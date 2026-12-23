//! The mixer's pages, as pavucontrol's tabs divide them and GNOME's and
//! KDE's sound settings show each item: the programs playing sound and
//! those recording it, each with its icon, volume, level, mute and the
//! device it is on; the outputs and inputs with their port, volume,
//! level, mute and balance, and which is the default; and the sound
//! cards' profiles. Every change goes to the sound server at once.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const Layout = ui.Layout;
const Handle = Layout.Handle;
const sound = toolkit.sound;
const pulse = @import("pulse.zig");
const Kind = pulse.Kind;
const Icons = @import("icons.zig").Icons;

const gpa = std.heap.c_allocator;

pub const Tab = enum { playback, recording, outputs, inputs, configuration };
pub const titles = [_][]const u8{ "Playback", "Recording", "Output Devices", "Input Devices", "Configuration" };

/// The icon beside each row, the height of a level meter, and the room
/// above and below a row's contents.
const icon_size = 32;
const meter_h = 5;
const pad = 8;
/// How long a turn of the wheel's volume is shown before the server's.
const wheel_hold_ms = 400;

/// What a row shows, from which its layout is built: the same for
/// measuring its height as for drawing it.
const Spec = struct {
    name: []const u8,
    /// Smaller, after the name: what a program plays.
    detail: []const u8 = "",
    /// A pop-up at the right of the name: a program's device, a device's
    /// port or a card's profile, labelled `choice_label` when not null.
    choices: []const []const u8 = &.{},
    choice_label: ?[]const u8 = null,
    /// A Default radio button, for a device.
    default: bool = false,
    volume: bool = true,
    /// "Volume" (and "Balance") before the sliders, for a device.
    labels: bool = false,
    balance: bool = false,
};

const Parts = struct {
    icon: Handle,
    name: Handle,
    detail: Handle,
    choice_label: ?Handle = null,
    choice: ?Handle = null,
    default: ?Handle = null,
    volume_label: ?Handle = null,
    bar: ?Handle = null,
    meter: ?Handle = null,
    percent: ?Handle = null,
    mute: ?Handle = null,
    balance: ?struct { label: Handle, bar: Handle, left: Handle, right: Handle } = null,
};

/// Lays a row out in `l`: its icon, beside its name over its controls.
fn build(l: *Layout, s: Spec) !Parts {
    const line = l.theme.metrics.line_height;
    const row = try l.row(l.root, .{});
    var p: Parts = .{
        .icon = try l.leaf(row, .fixed(icon_size), .fixed(icon_size), .{ .@"align" = .start }),
        .name = undefined,
        .detail = undefined,
    };
    const body = try l.column(row, .{ .expand = true, .spacing = .half });
    const head = try l.row(body, .{});
    p.name = try l.label(head, s.name, .normal, .{ .min_width = 3 * line, .@"align" = .center });
    // The detail takes the room left, so what follows sits at the right.
    p.detail = try l.label(head, s.detail, .small, .{ .min_width = 0, .expand = true, .@"align" = .center });
    if (s.choices.len > 0) {
        if (s.choice_label) |t| p.choice_label = try l.label(head, t, .normal, .{ .@"align" = .center });
        p.choice = try l.popUp(head, s.choices, .{ .min_width = 6 * line, .max_width = 16 * line, .@"align" = .center });
    }
    if (s.default) p.default = try l.checkBox(head, "Default", .{ .@"align" = .center });
    if (!s.volume) return p;

    const g = try l.grid(body, if (s.labels) 4 else 3, .{});
    if (s.labels) p.volume_label = try l.label(g, "Volume", .normal, .{ .@"align" = .start, .min_height = Layout.slider_height });
    // The level under the slider, as wide as its track.
    const cell = try l.column(g, .{ .expand = true, .spacing = .{ .px = 1 } });
    p.bar = try l.slider(cell, .{ .expand = true });
    p.meter = try l.leaf(cell, .{}, .fixed(meter_h), .{});
    p.percent = try l.label(g, "150%", .normal, .{ .@"align" = .start, .min_height = Layout.slider_height });
    p.mute = try l.checkBox(g, "Mute", .{ .@"align" = .start });
    if (s.balance) {
        const label = try l.label(g, "Balance", .normal, .{ .@"align" = .start, .min_height = Layout.slider_height });
        const bcell = try l.column(g, .{ .spacing = .none });
        const bar = try l.slider(bcell, .{ .expand = true });
        const ends = try l.row(bcell, .{ .spacing = .none });
        const left = try l.label(ends, "Left", .small, .{});
        _ = try l.glue(ends);
        p.balance = .{ .label = label, .bar = bar, .left = left, .right = try l.label(ends, "Right", .small, .{}) };
    }
    return p;
}

