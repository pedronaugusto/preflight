//! The graph the consumer check reads (`plain.zig`): `preflight fetch` fetches it whole
//! (`graph.zig`), and the check, run as its build runs it, fetches nothing.
const std = @import("std");
const test_options = @import("test_options");
const src = @import("source.zig");
const seam = @import("input.zig");
const graph = @import("graph.zig");
const plain = @import("../plain.zig");
const LinkedCache = @import("../testing/linked_cache.zig").LinkedCache;

const digest = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const outer = "outer-0.1.0-" ++ digest;
const inner = "inner-0.1.0-" ++ digest;
const lazy = "lazy-0.1.0-" ++ digest;

/// A manifest's pin of `hash`, whose url ends in it.
fn pin(comptime hash: []const u8) []const u8 {
    return ".{ .url = \"https://e.invalid/" ++ hash ++ "\", .hash = \"" ++ hash ++ "\" }";
}

/// The packages a fetch finds, each with its manifest.
const published = [_]struct { []const u8, []const u8 }{
    .{ outer, ".{ .name = .outer, .dependencies = .{ .inner = " ++ pin(inner) ++ " } }" },
    .{ inner, ".{ .name = .inner }" },
};
const package = ".{ .name = .package, .dependencies = .{ .outer = " ++ pin(outer) ++ ", .lazy = .{ .url = \"https://e.invalid/lazy\", .hash = \"" ++ lazy ++ "\", .lazy = true } } }";

test "the fetch takes each pin of the graph the store lacks, those of a package it fetched among them, and no lazy one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = package });
    const Zig = struct {
        /// The store, the package's directory here.
        var store: std.Io.Dir = undefined;
        /// `zig build --fetch` in the scratch build whose one dependency is a pin, which keeps
        /// the package the pin names in the store.
        fn fetch(c: src.Context, child: src.Child) anyerror!bool {
            try std.testing.expectEqual(@as(usize, 3), child.argv.len);
            try std.testing.expectEqualStrings("zig", child.argv[0]);
            try std.testing.expectEqualStrings("build", child.argv[1]);
            try std.testing.expectEqualStrings("--fetch", child.argv[2]);
            const scratch = try seam.packageFile(c.io, c.directory(), "build.zig.zon", c.a);
            for (published) |each| if (std.mem.find(u8, scratch, try c.a.print("\"{s}\"", .{each[0]})) != null) {
                try std.testing.expect(try plain.stored(c.a, c.io, store, each[0]) == .absent);
                try plain.testArchive(c.a, c.io, store, each[0], each[1]);
                return true;
            };
            return error.FetchedUnasked;
        }
    };
    Zig.store = tmp.dir;
    const c: src.Context = .{ .a = a, .io = io, .dir = .of(tmp.dir), .bound = &Zig.fetch };
    try std.testing.expectEqual(@as(usize, 2), try graph.fetch(c, tmp.dir));
    // The store holds the graph whole: nothing runs.
    try std.testing.expectEqual(@as(usize, 0), try graph.fetch(c, tmp.dir));
    // One of its packages gone, though what pins it is there.
    try tmp.dir.deleteFile(io, "p/" ++ inner ++ ".tar.gz");
    try std.testing.expectEqual(@as(usize, 1), try graph.fetch(c, tmp.dir));
}

test "a fetch that leaves its pin missing ends the graph's fetch, the pin and what pins it named" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = package });
    // The fetch ends well and keeps nothing under the pin's hash, as one of other bytes does.
    const Zig = struct {
        fn fetch(_: src.Context, _: src.Child) anyerror!bool {
            return true;
        }
    };
    var held: std.Io.Writer.Allocating = .init(a);
    const c: src.Context = .{ .a = a, .io = io, .dir = .of(tmp.dir), .bound = &Zig.fetch, .held = &held };
    try std.testing.expectError(error.FetchedPackageMissing, graph.fetch(c, tmp.dir));
    try std.testing.expectEqualStrings("preflight: https://e.invalid/" ++ outer ++ " left no package " ++ outer ++ " in Zig's package store, which build.zig.zon pins it as\n", held.written());
}

test "the consumer check fetches nothing: a pin the store lacks fails it, named with what fetches it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "global", "package" }) |path| try tmp.dir.createDirPath(io, path);
    try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = package });
    try tmp.dir.writeFile(io, .{ .sub_path = "program.zig", .data = "pub fn main() void {}\n" });
    const check = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.consumer, a);
    // As `addConsumerCheck` runs it, with a Zig that is not there: one it ran, to fetch, would
    // fail the check with another message.
    const ran = try seam.run(a, io, .{ .argv = &.{ check, "/nonexistent/zig", "project", "packages", "package", "program.zig", "package", "global", "consumers", "package" }, .cwd = .{ .dir = tmp.dir } }, .line);
    try std.testing.expect(ran.term == .exited and ran.term.exited == 1);
    try std.testing.expectEqualStrings("check-consumer: package's graph as plain zig builds it is not all fetched, and this check fetches nothing: `preflight fetch` does (the build's fetch-consumer step)\nhttps://e.invalid/" ++ outer ++ " (" ++ outer ++ "), pinned by package, is not in Zig's package store\n", ran.stderr);
}

