//! The tests counted per root after a run of the tests: one record per root module, which
//! preflight's runner writes when the build asks its binary which tests it holds
//! (`timings.zig`), read after the runs (`record.zig`).
const std = @import("std");
const src = @import("source.zig");
const strand = @import("strand");
const seam = @import("input.zig");
const lint_policy = @import("lint_policy.zig");
const ran = @import("ran.zig");

/// The counts of the last run, beside the records, unless the gate names the file it prints
/// (`summary_variable`).
pub const summary_name = "summary.txt";

/// The variable through which the gate names the file it prints the counts from: the build's
/// cache, where the records are, can be anywhere (`--cache-dir`, `ZIG_LOCAL_CACHE_DIR`).
pub const summary_variable = "PREFLIGHT_COUNTS";

/// The record of the binary `name`, its parts' summed when the job ran it as `parts` processes
/// at once (`--preflight-part`), or null where one is missing or unreadable, failed by name.
fn whole(c: *src.Context, dir: std.Io.Dir, name: []const u8, shard_part: []const u8, parts: usize) !?Record {
    var sum: ?Record = null;
    for (0..parts) |index| {
        const path = if (parts == 1)
            try c.a.print("{s}-{s}.json", .{ name, shard_part })
        else
            try c.a.print("{s}-{s}-{d}of{d}.json", .{ name, shard_part, index + 1, parts });
        const text = seam.file(c.io, dir, path, c.a, .timings) catch |err| switch (err) {
            error.FileNotFound => {
                if (parts == 1) c.fail("{s}: no count of its tests: its run never reached preflight's runner", .{name}) else c.fail("{s}: no count of its tests in part {d} of {d}: that run never reached preflight's runner", .{ name, index + 1, parts });
                return null;
            },
            else => return err,
        };
        const record = strand.json.parseLeaky(Record, c.a, text, .{}) catch {
            c.fail("{s}: its count of tests is not the runner's record", .{name});
            return null;
        };
        if (sum) |*so_far| {
            if (record.tests != so_far.tests) {
                c.fail("{s}: its parts hold {d} and {d} tests: they ran different binaries", .{ name, so_far.tests, record.tests });
                return null;
            }
            so_far.selected += record.selected;
            so_far.left_out += record.left_out;
            so_far.skipped = try std.mem.concat(c.a, []const u8, &.{ so_far.skipped, record.skipped });
        } else sum = record;
    }
    return sum;
}

/// The runner's record, as `timings.Count` writes it.
const Record = struct { root: []const u8, artifact: []const u8, filtered: bool, tests: usize, selected: usize, shard: []const u8 = "", skipped: []const []const u8 = &.{}, names: []const []const u8 = &.{}, left_out: usize = 0 };

/// Reads the record of each of `names` in the directory `records`, of the shard `shard`
/// names (`2/5`, or empty for all of the tests). A missing record is a run that never
/// reached preflight's runner, and a binary that holds no test, unfiltered, has its tests in
/// modules it imports, which Zig never runs, or none: both fail by name. The counts, and the
/// name of each test that skipped itself, a line each, and what a run of only what had not passed
/// left out, go to `summary`, given, else `summary_name` beside the records, either way.
/// Where the records name the tests, a run at the desk of every one of them, the test blocks of
/// the package's sources it did not hold are said, as a note (`ran.note`).
pub fn check(c: *src.Context, records: []const u8, names: []const []const u8, shard: []const u8, parts: []const usize, summary: ?[]const u8) !void {
    if (parts.len != 0 and parts.len != names.len) {
        c.fail("counts: {d} part counts for {d} records: each `--expect` takes its `--parts`", .{ parts.len, names.len });
        return;
    }
    const part = if (shard.len == 0) "all" else try std.mem.replaceOwned(u8, c.a, shard, "/", "of");
    try std.Io.Dir.cwd().createDirPath(c.io, records);
    var dir = try std.Io.Dir.cwd().openDir(c.io, records, .{});
    defer dir.close(c.io);
    var line: std.Io.Writer.Allocating = .init(c.a);
    try line.writer.writeAll("preflight: tests per root:");
    var skipped: std.Io.Writer.Allocating = .init(c.a);
    var tests: ran.Tests = .{};
    var every = shard.len == 0 and names.len != 0;
    var selected: usize = 0;
    var left_out: usize = 0;
    for (names, 0..) |name, i| {
        const record = try whole(c, dir, name, part, if (parts.len == 0) 1 else parts[i]) orelse {
            every = false;
            continue;
        };
        every = every and !record.filtered and record.names.len == record.tests;
        for (record.names) |test_name| try tests.put(c.a, record.root, test_name, false);
        if (record.tests == 0 and !record.filtered)
            c.fail("{s} ({s}): the binary holds no test: its tests are in modules it imports, which Zig never runs, or it has none; give its root the tests, or drop the run", .{ record.root, record.artifact });
        try line.writer.print("{s} {s} {d}", .{ if (i == 0) "" else ",", record.root, record.selected });
        if (record.selected != record.tests) try line.writer.print(" of {d}", .{record.tests});
        try line.writer.print(" ({s})", .{record.artifact});
        selected += record.selected;
        left_out += record.left_out;
        for (record.skipped) |test_name| try skipped.writer.print("preflight: skipped: {s} ({s})\n", .{ test_name, record.artifact });
    }
    try line.writer.writeByte('\n');
    try line.writer.writeAll(skipped.written());
    if (summary) |path| {
        if (std.Io.Dir.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(c.io, parent);
        try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = path, .data = line.written() });
    } else try dir.writeFile(c.io, .{ .sub_path = summary_name, .data = line.written() });
    if (left_out != 0) try leftOut(c, left_out, selected);
    if (!every or c.errors != 0) return;
    // The lint is what refuses a policy; a count of tests only reads where the sources are.
    const policy = try lint_policy.read(c, .refusals) orelse return;
    var said: std.Io.Writer.Allocating = .init(c.a);
    try ran.note(c.a, try src.collect(c.*, policy.sources()), &tests, &said.writer);
    if (said.written().len != 0) c.report("{s}", .{said.written()});
}

