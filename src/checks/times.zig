//! Each test's time in a hosted job: the test runners write a line per test as it ends into a
//! directory emptied for each build or replay (`timings.Tests`), and the job gathers them, each
//! with the step and the directory it ran in, into one file under its runner's temporary
//! directory, which the job uploads as its timings artifact. A shard's or a suite's size is then
//! read from what its tests took, not guessed. Evidence, never asserted: a gather that fails
//! says why, and the job's result is its tests'.
const std = @import("std");
const aegis = @import("aegis");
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
/// The job's steps' times, beside its tests' (`Ran`).
pub const steps_file = "steps.jsonl";

/// A step the job ran, a line of `steps_file`: what `preflight measured` sizes the package's
/// jobs from (`legs_seconds`, `options_seconds`, `shards`). Its seconds are the step's whole,
/// its compile, fetch and setup with its tests, as the job's budget counts them.
pub const Ran = struct {
    /// The job's own suite, 0, or a step folded into it (`then`), from 1 in its order.
    suite: usize,
    step: []const u8,
    /// Where it ran, from the repository's root (`placeIn`).
    directory: []const u8 = "",
    args: []const u8,
    /// An option value an options job compiled, `name=value`; empty for every other step.
    value: []const u8 = "",
    seconds: f64,
    /// When it ended, seconds since the epoch, the clock its tests' lines are on.
    ended: f64 = 0,
    passed: bool,
    /// It did not pass because the job's time ran out while it ran (`cutOff`): `seconds` is the
    /// least it takes.
    cut: bool = false,
    /// The job's own suite's line alone: the seconds from the job's start (`PREFLIGHT_STARTED`)
    /// to its gate's, its steps before it, which `setup_seconds` sizes; null elsewhere.
    setup: ?f64 = null,
    /// How what the setup restores came (`PREFLIGHT_SETUP_CACHE`, the setup's): `cold`, its Maker
    /// compiled there and no package, product, compile or tool restored; `warm`; or empty outside
    /// a hosted job. Only a cold setup's seconds are what a job must hold.
    setup_cache: []const u8 = "",
    /// How the job's compile cache came (`PREFLIGHT_COMPILE_CACHE`, the setup's): `cold`, none
    /// restored; `warm`; `apart`, its suites compiled in jobs of their own; or empty outside a
    /// hosted job. A cold step's seconds are what a job must hold; a warm one's are less.
    cache: []const u8 = "",
};

/// Adds `line` to the job's steps, its place and cache filled in from `c`'s directory and
/// `env`; nothing outside a hosted job. A line that cannot be written says why and is lost:
/// the times are evidence, and the job's result is its steps'.
pub fn ran(c: src.Context, env: *const std.process.Environ.Map, line: Ran) void {
    const temp = env.get("RUNNER_TEMP") orelse return;
    ranInto(c, env, temp, line) catch |err| c.report("preflight: the time of {s}, into {s}: {t}\n", .{ line.step, steps_file, err });
}

/// How long before the job's deadline a run inside its build is ended (`watchdog.naming_s`, which
/// main.zig holds this to): a step that failed from then on was ended by it.
pub const naming_s = 20;

/// Whether the job's time ran out on a step that has just failed after `took` seconds: it began
/// before its runs' last moment, `naming_s` before the deadline `text` holds, and ended after.
/// One that began later had no time to say anything of. False outside a hosted job.
pub fn cutOff(io: std.Io, text: ?[]const u8, took: f64) bool {
    const deadline = std.fmt.parseInt(i64, text orelse return false, 10) catch return false;
    const now = epoch.saturatingDurationTo(Wall.fromIoTimestamp(.now(io, .real), .exact) catch return false).toSeconds(f64);
    return ranOut(@floatFromInt(deadline -| naming_s), now, took);
}

fn ranOut(last: f64, now: f64, took: f64) bool {
    return now >= last and now - took < last;
}

test "a step that failed once its job's time was out was cut off by it, one that failed before or began after was not" {
    try std.testing.expect(ranOut(1000, 1002, 498));
    try std.testing.expect(!ranOut(1000, 990, 498));
    try std.testing.expect(!ranOut(1000, 1003, 2));
    const io = std.testing.io;
    try std.testing.expect(!cutOff(io, null, 10));
    try std.testing.expect(!cutOff(io, "soon", 10));
    try std.testing.expect(!cutOff(io, "4102444800", 10));
    // Its deadline long past when it began.
    try std.testing.expect(!cutOff(io, "1000", 10));
}

const Wall = aegis.units.Instant(std.Io.Clock.real, .nanosecond, i96);
/// What a line's seconds are counted from.
const epoch: Wall = .fromRaw(0);

