const std = @import("std");
const aegis = @import("aegis");
const src = @import("source.zig");

const Size = aegis.units.Bytes(u64);

/// Removes what Zig built from the cache at `path` where it holds more than `cap` bytes: the
/// next build makes it again. Its fetched packages and tools stay.
pub fn trim(c: src.Context, path: []const u8, cap: Size) !void {
    if (cap.eql(.fromRaw(0))) return error.InvalidCacheCap;
    const stat = std.Io.Dir.cwd().statFile(c.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (stat.kind != .directory) return error.InvalidCacheDirectory;
    var dir = try std.Io.Dir.cwd().openDir(c.io, path, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(c.io);
    var walker = try dir.walk(c.a);
    defer walker.deinit();
    var bytes: u64 = 0;
    while (try walker.next(c.io)) |entry| {
        if (entry.kind == .file) bytes +|= (try entry.dir.statFile(c.io, entry.basename, .{})).size;
    }
    if (Size.fromRaw(bytes).compare(cap) != .gt) return;
    c.report("cache: {f} exceeds {f}; rebuilding products\n", .{ Size.fromRaw(bytes), cap });
    for ([_][]const u8{ "o", "h", "z", "tmp" }) |name| try dir.deleteTree(c.io, name);
}

/// Removes each of `folders`, an object's own in a Zig cache (`o/<hash>`), under `dir`. One that
/// is gone is done: Zig takes an unchanged compile as made, whose object went before. A path of
/// any other shape is refused by name, and nothing is removed.
pub fn removeObjects(c: *src.Context, dir: std.Io.Dir, folders: []const []const u8) !void {
    const path = std.Io.Dir.path;
    for (folders) |folder| {
        const name = path.basename(folder);
        const holder = path.basename(path.dirname(folder) orelse "");
        const hash = name.len == std.Build.Cache.hex_digest_len and for (name) |byte| {
            if (!std.ascii.isHex(byte)) break false;
        } else true;
        if (!hash or !std.mem.eql(u8, holder, "o")) return c.fail("remove-objects: {s} is no object's folder of a Zig cache (o/<hash>)", .{folder});
    }
    for (folders) |folder| try dir.deleteTree(c.io, folder);
}

test "an object's folder is removed, one that is gone is done, and a path of another shape removes nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = "o/" ++ "0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a";
    const other = "o/" ++ "1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b";
    for ([_][]const u8{ one, other, "src" }) |folder| {
        try tmp.dir.createDirPath(io, folder);
        try tmp.dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ folder, "kept" }), .data = "x" });
    }
    var held: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .held = &held };
    for ([_][]const u8{ "src", "o", "o/short", "o/" ++ "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz", "h/" ++ "0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a", "" }) |refused| {
        try removeObjects(&c, tmp.dir, &.{ one, refused });
        try std.testing.expectEqual(1, c.errors);
        c.errors = 0;
        try tmp.dir.access(io, one ++ "/kept", .{});
    }
    try removeObjects(&c, tmp.dir, &.{one});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, one, .{}));
    try tmp.dir.access(io, other ++ "/kept", .{});
    try removeObjects(&c, tmp.dir, &.{ one, other });
    try std.testing.expectEqual(0, c.errors);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, other, .{}));
    try tmp.dir.access(io, "src/kept", .{});
}

test "cache pruning keeps fetched packages and tools, missing cache stays missing" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    const a = std.testing.allocator;
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    for ([_][]const u8{ "o", "h", "z", "tmp", "p", "tools" }) |name| {
        try tmp.dir.createDir(io, name, .default_dir);
        const file = try std.Io.Dir.path.join(a, &.{ name, "kept" });
        defer a.free(file);
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = &(@as([16384]u8, @splat('x'))) });
    }
    const c: src.Context = .{ .a = a, .io = io };
    // Six files of 16 KiB: at the cap, all stay; a byte less, and what a build made goes.
    try trim(c, path, .fromRaw(6 * 16384));
    try tmp.dir.access(io, "o/kept", .{});
    try trim(c, path, .fromRaw(6 * 16384 - 1));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "o", .{}));
    try tmp.dir.access(io, "p/kept", .{});
    try tmp.dir.access(io, "tools/kept", .{});
    try trim(c, path, .fromRaw(1));
    const missing = try std.Io.Dir.path.join(a, &.{ path, "absent" });
    defer a.free(missing);
    try trim(c, missing, .fromRaw(1));
}