/// Says that a run of only what had not passed left `left_out` of `selected` tests out, and that it
/// is no whole run.
fn leftOut(c: *src.Context, left_out: usize, selected: usize) !void {
    if (left_out == selected) {
        c.report("preflight: every test passed since the last whole run, so none ran; code changed since is not seen, and a whole run tests it\n", .{});
    } else c.report("preflight: {d} of {d} tests ran, the others having passed since the last whole run; code changed since is not seen, and a whole run tests it\n", .{ selected - left_out, selected });
}

test "the counts say what a run of only what had not passed left out, and nothing of a whole one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { left_out: [2]usize, said: []const u8 }{
        .{ .left_out = .{ 0, 0 }, .said = "" },
        .{ .left_out = .{ 2, 0 }, .said = "preflight: 3 of 5 tests ran, the others having passed since the last whole run; code changed since is not seen, and a whole run tests it\n" },
        .{ .left_out = .{ 3, 2 }, .said = "preflight: every test passed since the last whole run, so none ran; code changed since is not seen, and a whole run tests it\n" },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        for (case.left_out, [_]usize{ 3, 2 }, 1..) |left_out, tests, index| try tmp.dir.writeFile(std.testing.io, .{
            .sub_path = try a.print("tests{d}-macos-Debug-all.json", .{index}),
            .data = try a.print("{{\"root\":\"src/root{d}.zig\",\"artifact\":\"tests{d}\",\"filtered\":true,\"tests\":{d},\"selected\":{d},\"left_out\":{d}}}", .{ index, index, tests, tests, left_out }),
        });
        var held: std.Io.Writer.Allocating = .init(a);
        var c: src.Context = .{ .a = a, .io = std.testing.io, .held = &held };
        try check(&c, try tmp.dir.realPathFileAlloc(std.testing.io, ".", a), &.{ "tests1-macos-Debug", "tests2-macos-Debug" }, "", &.{}, null);
        try std.testing.expectEqual(@as(usize, 0), c.errors);
        try std.testing.expectEqualStrings(case.said, held.written());
    }
}

test "the counts name each root, and fail a missing record and a binary with no test" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "tests-macos-Debug-all.json", .data = "{\"root\":\"src/root.zig\",\"artifact\":\"tests\",\"filtered\":false,\"tests\":3,\"selected\":3}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "empty-macos-Debug-all.json", .data = "{\"root\":\"src/empty.zig\",\"artifact\":\"empty\",\"filtered\":false,\"tests\":0,\"selected\":0}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "only-macos-Debug-all.json", .data = "{\"root\":\"src/only.zig\",\"artifact\":\"only\",\"filtered\":true,\"tests\":0,\"selected\":0}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tests-macos-Debug-2of2.json", .data = "{\"root\":\"src/root.zig\",\"artifact\":\"tests\",\"filtered\":false,\"tests\":3,\"selected\":1,\"shard\":\"2/2\"}" });
    const records = try tmp.dir.realPathFileAlloc(io, ".", a);
    var held: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .held = &held };
    try check(&c, records, &.{ "tests-macos-Debug", "only-macos-Debug" }, "", &.{}, null);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try std.testing.expectEqualStrings("preflight: tests per root: src/root.zig 3 (tests), src/only.zig 0 (only)\n", try tmp.dir.readFileAlloc(io, summary_name, a, .limited(1024)));
    try check(&c, records, &.{"tests-macos-Debug"}, "2/2", &.{}, null);
    try std.testing.expectEqualStrings("preflight: tests per root: src/root.zig 1 of 3 (tests)\n", try tmp.dir.readFileAlloc(io, summary_name, a, .limited(1024)));
    try check(&c, records, &.{ "empty-macos-Debug", "gone-macos-Debug" }, "", &.{}, null);
    try std.testing.expectEqual(@as(usize, 2), c.errors);
    try std.testing.expect(std.mem.find(u8, held.written(), "src/empty.zig (empty): the binary holds no test") != null);
    try std.testing.expect(std.mem.find(u8, held.written(), "gone-macos-Debug: no count of its tests") != null);
}

