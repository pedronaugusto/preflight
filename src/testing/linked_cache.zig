//! A global Zig cache of a test's own that holds what Zig compiled in the run's. Zig compiles the
//! programs behind its own commands into its global cache: an empty one costs `zig fetch` a compile
//! first (some 200 s on a hosted Windows runner). Only the packages are the test's.
const std = @import("std");

/// Where Zig keeps what it compiled, `p` (the packages) left out.
const compiled = [_][]const u8{ "b", "h", "o", "tmp", "z" };

pub const LinkedCache = struct {
    dir: std.Io.Dir,
    /// The cache's absolute path, for `ZIG_GLOBAL_CACHE_DIR`.
    path: []const u8,
    /// False where the system refused a link: the cache is an empty one, right and slow.
    linked: bool,

    /// Makes `name` under `parent`, linked to the cache `global`. The caller ends it (`deinit`)
    /// before it removes `parent`.
    pub fn init(a: std.mem.Allocator, io: std.Io, parent: std.Io.Dir, name: []const u8, global: []const u8) !LinkedCache {
        try parent.createDirPath(io, name);
        const dir = try parent.openDir(io, name, .{});
        errdefer dir.close(io);
        var cache: LinkedCache = .{ .dir = dir, .path = try parent.realPathFileAlloc(io, name, a), .linked = true };
        errdefer cache.unlinkAll(io) catch {}; // the error that ended this is the one to say
        for (compiled) |part| {
            const held = try std.Io.Dir.path.join(a, &.{ global, part });
            // A link to what is not there yet is one Zig cannot make a directory at.
            try std.Io.Dir.cwd().createDirPath(io, held);
            dir.symLink(io, try std.Io.Dir.cwd().realPathFileAlloc(io, held, a), part, .{ .is_directory = true }) catch |err| switch (err) {
                error.AccessDenied, error.PermissionDenied => {
                    try cache.unlinkAll(io);
                    cache.linked = false;
                    break;
                },
                else => return err,
            };
        }
        return cache;
    }

    /// Removes the links, so that removing the test's directory reaches nothing of the run's cache.
    pub fn deinit(cache: *LinkedCache, io: std.Io) void {
        if (cache.linked) cache.unlinkAll(io) catch |err| std.debug.panic("a test's cache keeps its links to the run's, which its cleanup would empty: {t}", .{err});
        cache.dir.close(io);
        cache.* = undefined;
    }

    fn unlinkAll(cache: *LinkedCache, io: std.Io) !void {
        for (compiled) |part| try unlink(io, cache.dir, part);
    }
};

/// Removes the directory link `path` as the system made it: a file link (POSIX's) by unlinking
/// it, a directory link (Windows') by removing it as a directory, which removes the link and
/// never what it names (nightly run 46185923570 refused `deleteFile` on Windows: IsDir).
pub fn unlink(io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
    dir.deleteFile(io, path) catch |err| switch (err) {
        // No link: the system refused one, or none was made.
        error.FileNotFound => {},
        error.IsDir => try dir.deleteDir(io, path),
        else => return err,
    };
}

test "a linked cache reads and writes what the run's compiled, keeps its packages, and ends without touching either" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "global/o");
    try tmp.dir.createDirPath(io, "global/p");
    try tmp.dir.writeFile(io, .{ .sub_path = "global/o/program", .data = "compiled" });
    const global = try tmp.dir.realPathFileAlloc(io, "global", a);
    var cache = try LinkedCache.init(a, io, tmp.dir, "own", global);
    if (cache.linked) {
        try std.testing.expectEqualStrings("compiled", try cache.dir.readFileAlloc(io, "o/program", a, .limited(64)));
        try cache.dir.writeFile(io, .{ .sub_path = "h/made", .data = "here" });
        try std.testing.expectEqualStrings("here", try tmp.dir.readFileAlloc(io, "global/h/made", a, .limited(64)));
    }
    try std.testing.expectError(error.FileNotFound, cache.dir.access(io, "p", .{}));
    cache.deinit(io);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "own/o", .{}));
    try tmp.dir.deleteTree(io, "own");
    try std.testing.expectEqualStrings("compiled", try tmp.dir.readFileAlloc(io, "global/o/program", a, .limited(64)));
}
