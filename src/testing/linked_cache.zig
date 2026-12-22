//! A global Zig cache of a test's own that holds what Zig compiled in the run's. Zig compiles the
//! programs behind its own commands into its global cache: an empty one costs `zig fetch` a compile
//! first (some 200 s on a hosted Windows runner). Only the packages, and what a fetch unpacks, are
//! the test's.
const std = @import("std");

/// Where Zig keeps what it compiled: `p`, the packages, and `tmp`, where a `zig fetch` for no
/// project leaves what it unpacked, are the test's own and go with its directory.
const compiled = [_][]const u8{ "b", "h", "o", "z" };

pub const LinkedCache = struct {
    dir: std.Io.Dir,
    /// The cache's absolute path, for `ZIG_GLOBAL_CACHE_DIR`.
    path: []const u8,
    /// False where the system refused a link: the cache is an empty one, right and slow.
    linked: bool,
    /// Whether the cache holds links to the run's packages (`linkPackages`).
    packages: bool = false,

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

    /// Links each package the run's cache `global` holds (`p/<hash>.tar.gz`) into this one but
    /// those whose hash is one of `except`: a build that asks for a package unpacks it from here
    /// as from the run's own, and one left out it must fetch. Nothing where the cache could not
    /// link (`linked`).
    pub fn linkPackages(cache: *LinkedCache, a: std.mem.Allocator, io: std.Io, global: []const u8, except: []const []const u8) !void {
        if (!cache.linked) return;
        try cache.dir.createDir(io, "p", .default_dir);
        cache.packages = true;
        var held = std.Io.Dir.cwd().openDir(io, try std.Io.Dir.path.join(a, &.{ global, "p" }), .{ .iterate = true }) catch |err| switch (err) {
            // A run's cache that has fetched nothing holds no packages to link.
            error.FileNotFound => return,
            else => |e| return e,
        };
        defer held.close(io);
        var entries = held.iterate();
        next: while (try entries.next(io)) |entry| {
            for (except) |hash| if (std.mem.startsWith(u8, entry.name, hash) and std.mem.eql(u8, entry.name[hash.len..], ".tar.gz")) continue :next;
            const target = try held.realPathFileAlloc(io, entry.name, a);
            try cache.dir.symLink(io, target, try std.Io.Dir.path.join(a, &.{ "p", entry.name }), .{});
        }
    }

    /// Removes the links, so that removing the test's directory reaches nothing of the run's cache.
    pub fn deinit(cache: *LinkedCache, io: std.Io) void {
        // Links to files: removing the directory removes them and never what they name.
        if (cache.packages) cache.dir.deleteTree(io, "p") catch |err| std.debug.panic("a test's cache keeps its links to the run's packages: {t}", .{err});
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

test "a linked cache given the run's packages holds each but those it leaves out, and ends without touching them" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "global/p");
    for ([_][]const u8{ "kept-1-abc", "machine-1-def" }) |hash| try tmp.dir.writeFile(io, .{ .sub_path = try a.print("global/p/{s}.tar.gz", .{hash}), .data = hash });
    const global = try tmp.dir.realPathFileAlloc(io, "global", a);
    var cache = try LinkedCache.init(a, io, tmp.dir, "own", global);
    try cache.linkPackages(a, io, global, &.{"machine-1-def"});
    if (cache.linked) {
        try std.testing.expectEqualStrings("kept-1-abc", try cache.dir.readFileAlloc(io, "p/kept-1-abc.tar.gz", a, .limited(64)));
        try std.testing.expectError(error.FileNotFound, cache.dir.access(io, "p/machine-1-def.tar.gz", .{}));
    }
    cache.deinit(io);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "own/p", .{}));
    for ([_][]const u8{ "kept-1-abc", "machine-1-def" }) |hash| try tmp.dir.access(io, try a.print("global/p/{s}.tar.gz", .{hash}), .{});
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