test "the counts name each test that skipped itself, by the binary that holds it, those of each of its parts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    for ([_][]const u8{ "root.test.needs a GPU", "root.test.needs root" }, 1..) |name, index| try tmp.dir.writeFile(io, .{
        .sub_path = try a.print("tests-macos-Debug-all-{d}of2.json", .{index}),
        .data = try a.print("{{\"root\":\"src/root.zig\",\"artifact\":\"tests\",\"filtered\":false,\"tests\":3,\"selected\":{d},\"skipped\":[\"{s}\"]}}", .{ index, name }),
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "other-macos-Debug-all.json", .data = "{\"root\":\"src/other.zig\",\"artifact\":\"other\",\"filtered\":false,\"tests\":1,\"selected\":1,\"skipped\":[]}" });
    var held: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .held = &held };
    try check(&c, try tmp.dir.realPathFileAlloc(io, ".", a), &.{ "tests-macos-Debug", "other-macos-Debug" }, "", &.{ 2, 1 }, null);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try std.testing.expectEqualStrings(
        \\preflight: tests per root: src/root.zig 3 (tests), src/other.zig 1 (other)
        \\preflight: skipped: root.test.needs a GPU (tests)
        \\preflight: skipped: root.test.needs root (tests)
        \\
    , try tmp.dir.readFileAlloc(io, summary_name, a, .limited(1024)));
}

test "the counts go to the file the gate names, wherever the records are" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "cache/preflight-counts");
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/preflight-counts/tests-macos-Debug-all.json", .data = "{\"root\":\"src/root.zig\",\"artifact\":\"tests\",\"filtered\":false,\"tests\":3,\"selected\":3}" });
    const records = try tmp.dir.realPathFileAlloc(io, "cache/preflight-counts", a);
    const summary = try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "package", ".zig-cache", "preflight-counts", summary_name });
    var held: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .held = &held };
    try check(&c, records, &.{"tests-macos-Debug"}, "", &.{}, summary);
    try std.testing.expectEqualStrings("preflight: tests per root: src/root.zig 3 (tests)\n", try std.Io.Dir.cwd().readFileAlloc(io, summary, a, .limited(1024)));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "cache/preflight-counts/" ++ summary_name, .{}));
}

test "a binary run as parts at once is counted whole from its parts' records, and a missing part fails by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    // Shard 2 of 2, as 3 processes: 4 of its tests, 1, 2 and 1 a part.
    for ([_]usize{ 1, 2, 1 }, 1..) |selected, index| try tmp.dir.writeFile(io, .{
        .sub_path = try a.print("tests-macos-Debug-2of2-{d}of3.json", .{index}),
        .data = try a.print("{{\"root\":\"src/root.zig\",\"artifact\":\"tests\",\"filtered\":false,\"tests\":9,\"selected\":{d},\"shard\":\"2/2\"}}", .{selected}),
    });
    const records = try tmp.dir.realPathFileAlloc(io, ".", a);
    var held: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .held = &held };
    try check(&c, records, &.{"tests-macos-Debug"}, "2/2", &.{3}, null);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try std.testing.expectEqualStrings("preflight: tests per root: src/root.zig 4 of 9 (tests)\n", try tmp.dir.readFileAlloc(io, summary_name, a, .limited(1024)));
    // A run dealt by another seed than its job's, or by none, wrote no record of this shard's.
    try check(&c, records, &.{"tests-macos-Debug"}, "2/2@17", &.{3}, null);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, held.written(), "tests-macos-Debug: no count of its tests in part 1 of 3") != null);
    c.errors = 0;
    // As 4 processes, the fourth part never wrote its record.
    for (1..4) |index| try tmp.dir.writeFile(io, .{
        .sub_path = try a.print("tests-macos-Debug-2of2-{d}of4.json", .{index}),
        .data = "{\"root\":\"src/root.zig\",\"artifact\":\"tests\",\"filtered\":false,\"tests\":9,\"selected\":1,\"shard\":\"2/2\"}",
    });
    try check(&c, records, &.{"tests-macos-Debug"}, "2/2", &.{4}, null);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, held.written(), "tests-macos-Debug: no count of its tests in part 4 of 4") != null);
}