pub const Pages = struct {
    mixer: *pulse.Mixer,
    icons: *Icons,
    /// Volumes may go to 150%, as GNOME's over-amplification and KDE's
    /// Raise Maximum Volume let them.
    louder: bool = false,
    /// The slider being dragged or turned with the wheel and its value,
    /// shown instead of the server's until the server catches up: while
    /// the drag lasts, or until `until_ms` after a turn of the wheel, so
    /// quick turns add up instead of each starting from the server's
    /// value before the last.
    held: ?struct { id: Id, value: f32, until_ms: i64 = 0 } = null,
    views: [titles.len]Ui.RowView = @splat(.init(72)),
    /// The mixer's generation the views' row heights were measured at.
    generation: u32 = 0,
    /// The levels this pass shows, given to the mixer at its end.
    meters: std.ArrayList(pulse.MeterKey) = .empty,
    /// This pass's inputs (sources but monitors), by index into the
    /// mixer's sources, and the pop-ups' items.
    inputs: []usize = &.{},
    sink_names: []const []const u8 = &.{},
    source_names: []const []const u8 = &.{},

    /// The page of `tab` in `area`. Hold the mixer's lock.
    pub fn pass(p: *Pages, u: *Ui, tab: Tab, area: Rect) !void {
        const m = p.mixer;
        p.meters.clearRetainingCapacity();
        defer m.watchMeters(p.meters.items);
        if (m.generation != p.generation) {
            p.generation = m.generation;
            for (&p.views) |*v| v.invalidate();
        }
        if (m.state != .ready) return p.server(u, area);

        const a = u.arena.allocator();
        p.sink_names = try names(a, m.sinks.items);
        p.source_names = try names(a, m.sources.items);
        var inputs: std.ArrayList(usize) = .empty;
        for (m.sources.items, 0..) |d, i| if (!d.is_monitor) try inputs.append(a, i);
        p.inputs = inputs.items;

        const count = switch (tab) {
            .playback => m.playback.items.len,
            .recording => m.recording.items.len,
            .outputs => m.sinks.items.len,
            .inputs => p.inputs.len,
            .configuration => m.cards.items.len,
        };
        if (count == 0) return empty(u, area, switch (tab) {
            .playback => "No programs are playing sound.",
            .recording => "No programs are recording sound.",
            .outputs => "No output devices were found.",
            .inputs => "No input devices were found.",
            .configuration => "No sound cards were found.",
        });
        var rows = try u.beginRows(Id.of("rows", @backingInt(tab)), area, count, &p.views[@backingInt(tab)], Heights{ .p = p, .tab = tab });
        defer rows.end();
        while (rows.next()) |r| {
            // An etched line between rows.
            if (r.index > 0) {
                u.fill(.{ .x = r.rect.x, .y = r.rect.y, .w = r.rect.w, .h = 1 }, u.theme.palette.shade);
                u.fill(.{ .x = r.rect.x, .y = r.rect.y + 1, .w = r.rect.w, .h = 1 }, u.theme.palette.white);
            }
            const inner: Rect = .{ .x = r.rect.x + 4, .y = r.rect.y + pad, .w = r.rect.w - 8, .h = r.rect.h - 2 * pad };
            const row = try p.spec(u, tab, r.index);
            var l = try u.layout(inner, .{});
            const parts = try build(&l, row);
            l.solve();
            p.header(u, &l, parts, row, try p.iconNames(u, tab, r.index));
            switch (tab) {
                .playback => try p.stream(u, &l, parts, row, .playback, r.index),
                .recording => try p.stream(u, &l, parts, row, .recording, r.index),
                .outputs => try p.device(u, &l, parts, row, .sink, r.index),
                .inputs => try p.device(u, &l, parts, row, .source, p.inputs[r.index]),
                .configuration => try p.card(u, &l, parts, row, &m.cards.items[r.index]),
            }
        }
    }

    /// Row heights for `beginRows`: each row laid out at the width it
    /// will be drawn at.
    const Heights = struct {
        p: *Pages,
        tab: Tab,

        pub fn rowHeight(h: Heights, u: *Ui, i: usize, width: i32) i32 {
            const s = h.p.spec(u, h.tab, i) catch return 80;
            var l = u.layout(.{ .w = width - 8, .h = 1000 }, .{}) catch return 80;
            _ = build(&l, s) catch return 80;
            return @max(icon_size, l.preferredHeight()) + 2 * pad;
        }
    };

    /// What row `i` of `tab` shows. Its strings live for the pass.
    fn spec(p: *Pages, u: *Ui, tab: Tab, i: usize) !Spec {
        const m = p.mixer;
        const a = u.arena.allocator();
        switch (tab) {
            .playback, .recording => {
                const s = &(if (tab == .playback) m.playback else m.recording).items[i];
                const choices = if (tab == .playback) p.sink_names else p.source_names;
                return .{ .name = s.app, .detail = s.media, .choices = if (choices.len > 1) choices else &.{} };
            },
            .outputs, .inputs => {
                const d = if (tab == .outputs) &m.sinks.items[i] else &m.sources.items[p.inputs[i]];
                var ports: []const []const u8 = &.{};
                if (d.ports.len > 1) {
                    const items = try a.alloc([]const u8, d.ports.len);
                    for (d.ports, items) |port, *it| it.* = if (port.available) port.description else try std.fmt.allocPrint(a, "{s} (unplugged)", .{port.description});
                    ports = items;
                }
                return .{
                    .name = d.description,
                    .choices = ports,
                    .default = true,
                    .labels = true,
                    .balance = tab == .outputs and d.map.channels > 1 and c.pa_channel_map_can_balance(&d.map) != 0,
                };
            },
            .configuration => {
                const k = &m.cards.items[i];
                const items = try a.alloc([]const u8, k.profiles.len);
                for (k.profiles, items) |pr, *it| it.* = if (pr.available) pr.description else try std.fmt.allocPrint(a, "{s} (unavailable)", .{pr.description});
                return .{ .name = k.description, .choices = items, .choice_label = "Profile", .volume = false };
            },
        }
    }

    /// The icons to try for row `i`, the best first.
    fn iconNames(p: *Pages, u: *Ui, tab: Tab, i: usize) ![]const []const u8 {
        const m = p.mixer;
        const a = u.arena.allocator();
        return switch (tab) {
            .playback => try a.dupe([]const u8, &.{ m.playback.items[i].icon, "applications-multimedia", "audio-x-generic" }),
            .recording => try a.dupe([]const u8, &.{ m.recording.items[i].icon, "audio-input-microphone", "applications-multimedia" }),
            .outputs => try a.dupe([]const u8, &.{ m.sinks.items[i].icon, "audio-card", "audio-speakers" }),
            .inputs => try a.dupe([]const u8, &.{ m.sources.items[p.inputs[i]].icon, "audio-input-microphone", "audio-card" }),
            .configuration => try a.dupe([]const u8, &.{ m.cards.items[i].icon, "audio-card" }),
        };
    }

    fn header(p: *Pages, u: *Ui, l: *const Layout, parts: Parts, s: Spec, icon_names: []const []const u8) void {
        if (!u.painting()) return;
        if (p.icons.get(icon_names, u.devicePixels(icon_size))) |img| u.image(img, l.rect(parts.icon));
        var buf: [256]u8 = undefined;
        const nr = l.rect(parts.name);
        u.label(nr, ui.fit(u.theme.fonts.normal, s.name, nr.w - 8, &buf), .{});
        const dr = l.rect(parts.detail);
        u.label(dr, ui.fit(u.theme.small, s.detail, dr.w - 8, &buf), .{ .font = u.theme.small, .color = u.theme.palette.secondary });
        if (parts.choice_label) |h| u.label(l.rect(h), s.choice_label.?, .{});
    }

    fn stream(p: *Pages, u: *Ui, l: *const Layout, parts: Parts, s: Spec, comptime kind: Kind, i: usize) !void {
        const m = p.mixer;
        const st = &m.streams(kind).items[i];
        if (parts.choice) |h| {
            const devs = m.devices(kind).items;
            var sel = pulse.Mixer.find(devs, st.device) orelse 0;
            if (try u.popUp(Id.of("device-" ++ @tagName(kind), st.index), l.rect(h), &sel, .{ .items = s.choices }))
                m.move(kind, st.index, devs[sel].index);
        }
        p.volume(u, l, parts, kind, st.index, st.volume, st.mute, st.has_volume, .{ .kind = kind, .index = st.index, .device = st.device });
    }

    fn device(p: *Pages, u: *Ui, l: *const Layout, parts: Parts, s: Spec, comptime kind: Kind, i: usize) !void {
        const m = p.mixer;
        const d = &m.devices(kind).items[i];
        if (parts.choice) |h| {
            var sel = d.active_port orelse 0;
            if (try u.popUp(Id.of("port-" ++ @tagName(kind), d.index), l.rect(h), &sel, .{ .items = s.choices }))
                m.setPort(kind, d.index, d.ports[sel].name);
        }
        if (parts.default) |h| if (u.radio(Id.of("default-" ++ @tagName(kind), d.index), l.rect(h), "Default", m.isDefault(kind, d)))
            m.setDefault(kind, d.name);
        if (parts.volume_label) |h| u.label(l.rect(h), "Volume", .{});
        p.volume(u, l, parts, kind, d.index, d.volume, d.mute, true, .{ .kind = kind, .index = d.index });
        if (parts.balance) |b| {
            u.label(l.rect(b.label), "Balance", .{});
            if (p.slider(u, Id.of("balance-" ++ @tagName(kind), d.index), l.rect(b.bar), c.pa_cvolume_get_balance(&d.volume, &d.map), -1, 1)) |v| {
                var vol = d.volume;
                // Snap to the middle, as it is hard to hit by hand.
                _ = c.pa_cvolume_set_balance(&vol, &d.map, if (@abs(v) < 0.04) 0 else v);
                m.setVolume(kind, d.index, &vol);
            }
            u.label(l.rect(b.left), "Left", .{ .font = u.theme.small });
            u.label(l.rect(b.right), "Right", .{ .font = u.theme.small, .alignment = .right });
        }
    }

    fn card(p: *Pages, u: *Ui, l: *const Layout, parts: Parts, s: Spec, k: *const pulse.Card) !void {
        const h = parts.choice orelse return;
        var sel = k.active orelse 0;
        if (try u.popUp(Id.of("profile", k.index), l.rect(h), &sel, .{ .items = s.choices }))
            p.mixer.setProfile(k.index, k.profiles[sel].name);
    }

    /// A row's volume slider with its percentage and level under it, and
    /// its mute switch.
    fn volume(p: *Pages, u: *Ui, l: *const Layout, parts: Parts, comptime kind: Kind, index: u32, vol: c.pa_cvolume, mute: bool, settable: bool, key: pulse.MeterKey) void {
        const m = p.mixer;
        const lvl = sound.level(&vol);
        const max: f32 = if (p.louder) 1.5 else 1;
        const wid = Id.of("volume-" ++ @tagName(kind), index);
        if (p.slider(u, wid, l.rect(parts.bar.?), @min(lvl, max), 0, max)) |v| if (settable) {
            const nv = sound.withLevel(vol, v);
            m.setVolume(kind, index, &nv);
        };
        var buf: [16]u8 = undefined;
        const shown = p.shownValue(u, wid, lvl);
        u.label(l.rect(parts.percent.?), std.fmt.bufPrint(&buf, "{d}%", .{@as(u32, @intFromFloat(@round(shown * 100)))}) catch "", .{ .alignment = .right });
        var on = mute;
        if (u.checkBox(Id.of("mute-" ++ @tagName(kind), index), l.rect(parts.mute.?), "Mute", &on)) m.setMute(kind, index, on);
        p.meters.append(gpa, key) catch {};
        // On the slider's scale, so a full-scale sound stops under the
        // 100% mark.
        meter(u, l.rect(parts.meter.?), m.level(key) / max);
    }

    /// A slider showing `actual`, the server's value. Returns the new value while it moves.
    fn slider(p: *Pages, u: *Ui, wid: Id, r: Rect, actual: f32, min: f32, max: f32) ?f32 {
        var v = p.shownValue(u, wid, actual);
        const moved = u.slider(wid, r, &v, .{ .min = min, .max = max });
        if (u.active == wid) {
            p.held = .{ .id = wid, .value = v };
        } else if (moved) {
            p.held = .{ .id = wid, .value = v, .until_ms = nowMs() + wheel_hold_ms };
        } else if (p.held) |h| if (h.id == wid and nowMs() >= h.until_ms) {
            p.held = null;
        };
        return if (moved) v else null;
    }

    /// What slider `wid` shows: its held value, else `actual`.
    fn shownValue(p: *const Pages, u: *const Ui, wid: Id, actual: f32) f32 {
        const h = p.held orelse return actual;
        return if (h.id == wid and (u.active == wid or nowMs() < h.until_ms)) h.value else actual;
    }

    /// Why there is nothing to show, while connecting or after the server
    /// went away.
    fn server(p: *Pages, u: *Ui, area: Rect) !void {
        const m = p.mixer;
        var l = try u.layout(area.inset(8), .{ .spacing = .wide });
        const msg = if (m.state == .connecting) "Connecting to the sound server\u{2026}" else "No sound server answered. The mixer needs PipeWire with its PulseAudio service (pipewire-pulse), or PulseAudio. It tries again every few seconds.";
        const box = try l.group(l.root, .{});
        const msg_label = try l.wrapLabel(box, msg, .normal, .{});
        const retry = try l.button(box, "Try Again", .{ .min_width = 100, .@"align" = .end });
        l.solve();
        u.frameBox(l.rect(box), "Sound Server");
        u.label(l.rect(msg_label), msg, .{ .wrap = true });
        if (u.button(Id.of("retry", 0), l.rect(retry), "Try Again", .{ .enabled = m.state == .failed })) m.retry();
    }
};

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

