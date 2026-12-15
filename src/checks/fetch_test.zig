//! The graph the consumer check reads (`plain.zig`): `preflight fetch` fetches it whole
//! (`graph.zig`), and the check, run as its build runs it, fetches nothing.
const std = @import("std");
const test_options = @import("test_options");
const src = @import("source.zig");
const seam = @import("input.zig");
const graph = @import("graph.zig");
const plain = @import("../plain.zig");

const digest = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const outer = "outer-0.1.0-" ++ digest;
const inner = "inner-0.1.0-" ++ digest;
const lazy = "lazy-0.1.0-" ++ digest;

/// A manifest's pin of `hash`, whose url ends in it.
fn pin(comptime hash: []const u8) []const u8 {
    return ".{ .url = \"https://e.invalid/" ++ hash ++ "\", .hash = \"" ++ hash ++ "\" }";
}

/// The packages `zig fetch` finds, each with its manifest.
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
        /// `zig fetch <url>`, which keeps the package at the url in the store, the package's
        /// directory here.
        fn fetch(c: src.Context, child: src.Child) anyerror!bool {
            try std.testing.expectEqual(@as(usize, 3), child.argv.len);
            try std.testing.expectEqualStrings("zig", child.argv[0]);
            try std.testing.expectEqualStrings("fetch", child.argv[1]);
            for (published) |each| if (std.mem.endsWith(u8, child.argv[2], each[0])) {
                try std.testing.expect(try plain.stored(c.a, c.io, c.directory(), each[0]) == .absent);
                try plain.testArchive(c.a, c.io, c.directory(), each[0], each[1]);
                return true;
            };
            return error.FetchedUnasked;
        }
    };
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
    try std.testing.expectEqualStrings("preflight: zig fetch https://e.invalid/" ++ outer ++ " left no package " ++ outer ++ " in Zig's package store, which build.zig.zon pins it as\n", held.written());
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
