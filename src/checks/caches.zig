//! A hosted job's caches, which the setup action restores and the save action keeps: the
//! fetched packages, what Zig builds for itself and the package's compile cache. What the job
//! asks of them before a fetch and before a save is answered here, from Zig, not a shell.
const std = @import("std");
const gantry = @import("gantry");
const aegis = @import("aegis");
const src = @import("source.zig");
const seam = @import("input.zig");
const plain = @import("../plain.zig");
const Cache = std.Build.Cache;

/// The global cache the context's Zig uses: its environment's `ZIG_GLOBAL_CACHE_DIR`, else the one
/// `zig env` names.
pub fn globalCache(c: src.Context) ![]const u8 {
    if (c.environ_map) |environ| if (environ.get("ZIG_GLOBAL_CACHE_DIR")) |cache| if (cache.len != 0) return cache;
    const result = try seam.runReport(c.a, c.io, .{ .argv = &.{ c.zig, "env" } }, .text);
    if (result.term != .exited or result.term.exited != 0) return error.ZigEnvironmentFailed;
    const Env = struct { global_cache_dir: []const u8 };
    var diagnostics: std.zon.parse.Diagnostics = .{ .errors = &.{} };
    const zig_env = try std.zon.parse.fromSlice(Env, .{
        .gpa = c.a,
        .arena = c.a,
        .source = try c.a.dupeSentinel(u8, result.stdout, 0),
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    });
    return zig_env.global_cache_dir;
}

/// What a prune of the package store did: the packages the dependency tree names, and the
/// entries it took out.
pub const Pruned = struct { named: usize, pruned: usize };

