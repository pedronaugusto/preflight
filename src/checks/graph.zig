//! The packages the consumer check reads: the graph plain `zig build` fetches (`plain.zig`),
//! every pin at the revision written, where a build of bay's fetched only the one it selected.
//! They are fetched here, by `preflight fetch`, and nowhere else: the check itself reads Zig's
//! package store and fetches nothing, so it runs with no network once this has.
const std = @import("std");
const src = @import("source.zig");
const seam = @import("input.zig");
const command = @import("command.zig");
const plain = @import("../plain.zig");

/// The step that reads the graph, which `addConsumerCheck` adds to a package's build.
pub const step = "check-consumer";

/// Whether the build `listing` lists the steps of (`zig build --list-steps` and its options, the
/// last of `command.fetches`, whose fetch configured it) has `step`.
pub fn read(c: src.Context, listing: []const []const u8) !bool {
    const ran = try seam.runReport(c.a, c.io, .{ .argv = listing, .cwd = c.childCwd(), .environ_map = c.environ_map }, .text);
    if (!command.succeeded(ran)) {
        c.report("preflight: the build's steps could not be listed (`{s}`):\n{s}", .{ try std.mem.join(c.a, " ", listing), ran.stderr });
        return error.CommandFailed;
    }
    return lists(ran.stdout);
}

/// Whether `listed`, a line per step (its name, then what it does), names `step`.
fn lists(listed: []const u8) bool {
    var lines = std.mem.tokenizeAny(u8, listed, "\r\n");
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        if (std.mem.eql(u8, words.next() orelse continue, step)) return true;
    }
    return false;
}

test "a package's graph is fetched where its build has the consumer check" {
    for ([_]struct { []const u8, bool }{
        .{ "  install (default)            Copy build artifacts to prefix path\n  check-consumer               Build a project that depends on mail\n", true },
        .{ "  check-consumer-cold          As check-consumer\n  fetch-consumer               Fetch what check-consumer reads\n", false },
        .{ "", false },
    }) |case| try std.testing.expectEqual(case[1], lists(case[0]));
}

/// Fetches each pin of the graph of the package in the context's directory that `global`, Zig's
/// global cache, lacks, a lazy one excepted, until it holds the graph whole; returns how many.
/// Each pin is fetched as the one dependency of a scratch build (`zig build --fetch`), never
/// by `zig fetch <url>`: Zig 0.17's `zig fetch` prints an archive's hash with its one top
/// directory taken away but keeps that directory in the copy it stores, so every later build
/// with no unpacked copy of its own unpacks other content and refuses the pin, and a hosted
/// job's saved store carries that copy to every run after. A build's fetch stores the package
/// as it hashes it. Each fetch is bounded and tried again (`command.retry`), in the context's
/// environment, whose Zig keeps what it fetches in `global`. A fetch that leaves its pin
/// missing, as a source whose bytes hash otherwise does, ends it, named.
pub fn fetch(c: src.Context, global: std.Io.Dir) !usize {
    const root = try seam.packageFile(c.io, c.directory(), "build.zig.zon", c.a);
    var asked: std.array_hash_map.String(void) = .empty;
    while (true) {
        const graph = try plain.read(c.a, c.io, c.directory(), root, "build.zig.zon", global);
        if (graph.missing.len == 0) return asked.count();
        for (graph.missing) |pin| {
            if ((try asked.getOrPut(c.a, pin.hash)).found_existing) {
                c.report("preflight: {s} left no package {s} in Zig's package store, which {s} pins it as\n", .{ pin.url, pin.hash, pin.by });
                return error.FetchedPackageMissing;
            }
            fetchPin(c, pin.url, pin.hash) catch |err| {
                c.report("preflight: {s}, pinned by {s}, could not be fetched ({t})\n", .{ pin.url, pin.by, err });
                return err;
            };
        }
    }
}

/// Where a pin's scratch build is made, under the package's directory, and removed after.
pub const scratch = ".zig-cache/preflight-fetch";
const scratch_name = "preflight_fetch";

/// `url`, pinned as `hash`, fetched by a build whose one dependency it is: Zig checks the bytes
/// against the hash and keeps them in its store as hashed.
fn fetchPin(c: src.Context, url: []const u8, hash: []const u8) !void {
    const dir = c.directory();
    try dir.deleteTree(c.io, scratch);
    try dir.createDirPath(c.io, scratch);
    defer dir.deleteTree(c.io, scratch) catch |err| c.report("preflight: {s} is left in the package ({t})\n", .{ scratch, err });
    var build = try dir.openDir(c.io, scratch, .{});
    defer build.close(c.io);
    try build.writeFile(c.io, .{ .sub_path = "build.zig", .data = "pub fn build(_: *@import(\"std\").Build) void {}\n" });
    try build.writeFile(c.io, .{ .sub_path = "build.zig.zon", .data = try manifest(c.a, url, hash) });
    var at = c;
    at.dir = .of(build);
    at.bay = null;
    try command.retry(at, "fetch", try at.buildOf(&.{"--fetch"}));
}

/// The scratch build's manifest: its one dependency `url` pinned as `hash`, and the fingerprint
/// Zig asks of its name (the checksum of the name above an id).
fn manifest(a: std.mem.Allocator, url: []const u8, hash: []const u8) ![]const u8 {
    const fingerprint = (@as(u64, std.hash.Crc32.hash(scratch_name)) << 32) | 1;
    return a.print(".{{ .name = .{s}, .version = \"0.0.0\", .fingerprint = 0x{x}, .paths = .{{\"\"}}, .dependencies = .{{ .pinned = .{{ .url = \"{f}\", .hash = \"{f}\" }} }} }}\n", .{ scratch_name, fingerprint, std.zig.fmtString(url), std.zig.fmtString(hash) });
}
