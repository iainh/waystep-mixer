//! waystep-mixer: WayStep's sound mixer, drawn with WayStep's toolkit in
//! the same look as the control centre and the activity monitor. Five
//! tabs, as pavucontrol has: the programs playing sound (Playback) and
//! recording it (Recording), the outputs (Output Devices) and inputs
//! (Input Devices), and the sound cards' profiles (Configuration), with
//! a status bar under them.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const build_options = @import("build_options");
const ui = toolkit.ui;
const Ui = ui.Context;
const Id = ui.Id;
const Rect = ui.Rect;
const client = toolkit.client;
const tabs = ui.tabs;
const Store = toolkit.store.Store;
const pulse = @import("pulse.zig");
const pages = @import("pages.zig");
const Tab = pages.Tab;
const Icons = @import("icons.zig").Icons;

const gpa = std.heap.c_allocator;

/// The tabs across the window: sized to their titles, with no close buttons.
const page_tabs: tabs.Options = .{ .closable = false, .widths = .fit };

/// The mixer's own defaults domain, and its key for volumes above 100%.
const domain = "WaystepMixer";
const louder_key = "AllowLouder";

/// The meters' timer, 25 times a second as pavucontrol's meters update,
/// and how many of its ticks pass between tries to reach a sound server
/// that went away.
const tick_ms = 40;
const retry_ticks = 75;

pub const App = struct {
    disp: *client.Display,
    win: *client.Surface,
    ui: Ui,
    lib: *toolkit.font.Library,
    store: Store,
    mixer: *pulse.Mixer,
    icons: Icons,
    pages: pages.Pages,
    tab: usize = 0,
    tab_state: tabs.State = .{},
    /// Written by libpulse's thread when a list changes.
    wake_fd: i32,
    tick_fd: i32,
    ticks: u32 = 0,

    fn statusHeight(u: *const Ui) i32 {
        return u.theme.metrics.row_height + 8;
    }

    fn pass(app: *App) !void {
        const u = &app.ui;
        const width = app.win.width;
        const height = app.win.height;
        u.fill(.{ .w = width, .h = height }, u.theme.palette.gray);
        const sh = statusHeight(u);
        const body: Rect = .{ .w = width, .h = height - sh };
        switch (tabs.tabs(u, .of("tab", 0), body, &pages.titles, app.tab, &app.tab_state, page_tabs)) {
            .select => |i| app.tab = i,
            else => {},
        }
        const area = tabs.content(u, body, page_tabs);
        const m = app.mixer;
        {
            m.lock();
            defer m.unlock();
            try app.pages.pass(u, @fromBackingInt(@intCast(app.tab)), area);
            app.statusBar(.{ .x = 0, .y = height - sh, .w = width, .h = sh });
        }
        // Keys no widget took.
        if (u.event == .key) {
            const k = u.event.key;
            if (k.key == .tab and k.mods.ctrl) {
                const n = pages.titles.len;
                app.tab = if (k.mods.shift) (app.tab + n - 1) % n else (app.tab + 1) % n;
                u.event = .none;
                u.changed = true;
            }
        }
    }

    /// The switch for volumes above 100%, and the server the mixer is
    /// connected to. Hold the mixer's lock.
    fn statusBar(app: *App, r: Rect) void {
        const u = &app.ui;
        const m = app.mixer;
        u.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, u.theme.palette.shade);
        const label = "Allow louder than 100%";
        const cw = u.checkWidth(label);
        const rh = u.theme.metrics.row_height;
        const cy = r.y + @divTrunc(r.h - rh, 2);
        if (u.checkBox(Id.of("louder", 0), .{ .x = r.x + 8, .y = cy, .w = cw, .h = rh }, label, &app.pages.louder))
            app.store.writeIn(domain, louder_key, if (app.pages.louder) "YES" else "NO") catch {};
        if (!u.painting()) return;
        const text = if (m.state == .ready) m.server_name orelse "" else if (m.state == .connecting) "Connecting\u{2026}" else "Not connected";
        const x = r.x + 16 + cw;
        var buf: [256]u8 = undefined;
        const w = r.x + r.w - 8 - x;
        u.label(.{ .x = x, .y = cy, .w = w, .h = rh }, ui.fit(u.theme.fonts.normal, text, w - 8, &buf), .{ .alignment = .right, .color = u.theme.palette.secondary });
    }

    // ---- the window's callbacks ----

    fn paint(ctx: *anyopaque, p: *ui.Paint) ?ui.Rect {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.ui.begin(.none, p.surface());
        app.pass() catch |e| std.log.err("drawing the window: {t}", .{e});
        app.ui.end();
        app.ui.changed = false;
        return null;
    }

    fn overlay(ctx: *anyopaque, p: *ui.Paint) ?ui.Rect {
        const app: *App = @ptrCast(@alignCast(ctx));
        return app.ui.overlay(p.surface());
    }

    fn input(ctx: *anyopaque, ev: client.Input) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const u = &app.ui;
        const e = client.uiEvent(u, ev) orelse return;
        u.begin(e, null);
        app.pass() catch |err| std.log.err("handling input: {t}", .{err});
        u.end();
        app.win.redrawAfter(u, e);
    }

    fn onClose(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.disp.quit();
    }

    /// A list changed, or the connection did.
    fn onWake(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        client.drain(fd);
        app.win.redraw();
    }

    /// The meters fall, and draw again when they moved; a server that
    /// went away is tried again now and then.
    fn onTick(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        client.drain(fd);
        const m = app.mixer;
        app.ticks +%= 1;
        m.lock();
        const moved = m.tickMeters();
        const retry = m.state == .failed and app.ticks % retry_ticks == 0;
        m.unlock();
        if (retry) m.retry();
        if (moved) app.win.redraw();
    }
};

