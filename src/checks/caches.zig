//! A hosted job's caches, which the setup action restores and the save action keeps: the
//! fetched packages, what Zig builds for itself and the package's compile cache. What the job
//! asks of them before a fetch and before a save is answered here, from Zig, not a shell.
const std = @import("std");
const gantry = @import("gantry");
const aegis = @import("aegis");
const src = @import("source.zig");
const seam = @import("input.zig");

/// What a prune of the package store did: the packages the dependency tree names, and the
/// entries it took out.
pub const Pruned = struct { named: usize, pruned: usize };

/// The package store `store` (Zig's global cache's `p`) keeps only what the dependency tree
/// names: each `.hash` of the manifests under `roots` and, transitively, of each named
/// package's own manifest the store holds. A restore from an earlier key holds what an earlier
/// pin named, and Zig compiles the build script of every package it finds in the store.
pub fn prune(c: src.Context, store: []const u8, roots: []const []const u8) !Pruned {
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(c.io, store, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .{ .named = 0, .pruned = 0 },
        else => return err,
    };
    defer dir.close(c.io);
    var named: std.array_hash_map.String(void) = .empty;
    var queue: std.ArrayList([]const u8) = .empty;
    for (roots) |root| try manifests(c, root, &queue);
    while (queue.pop()) |manifest| {
        const text = try seam.packageFile(c.io, cwd, manifest, c.a);
        for (try pins(c.a, manifest, text)) |dependency| {
            if (dependency.origin != .remote or dependency.requirement.len == 0) continue;
            if ((try named.getOrPut(c.a, dependency.requirement)).found_existing) continue;
            const own = try std.Io.Dir.path.join(c.a, &.{ store, dependency.requirement, "build.zig.zon" });
            if (cwd.access(c.io, own, .{})) |_| try queue.append(c.a, own) else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
        }
    }
    var gone: std.ArrayList([]const u8) = .empty;
    var listing = dir.iterate();
    while (try listing.next(c.io)) |entry| {
        if (!named.contains(entry.name)) try gone.append(c.a, try c.a.dupe(u8, entry.name));
    }
    for (gone.items) |name| try dir.deleteTree(c.io, name);
    return .{ .named = named.count(), .pruned = gone.items.len };
}

/// What the `build.zig.zon` at `path`, an OS path, pins. gantry names a manifest by its
/// path in the package, `/`-separated, and tells its kind by the last part: an OS path on
/// Windows is `\`-separated, so gantry is given the manifest's name (warp ci 49440535104,
/// Windows: `preflight fetch` refused `...\p\<hash>\build.zig.zon` as UnsupportedManifest).
fn pins(a: std.mem.Allocator, path: []const u8, text: []const u8) ![]const gantry.Dependency {
    aegis.assert.invariant(std.mem.endsWith(u8, path, "build.zig.zon"), "the package store is read through Zig's manifests");
    return gantry.manifests.parse(a, "build.zig.zon", text);
}

test "a manifest at a Windows path is read for its pins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = ".{ .name = .a, .version = \"0.0.0\", .dependencies = .{ .c = .{ .url = \"git+https://example.com/c-1#0000\", .hash = \"c-1\" } } }\n";
    const found = try pins(a, "D:\\a\\_temp/zig-global\\p\\a-1\\build.zig.zon", text);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("c-1", found[0].requirement);
}