fn ranInto(c: src.Context, env: *const std.process.Environ.Map, temp: []const u8, given: Ran) !void {
    var line = given;
    line.directory = placeIn(env.get("GITHUB_WORKSPACE"), try c.directory().realPathFileAlloc(c.io, ".", c.a));
    line.ended = epoch.saturatingDurationTo(try Wall.fromIoTimestamp(.now(c.io, .real), .exact)).toSeconds(f64);
    // An option value's line is written once every value has ended: its build said (`SideBySide.Ended`).
    if (!line.passed and line.value.len == 0) line.cut = cutOff(c.io, env.get("PREFLIGHT_DEADLINE"), line.seconds);
    line.cache = env.get("PREFLIGHT_COMPILE_CACHE") orelse "";
    line.setup_cache = env.get("PREFLIGHT_SETUP_CACHE") orelse "";
    var text: std.Io.Writer.Allocating = .init(c.a);
    try strand.json.write(&text.writer, line, .{});
    try text.writer.writeByte('\n');
    const into = try std.Io.Dir.path.join(c.a, &.{ temp, job_directory });
    try std.Io.Dir.cwd().createDirPath(c.io, into);
    const file = try std.Io.Dir.cwd().createFile(c.io, try std.Io.Dir.path.join(c.a, &.{ into, steps_file }), .{ .truncate = false });
    defer file.close(c.io);
    var buffer: [1024]u8 = undefined;
    var writer = file.writer(c.io, &buffer);
    try writer.seekTo(try file.length(c.io));
    try writer.interface.writeAll(text.written());
    try writer.interface.flush();
}

/// A line a runner writes (`timings.Timed`).
pub const Timed = struct {
    test_name: []const u8,
    seconds: f64,
    ended: f64,
    compiled: ?f64,
    status: []const u8,
    root: []const u8,
    artifact: []const u8,
    shard: []const u8,
    part: []const u8,
};

/// The variable that names the suite of the job a build or replay runs (`Ran.suite`): unset
/// for its own, 0.
pub const suite_variable = "PREFLIGHT_SUITE";

/// A line of the job's file: a runner's, with the step that ran it, its suite's place in the
/// job (`Ran.suite`) and the directory, from the repository's root (`GITHUB_WORKSPACE`), that
/// the step ran in.
pub const Line = struct {
    step: []const u8,
    suite: usize = 0,
    directory: []const u8,
    test_name: []const u8,
    seconds: f64,
    ended: f64,
    compiled: ?f64,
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
    const suite = std.fmt.parseUnsigned(usize, env.get(suite_variable) orelse "0", 10) catch 0;
    var lines: std.Io.Writer.Allocating = .init(c.a);
    var entries = dir.iterate();
    while (try entries.next(c.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
        const text = try seam.file(c.io, dir, entry.name, c.a, .timings);
        try joined(c.a, &lines.writer, text, step, suite, place);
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
pub fn joined(a: std.mem.Allocator, out: *std.Io.Writer, text: []const u8, step: []const u8, suite: usize, place: []const u8) !void {
    const whole = if (std.mem.findScalarLast(u8, text, '\n')) |last| text[0 .. last + 1] else return;
    var lines = std.mem.tokenizeScalar(u8, whole, '\n');
    while (lines.next()) |line| {
        const timed = strand.json.parseLeaky(Timed, a, line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        try strand.json.write(out, Line{
            .step = step,
            .suite = suite,
            .directory = place,
            .test_name = timed.test_name,
            .seconds = timed.seconds,
            .ended = timed.ended,
            .compiled = timed.compiled,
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
        \\{"test_name":"a \"quoted\" test","seconds":1.5,"ended":1797884560.5,"compiled":1797884500.25,"status":"pass","root":"src/root.zig","artifact":"unit","shard":"2/5","part":""}
        \\not a runner's line
        \\{"test_name":"cut","seconds":
    ;
    try joined(a, &out.writer, text, "ci-test", 2, "sample/bay");
    const lines = out.written();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, lines, "\n"));
    const line = try strand.json.parseLeaky(Line, a, lines[0 .. lines.len - 1], .{});
    try std.testing.expectEqualStrings("ci-test", line.step);
    try std.testing.expectEqualStrings("sample/bay", line.directory);
    try std.testing.expectEqual(@as(usize, 2), line.suite);
    try std.testing.expectEqualStrings("a \"quoted\" test", line.test_name);
    try std.testing.expectEqual(@as(f64, 1.5), line.seconds);
    try std.testing.expectEqual(@as(f64, 1797884560.5), line.ended);
    try std.testing.expectEqual(@as(?f64, 1797884500.25), line.compiled);
    try std.testing.expectEqualStrings("2/5", line.shard);
}

test "a step's place is its directory from the repository's root" {
    try std.testing.expectEqualStrings(".", placeIn("/w/pkg", "/w/pkg"));
    try std.testing.expectEqualStrings(".", placeIn("/w/pkg/", "/w/pkg"));
    try std.testing.expectEqualStrings("sample/bay", placeIn("/w/pkg", "/w/pkg/sample/bay"));
    try std.testing.expectEqualStrings("/w/pkgs/x", placeIn("/w/pkg", "/w/pkgs/x"));
    try std.testing.expectEqualStrings("/w/pkg/x", placeIn(null, "/w/pkg/x"));
}
