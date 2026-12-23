//! The sound server as a mixer sees it, through libpulse, as GNOME's and
//! KDE's mixers and pavucontrol reach PipeWire (through pipewire-pulse)
//! or PulseAudio: its outputs and inputs with their ports, the programs
//! playing and recording, the sound cards with their profiles, and the
//! level of each, measured by peak-detecting recording streams as
//! pavucontrol measures them.
//!
//! This is wstk's `sound.Mixer` grown for a whole mixer: libpulse runs
//! its own thread; callers hold `lock` while they read the lists or
//! change something, and the thread writes `wake_fd` (an eventfd) when
//! a list changes. Levels change too often to wake the window for each:
//! it reads them on a timer of its own.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");

const gpa = std.heap.c_allocator;

pub const Port = struct {
    name: [:0]u8,
    description: []u8,
    /// False when the card knows nothing is plugged in.
    available: bool,
};

/// An output (sink) or an input (source).
pub const Device = struct {
    index: u32,
    name: [:0]u8,
    description: []u8,
    icon: []u8,
    /// Where its sound can be listened to: a sink's monitor, or the
    /// source itself.
    monitor: [:0]u8,
    volume: c.pa_cvolume,
    map: c.pa_channel_map,
    mute: bool,
    ports: []Port,
    active_port: ?usize,
    /// An output's monitor: what it plays, as an input. Programs can
    /// record from one, but it is not an input anyone plugged in.
    is_monitor: bool = false,

    fn deinit(d: *Device) void {
        for (d.ports) |p| {
            gpa.free(p.name);
            gpa.free(p.description);
        }
        gpa.free(d.ports);
        gpa.free(d.name);
        gpa.free(d.description);
        gpa.free(d.icon);
        gpa.free(d.monitor);
    }
};

/// A program playing (a sink input) or recording (a source output).
pub const Stream = struct {
    index: u32,
    /// The output it plays through, or the input it records from.
    device: u32,
    /// The program's name, what it plays, and its icon's name.
    app: []u8,
    media: []u8,
    icon: []u8,
    volume: c.pa_cvolume,
    map: c.pa_channel_map,
    mute: bool,
    /// False for a stream whose volume cannot be set, such as one passed
    /// through to the device undecoded.
    has_volume: bool,

    fn deinit(s: *Stream) void {
        gpa.free(s.app);
        gpa.free(s.media);
        gpa.free(s.icon);
    }
};

pub const Profile = struct {
    name: [:0]u8,
    description: []u8,
    available: bool,
};

pub const Card = struct {
    index: u32,
    name: [:0]u8,
    description: []u8,
    icon: []u8,
    profiles: []Profile,
    active: ?usize,

    fn deinit(k: *Card) void {
        for (k.profiles) |p| {
            gpa.free(p.name);
            gpa.free(p.description);
        }
        gpa.free(k.profiles);
        gpa.free(k.name);
        gpa.free(k.description);
        gpa.free(k.icon);
    }
};

pub const State = enum { connecting, ready, failed };

/// What a volume, mute or level belongs to.
pub const Kind = enum { sink, source, playback, recording };

/// What a meter measures: an output or input, or a program's stream on
/// the device it is on (moving it to another device is another meter).
pub const MeterKey = struct { kind: Kind, index: u32, device: u32 = c.PA_INVALID_INDEX };

const Meter = struct {
    key: MeterKey,
    stream: *c.pa_stream,
    /// The highest amplitude heard since the last tick, from 0 to 1.
    level: f32 = 0,
    /// The level the window draws, on a volume slider's scale.
    shown: f32 = 0,
    /// Kept by the last `watchMeters`.
    wanted: bool = true,
};

/// The lists the server sends, each asked for again whole when anything
/// in it changes; they are short.
const Facility = enum { sink, source, playback, recording, card, server };

