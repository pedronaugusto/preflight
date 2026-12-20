//! Each test's time in a hosted job: the test runners write a line per test as it ends into a
//! directory emptied for each build or replay (`timings.Tests`), and the job gathers them, each
//! with the step and the directory it ran in, into one file under its runner's temporary
//! directory, which the job uploads as its timings artifact. A shard's or a suite's size is then
//! read from what its tests took, not guessed. Evidence, never asserted: a gather that fails
//! says why, and the job's result is its tests'.
const std = @import("std");
const strand = @import("strand");
const src = @import("source.zig");
const seam = @import("input.zig");

/// The variable that names the directory to the runners: `timings.tests_variable`, which the
/// runner's module holds (a test binary has that file as the runner's module alone).
pub const variable = "PREFLIGHT_TIMINGS";
/// Where one build's or replay's runners write their times, in the package's directory.
pub const directory = ".zig-cache/preflight-timings";
/// The job's times, under its runner's temporary directory (`RUNNER_TEMP`): what it uploads.
pub const job_directory = "preflight-timings";
pub const job_file = "timings.jsonl";

/// A line a runner writes (`timings.Timed`).
pub const Timed = struct {
    test_name: []const u8,
    seconds: f64,
    status: []const u8,
    root: []const u8,
    artifact: []const u8,
    shard: []const u8,
    part: []const u8,
};

/// A line of the job's file: a runner's, with the step that ran it and the directory, from the
/// repository's root (`GITHUB_WORKSPACE`), that the step ran in.
pub const Line = struct {
    step: []const u8,
    directory: []const u8,
    test_name: []const u8,
    seconds: f64,
    status: []const u8,
    root: []const u8,
    artifact: []const u8,
    shard: []const u8,
    part: []const u8,
};

/// An emptied directory for the runners of the build or replay about to run, named to them in
/// `env`; nothing outside a hosted job, which has no runner's temporary directory to gather into.
pub fn prepare(c: src.Context, env: *std.process.Environ.Map) !void {
    if (env.get("RUNNER_TEMP") == null) return;
    try c.directory().deleteTree(c.io, directory);
    try c.directory().createDirPath(c.io, directory);
    try env.put(variable, try std.Io.Dir.path.join(c.a, &.{ try c.directory().realPathFileAlloc(c.io, ".", c.a), directory }));
}

/// Appends the times the runners wrote for `step` to the job's file. A gather that fails says
/// why and ends there: the times are evidence, and the job's result is its tests'.
pub fn gather(c: src.Context, env: *const std.process.Environ.Map, step: []const u8) void {
    const temp = env.get("RUNNER_TEMP") orelse return;
    gatherInto(c, env, temp, step) catch |err| c.report("preflight: the tests' times, from {s}: {t}\n", .{ directory, err });
}

fn gatherInto(c: src.Context, env: *const std.process.Environ.Map, temp: []const u8, step: []const u8) !void {
    var dir = c.directory().openDir(c.io, directory, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(c.io);
    const here = try c.directory().realPathFileAlloc(c.io, ".", c.a);
    const place = placeIn(env.get("GITHUB_WORKSPACE"), here);
    var lines: std.Io.Writer.Allocating = .init(c.a);
    var entries = dir.iterate();
    while (try entries.next(c.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        const text = try seam.file(c.io, dir, entry.name, c.a, .timings);
        try joined(c.a, &lines.writer, text, step, place);
    }
    if (lines.written().len == 0) return;
    const into = try std.Io.Dir.path.join(c.a, &.{ temp, job_directory });
    try std.Io.Dir.cwd().createDirPath(c.io, into);
    const file = try std.Io.Dir.cwd().createFile(c.io, try std.Io.Dir.path.join(c.a, &.{ into, job_file }), .{ .truncate = false });
    defer file.close(c.io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(c.io, &buffer);
    try writer.seekTo(try file.length(c.io));
    try writer.interface.writeAll(lines.written());
    try writer.interface.flush();
}

/// Each whole line of a runner's `text`, with `step` and `place`, written to `out`. A line cut
/// short (a process its deadline ended mid-write) or not a runner's is left out.
pub fn joined(a: std.mem.Allocator, out: *std.Io.Writer, text: []const u8, step: []const u8, place: []const u8) !void {
    const whole = if (std.mem.findScalarLast(u8, text, '\n')) |last| text[0 .. last + 1] else return;
    var lines = std.mem.tokenizeScalar(u8, whole, '\n');
    while (lines.next()) |line| {
        const timed = strand.json.parseLeaky(Timed, a, line, .{}, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        try strand.json.write(out, Line{
            .step = step,
            .directory = place,
            .test_name = timed.test_name,
            .seconds = timed.seconds,
            .status = timed.status,
            .root = timed.root,
            .artifact = timed.artifact,
            .shard = timed.shard,
            .part = timed.part,
        }, .{});
        try out.writeByte('\n');
    }
}

/// `here`, a directory under the repository's root `workspace`, from that root: `.` for the root
/// itself; `here` whole where it is not under it or no root is given.
pub fn placeIn(workspace: ?[]const u8, here: []const u8) []const u8 {
    const root = std.mem.trimEnd(u8, workspace orelse return here, "/\\");
    if (!std.mem.startsWith(u8, here, root)) return here;
    const rest = here[root.len..];
    if (rest.len == 0) return ".";
    if (rest[0] != '/' and rest[0] != '\\') return here;
    return rest[1..];
}

test "a runner's lines join the job's with their step and place, and a line cut short or not a runner's is left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    const text =
        \\{"test_name":"a \"quoted\" test","seconds":1.5,"status":"pass","root":"src/root.zig","artifact":"unit","shard":"2/5","part":""}
        \\not a runner's line
        \\{"test_name":"cut","seconds":
    ;
    try joined(a, &out.writer, text, "ci-test", "sample/bay");
    const lines = out.written();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, lines, "\n"));
    const line = try strand.json.parseLeaky(Line, a, lines[0 .. lines.len - 1], .{}, .{});
    try std.testing.expectEqualStrings("ci-test", line.step);
    try std.testing.expectEqualStrings("sample/bay", line.directory);
    try std.testing.expectEqualStrings("a \"quoted\" test", line.test_name);
    try std.testing.expectEqual(@as(f64, 1.5), line.seconds);
    try std.testing.expectEqualStrings("2/5", line.shard);
}

test "a step's place is its directory from the repository's root" {
    try std.testing.expectEqualStrings(".", placeIn("/w/pkg", "/w/pkg"));
    try std.testing.expectEqualStrings(".", placeIn("/w/pkg/", "/w/pkg"));
    try std.testing.expectEqualStrings("sample/bay", placeIn("/w/pkg", "/w/pkg/sample/bay"));
    try std.testing.expectEqualStrings("/w/pkgs/x", placeIn("/w/pkg", "/w/pkgs/x"));
    try std.testing.expectEqualStrings("/w/pkg/x", placeIn(null, "/w/pkg/x"));
}
