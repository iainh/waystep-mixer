//! The icons beside programs, devices and cards, by the names the sound
//! server gives (a program's `application.icon_name`, a device's
//! `device.icon_name`), from the user's icon theme, as GNOME's and KDE's
//! mixers show them.

const std = @import("std");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const icon_theme = toolkit.icon_theme;

const gpa = std.heap.c_allocator;

/// Icons by name, loaded once and kept: there are few.
pub const Icons = struct {
    lookup: icon_theme.Lookup,
    arena: std.heap.ArenaAllocator,
    /// Loaded icons by "name@size"; null for one not found.
    cache: std.StringHashMapUnmanaged(?*raster.Image) = .empty,

    /// Fallbacks with most programs' and devices' icons, when the user's
    /// theme lacks them.
    const fallbacks = [_][]const u8{ "breeze", "Adwaita", "AdwaitaLegacy" };

    pub fn init(io: std.Io, env: *const std.process.Environ.Map, home: []const u8) Icons {
        const theme = icon_theme.userTheme(gpa, io, env, home) catch "Adwaita";
        return .{ .lookup = .init(gpa, io, env, home, theme, &fallbacks), .arena = .init(gpa) };
    }

    /// The first of `names` found, about `px` pixels square. The image
    /// belongs to the cache.
    pub fn get(ic: *Icons, names: []const []const u8, px: u32) ?*raster.Image {
        for (names) |n| if (ic.one(n, px)) |img| return img;
        return null;
    }

    fn one(ic: *Icons, name: []const u8, px: u32) ?*raster.Image {
        if (name.len == 0) return null;
        var kbuf: [512]u8 = undefined;
        const key = std.fmt.bufPrint(&kbuf, "{s}@{d}", .{ name, px }) catch return null;
        if (ic.cache.get(key)) |v| return v;
        const img = ic.find(name, px);
        const a = ic.arena.allocator();
        ic.cache.put(a, a.dupe(u8, key) catch return img, img) catch {};
        return img;
    }

    fn find(ic: *Icons, name: []const u8, px: u32) ?*raster.Image {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (ic.lookup.find(name, px, &buf)) |p| return load(p, px);
        // Themes often have only one of an icon and its symbolic form.
        const suffix = "-symbolic";
        var nbuf: [256]u8 = undefined;
        const other = if (std.mem.endsWith(u8, name, suffix)) name[0 .. name.len - suffix.len] else std.fmt.bufPrint(&nbuf, "{s}" ++ suffix, .{name}) catch return null;
        return load(ic.lookup.find(other, px, &buf) orelse return null, px);
    }
};

/// The picture at `path`, an SVG drawn `px` pixels on its longer side;
/// null when it cannot be read.
fn load(path: []const u8, px: u32) ?*raster.Image {
    const z = gpa.dupeSentinel(u8, path, 0) catch return null;
    defer gpa.free(z);
    return raster.loadImage(gpa, z, .{ .svg_size = px }) catch null;
}