/// The descriptions of `list`'s devices, for a pop-up.
fn names(a: std.mem.Allocator, list: []const pulse.Device) ![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (list, out) |d, *o| o.* = d.description;
    return out;
}

fn empty(u: *Ui, area: Rect, msg: []const u8) void {
    const h = u.theme.metrics.line_height;
    u.label(.{ .x = area.x, .y = area.y + @divTrunc(area.h - h, 2), .w = area.w, .h = h }, msg, .{ .alignment = .center, .color = u.theme.palette.secondary });
}

/// A level meter: a slim well filled with the accent up to `level`, as
/// the slider above it is filled up to its thumb.
fn meter(u: *Ui, r: Rect, level: f32) void {
    if (!u.painting() or r.w < 3) return;
    const cv = u.canvas();
    const pal = u.theme.palette;
    const inner: Rect = .{ .x = r.x + 1, .y = r.y + 1, .w = r.w - 2, .h = r.h - 2 };
    cv.gradient(inner, pal.track.top, pal.track.bottom, .vertical);
    const lit: i32 = @intFromFloat(@round(std.math.clamp(level, 0, 1) * @as(f32, @floatFromInt(inner.w))));
    cv.gradient(.{ .x = inner.x, .y = inner.y, .w = lit, .h = inner.h }, pal.accent_top, pal.accent_bottom, .vertical);
    cv.outline(r, pal.outline);
}