pub const Mixer = struct {
    ml: ?*c.pa_threaded_mainloop = null,
    ctx: ?*c.pa_context = null,
    wake_fd: i32 = -1,
    state: State = .connecting,
    sinks: std.ArrayList(Device) = .empty,
    sources: std.ArrayList(Device) = .empty,
    playback: std.ArrayList(Stream) = .empty,
    recording: std.ArrayList(Stream) = .empty,
    cards: std.ArrayList(Card) = .empty,
    default_sink: ?[:0]u8 = null,
    default_source: ?[:0]u8 = null,
    /// The server's name and version, such as "PulseAudio (on PipeWire
    /// 1.6.12) 15.0.0".
    server_name: ?[]u8 = null,
    /// Counts the changes to the lists, so a page can tell its rows may
    /// have changed shape.
    generation: u32 = 0,
    /// Lists being received; each replaces its list at its end.
    new_sinks: std.ArrayList(Device) = .empty,
    new_sources: std.ArrayList(Device) = .empty,
    new_playback: std.ArrayList(Stream) = .empty,
    new_recording: std.ArrayList(Stream) = .empty,
    new_cards: std.ArrayList(Card) = .empty,
    /// A list asked for and not yet ended, and whether it changed again
    /// meanwhile and must be asked for once more: two answers at once
    /// would fill one new list together.
    asked: std.EnumSet(Facility) = .empty,
    again: std.EnumSet(Facility) = .empty,
    /// Our own client, whose meters' recording streams are not shown.
    own_client: u32 = c.PA_INVALID_INDEX,
    meters: std.ArrayList(*Meter) = .empty,

    /// Starts the thread and connects; `m` must not move.
    pub fn start(m: *Mixer, wake_fd: i32) void {
        m.wake_fd = wake_fd;
        if (m.ml == null) {
            m.ml = c.pa_threaded_mainloop_new() orelse return m.fail();
            if (c.pa_threaded_mainloop_start(m.ml) < 0) return m.fail();
        }
        m.lock();
        defer m.unlock();
        m.connect();
    }

    /// Connects again after the server went away.
    pub fn retry(m: *Mixer) void {
        if (m.ml == null) return m.start(m.wake_fd);
        m.lock();
        defer m.unlock();
        m.connect();
    }

    fn connect(m: *Mixer) void {
        m.closeMeters();
        if (m.ctx) |ctx| {
            c.pa_context_set_state_callback(ctx, null, null);
            c.pa_context_set_subscribe_callback(ctx, null, null);
            c.pa_context_disconnect(ctx);
            c.pa_context_unref(ctx);
            m.ctx = null;
        }
        m.asked = .empty;
        m.again = .empty;
        m.state = .connecting;
        const props = c.pa_proplist_new();
        defer c.pa_proplist_free(props);
        _ = c.pa_proplist_sets(props, c.PA_PROP_APPLICATION_ID, "org.waystep.mixer");
        _ = c.pa_proplist_sets(props, c.PA_PROP_APPLICATION_ICON_NAME, "waystep-mixer");
        const ctx = c.pa_context_new_with_proplist(c.pa_threaded_mainloop_get_api(m.ml), "Sound Mixer", props) orelse return m.fail();
        m.ctx = ctx;
        c.pa_context_set_state_callback(ctx, onState, m);
        c.pa_context_set_subscribe_callback(ctx, onEvent, m);
        if (c.pa_context_connect(ctx, null, c.PA_CONTEXT_NOAUTOSPAWN, null) < 0) m.fail();
    }

    fn fail(m: *Mixer) void {
        m.state = .failed;
        m.wake();
    }

    pub fn lock(m: *Mixer) void {
        if (m.ml) |ml| c.pa_threaded_mainloop_lock(ml);
    }

    pub fn unlock(m: *Mixer) void {
        if (m.ml) |ml| c.pa_threaded_mainloop_unlock(ml);
    }

    fn wake(m: *Mixer) void {
        const one: u64 = 1;
        _ = c.write(m.wake_fd, &one, 8);
    }

    pub fn devices(m: *Mixer, kind: Kind) *std.ArrayList(Device) {
        return if (kind == .sink or kind == .playback) &m.sinks else &m.sources;
    }

    pub fn streams(m: *Mixer, kind: Kind) *std.ArrayList(Stream) {
        return if (kind == .playback or kind == .sink) &m.playback else &m.recording;
    }

    /// Whether `d` is the output or input sound goes to when a program
    /// does not choose one.
    pub fn isDefault(m: *const Mixer, kind: Kind, d: *const Device) bool {
        const name = (if (kind == .sink) m.default_sink else m.default_source) orelse return false;
        return std.mem.eql(u8, d.name, name);
    }

    /// The device with server index `index` in `list`.
    pub fn find(list: []const Device, index: u32) ?usize {
        for (list, 0..) |d, i| if (d.index == index) return i;
        return null;
    }

    // ---- changes; hold the lock ----

    fn done(op: ?*c.pa_operation) void {
        if (op) |o| c.pa_operation_unref(o);
    }

    pub fn setVolume(m: *Mixer, kind: Kind, index: u32, v: *const c.pa_cvolume) void {
        const ctx = m.ctx orelse return;
        done(switch (kind) {
            .sink => c.pa_context_set_sink_volume_by_index(ctx, index, v, null, null),
            .source => c.pa_context_set_source_volume_by_index(ctx, index, v, null, null),
            .playback => c.pa_context_set_sink_input_volume(ctx, index, v, null, null),
            .recording => c.pa_context_set_source_output_volume(ctx, index, v, null, null),
        });
    }

    pub fn setMute(m: *Mixer, kind: Kind, index: u32, mute: bool) void {
        const ctx = m.ctx orelse return;
        const on: c_int = @intFromBool(mute);
        done(switch (kind) {
            .sink => c.pa_context_set_sink_mute_by_index(ctx, index, on, null, null),
            .source => c.pa_context_set_source_mute_by_index(ctx, index, on, null, null),
            .playback => c.pa_context_set_sink_input_mute(ctx, index, on, null, null),
            .recording => c.pa_context_set_source_output_mute(ctx, index, on, null, null),
        });
    }

    /// Makes `name` the output (`.sink`) or input (`.source`) programs use
    /// unless they choose another.
    pub fn setDefault(m: *Mixer, kind: Kind, name: [:0]const u8) void {
        const ctx = m.ctx orelse return;
        done(if (kind == .sink)
            c.pa_context_set_default_sink(ctx, name.ptr, null, null)
        else
            c.pa_context_set_default_source(ctx, name.ptr, null, null));
    }

    /// Moves a program's stream to another output or input.
    pub fn move(m: *Mixer, kind: Kind, stream: u32, device: u32) void {
        const ctx = m.ctx orelse return;
        done(if (kind == .playback)
            c.pa_context_move_sink_input_by_index(ctx, stream, device, null, null)
        else
            c.pa_context_move_source_output_by_index(ctx, stream, device, null, null));
    }

    pub fn setPort(m: *Mixer, kind: Kind, index: u32, port: [:0]const u8) void {
        const ctx = m.ctx orelse return;
        done(if (kind == .sink)
            c.pa_context_set_sink_port_by_index(ctx, index, port.ptr, null, null)
        else
            c.pa_context_set_source_port_by_index(ctx, index, port.ptr, null, null));
    }

    pub fn setProfile(m: *Mixer, card: u32, profile: [:0]const u8) void {
        const ctx = m.ctx orelse return;
        done(c.pa_context_set_card_profile_by_index(ctx, card, profile.ptr, null, null));
    }

    // ---- levels; hold the lock ----

    /// Measures exactly the levels in `keys` from now on: meters not
    /// named stop, and those named start. A page names what it shows,
    /// so a microphone is only listened to while its level is on screen.
    pub fn watchMeters(m: *Mixer, keys: []const MeterKey) void {
        for (m.meters.items) |mt| mt.wanted = false;
        for (keys) |k| {
            if (m.meterFor(k)) |mt| {
                mt.wanted = true;
            } else if (m.openMeter(k)) |mt| {
                m.meters.append(gpa, mt) catch closeMeter(mt);
            }
        }
        var i: usize = 0;
        while (i < m.meters.items.len) {
            const mt = m.meters.items[i];
            if (mt.wanted) {
                i += 1;
            } else {
                closeMeter(mt);
                _ = m.meters.swapRemove(i);
            }
        }
    }

    fn meterFor(m: *const Mixer, k: MeterKey) ?*Meter {
        for (m.meters.items) |mt| if (std.meta.eql(mt.key, k)) return mt;
        return null;
    }

    /// The level of `k` as last drawn, from 0 to 1, on the scale of a
    /// volume slider: the cube root of the amplitude, as PulseAudio's
    /// volumes are the cube root of their gain, so a sound at full scale
    /// played at 70% shows at 70%.
    pub fn level(m: *const Mixer, k: MeterKey) f32 {
        return if (m.meterFor(k)) |mt| mt.shown else 0;
    }

    /// Lets the levels fall towards the peaks heard since the last tick,
    /// as a meter's needle falls back: called on the window's timer.
    /// True when a level moved enough to draw again.
    pub fn tickMeters(m: *Mixer) bool {
        var moved = false;
        for (m.meters.items) |mt| {
            const next = fall(mt.shown, std.math.cbrt(mt.level));
            mt.level = 0;
            if (@abs(next - mt.shown) >= 0.004) moved = true;
            mt.shown = next;
        }
        return moved;
    }

    fn openMeter(m: *Mixer, k: MeterKey) ?*Meter {
        const ctx = m.ctx orelse return null;
        if (m.state != .ready) return null;
        const list = m.devices(k.kind).items;
        const on = if (k.kind == .sink or k.kind == .source) k.index else k.device;
        const dev = &list[find(list, on) orelse return null];
        var spec: c.pa_sample_spec = .{
            .format = if (builtin.cpu.arch.endian() == .little) c.PA_SAMPLE_FLOAT32LE else c.PA_SAMPLE_FLOAT32BE,
            .rate = 25,
            .channels = 1,
        };
        const s = c.pa_stream_new(ctx, "Peak detect", &spec, null) orelse return null;
        // A program's own sound, out of what its output plays.
        if (k.kind == .playback) _ = c.pa_stream_set_monitor_stream(s, k.index);
        const mt = gpa.create(Meter) catch {
            c.pa_stream_unref(s);
            return null;
        };
        mt.* = .{ .key = k, .stream = s };
        c.pa_stream_set_read_callback(s, onPeak, mt);
        var attr = std.mem.zeroes(c.pa_buffer_attr);
        attr.fragsize = @sizeOf(f32);
        attr.maxlength = std.math.maxInt(u32);
        // The device stays awake while its level shows, as GNOME's meters
        // keep it: pipewire-pulse does not answer a stream that lets a
        // suspended device sleep until it wakes, so its meter could
        // neither show a level nor be closed.
        const flags = c.PA_STREAM_DONT_MOVE | c.PA_STREAM_PEAK_DETECT | c.PA_STREAM_ADJUST_LATENCY;
        if (c.pa_stream_connect_record(s, dev.monitor.ptr, &attr, @intCast(flags)) < 0) {
            closeMeter(mt);
            return null;
        }
        return mt;
    }

    /// Stops measuring `mt`. libpulse cannot disconnect a stream the
    /// server has not answered yet, as when a tab is left at once: such
    /// a stream is disconnected when the answer comes, or the server
    /// would keep it.
    fn closeMeter(mt: *Meter) void {
        const s = mt.stream;
        gpa.destroy(mt);
        c.pa_stream_set_read_callback(s, null, null);
        if (c.pa_stream_get_state(s) == c.PA_STREAM_CREATING) {
            c.pa_stream_set_state_callback(s, onClosingState, null);
            return;
        }
        _ = c.pa_stream_disconnect(s);
        c.pa_stream_unref(s);
    }

    /// A meter closed before the server answered: disconnected once it
    /// is, and let go once it ends.
    fn onClosingState(s: ?*c.pa_stream, _: ?*anyopaque) callconv(.c) void {
        switch (c.pa_stream_get_state(s)) {
            c.PA_STREAM_READY => _ = c.pa_stream_disconnect(s),
            c.PA_STREAM_FAILED, c.PA_STREAM_TERMINATED => {
                c.pa_stream_set_state_callback(s, null, null);
                c.pa_stream_unref(s);
            },
            else => {},
        }
    }

    fn closeMeters(m: *Mixer) void {
        for (m.meters.items) |mt| closeMeter(mt);
        m.meters.clearRetainingCapacity();
    }

    // ---- libpulse's thread ----

    fn onPeak(s: ?*c.pa_stream, _: usize, data: ?*anyopaque) callconv(.c) void {
        const mt: *Meter = @ptrCast(@alignCast(data));
        var p: ?*const anyopaque = null;
        var n: usize = 0;
        if (c.pa_stream_peek(s, &p, &n) < 0) return;
        // A hole in the stream, to be dropped too.
        if (p == null) {
            if (n > 0) _ = c.pa_stream_drop(s);
            return;
        }
        const samples: [*]align(1) const f32 = @ptrCast(p.?);
        for (samples[0 .. n / @sizeOf(f32)]) |v| mt.level = @max(mt.level, @min(@abs(v), 1));
        _ = c.pa_stream_drop(s);
    }

    fn onState(ctx: ?*c.pa_context, data: ?*anyopaque) callconv(.c) void {
        const m: *Mixer = @ptrCast(@alignCast(data));
        switch (c.pa_context_get_state(ctx)) {
            c.PA_CONTEXT_READY => {
                m.state = .ready;
                m.own_client = c.pa_context_get_index(ctx);
                done(c.pa_context_subscribe(ctx, c.PA_SUBSCRIPTION_MASK_SINK | c.PA_SUBSCRIPTION_MASK_SOURCE |
                    c.PA_SUBSCRIPTION_MASK_SINK_INPUT | c.PA_SUBSCRIPTION_MASK_SOURCE_OUTPUT |
                    c.PA_SUBSCRIPTION_MASK_CARD | c.PA_SUBSCRIPTION_MASK_SERVER, null, null));
                inline for (comptime std.enums.values(Facility)) |f| m.refresh(f);
            },
            c.PA_CONTEXT_FAILED, c.PA_CONTEXT_TERMINATED => {
                m.state = .failed;
                // Its streams went with it.
                for (m.meters.items) |mt| {
                    c.pa_stream_set_read_callback(mt.stream, null, null);
                    c.pa_stream_unref(mt.stream);
                    gpa.destroy(mt);
                }
                m.meters.clearRetainingCapacity();
                inline for (.{ &m.sinks, &m.sources, &m.playback, &m.recording, &m.cards, &m.new_sinks, &m.new_sources, &m.new_playback, &m.new_recording, &m.new_cards }) |l| {
                    for (l.items) |*d| d.deinit();
                    l.clearRetainingCapacity();
                }
                m.generation +%= 1;
                m.wake();
            },
            else => {},
        }
    }

    fn refresh(m: *Mixer, comptime f: Facility) void {
        if (m.asked.contains(f)) return m.again.insert(f);
        const ctx = m.ctx;
        m.asked.insert(f);
        const op = switch (f) {
            .sink => c.pa_context_get_sink_info_list(ctx, onSink, m),
            .source => c.pa_context_get_source_info_list(ctx, onSource, m),
            .playback => c.pa_context_get_sink_input_info_list(ctx, onPlayback, m),
            .recording => c.pa_context_get_source_output_info_list(ctx, onRecording, m),
            .card => c.pa_context_get_card_info_list(ctx, onCard, m),
            .server => c.pa_context_get_server_info(ctx, onServer, m),
        };
        if (op == null) m.asked.remove(f);
        done(op);
    }

    fn onEvent(_: ?*c.pa_context, t: c.pa_subscription_event_type_t, _: u32, data: ?*anyopaque) callconv(.c) void {
        const m: *Mixer = @ptrCast(@alignCast(data));
        switch (t & c.PA_SUBSCRIPTION_EVENT_FACILITY_MASK) {
            c.PA_SUBSCRIPTION_EVENT_SINK => m.refresh(.sink),
            c.PA_SUBSCRIPTION_EVENT_SOURCE => m.refresh(.source),
            c.PA_SUBSCRIPTION_EVENT_SINK_INPUT => m.refresh(.playback),
            c.PA_SUBSCRIPTION_EVENT_SOURCE_OUTPUT => m.refresh(.recording),
            c.PA_SUBSCRIPTION_EVENT_CARD => m.refresh(.card),
            c.PA_SUBSCRIPTION_EVENT_SERVER => m.refresh(.server),
            else => {},
        }
    }

    /// Ends list `f`: at its end (`eol` > 0) the new list replaces the one
    /// shown, after an error it is dropped. A change heard meanwhile asks
    /// for it again.
    fn finish(m: *Mixer, comptime f: Facility, comptime T: type, list: *std.ArrayList(T), new: *std.ArrayList(T), eol: c_int) void {
        if (eol > 0) {
            for (list.items) |*d| d.deinit();
            list.deinit(gpa);
            list.* = new.*;
            new.* = .empty;
            m.generation +%= 1;
            m.wake();
        } else {
            for (new.items) |*d| d.deinit();
            new.clearRetainingCapacity();
        }
        m.asked.remove(f);
        if (m.again.contains(f)) {
            m.again.remove(f);
            m.refresh(f);
        }
    }

    fn onSink(_: ?*c.pa_context, info: [*c]const c.pa_sink_info, eol: c_int, data: ?*anyopaque) callconv(.c) void {
        const m: *Mixer = @ptrCast(@alignCast(data));
        if (eol != 0) return m.finish(.sink, Device, &m.sinks, &m.new_sinks, eol);
        const i = info.*;
        if (deviceOf(i, i.monitor_source_name, "audio-card")) |d| m.new_sinks.append(gpa, d) catch {};
    }

    fn onSource(_: ?*c.pa_context, info: [*c]const c.pa_source_info, eol: c_int, data: ?*anyopaque) callconv(.c) void {
        const m: *Mixer = @ptrCast(@alignCast(data));
        if (eol != 0) return m.finish(.source, Device, &m.sources, &m.new_sources, eol);
        const i = info.*;
        var d = deviceOf(i, i.name, "audio-input-microphone") orelse return;
        d.is_monitor = i.monitor_of_sink != c.PA_INVALID_INDEX;
        m.new_sources.append(gpa, d) catch d.deinit();
    }

    fn onPlayback(_: ?*c.pa_context, info: [*c]const c.pa_sink_input_info, eol: c_int, data: ?*anyopaque) callconv(.c) void {
        const m: *Mixer = @ptrCast(@alignCast(data));
        if (eol != 0) return m.finish(.playback, Stream, &m.playback, &m.new_playback, eol);
        const i = info.*;
        if (hidden(i.proplist)) return;
        if (streamOf(i, i.sink, i.has_volume != 0)) |s| m.new_playback.append(gpa, s) catch {};
    }

    fn onRecording(_: ?*c.pa_context, info: [*c]const c.pa_source_output_info, eol: c_int, data: ?*anyopaque) callconv(.c) void {
        const m: *Mixer = @ptrCast(@alignCast(data));
        if (eol != 0) return m.finish(.recording, Stream, &m.recording, &m.new_recording, eol);
        const i = info.*;
        // Our own meters, and other mixers'.
        if (i.client == m.own_client or hidden(i.proplist)) return;
        if (prop(i.proplist, "resample.peaks")) |v| if (std.mem.eql(u8, v, "true")) return;
        if (streamOf(i, i.source, i.has_volume != 0)) |s| m.new_recording.append(gpa, s) catch {};
    }

    fn onCard(_: ?*c.pa_context, info: [*c]const c.pa_card_info, eol: c_int, data: ?*anyopaque) callconv(.c) void {
        const m: *Mixer = @ptrCast(@alignCast(data));
        if (eol != 0) return m.finish(.card, Card, &m.cards, &m.new_cards, eol);
        if (cardOf(info.*)) |k| m.new_cards.append(gpa, k) catch {};
    }

    fn onServer(_: ?*c.pa_context, info: [*c]const c.pa_server_info, data: ?*anyopaque) callconv(.c) void {
        const m: *Mixer = @ptrCast(@alignCast(data));
        m.asked.remove(.server);
        if (info != null) {
            inline for (.{ .{ &m.default_sink, info.*.default_sink_name }, .{ &m.default_source, info.*.default_source_name } }) |p| {
                if (p[0].*) |old| gpa.free(old);
                p[0].* = if (p[1]) |n| gpa.dupeSentinel(u8, std.mem.span(n), 0) catch null else null;
            }
            if (m.server_name) |old| gpa.free(old);
            m.server_name = std.fmt.allocPrint(gpa, "{s} {s}", .{ span(info.*.server_name), span(info.*.server_version) }) catch null;
            m.generation +%= 1;
            m.wake();
        }
        if (m.again.contains(.server)) {
            m.again.remove(.server);
            m.refresh(.server);
        }
    }
};