/// Every `build.zig.zon` under `root`, a missing root holding none; Zig's caches, its package
/// directories and git's own are no part of the tree.
fn manifests(c: src.Context, root: []const u8, queue: *std.ArrayList([]const u8)) !void {
    var dir = std.Io.Dir.cwd().openDir(c.io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(c.io);
    var walker = try dir.walkSelectively(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| switch (entry.kind) {
        .directory => if (!std.mem.eql(u8, entry.basename, ".zig-cache") and !std.mem.eql(u8, entry.basename, "zig-pkg") and !std.mem.eql(u8, entry.basename, ".git")) try walker.enter(c.io, entry),
        .file => if (std.mem.eql(u8, entry.basename, "build.zig.zon")) try queue.append(c.a, try std.Io.Dir.path.join(c.a, &.{ root, entry.path })),
        else => {},
    };
}

/// Whether any of `parts` under `cache` holds an entry: a cache the job made, which a save
/// keeps. One it never made is not saved: the save would warn that its path is not there.
pub fn made(c: src.Context, cache: []const u8, parts: []const []const u8) !bool {
    for (parts) |part| {
        const path = try std.Io.Dir.path.join(c.a, &.{ cache, part });
        var dir = std.Io.Dir.cwd().openDir(c.io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        defer dir.close(c.io);
        var listing = dir.iterate();
        if (try listing.next(c.io) != null) return true;
    }
    return false;
}

/// The parts of a package's compile cache a save keeps: every directory Zig keeps there by
/// content, the configurations (c) with the manifests (h) that name them.
pub const compiled_parts = [_][]const u8{ "o", "h", "z", "c" };
/// What no run made for this long goes before a save.
pub const compiled_age: aegis.units.Duration(.day, u32) = .fromRaw(14);
/// The most a save keeps, near 1 GiB compressed.
pub const compiled_bound: aegis.units.Bytes(u64) = .literal("2GiB");

/// What a bounded compile cache holds for its save: whether it holds anything, and its size.
pub const Bounded = struct { made: bool, bytes: aegis.units.Bytes(u64) };

/// The package's compile cache `cache` bounded before its save: each entry of o, h and z made
/// before `now` less `compiled_age` goes (the save keeps each entry's time, so a restored one is
/// as old as the run that made it, and one still in use is compiled again once). The
/// configurations (c) stay whatever their age: a run that uses one rewrites its manifest (h)
/// and only reads it, so one pruned by its own age is one a kept manifest still names, which
/// Zig reads and fails on.
pub fn bound(c: src.Context, cache: []const u8, now: std.Io.Timestamp) !Bounded {
    const cwd = std.Io.Dir.cwd();
    const oldest = now.subDuration(compiled_age.toIoDuration());
    for ([_][]const u8{ "o", "h", "z" }) |part| {
        var dir = cwd.openDir(c.io, try std.Io.Dir.path.join(c.a, &.{ cache, part }), .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        defer dir.close(c.io);
        var stale: std.ArrayList([]const u8) = .empty;
        var listing = dir.iterate();
        while (try listing.next(c.io)) |entry| {
            const stat = try dir.statFile(c.io, entry.name, .{ .follow_symlinks = false });
            if (stat.mtime.compare(.lt, oldest)) try stale.append(c.a, try c.a.dupe(u8, entry.name));
        }
        for (stale.items) |name| try dir.deleteTree(c.io, name);
    }
    if (!try made(c, cache, &compiled_parts)) return .{ .made = false, .bytes = .fromRaw(0) };
    var bytes: u64 = 0;
    for (compiled_parts) |part| bytes +|= try size(c, try std.Io.Dir.path.join(c.a, &.{ cache, part }));
    return .{ .made = true, .bytes = .fromRaw(bytes) };
}

/// The bytes of every file under `path`; none where there is nothing.
fn size(c: src.Context, path: []const u8) !u64 {
    var dir = std.Io.Dir.cwd().openDir(c.io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return 0,
        else => return err,
    };
    defer dir.close(c.io);
    var walker = try dir.walk(c.a);
    defer walker.deinit();
    var bytes: u64 = 0;
    while (try walker.next(c.io)) |entry| {
        if (entry.kind == .file) bytes +|= (try entry.dir.statFile(c.io, entry.basename, .{})).size;
    }
    return bytes;
}

/// How many entries Zig's global cache `global` holds of what it builds (its `o`).
pub fn entries(c: src.Context, global: []const u8) !usize {
    var dir = std.Io.Dir.cwd().openDir(c.io, try std.Io.Dir.path.join(c.a, &.{ global, "o" }), .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return 0,
        else => return err,
    };
    defer dir.close(c.io);
    var count: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(c.io)) |_| count += 1;
    return count;
}

test "the package store keeps what the dependency tree names, transitively, and nothing else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const c: src.Context = .{ .a = a, .io = io };
    const pin = struct {
        fn text(alloc: std.mem.Allocator, name: []const u8, deps: []const []const u8) []const u8 {
            var list: std.ArrayList(u8) = .empty;
            list.print(alloc, ".{{ .name = .{s}, .version = \"0.0.0\", .dependencies = .{{", .{name}) catch unreachable;
            for (deps) |hash| list.print(alloc, " .{s} = .{{ .url = \"git+https://example.com/{s}#0000\", .hash = \"{s}\" }},", .{ hash[0..1], hash, hash }) catch unreachable;
            list.appendSlice(alloc, " } }\n") catch unreachable;
            return list.items;
        }
    }.text;
    // The package pins a; preflight's checkout pins b; a pins c, which the store holds. d is an
    // earlier pin's, and a manifest under the package's caches names e, which is not the tree.
    try tmp.dir.createDirPath(io, "package/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = pin(a, "package", &.{"a-1"}) });
    try tmp.dir.createDirPath(io, "package/.zig-cache/x");
    try tmp.dir.writeFile(io, .{ .sub_path = "package/.zig-cache/x/build.zig.zon", .data = pin(a, "cached", &.{"e-1"}) });
    try tmp.dir.createDirPath(io, "preflight");
    try tmp.dir.writeFile(io, .{ .sub_path = "preflight/build.zig.zon", .data = pin(a, "preflight", &.{"b-1"}) });
    for ([_][]const u8{ "a-1", "b-1", "c-1", "d-1", "e-1" }) |hash| try tmp.dir.createDirPath(io, try std.Io.Dir.path.join(a, &.{ "store", hash }));
    try tmp.dir.writeFile(io, .{ .sub_path = "store/a-1/build.zig.zon", .data = pin(a, "a", &.{"c-1"}) });
    const store = try std.Io.Dir.path.join(a, &.{ root, "store" });
    const done = try prune(c, store, &.{ try std.Io.Dir.path.join(a, &.{ root, "package" }), try std.Io.Dir.path.join(a, &.{ root, "preflight" }), try std.Io.Dir.path.join(a, &.{ root, "absent" }) });
    try std.testing.expectEqual(@as(usize, 3), done.named);
    try std.testing.expectEqual(@as(usize, 2), done.pruned);
    for ([_][]const u8{ "store/a-1", "store/b-1", "store/c-1" }) |kept| try tmp.dir.access(io, kept, .{});
    for ([_][]const u8{ "store/d-1", "store/e-1" }) |gone| try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, gone, .{}));
    // No store: nothing to prune.
    try std.testing.expectEqual(@as(usize, 0), (try prune(c, try std.Io.Dir.path.join(a, &.{ root, "none" }), &.{})).named);
}

test "a compile cache is bounded by age before its save, its configurations kept whatever theirs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const c: src.Context = .{ .a = a, .io = io };
    const cache = try std.Io.Dir.path.join(a, &.{ root, "cache" });
    // Nothing made: nothing to save.
    try std.testing.expect(!(try bound(c, cache, .now(io, .real))).made);
    try std.testing.expect(!try made(c, cache, &compiled_parts));
    for ([_][]const u8{ "cache/o/new", "cache/o/old", "cache/h", "cache/c" }) |path| try tmp.dir.createDirPath(io, path);
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/o/new/test", .data = "12345678" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/o/old/test", .data = "1234" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/h/old.txt", .data = "12" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/c/old", .data = "1" });
    const now: std.Io.Timestamp = .now(io, .real);
    const old = now.subDuration(compiled_age.toIoDuration()).subDuration(aegis.units.Duration(.minute, u32).fromRaw(1).toIoDuration());
    for ([_][]const u8{ "cache/o/old", "cache/h/old.txt", "cache/c/old" }) |path| try tmp.dir.setTimestamps(io, path, .{ .modify_timestamp = .{ .new = old } });
    const bounded = try bound(c, cache, now);
    try std.testing.expect(bounded.made);
    try std.testing.expectEqual(@as(u64, 9), bounded.bytes.raw());
    try tmp.dir.access(io, "cache/o/new/test", .{});
    try tmp.dir.access(io, "cache/c/old", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "cache/o/old", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "cache/h/old.txt", .{}));
    try std.testing.expectEqual(@as(usize, 1), try entries(c, cache));
}