/// The package store of Zig's global cache `global` (its `p`) keeps only what the dependency
/// tree names: each `.hash` of the manifests under `roots`, in every list of theirs (what a
/// package is developed with, and what it overrides, is fetched where it is the root), and,
/// transitively, of the `.dependencies` of each package they take: one taken by its hash, read
/// from the archive the store holds it as (`plain.archived`), and one taken by path, read where
/// it is, beside the root or in the archive of the package that takes it. What a taken package
/// is developed with, no build of the root fetches. A restore from an earlier key holds what an earlier pin named, which a save would
/// keep on.
pub fn prune(c: src.Context, global: []const u8, roots: []const []const u8) !Pruned {
    const cwd = std.Io.Dir.cwd();
    var cache = cwd.openDir(c.io, global, .{}) catch |err| switch (err) {
        error.FileNotFound => return .{ .named = 0, .pruned = 0 },
        else => return err,
    };
    defer cache.close(c.io);
    var dir = cache.openDir(c.io, "p", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .{ .named = 0, .pruned = 0 },
        else => return err,
    };
    defer dir.close(c.io);
    // Each package named, by what the store calls it.
    var named: std.array_hash_map.String(void) = .empty;
    var queue: std.ArrayList(Manifest) = .empty;
    for (roots) |root| try manifests(c, root, &queue);
    // Each manifest read, by where it is: two packages may take each other by path.
    var read: std.array_hash_map.String(void) = .empty;
    for (queue.items) |manifest| try read.put(c.a, try std.Io.Dir.path.resolveAlloc(c.a, &.{manifest.path}), {});
    while (queue.pop()) |manifest| {
        // gantry tells a manifest's kind by its name, `/`-separated: given the name alone, no
        // system's path reaches it.
        const dependencies = gantry.manifests.parse(c.a, "build.zig.zon", manifest.text) catch |err| switch (err) {
            // A test's broken manifest, or a build's that fails for it by name: the store is
            // pruned without what it names, which a build that needs it fetches again.
            error.InvalidManifest, error.InvalidEscape => {
                c.report("{s}: no manifest Zig reads; the packages it names are not kept for it\n", .{manifest.path});
                continue;
            },
            else => |e| return e,
        };
        for (dependencies) |dependency| {
            if (manifest.taken and dependency.scope() != .runtime) continue;
            if (dependency.origin == .local) {
                if (try beside(c, cache, manifest, dependency.source)) |own| if (!(try read.getOrPut(c.a, own.path)).found_existing) try queue.append(c.a, own);
                continue;
            }
            if (dependency.origin != .remote or dependency.requirement.len == 0) continue;
            const archive = try plain.archiveName(c.a, dependency.requirement);
            if ((try named.getOrPut(c.a, archive)).found_existing) continue;
            switch (try plain.stored(c.a, c.io, cache, dependency.requirement)) {
                .manifest => |own| try queue.append(c.a, .{ .path = archive, .text = own, .taken = true, .package = dependency.requirement }),
                .bare, .absent => {},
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

/// A manifest `prune` reads: where it is, a file's path or its package's archive, its text,
/// whether it is of a package another takes, and, of one the store holds, the package's hash and
/// the manifest's directory in it.
const Manifest = struct { path: []const u8, text: []const u8, taken: bool = false, package: ?[]const u8 = null, directory: []const u8 = "." };

/// The manifest of the package `manifest` takes by `path`; null where there is none, or the path
/// leads out of the stored package that names it, which Zig refuses.
fn beside(c: src.Context, cache: std.Io.Dir, manifest: Manifest, path: []const u8) !?Manifest {
    if (manifest.package) |hash| {
        const directory = (try plain.inside(c.a, manifest.directory, path)) orelse return null;
        const file = try c.a.print("{s}/build.zig.zon", .{directory});
        return switch (try plain.archived(c.a, c.io, cache, hash, file)) {
            .manifest => |text| .{ .path = try c.a.print("{s}/{s}", .{ try plain.archiveName(c.a, hash), file }), .text = text, .taken = true, .package = hash, .directory = directory },
            .bare, .absent => null,
        };
    }
    const file = try std.Io.Dir.path.resolveAlloc(c.a, &.{ std.Io.Dir.path.dirname(manifest.path) orelse ".", path, "build.zig.zon" });
    const text = seam.packageFile(c.io, .cwd(), file, c.a) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    return .{ .path = file, .text = text, .taken = true };
}

/// Every `build.zig.zon` under `root`, a missing root holding none; Zig's caches, its package
/// directories and git's own are no part of the tree.
fn manifests(c: src.Context, root: []const u8, queue: *std.ArrayList(Manifest)) !void {
    var dir = std.Io.Dir.cwd().openDir(c.io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(c.io);
    var walker = try dir.walkSelectively(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| switch (entry.kind) {
        .directory => if (!std.mem.eql(u8, entry.basename, ".zig-cache") and !std.mem.eql(u8, entry.basename, "zig-pkg") and !std.mem.eql(u8, entry.basename, ".git")) try walker.enter(c.io, entry),
        .file => if (std.mem.eql(u8, entry.basename, "build.zig.zon")) try queue.append(c.a, .{ .path = try std.Io.Dir.path.join(c.a, &.{ root, entry.path }), .text = try seam.packageFile(c.io, entry.dir, entry.basename, c.a) }),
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
/// as old as the run that made it, and one still in use is compiled again once). An output (o)
/// stays as long as a manifest (h) that names it: Zig takes a manifest that holds for its output's
/// being there, and fails on one that is gone, and a run may write a manifest again over an output
/// whose directory keeps its first time. The configurations (c) stay whatever their age: a run
/// that uses one rewrites its manifest and only reads it, so one pruned by its own age is one a
/// kept manifest still names.
pub fn bound(c: src.Context, cache: []const u8, now: std.Io.Timestamp) !Bounded {
    const cwd = std.Io.Dir.cwd();
    const oldest = now.subDuration(compiled_age.toIoDuration());
    // The outputs the kept manifests name, by their directories' names.
    var held: std.array_hash_map.Auto(Cache.HexDigest, void) = .empty;
    for ([_][]const u8{ "h", "z", "o" }) |part| {
        var dir = cwd.openDir(c.io, try std.Io.Dir.path.join(c.a, &.{ cache, part }), .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        defer dir.close(c.io);
        var stale: std.ArrayList([]const u8) = .empty;
        var listing = dir.iterate();
        while (try listing.next(c.io)) |entry| {
            const stat = try dir.statFile(c.io, entry.name, .{ .follow_symlinks = false });
            if (stat.mtime.compare(.lt, oldest)) {
                if (entry.name.len == Cache.hex_digest_len and part[0] == 'o' and held.contains(entry.name[0..Cache.hex_digest_len].*)) continue;
                try stale.append(c.a, try c.a.dupe(u8, entry.name));
            } else if (part[0] == 'h' and entry.kind == .file) {
                const manifest = try seam.file(c.io, dir, entry.name, c.a, .manifest);
                defer c.a.free(manifest);
                if (outputOf(entry.name, manifest)) |output| try held.put(c.a, output, {});
            }
        }
        for (stale.items) |name| try dir.deleteTree(c.io, name);
    }
    if (!try made(c, cache, &compiled_parts)) return .{ .made = false, .bytes = .fromRaw(0) };
    var bytes: u64 = 0;
    for (compiled_parts) |part| bytes +|= try size(c, try std.Io.Dir.path.join(c.a, &.{ cache, part }));
    return .{ .made = true, .bytes = .fromRaw(bytes) };
}

/// The directory of `o` that the manifest `name` of `h` stands for, as Zig 0.17 names it: the hash
/// of the manifest's own name, which is its inputs', and of each file it lists. Null for a file
/// that is no manifest of Zig's.
fn outputOf(name: []const u8, manifest: []const u8) ?Cache.HexDigest {
    const File = Cache.Manifest.File;
    if (name.len != Cache.hex_digest_len) return null;
    var inputs: Cache.BinDigest = undefined;
    _ = std.fmt.hexToBytes(&inputs, name) catch return null;
    var hasher = Cache.hasher_init;
    hasher.update(&inputs);
    // A zero byte ends the records.
    var at: usize = 0;
    while (at + 1 < manifest.len) {
        const offset: File.Offset = @fromBackingInt(std.math.cast(u32, at) orelse return null);
        const file = offset.getFallibleConst(manifest) catch return null;
        const path = offset.pathFallible(manifest) catch return null;
        hasher.update(&file.digest);
        at += File.sizeOf(path.len);
    }
    var output: Cache.BinDigest = undefined;
    hasher.final(&output);
    return Cache.binToHex(output);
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
    var said: std.Io.Writer.Allocating = .init(a);
    const c: src.Context = .{ .a = a, .io = io, .held = &said };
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
    // A manifest a test of the package's reads as broken: it names nothing, and is named.
    try tmp.dir.createDirPath(io, "package/testdata");
    try tmp.dir.writeFile(io, .{ .sub_path = "package/testdata/build.zig.zon", .data = ".{ .name =" });
    // As Zig 0.17 keeps them: each package an archive, none unpacked.
    var cache = try tmp.dir.createDirPathOpen(io, "cache", .{});
    defer cache.close(io);
    for ([_][]const u8{ "b-1", "c-1", "d-1", "e-1" }) |hash| try plain.testArchive(a, io, cache, hash, pin(a, hash[0..1], &.{}));
    try plain.testArchive(a, io, cache, "a-1", pin(a, "a", &.{"c-1"}));
    const global = try std.Io.Dir.path.join(a, &.{ root, "cache" });
    const done = try prune(c, global, &.{ try std.Io.Dir.path.join(a, &.{ root, "package" }), try std.Io.Dir.path.join(a, &.{ root, "preflight" }), try std.Io.Dir.path.join(a, &.{ root, "absent" }) });
    try std.testing.expectEqual(@as(usize, 3), done.named);
    try std.testing.expectEqual(@as(usize, 2), done.pruned);
    for ([_][]const u8{ "a-1.tar.gz", "b-1.tar.gz", "c-1.tar.gz" }) |kept| try cache.access(io, try std.Io.Dir.path.join(a, &.{ "p", kept }), .{});
    for ([_][]const u8{ "d-1.tar.gz", "e-1.tar.gz" }) |gone| try std.testing.expectError(error.FileNotFound, cache.access(io, try std.Io.Dir.path.join(a, &.{ "p", gone }), .{}));
    try std.testing.expect(std.mem.find(u8, said.written(), try std.Io.Dir.path.join(a, &.{ root, "package", "testdata", "build.zig.zon" })) != null);
    // No store: nothing to prune.
    try std.testing.expectEqual(@as(usize, 0), (try prune(c, try std.Io.Dir.path.join(a, &.{ root, "none" }), &.{})).named);
}

test "the package store keeps what a package taken by path names, beside the root or in the archive that takes it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    for ([_][]const u8{ "package", "core" }) |path| try tmp.dir.createDirPath(io, path);
    try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = ".{ .name = .package, .dependencies = .{ .core = .{ .path = \"../core\" }, .gone = .{ .path = \"../gone\" } } }" });
    // It takes the package back, and what it is developed with is no build of the package's.
    try tmp.dir.writeFile(io, .{ .sub_path = "core/build.zig.zon", .data = ".{ .name = .core, .dependencies = .{ .package = .{ .path = \"../package\" }, .f = .{ .url = \"git+https://example.com/f#0\", .hash = \"f-1\" } }, .dev_dependencies = .{ .d = .{ .url = \"git+https://example.com/d#0\", .hash = \"d-1\" } } }" });
    var cache = try tmp.dir.createDirPathOpen(io, "cache", .{});
    defer cache.close(io);
    try plain.testArchiveOf(a, io, cache, "f-1", &.{
        .{ "build.zig.zon", ".{ .name = .f, .dependencies = .{ .sub = .{ .path = \"sub\" } } }" },
        .{ "sub/build.zig.zon", ".{ .name = .sub, .dependencies = .{ .g = .{ .url = \"git+https://example.com/g#0\", .hash = \"g-1\" } } }" },
    });
    for ([_][]const u8{ "g-1", "d-1" }) |hash| try plain.testArchive(a, io, cache, hash, ".{ .name = .leaf }");
    const c: src.Context = .{ .a = a, .io = io };
    _ = try prune(c, try std.Io.Dir.path.join(a, &.{ root, "cache" }), &.{try std.Io.Dir.path.join(a, &.{ root, "package" })});
    for ([_][]const u8{ "p/f-1.tar.gz", "p/g-1.tar.gz" }) |kept| try cache.access(io, kept, .{});
    try std.testing.expectError(error.FileNotFound, cache.access(io, "p/d-1.tar.gz", .{}));
}

test "the package store keeps every list of a root manifest, and of a stored package its dependencies alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const c: src.Context = .{ .a = a, .io = io };
    // A manifest that pins one package in each of its lists, named for the list it is in.
    const text = struct {
        fn of(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            try out.print(alloc, ".{{ .name = .{s}, .version = \"0.0.0\"", .{name});
            for (gantry.manifests.zon_lists) |list| try out.print(alloc, ", .{s} = .{{ .{s}_{s} = .{{ .url = \"git+https://example.com/x#0000\", .hash = \"{s}_{s}-1\" }} }}", .{ list, name, list, name, list });
            try out.appendSlice(alloc, " }\n");
            return out.items;
        }
    }.of;
    try tmp.dir.createDirPath(io, "package");
    try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = try text(a, "root") });
    var cache = try tmp.dir.createDirPathOpen(io, "cache", .{});
    defer cache.close(io);
    for (gantry.manifests.zon_lists) |list| {
        const own = try a.print("root_{s}", .{list});
        try plain.testArchive(a, io, cache, try a.print("{s}-1", .{own}), try text(a, own));
        for (gantry.manifests.zon_lists) |inner| {
            const under = try a.print("{s}_{s}", .{ own, inner });
            try plain.testArchive(a, io, cache, try a.print("{s}-1", .{under}), try a.print(".{{ .name = .{s}, .version = \"0.0.0\" }}\n", .{under}));
        }
    }
    _ = try prune(c, try std.Io.Dir.path.join(a, &.{ root, "cache" }), &.{try std.Io.Dir.path.join(a, &.{ root, "package" })});
    for (gantry.manifests.zon_lists) |list| {
        try cache.access(io, try a.print("p/root_{s}-1.tar.gz", .{list}), .{});
        for (gantry.manifests.zon_lists) |inner| {
            const under = try a.print("p/root_{s}_{s}-1.tar.gz", .{ list, inner });
            if (std.mem.eql(u8, inner, "dependencies")) try cache.access(io, under, .{}) else try std.testing.expectError(error.FileNotFound, cache.access(io, under, .{}));
        }
    }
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
    for ([_][]const u8{ "cache/o/made", "cache/h", "cache/c" }) |path| try tmp.dir.createDirPath(io, path);
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/o/made/test", .data = "1234" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/h/made.txt", .data = "12" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/c/made", .data = "1" });
    const written: std.Io.Timestamp = .now(io, .real);
    const aged = written.addDuration(compiled_age.toIoDuration());
    // The clock moves and the entries made now stay: std sets no directory's time on Windows,
    // where a hosted job bounds its cache too, and a file's only through the file open.
    {
        const later = try tmp.dir.createFile(io, "cache/h/later.txt", .{});
        defer later.close(io);
        try later.writeStreamingAll(io, "12345678");
        try later.setTimestamps(io, .{ .modify_timestamp = .{ .new = aged } });
    }
    const minute = aegis.units.Duration(.minute, u32).fromRaw(1).toIoDuration();
    // Younger than the age, everything stays.
    const young = try bound(c, cache, aged.subDuration(minute));
    try std.testing.expect(young.made);
    try std.testing.expectEqual(@as(u64, 15), young.bytes.raw());
    try std.testing.expectEqual(@as(usize, 1), try entries(c, cache));
    // Past it, what was made then goes, a configuration aside, and what a later run made stays.
    const old = try bound(c, cache, aged.addDuration(minute));
    try std.testing.expect(old.made);
    try std.testing.expectEqual(@as(u64, 9), old.bytes.raw());
    try tmp.dir.access(io, "cache/h/later.txt", .{});
    try tmp.dir.access(io, "cache/c/made", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "cache/o/made", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "cache/h/made.txt", .{}));
    try std.testing.expectEqual(@as(usize, 0), try entries(c, cache));
}

test "an output older than the age stays while a manifest that names it does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const c: src.Context = .{ .a = a, .io = io };
    try tmp.dir.createDirPath(io, "cache/o");
    try tmp.dir.writeFile(io, .{ .sub_path = "input.zig", .data = "pub const a = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "found.zig", .data = "pub const b = 2;\n" });
    // A manifest as Zig itself writes one, of a file it is given and one it finds on its way.
    var zig: Cache = .{ .gpa = a, .io = io, .manifest_dir = try tmp.dir.createDirPathOpen(io, "cache/h", .{}), .cwd = root };
    defer zig.manifest_dir.close(io);
    zig.addPrefix(.{ .path = root, .handle = tmp.dir });
    var manifest = zig.obtain();
    var closed = false;
    defer if (!closed) manifest.deinit();
    manifest.hash.addBytes("a generator");
    _ = try manifest.addInputPath(.{ .root_dir = zig.prefixes()[0], .sub_path = "input.zig" }, .{});
    var diagnostic: Cache.Manifest.CheckDiagnostic = undefined;
    try std.testing.expect(try manifest.check(&diagnostic, .none) != .hit);
    try manifest.addDiscoveredPath(.{ .discovered_path = .{ .unresolved = .{ .root_dir = zig.prefixes()[0], .sub_path = "found.zig" } } });
    const output = manifest.missDigestHex();
    try manifest.finalize();
    manifest.deinit();
    closed = true;
    const named = try a.print("cache/o/{s}", .{&output});
    for ([_][]const u8{ named, "cache/o/00000000000000000000000000000000" }) |path| {
        try tmp.dir.createDirPath(io, path);
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/out", .{path}), .data = "1" });
    }
    // The manifest was written again a while after the outputs: `bound` runs past their age.
    const aged = std.Io.Timestamp.now(io, .real).addDuration(compiled_age.toIoDuration());
    var name: ?[]const u8 = null;
    {
        var dir = try tmp.dir.openDir(io, "cache/h", .{ .iterate = true });
        defer dir.close(io);
        var listing = dir.iterate();
        while (try listing.next(io)) |entry| if (entry.name.len == Cache.hex_digest_len) {
            name = try a.dupe(u8, entry.name);
        };
        const again = try dir.openFile(io, name.?, .{ .mode = .read_write });
        defer again.close(io);
        try again.setTimestamps(io, .{ .modify_timestamp = .{ .new = aged } });
    }
    const minute = aegis.units.Duration(.minute, u32).fromRaw(1).toIoDuration();
    _ = try bound(c, try std.Io.Dir.path.join(a, &.{ root, "cache" }), aged.addDuration(minute));
    try tmp.dir.access(io, try a.print("cache/h/{s}", .{name.?}), .{});
    try tmp.dir.access(io, try a.print("{s}/out", .{named}), .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "cache/o/00000000000000000000000000000000", .{}));
}