/// How far a meter falls in one tick of the window's timer (25 a
/// second) towards a lower peak: a third of the way, so silence empties
/// it in about half a second. A higher peak shows at once.
fn fall(shown: f32, peak: f32) f32 {
    if (peak >= shown) return peak;
    const next = shown - (shown - peak) / 3;
    return if (next < 0.004) 0 else next;
}

/// Streams that belong to the sound system rather than a program: filter
/// chains' own streams (such as speaker protection), and other mixers'
/// meters.
fn hidden(pl: ?*c.pa_proplist) bool {
    if (prop(pl, "node.virtual")) |v| if (std.mem.eql(u8, v, "true")) return true;
    const id = prop(pl, c.PA_PROP_APPLICATION_ID) orelse return false;
    for ([_][]const u8{ "org.waystep.mixer", "org.PulseAudio.pavucontrol", "org.gnome.VolumeControl", "org.kde.kmixd" }) |other|
        if (std.mem.eql(u8, id, other)) return true;
    return false;
}

fn prop(pl: ?*c.pa_proplist, key: [*:0]const u8) ?[]const u8 {
    const v = c.pa_proplist_gets(pl, key) orelse return null;
    const s = std.mem.span(v);
    return if (s.len == 0) null else s;
}

fn dupe(s: []const u8) ![]u8 {
    return gpa.dupe(u8, s);
}