fn usage() u8 {
    std.debug.print(
        \\Usage: waystep-mixer [--tab playback|recording|outputs|inputs|configuration]
        \\
        \\Sets the volume of each program playing or recording sound and of
        \\each output and input, and the sound cards' profiles, through
        \\PipeWire or PulseAudio.
        \\
    , .{});
    return 1;
}

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    var start: Tab = .playback;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
            std.debug.print("waystep-mixer {s}\n", .{build_options.version});
            return 0;
        } else if (std.mem.eql(u8, a, "--tab") and i + 1 < args.len) {
            i += 1;
            start = std.meta.stringToEnum(Tab, args[i]) orelse return usage();
        } else return usage();
    }
    run(init, start) catch |e| {
        std.debug.print("waystep-mixer: {t}\n", .{e});
        return 1;
    };
    return 0;
}

fn run(init: std.process.Init, start: Tab) !void {
    const app = try gpa.create(App);
    const env = init.environ_map;
    var store = Store.init(gpa, init.io, env, .{
        .prog = "waystep-mixer",
        .version = build_options.version,
        .pkgdatadir = build_options.pkgdatadir,
        .pkgconfdir = build_options.pkgconfdir,
    });
    const home = store.home();
    const cfg = toolkit.gtk_settings.fontConfig(gpa, init.io, env, home) orelse ui.FontConfig{};
    ui.scroller_arrows.* = .read(gpa, init.io, env);
    app.lib = try gpa.create(toolkit.font.Library);
    app.lib.* = try toolkit.font.Library.init(gpa, .{});
    var u = try Ui.init(gpa, app.lib, cfg);
    u.theme.palette = .withAccent(ui.readAccent(gpa, init.io, env));

    const mixer = try gpa.create(pulse.Mixer);
    mixer.* = .{};
    const louder = if (store.readStringIn(gpa, domain, louder_key)) |v| v.len > 0 and std.mem.indexOfScalar(u8, "yYtT1", v[0]) != null else false;
    app.* = .{
        .disp = undefined,
        .win = undefined,
        .ui = u,
        .lib = app.lib,
        .store = store,
        .mixer = mixer,
        .icons = .init(init.io, env, home),
        .pages = .{ .mixer = mixer, .icons = undefined, .louder = louder },
        .tab = @backingInt(start),
        .wake_fd = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK),
        .tick_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK),
    };
    app.pages.icons = &app.icons;

    // 640 by 520 at the 20-pixel row the pages were drawn for, larger
    // for a larger font.
    const k = @as(f32, @floatFromInt(app.ui.theme.metrics.row_height)) / 20;
    const size = [2]i32{ @intFromFloat(640 * k), @intFromFloat(520 * k) };
    app.disp = try client.Display.connect();
    app.win = try app.disp.window(.{ .ctx = app, .paint = App.paint, .overlay = App.overlay, .ui = &app.ui, .input = App.input, .close = App.onClose }, "Sound Mixer", "waystep-mixer", size[0], size[1]);
    app.win.setMinSize(@intFromFloat(440 * k), @intFromFloat(320 * k));

    mixer.start(app.wake_fd);
    var spec = std.mem.zeroes(c.struct_itimerspec);
    spec.it_interval.tv_nsec = tick_ms * 1_000_000;
    spec.it_value = spec.it_interval;
    _ = c.timerfd_settime(app.tick_fd, 0, &spec, null);
    app.disp.watch(app.wake_fd, app, App.onWake);
    app.disp.watch(app.tick_fd, app, App.onTick);
    app.disp.run();
}

test {
    _ = @import("pulse.zig");
    _ = @import("pages.zig");
}