/// A package's manifest, the fingerprint Zig asks of its name in it.
fn manifest(a: std.mem.Allocator, name: []const u8, dependencies: []const u8) ![]const u8 {
    const fingerprint = (@as(u64, std.hash.Crc32.hash(name)) << 32) | 7;
    return a.print(".{{ .name = .{s}, .version = \"0.1.0\", .fingerprint = 0x{x}, .minimum_zig_version = \"0.17.0\", .dependencies = .{{{s}}}, .paths = .{{\"\"}} }}\n", .{ name, fingerprint, dependencies });
}

/// `path` with forward slashes, as a URL's path is written on every host.
fn slashed(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    const out = try a.dupe(u8, path);
    std.mem.replaceScalar(u8, out, '\\', '/');
    return out;
}

test "a pin whose archive holds one top directory is fetched as a build fetches it, so a build with nothing unpacked takes the store's copy as pinned" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const zig = test_options.zig;
    var env = try std.testing.environ.createMap(a);
    for ([_][]const u8{ "http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "PREFLIGHT_JOB_TIMEOUT" }) |name| _ = env.swapRemove(name);
    // The archive: its one file under one top directory, as a release's tarball holds its tree;
    // the file this run's own, so no store holds the package yet.
    try tmp.dir.createDirPath(io, "top/dep-1");
    try tmp.dir.writeFile(io, .{ .sub_path = "top/dep-1/word.txt", .data = root });
    const carry = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.carry, a);
    const archived = try seam.build(a, io, .{ .argv = &.{ carry, "pack", "top", "dep.tar.gz" }, .cwd = .{ .path = root } });
    try std.testing.expect(archived.term == .exited and archived.term.exited == 0);
    // `file:` and the path, never `file://`: Zig opens the URL's path as it is, and on Windows
    // `file://D:\a\x` is no URL, `D:` read as a host and its port (InvalidPort, nightly
    // 50283525253), where `file:D:/a/x` is the path, as `file:/tmp/x` is elsewhere.
    const url = try a.print("file:{s}/dep.tar.gz", .{try slashed(a, root)});
    // Its hash, from `zig fetch` into a store of its own: the copy that one keeps is the one at
    // fault, and nothing reads it.
    var apart = try LinkedCache.init(a, io, tmp.dir, "apart", test_options.zig_global_cache);
    defer apart.deinit(io);
    var hashing = try env.clone(a);
    try hashing.put("ZIG_GLOBAL_CACHE_DIR", apart.path);
    const hashed = try seam.build(a, io, .{ .argv = &.{ zig, "fetch", url }, .cwd = .{ .path = root }, .environ_map = &hashing });
    const hash = std.mem.trim(u8, hashed.stdout, " \r\n");
    if (!std.mem.startsWith(u8, hash, "N-V-")) std.debug.print("zig fetch {s}:\n{s}{s}\n", .{ url, hashed.stdout, hashed.stderr });
    try std.testing.expect(std.mem.startsWith(u8, hash, "N-V-"));
    // The package that pins it, its build installing the archive's file.
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/build.zig.zon", .data = try manifest(a, "app", try a.print(" .dep = .{{ .url = \"{s}\", .hash = \"{s}\" }} ", .{ url, hash })) });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/build.zig", .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    b.getInstallStep().dependOn(&b.addInstallFile(b.dependency("dep", .{}).path("word.txt"), "word.txt").step);
        \\}
        \\
    });
    // The store a hosted job restores and saves, the graph fetched into it.
    var shared = try LinkedCache.init(a, io, tmp.dir, "shared", test_options.zig_global_cache);
    defer shared.deinit(io);
    try env.put("ZIG_GLOBAL_CACHE_DIR", shared.path);
    var store = try std.Io.Dir.cwd().openDir(io, shared.path, .{});
    defer store.close(io);
    var app = try tmp.dir.openDir(io, "app", .{});
    defer app.close(io);
    const c: src.Context = .{ .a = a, .io = io, .dir = .of(app), .zig = zig, .environ_map = &env };
    try std.testing.expectEqual(@as(usize, 1), try graph.fetch(c, store));
    // The source gone, and nothing unpacked beside the package, as in the next run's job: the
    // build unpacks the store's copy, which must be the tree the pin hashes.
    try tmp.dir.deleteFile(io, "dep.tar.gz");
    try std.testing.expectError(error.FileNotFound, app.access(io, "zig-pkg", .{}));
    const built = try seam.build(a, io, .{ .argv = &.{ zig, "build" }, .cwd = .{ .path = try std.Io.Dir.path.join(a, &.{ root, "app" }) }, .environ_map = &env });
    if (!(built.term == .exited and built.term.exited == 0)) std.debug.print("{s}\n", .{built.stderr});
    try std.testing.expect(built.term == .exited and built.term.exited == 0);
    try std.testing.expectEqualStrings(root, try seam.file(io, app, "zig-out/word.txt", a, .record));
}