fn dupeZ(s: []const u8) ![:0]u8 {
    return gpa.dupeSentinel(u8, s, 0);
}

fn span(s: [*c]const u8) []const u8 {
    return if (s == null) "" else std.mem.span(s);
}

/// A sink or source from its info; `monitor` is where its level is
/// heard, `icon` the icon when the server names none.
fn deviceOf(info: anytype, monitor: [*c]const u8, icon: []const u8) ?Device {
    const name = dupeZ(span(info.name)) catch return null;
    var d: Device = .{
        .index = info.index,
        .name = name,
        .description = &.{},
        .icon = &.{},
        .monitor = dupeZ(span(monitor)) catch {
            gpa.free(name);
            return null;
        },
        .volume = info.volume,
        .map = info.channel_map,
        .mute = info.mute != 0,
        .ports = &.{},
        .active_port = null,
    };
    fill(&d, info, icon) catch {
        d.deinit();
        return null;
    };
    return d;
}

fn fill(d: *Device, info: anytype, icon: []const u8) !void {
    d.description = try dupe(if (info.description != null) span(info.description) else d.name);
    d.icon = try dupe(prop(info.proplist, c.PA_PROP_DEVICE_ICON_NAME) orelse icon);
    const n: usize = info.n_ports;
    const ports = try gpa.alloc(Port, n);
    var kept: usize = 0;
    errdefer {
        for (ports[0..kept]) |p| {
            gpa.free(p.name);
            gpa.free(p.description);
        }
        gpa.free(ports);
    }
    for (0..n) |i| {
        const p = info.ports[i];
        const name = try dupeZ(span(p.*.name));
        ports[kept] = .{
            .name = name,
            .description = dupe(if (p.*.description != null) span(p.*.description) else name) catch {
                gpa.free(name);
                return error.OutOfMemory;
            },
            .available = p.*.available != c.PA_PORT_AVAILABLE_NO,
        };
        if (p == info.active_port) d.active_port = kept;
        kept += 1;
    }
    d.ports = ports;
}

