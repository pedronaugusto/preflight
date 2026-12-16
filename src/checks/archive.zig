//! A directory as one tar and back, for what a hosted job hands another through an artifact:
//! the run's Maker (`maker.zig`) and what a compile apart made (`preflight compiled`). An
//! artifact's own archive keeps no file's mode, and a program it held could not be run ("failed
//! to execve with AccessDenied", warp's 49393059125), so each file travels with its mode and its
//! time. Files stream through, never held whole: a compile's caches hold test binaries of
//! hundreds of MB. The archive names its members with `/` and is opened by its path, never
//! through a shell, so Windows' "D:" is a drive (GNU tar read it as a remote host).
const std = @import("std");
const aegis = @import("aegis");
const hold = @import("hold");
const src = @import("source.zig");
const seam = @import("input.zig");

/// `from`'s files, but those under each of `leave` (relative, `/`-separated), as the tar `out`,
/// each with its mode and time, in the order of their names; how many it holds.
pub fn pack(c: src.Context, from: []const u8, out: []const u8, leave: []const []const u8) !usize {
    const cwd = std.Io.Dir.cwd();
    var dir = try cwd.openDir(c.io, from, .{ .iterate = true });
    defer dir.close(c.io);
    var paths: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walkSelectively(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| {
        // A tar names its members with `/`, whatever the system.
        const name = try std.mem.replaceOwned(u8, c.a, entry.path, std.Io.Dir.path.sep_str, "/");
        switch (entry.kind) {
            .directory => if (!left(name, leave)) try walker.enter(c.io, entry),
            .file => try paths.append(c.a, name),
            else => {},
        }
    }
    std.mem.sort([]const u8, paths.items, {}, lessThan);
    if (std.Io.Dir.path.dirname(out)) |parent| try cwd.createDirPath(c.io, parent);
    const file = try cwd.createFile(c.io, out, .{});
    defer file.close(c.io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writerStreaming(c.io, &buffer);
    var staged: [64 * 1024]u8 = undefined;
    var tar: hold.tar.Writer = .init(&writer.interface, &staged, .{});
    var contents: [64 * 1024]u8 = undefined;
    for (paths.items) |name| {
        const path = try std.mem.replaceOwned(u8, c.a, name, "/", std.Io.Dir.path.sep_str);
        var opened: aegis.own.File = .init(try dir.openFile(c.io, path, .{}));
        defer opened.deinit(c.io);
        const stat = try opened.borrow().stat(c.io);
        var reader = seam.streamed(c.io, opened.borrow().*, &contents);
        try tar.begin(.{ .entry = .{ .name = name, .size = stat.size, .mode = mode(stat.permissions), .uid = 0, .gid = 0, .mtime = stat.mtime } });
        reader.interface.streamExact64(tar.contents(), stat.size) catch |err| return tar.failure orelse err;
        try tar.end();
    }
    try tar.finish();
    try writer.interface.flush();
    return paths.items.len;
}

/// Whether `name` is one of `leave` or under one.
fn left(name: []const u8, leave: []const []const u8) bool {
    for (leave) |one| {
        if (std.mem.eql(u8, name, one)) return true;
        if (std.mem.startsWith(u8, name, one) and name.len > one.len and name[one.len] == '/') return true;
    }
    return false;
}

/// A file's mode as a tar keeps it: its own where the system has one, else a plain file's.
fn mode(permissions: std.Io.File.Permissions) u32 {
    if (comptime std.Io.File.Permissions.has_executable_bit) return @intCast(permissions.toMode() & 0o777);
    return 0o644;
}

fn lessThan(_: void, l: []const u8, r: []const u8) bool {
    return std.mem.lessThan(u8, l, r);
}

/// The tar at `archive` unpacked into `into`, each file with its mode and time; a file already
/// there is replaced, as Zig's caches address each by its content.
pub fn unpack(c: src.Context, archive: []const u8, into: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var buffer: [64 * 1024]u8 = undefined;
    var opened: aegis.own.File = .init(try cwd.openFile(c.io, archive, .{}));
    defer opened.deinit(c.io);
    var reader = seam.streamed(c.io, opened.borrow().*, &buffer);
    var contents: [64 * 1024]u8 = undefined;
    var tar: hold.tar.Reader = .init(c.a, &reader.interface, &contents, .{});
    defer tar.deinit();
    try cwd.createDirPath(c.io, into);
    var to = try cwd.openDir(c.io, into, .{});
    defer to.close(c.io);
    _ = try hold.extract(c.io, c.a, to, .{ .tar = &tar }, .{});
}

test "a directory travels as a tar with each file's mode and time, less what it leaves out" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const c: src.Context = .{ .a = a, .io = io };
    // A compile apart's caches: a test binary, an object, and the scratch directories it leaves.
    try tmp.dir.createDirPath(io, "made/local/o/1f");
    try tmp.dir.writeFile(io, .{ .sub_path = "made/local/o/1f/test", .data = "program" });
    try tmp.dir.setFilePermissions(io, "made/local/o/1f/test", .fromMode(0o755), .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "made/local/o/1f/test.o", .data = "object" });
    const then: std.Io.Timestamp = .fromNanoseconds(1_700_000_000 * std.time.ns_per_s);
    {
        const object = try tmp.dir.openFile(io, "made/local/o/1f/test.o", .{ .mode = .read_write });
        defer object.close(io);
        try object.setTimestamps(io, .{ .modify_timestamp = .{ .new = then } });
    }
    for ([_][]const u8{ "made/local/tmp", "made/global/tmp", "made/global/tmpfile" }) |scratch| try tmp.dir.createDirPath(io, scratch);
    try tmp.dir.writeFile(io, .{ .sub_path = "made/local/tmp/config", .data = "scratch" });
    try tmp.dir.writeFile(io, .{ .sub_path = "made/global/tmp/config", .data = "scratch" });
    try tmp.dir.writeFile(io, .{ .sub_path = "made/global/tmpfile/kept", .data = "kept" });
    const out = try std.Io.Dir.path.join(a, &.{ root, "artifact", "compiled-linux.tar" });
    try std.testing.expectEqual(@as(usize, 3), try pack(c, try std.Io.Dir.path.join(a, &.{ root, "made" }), out, &.{ "local/tmp", "global/tmp" }));
    // Unpacked where an earlier archive's file is already: it is replaced, not refused.
    try tmp.dir.createDirPath(io, "root/local/o/1f");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/local/o/1f/test.o", .data = "object" });
    try unpack(c, out, try std.Io.Dir.path.join(a, &.{ root, "root" }));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), (try tmp.dir.statFile(io, "root/local/o/1f/test", .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), (try tmp.dir.statFile(io, "root/local/o/1f/test.o", .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqual(then.toSeconds(), (try tmp.dir.statFile(io, "root/local/o/1f/test.o", .{})).mtime.toSeconds());
    try tmp.dir.access(io, "root/global/tmpfile/kept", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "root/local/tmp", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "root/global/tmp", .{}));
}
