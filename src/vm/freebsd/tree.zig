//! A copy of one of the FreeBSD machine's directories, as its first process makes the
//! program's /etc (guest.zig): its files with their modes, its links and its directories.
//! An entry's kind is what its directory says, and where it says none (DT_UNKNOWN, which
//! any file system may give), what lstat says. FreeBSD's cd9660, the machine's root, names
//! no entry's kind: a copy that took the listing's word refused /etc's first entry, and the
//! machine ended without running its program (warp's nightly 47618118364: "/etc/X11: a
//! unknown, which the copy does not make").
const std = @import("std");
const Io = std.Io;
const seam = @import("input.zig");

/// The entry a copy does not make, under the directory copied, and its kind.
pub const Refused = struct { path: []const u8, kind: Io.File.Kind };

/// Copies the directory `source` into `target`, each directory under it made in `target`.
/// An entry of a kind the copy does not make (a device, a socket) ends it with
/// `error.CopyKind`, the entry in `refused`.
pub fn copy(io: Io, gpa: std.mem.Allocator, source: Io.Dir, target: Io.Dir, refused: *?Refused) !void {
    return copyUnder(io, gpa, source, target, "", refused);
}

fn copyUnder(io: Io, gpa: std.mem.Allocator, source: Io.Dir, target: Io.Dir, under: []const u8, refused: *?Refused) !void {
    var entries = source.iterate();
    while (try entries.next(io)) |entry| {
        const kind = try kindOf(io, source, entry);
        switch (kind) {
            .directory => {
                try target.createDirPath(io, entry.name);
                var from = try source.openDir(io, entry.name, .{ .iterate = true });
                defer from.close(io);
                var to = try target.openDir(io, entry.name, .{});
                defer to.close(io);
                try copyUnder(io, gpa, from, to, try Io.Dir.path.join(gpa, &.{ under, entry.name }), refused);
            },
            .file => try source.copyFile(entry.name, target, entry.name, io, .{}),
            .sym_link => {
                var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
                try target.symLink(io, try seam.link(io, source, entry.name, &buffer), entry.name, .{});
            },
            else => {
                refused.* = .{ .path = try Io.Dir.path.join(gpa, &.{ under, entry.name }), .kind = kind };
                return error.CopyKind;
            },
        }
    }
}

/// The kind of `entry` of `dir`: the listing's, or lstat's where the listing names none. A
/// link is a link, never what it names.
pub fn kindOf(io: Io, dir: Io.Dir, entry: Io.Dir.Entry) !Io.File.Kind {
    if (entry.kind != .unknown) return entry.kind;
    return (try dir.statFile(io, entry.name, .{ .follow_symlinks = false })).kind;
}

/// `entry` of a walk with its kind known (`kindOf`): std's walk goes into what its listing
/// calls a directory alone, so one that may meet a listing that names no kinds asks this of
/// each entry and goes into it itself (`walkSelectively`).
pub fn known(io: Io, entry: Io.Dir.Walker.Entry) !Io.Dir.Walker.Entry {
    var found = entry;
    found.kind = try kindOf(io, entry.dir, .{ .name = entry.basename, .kind = entry.kind, .inode = 0 });
    return found;
}

test "an entry whose listing names no kind is copied as what it is: a directory with what it holds, a file, a link" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "etc/X11/xorg.conf.d");
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/X11/xorg.conf.d/10-keys.conf", .data = "keys" });
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/hosts", .data = "::1 localhost\n" });
    try tmp.dir.symLink(io, "../var/run/os-release", "etc/os-release", .{});
    try tmp.dir.createDirPath(io, "copy");
    var source = try tmp.dir.openDir(io, "etc", .{ .iterate = true });
    defer source.close(io);
    var target = try tmp.dir.openDir(io, "copy", .{});
    defer target.close(io);
    // As FreeBSD's cd9660 lists them: no entry's kind.
    for ([_][]const u8{ "X11", "hosts", "os-release" }, [_]Io.File.Kind{ .directory, .file, .sym_link }) |name, kind| {
        try std.testing.expectEqual(kind, try kindOf(io, source, .{ .name = name, .kind = .unknown, .inode = 0 }));
        const path = try a.dupeSentinel(u8, name, 0);
        try std.testing.expectEqual(kind, (try known(io, .{ .dir = source, .basename = path, .path = path, .kind = .unknown })).kind);
    }
    var refused: ?Refused = null;
    try copy(io, a, source, target, &refused);
    try std.testing.expect(refused == null);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("keys", try target.readFile(io, "X11/xorg.conf.d/10-keys.conf", &buffer));
    try std.testing.expectEqualStrings("::1 localhost\n", try target.readFile(io, "hosts", &buffer));
    var link: [Io.Dir.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("../var/run/os-release", try seam.link(io, target, "os-release", &link));
}