/// A sink input or source output from its info, on device `on`.
fn streamOf(info: anytype, on: u32, has_volume: bool) ?Stream {
    const pl = info.proplist;
    const media: []const u8 = prop(pl, c.PA_PROP_MEDIA_NAME) orelse span(info.name);
    const app = prop(pl, c.PA_PROP_APPLICATION_NAME) orelse media;
    // The icon the program names, else one named after its program file,
    // as KDE's mixer finds one.
    const icon = prop(pl, c.PA_PROP_APPLICATION_ICON_NAME) orelse prop(pl, c.PA_PROP_MEDIA_ICON_NAME) orelse
        prop(pl, c.PA_PROP_APPLICATION_PROCESS_BINARY) orelse "";
    var s: Stream = .{
        .index = info.index,
        .device = on,
        .app = dupe(app) catch return null,
        .media = &.{},
        .icon = &.{},
        .volume = info.volume,
        .map = info.channel_map,
        .mute = info.mute != 0,
        .has_volume = has_volume,
    };
    s.media = dupe(if (std.mem.eql(u8, media, app)) "" else media) catch {
        s.deinit();
        return null;
    };
    s.icon = dupe(icon) catch {
        s.deinit();
        return null;
    };
    return s;
}

fn cardOf(info: c.pa_card_info) ?Card {
    var k: Card = .{
        .index = info.index,
        .name = dupeZ(span(info.name)) catch return null,
        .description = &.{},
        .icon = &.{},
        .profiles = &.{},
        .active = null,
    };
    k.description = dupe(prop(info.proplist, c.PA_PROP_DEVICE_DESCRIPTION) orelse k.name) catch {
        k.deinit();
        return null;
    };
    k.icon = dupe(prop(info.proplist, c.PA_PROP_DEVICE_ICON_NAME) orelse "audio-card") catch {
        k.deinit();
        return null;
    };
    const n: usize = info.n_profiles;
    const profiles = gpa.alloc(Profile, n) catch {
        k.deinit();
        return null;
    };
    var kept: usize = 0;
    for (0..n) |i| {
        const p = info.profiles2[i];
        const name = dupeZ(span(p.*.name)) catch break;
        const desc = dupe(if (p.*.description != null) span(p.*.description) else name) catch {
            gpa.free(name);
            break;
        };
        profiles[kept] = .{ .name = name, .description = desc, .available = p.*.available != 0 };
        if (p == info.active_profile2) k.active = kept;
        kept += 1;
    }
    k.profiles = profiles[0..kept];
    if (kept < n) {
        // Short of memory: the profiles read so far, in their own slice.
        k.profiles = gpa.realloc(profiles, kept) catch profiles[0..kept];
    }
    return k;
}

test "a meter shows a louder peak at once and falls back to silence" {
    try std.testing.expectEqual(@as(f32, 0.8), fall(0.2, 0.8));
    // A third of the way down each tick, not straight to the peak.
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), fall(0.9, 0.0), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), fall(0.9, 0.6), 0.0001);
    var v: f32 = 1;
    var ticks: usize = 0;
    while (v > 0) : (ticks += 1) v = fall(v, 0);
    // About half a second at 25 ticks a second, and then exactly empty.
    try std.testing.expect(ticks >= 10 and ticks <= 16);
    try std.testing.expectEqual(@as(f32, 0), v);
}
