//! The fuzz job (`ci-fuzz`): the package's properties under the fuzzer for a budget of
//! minutes. Zig's `--fuzz` takes a count of runs, never a time, so the budget is spent in
//! shakedown-fuzz sessions one after another: the first small, each next asked for the runs
//! the last one's measured rate says fit what is left, until too little is left for another.
//! A run's cost is no constant (a package's properties differ, and so do their inputs), so the
//! pace is no guarantee: the deadline is. A session still running when the budget is spent is
//! ended there, its whole process group, and the job passes on what it fuzzed; the fuzzer has
//! written its corpus as it grew. A finding written before the end still fails it, and so does an
//! input that crashed the fuzzer, which shakedown-fuzz writes up as a finding only once its build
//! has ended, a build that failed before its fuzzers started, and a budget that ended before the
//! fuzzer ran an input. The first finding ends it,
//! failed, with each finding's file printed: the test, the error, the tape the fuzzer found
//! and the shrunk one to add to the property's `.regressions`. The store keeps the
//! fuzzer's corpora (`<package>/cache/f`, and an input that crashed it, `f/crash`), which
//! the hosted job caches from run to run and keeps as an artifact with the findings.
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const src = @import("source.zig");
const jobs_given = @import("../jobs.zig");
const seam = @import("input.zig");
const conduit = @import("conduit");
const fuzzed = @import("fuzzed.zig");
const matrix = @import("matrix.zig");

/// The runs the first session asks for: few, so that its build and a slow property's pace are
/// measured before any session is asked for many.
pub const first_limit: u64 = 1_000;
/// The fewest runs a session asks for.
const least_limit: u64 = 1_000;
/// The spans the budget is reckoned in.
pub const Span = aegis.units.Duration(.millisecond, u64);
/// How long a session is meant to take once the pace is known: long enough that its build
/// is a small part of it, short enough that the budget's end is met closely.
const session_goal: Span = .literal("5m");
/// What must be left of the budget for another session to start.
const least_left: Span = .literal("30s");
/// The shortest a session counts as having taken, so that a pace is never a division by zero.
const least_took: Span = .literal("1s");
/// How long a session asked to end at the deadline has before it is ended outright.
const ending_grace = aegis.units.Duration(.second, u32).literal("10s").toIoDuration();

/// The minutes the job fuzzes for: `given` (`--minutes`), else `PREFLIGHT_FUZZ_MINUTES` (a
/// dispatched run's `fuzz-minutes`) when set and not empty, else `fuzz_minutes` in the
/// configuration, 15 by default.
pub fn minutes(c: *src.Context, given: ?u32, config: src.Value) !usize {
    if (given) |value| return checked(c, value);
    if (c.environ_map) |env| if (env.get("PREFLIGHT_FUZZ_MINUTES")) |text| if (std.mem.trim(u8, text, " ").len != 0) {
        const value = std.fmt.parseUnsigned(u32, std.mem.trim(u8, text, " "), 10) catch {
            c.fail("ci-fuzz: PREFLIGHT_FUZZ_MINUTES is {s}, not a whole number of minutes", .{text});
            return error.CheckFailed;
        };
        return checked(c, value);
    };
    return matrix.fuzzMinutes(config) catch {
        c.fail("ci-fuzz: ci/workflow.json: {s}", .{matrix.problem});
        return error.CheckFailed;
    };
}

fn checked(c: *src.Context, value: u32) !usize {
    if (value > matrix.max_dispatched_fuzz_minutes) {
        c.fail("ci-fuzz: {d} minutes is more than a hosted job holds; at most {d}", .{ value, matrix.max_dispatched_fuzz_minutes });
        return error.CheckFailed;
    }
    return value;
}

/// The runs the next session asks for: as many as `limit` took `took` to run, scaled to the
/// session's goal or what is `left`, whichever is less, and never more than eight times the
/// last, since a first session's pace counts its build.
pub fn nextLimit(limit: u64, took: Span, left: Span) u64 {
    const goal = if (left.compare(session_goal) == .lt) left else session_goal;
    const spent = if (took.compare(least_took) == .lt) least_took else took;
    // The goal as a multiple of the time the last session took: a pure number.
    const ratio = goal.toSeconds(f64) / spent.toSeconds(f64);
    const runs: f64 = @floatFromInt(limit);
    return @intFromFloat(std.math.clamp(runs * ratio, @as(f64, @floatFromInt(least_limit)), runs * 8));
}

/// The time since `since` on the awake clock: none for a clock read out of order.
fn elapsed(c: *src.Context, since: std.Io.Clock.Timestamp) Span {
    return .fromIoDurationClamped(since.untilNow(c.io).raw, .down);
}

/// How a bounded run ended: of itself, passing or failing, or at the deadline.
pub const Ended = enum { passed, failed, expired };

/// Runs one session, `argv` with `environ`, in a process group of its own, ended when `left` is
/// spent.
fn session(c: *src.Context, argv: []const []const u8, environ: *const std.process.Environ.Map, left: Span) !Ended {
    if (builtin.target.os.tag == .windows) {
        // Zig's fuzzer runs on no Windows host (`hardened-fuzz` says so), and the job runs on Linux.
        c.fail("ci-fuzz: the fuzzer runs on Linux and macOS, not Windows", .{});
        return .failed;
    }
    return bounded(c, .{ .argv = argv, .cwd = c.childCwd(), .environ_map = environ }, left);
}

/// The step the sessions of `fuzzer`'s command line fuzz, its `--step`.
fn stepOf(fuzzer: []const []const u8) ?[]const u8 {
    for (fuzzer, 0..) |flag, i| if (std.mem.eql(u8, flag, "--step") and i + 1 < fuzzer.len) return fuzzer[i + 1];
    return null;
}

/// What `bounded` runs: a command, where and with what environment.
pub const Bounded = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd,
    environ_map: ?*const std.process.Environ.Map,
};

/// Runs `command` contained, its build and the build's fuzzers with it, asked to end when `left`
/// is spent and ended outright `ending_grace` later: conduit's tree, a process group of its own
/// (or a cgroup) on Linux and macOS.
pub fn bounded(c: *src.Context, command: Bounded, left: Span) !Ended {
    if (builtin.target.os.tag == .windows) return error.Unsupported;
    var child = try conduit.Child.spawn(c.a, c.io, .{ .argv = command.argv, .cwd = try c.cwdPath(command.cwd), .environ = command.environ_map, .descendants = .contain });
    defer child.deinit(c.io);
    const term = try child.waitTimeout(c.io, .{ .duration = .{ .raw = left.toIoDuration(), .clock = .awake } }) orelse {
        // The budget's end: the session's whole tree, asked and then made to end.
        _ = try child.killWait(c.io, ending_grace);
        return .expired;
    };
    return if (conduit.succeeded(term)) .passed else .failed;
}

/// Runs `fuzzer` (shakedown-fuzz and the package, build and step it fuzzes) in sessions for
/// `budget` on the store `store`, and fails `c` on the first finding or on a session that
/// failed without one. A session the budget's end interrupts passes, unless it had written a
/// finding or saved an input that crashed the fuzzer, its build had failed before it fuzzed
/// (`fuzzed.Began`), or no session had run an input. One interrupted before its fuzzers ran an
/// input, its build or its tests' unfuzzed run not through, has failed nothing.
pub fn run(c: *src.Context, budget: Span, store: []const u8, fuzzer: []const []const u8) !void {
    return inSessions(c, budget, least_left, store, fuzzer);
}

/// `run`, beginning no session with less than `least` of the budget left.
fn inSessions(c: *src.Context, budget: Span, least: Span, store: []const u8, fuzzer: []const []const u8) !void {
    if (budget.eql(.literal("0s"))) {
        c.report("ci-fuzz: fuzz_minutes is 0: nothing to fuzz\n", .{});
        return;
    }
    try std.Io.Dir.cwd().createDirPath(c.io, store);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(c.io, store, c.a);
    const step = stepOf(fuzzer) orelse return error.UnknownFuzzerArgument;
    var environ = try (c.environ_map orelse return error.EnvironmentUnknown).clone(c.a);
    // Findings and a crash input an earlier run left here are not this run's: the fuzz job
    // restores `cache/f` from the Actions cache, and a crash kept there would be reported
    // as this run's input.
    try clearEarlier(c, root);
    const before = try runsIn(c, root);
    const whole = budget;
    const start: std.Io.Clock.Timestamp = .now(c.io, .awake);
    var limit = first_limit;
    var sessions: usize = 0;
    var asked: u64 = 0;
    while (true) {
        const session_start: std.Io.Clock.Timestamp = .now(c.io, .awake);
        const session_before = try runsIn(c, root);
        const argv = try std.mem.concat(c.a, []const u8, &.{ try heldFuzzer(c.a, fuzzer, c.jobs), &.{ "--store", root, "--sessions", "1", "--limit", try c.a.print("{d}", .{limit}) } });
        const began: fuzzed.Began = try .ask(c.io, &environ, step, try std.Io.Dir.path.join(c.a, &.{ root, "began" }));
        defer began.forget(c.io) catch |err| c.report("ci-fuzz: {s} is left in the store ({t})\n", .{ began.path, err });
        const ended = try session(c, argv, &environ, whole.saturatingSub(elapsed(c, start)));
        sessions += 1;
        asked += limit;
        if (ended == .expired) {
            // A finding written before the end is one all the same.
            const found = try printFindings(c, root);
            if (found != 0) {
                c.fail("ci-fuzz: {d} finding(s) in session {d}, which the budget's end interrupted; each file above is one, and its minimal tape is the regression to keep", .{ found, sessions });
                return;
            }
            // The fuzzer keeps the input as it crashes; the session's finding of it comes later.
            if (try crashed(c, root)) |input| return c.fail("ci-fuzz: session {d}, which the budget's end interrupted, failed on an input the fuzzer kept at {s}", .{ sessions, input });
            const now = try runsIn(c, root);
            const ran = now -| before;
            if (ran == 0) return c.fail("ci-fuzz: {f} spent during session {d} before the fuzzer ran an input, its build having taken the time; give the job more minutes or make its build quicker", .{ whole, sessions });
            // Zig starts the fuzzers once all before them has ended, failed or not: where they ran
            // and the build did not say it passed, something before them failed.
            const fuzzing = now > session_before;
            if (fuzzing and !try began.passed(c.io)) return c.fail("ci-fuzz: the build of {s} in session {d}, which the budget's end interrupted, failed before it fuzzed, on a test run once unfuzzed or on a compile, each named above", .{ step, sessions });
            c.report("ci-fuzz: {f} spent during session {d}, which was ended there{s}; {d} session(s), {d} runs: no finding\n", .{ whole, sessions, if (fuzzing) "" else ", before its fuzzers ran an input", sessions, ran });
            return;
        }
        if (ended == .failed) {
            const found = try printFindings(c, root);
            if (found != 0) {
                c.fail("ci-fuzz: {d} finding(s) in session {d}; each file above is one, and its minimal tape is the regression to keep", .{ found, sessions });
            } else if (try crashed(c, root)) |input| {
                // A failure no property reported, as a std.testing.fuzz test's or a crash's.
                c.fail("ci-fuzz: session {d} failed on an input the fuzzer kept at {s}", .{ sessions, input });
            } else c.fail("ci-fuzz: session {d} failed with no finding written and no input kept; the store is {s}", .{ sessions, root });
            return;
        }
        const took = elapsed(c, session_start);
        const left = whole.saturatingSub(elapsed(c, start));
        if (left.compare(least) == .lt) break;
        limit = nextLimit(limit, took, left);
    }
    c.report("ci-fuzz: {f}, {d} session(s), {d} runs asked: no finding\n", .{ whole, sessions, asked });
}

/// The `fuzz` step's (`fuzz-budget --once`): `fuzzer` as it is given, its own arguments after `--`
/// among them, for as long as it runs.
pub fn once(c: *src.Context, fuzzer: []const []const u8) !void {
    if (!try c.runChild(.{ .name = "fuzz", .argv = try heldFuzzer(c.a, fuzzer, c.jobs), .cwd = .inherit })) c.fail("fuzz: the fuzzer failed", .{});
}

/// `fuzzer`'s command line, each build it makes held to `jobs`: shakedown-fuzz makes them, and is
/// told what to give them by `--build-arg`.
fn heldFuzzer(a: std.mem.Allocator, fuzzer: []const []const u8, jobs: ?u32) std.mem.Allocator.Error![]const []const u8 {
    const count = jobs orelse return fuzzer;
    return std.mem.concat(a, []const u8, &.{ fuzzer, &.{ "--build-arg", try a.print("-j{d}", .{count}) } });
}

/// A compile apart of the fuzz job (`fuzz-budget --compile-only`): the build each session makes,
/// as shakedown-fuzz runs it from `fuzzer` (its `--package`, `--bay` or `--zig`, `--step` and
/// each `--build-arg`), on the session's cache under the store (`<store>/<package>/cache`),
/// compiling only (`-Dci-compile-only`, a `--build-arg` of the fuzzer's here), twice: plain,
/// as `--fuzz` first builds the tests and runs them, and instrumented, as it then rebuilds each
/// fuzzed one (`-Dci-fuzz-instrumented`). The fuzz job's sessions then find both compiled.
pub fn compile(c: *src.Context, store: []const u8, fuzzer: []const []const u8) !void {
    const builds = try sessionCompiles(c.a, c.io, store, fuzzer);
    for (builds) |build| {
        // Each binary's time and peak memory in the job's log, as a compile job's own.
        const argv = try jobs_given.held(c.a, try std.mem.concat(c.a, []const u8, &.{ build.argv, &.{ "--summary", "all" } }), c.jobs);
        if (!try c.runChild(.{ .name = "fuzz compile", .argv = argv, .cwd = .{ .path = build.cwd } })) return c.fail("ci-fuzz: the compile apart of the fuzz job's build failed", .{});
    }
}

pub const SessionCompile = struct { argv: []const []const u8, cwd: []const u8 };

/// The two compiles of `compile`, from `fuzzer`'s arguments: what each session's build is given
/// but `--fuzz`.
pub fn sessionCompiles(a: std.mem.Allocator, io: std.Io, store: []const u8, fuzzer: []const []const u8) ![2]SessionCompile {
    var package: []const u8 = ".";
    var command: []const []const u8 = &.{};
    var step: ?[]const u8 = null;
    var build_args: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i + 1 < fuzzer.len) : (i += 2) {
        const flag = fuzzer[i];
        const value = fuzzer[i + 1];
        if (std.mem.eql(u8, flag, "--package")) package = value else if (std.mem.eql(u8, flag, "--bay")) {
            command = try a.dupe([]const u8, &.{ value, "dev" });
        } else if (std.mem.eql(u8, flag, "--zig")) {
            command = try a.dupe([]const u8, &.{ value, "build" });
        } else if (std.mem.eql(u8, flag, "--step")) step = value else if (std.mem.eql(u8, flag, "--build-arg")) {
            try build_args.append(a, value);
        } else return error.UnknownFuzzerArgument;
    }
    if (i != fuzzer.len or command.len == 0 or step == null) return error.UnknownFuzzerArgument;
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, package, a);
    // As shakedown-fuzz names its store's package: the directory's own name.
    const cache = try std.Io.Dir.path.join(a, &.{ store, std.Io.Dir.path.basename(root), "cache" });
    var out: [2]SessionCompile = undefined;
    for (&out, [_][]const []const u8{ &.{}, &.{"-Dci-fuzz-instrumented=true"} }) |*build, extra| {
        build.* = .{ .cwd = root, .argv = try std.mem.concat(a, []const u8, &.{ command, &.{ step.?, "--cache-dir", cache }, build_args.items, extra }) };
    }
    return out;
}

/// The store the fuzz job keeps when it is given none: under the caches a compile apart carries
/// to it (`PREFLIGHT_CACHE_ROOT`), where its compile made the sessions' builds, else the package's
/// `.zig-cache`. `given` is `--store`'s value, `default_store` when not given.
pub fn storeFor(a: std.mem.Allocator, environ: *const std.process.Environ.Map, given: []const u8) ![]const u8 {
    if (!std.mem.eql(u8, given, default_store)) return given;
    const root = environ.get("PREFLIGHT_CACHE_ROOT") orelse return given;
    if (root.len == 0) return given;
    return std.Io.Dir.path.join(a, &.{ root, store_directory });
}

/// The store's directory under the caches' root (`storeFor`).
pub const store_directory = "preflight-fuzz";

/// The Zig cache of each package the store under the caches' `root` holds, relative to `root`
/// and `/`-separated (`<store_directory>/<package>/cache`): what a compile apart carries of the
/// fuzz job's sessions.
pub fn storeCaches(c: *src.Context, root: []const u8) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    var dir = std.Io.Dir.cwd().openDir(c.io, try std.Io.Dir.path.join(c.a, &.{ root, store_directory }), .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return found.items,
        else => |e| return e,
    };
    defer dir.close(c.io);
    var entries = dir.iterate();
    while (try entries.next(c.io)) |entry| {
        if (entry.kind != .directory) continue;
        // A package's directory with no cache yet: its sessions have built nothing.
        const stat = dir.statFile(c.io, try std.Io.Dir.path.join(c.a, &.{ entry.name, "cache" }), .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        if (stat.kind == .directory) try found.append(c.a, try c.a.print("{s}/{s}/cache", .{ store_directory, entry.name }));
    }
    std.mem.sort([]const u8, found.items, {}, lessThan);
    return found.items;
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

/// The store `--store` names by default.
pub const default_store = ".zig-cache/preflight-fuzz";

/// Deletes `<package>/findings` under the store `root`, for each package the store holds.
fn clearEarlier(c: *src.Context, root: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(c.io, root, .{ .iterate = true });
    defer dir.close(c.io);
    var entries = dir.iterate();
    while (try entries.next(c.io)) |entry| {
        if (entry.kind != .directory) continue;
        try dir.deleteTree(c.io, try std.Io.Dir.path.join(c.a, &.{ entry.name, "findings" }));
        dir.deleteFile(c.io, try std.Io.Dir.path.join(c.a, &.{ entry.name, "cache", "f", "crash" })) catch |err| switch (err) {
            error.FileNotFound => {}, // no crash kept: nothing of an earlier run's to clear
            else => return err,
        };
    }
}

/// Prints each finding under the store `root`, and to the job's summary when there is one;
/// returns how many there are.
fn printFindings(c: *src.Context, root: []const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(c.io, root, .{ .iterate = true });
    defer dir.close(c.io);
    var count: usize = 0;
    var packages = dir.iterate();
    while (try packages.next(c.io)) |package| {
        if (package.kind != .directory) continue;
        const folder = try std.Io.Dir.path.join(c.a, &.{ package.name, "findings" });
        var found = dir.openDir(c.io, folder, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer found.close(c.io);
        var files = found.iterate();
        while (try files.next(c.io)) |file| {
            if (file.kind != .file) continue;
            const path = try std.Io.Dir.path.join(c.a, &.{ root, folder, file.name });
            const bytes = try seam.file(c.io, std.Io.Dir.cwd(), path, c.a, .record);
            count += 1;
            // shakedown-fuzz wrote it, from what the package's tests printed: input until read.
            const finding = aegis.input.Untrusted([]const u8).init(bytes).parse({}, Finding.read) catch {
                c.report("ci-fuzz: finding {s}: not a finding shakedown-fuzz writes; the file is kept with the artifact\n", .{path});
                continue;
            };
            const text = try c.a.print("test: {s}\nerror: {s}\nfound: {s}\nminimal: {s}\n", .{ finding.test_name, finding.err, finding.found, finding.minimal });
            c.report("ci-fuzz: finding {s}:\n{s}keep it: add \"{s}\" to the property's `.regressions`\n", .{ path, text, finding.minimal });
            if (c.summary_path) |summary| try append(c.*, summary, try c.a.print("<details open><summary>fuzz finding: {s}</summary>\n\n```\n{s}```\n</details>\n", .{ file.name, text }));
        }
    }
    return count;
}

/// A finding as shakedown-fuzz writes it: the test, the error, the tape the fuzzer found and the
/// shrunk one, a line each and in that order.
pub const Finding = struct {
    test_name: []const u8,
    err: []const u8,
    found: []const u8,
    minimal: []const u8,

    pub fn read(_: void, text: []const u8) error{InvalidFinding}!Finding {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var values: [4][]const u8 = undefined;
        for (&values, [_][]const u8{ "test: ", "error: ", "found: ", "minimal: " }) |*value, label| {
            const line = lines.next() orelse return error.InvalidFinding;
            if (!std.mem.startsWith(u8, line, label)) return error.InvalidFinding;
            value.* = line[label.len..];
            for (value.*) |byte| if (byte < 32 or byte == 127) return error.InvalidFinding;
        }
        return .{ .test_name = values[0], .err = values[1], .found = values[2], .minimal = values[3] };
    }
};

/// The input the fuzzer last crashed on, `<package>/cache/f/crash` under the store `root`.
fn crashed(c: *src.Context, root: []const u8) !?[]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(c.io, root, .{ .iterate = true });
    defer dir.close(c.io);
    var entries = dir.iterate();
    while (try entries.next(c.io)) |entry| {
        if (entry.kind != .directory) continue;
        const input = try std.Io.Dir.path.join(c.a, &.{ entry.name, "cache", "f", "crash" });
        if (dir.access(c.io, input, .{})) |_| return try std.Io.Dir.path.join(c.a, &.{ root, input }) else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }
    return null;
}

/// The runs the fuzzer has counted in every cache the store `root` holds (`<package>/cache`),
/// earlier jobs' among them: a cache's coverage files count on from run to run.
fn runsIn(c: *src.Context, root: []const u8) !u64 {
    var dir = try std.Io.Dir.cwd().openDir(c.io, root, .{ .iterate = true });
    defer dir.close(c.io);
    var runs: u64 = 0;
    var entries = dir.iterate();
    while (try entries.next(c.io)) |entry| {
        if (entry.kind != .directory) continue;
        var cache = dir.openDir(c.io, try std.Io.Dir.path.join(c.a, &.{ entry.name, "cache" }), .{}) catch |err| switch (err) {
            error.FileNotFound => continue, // a package no session has built yet
            else => return err,
        };
        defer cache.close(c.io);
        runs +|= (try fuzzed.state(c.io, cache)).runs;
    }
    return runs;
}

/// Appends `text` to the file at `path`, as a job's summary takes its sections.
pub fn append(c: src.Context, path: []const u8, text: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(c.io, path, .{ .truncate = false, .read = true });
    defer file.close(c.io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(c.io, &buffer);
    writer.pos = (try file.stat(c.io)).size;
    try writer.interface.writeAll(text);
    try writer.interface.flush();
}

test "a session asks for the runs that fit its goal or what is left, at most eight times the last" {
    // A session of a minute paces the next to five.
    try std.testing.expectEqual(@as(u64, 500_000), nextLimit(100_000, .literal("1m"), .literal("14m")));
    // Never more than eight times the last, though the pace says more.
    try std.testing.expectEqual(@as(u64, 800_000), nextLimit(100_000, .literal("2s"), .literal("14m")));
    // Two minutes left make a session of two.
    try std.testing.expectEqual(@as(u64, 200_000), nextLimit(100_000, .literal("1m"), .literal("2m")));
    // A slow session asks for fewer, and never fewer than the least.
    try std.testing.expectEqual(@as(u64, 50_000), nextLimit(100_000, .literal("10m"), .literal("14m")));
    try std.testing.expectEqual(least_limit, nextLimit(100_000, .literal("1h"), .literal("31s")));
    // A session that took no measurable time counts as one second.
    try std.testing.expectEqual(@as(u64, 800_000), nextLimit(100_000, .literal("0s"), .literal("14m")));
}

/// What a stand-in for shakedown-fuzz leaves in its store before the budget ends it: `unsaid` is
/// runs of a build that failed before it fuzzed, which says of no step that it passed. The last two
/// end their first session by themselves, its runs left; the second then runs past the budget with
/// its fuzzers not begun, or as `unsaid`.
const Leaves = enum { nothing, runs, unsaid, crash, finding, second_not_begun, second_unsaid };

/// A stand-in for shakedown-fuzz: a shell script that finds the store among its arguments, writes
/// there what `leaves` says, as the fuzzer and shakedown-fuzz do, and runs past any budget, in a
/// process of its own (`sleep`) as a session's build does.
fn standIn(a: std.mem.Allocator, dir: std.Io.Dir, leaves: Leaves) ![]const []const u8 {
    const io = std.testing.io;
    const script =
        \\while [ $# -gt 0 ]; do if [ "$1" = --store ]; then store=$2; fi; shift; done
        \\
    ;
    // A coverage file the fuzzer has counted seven runs in.
    const header: std.Build.abi.fuzz.SeenPcsHeader = .{ .n_runs = 7, .unique_runs = 1, .pcs_len = 1 };
    try dir.writeFile(io, .{ .sub_path = "coverage", .data = std.mem.asBytes(&header) });
    const runs =
        \\mkdir -p "$store/pkg/cache/v"
        \\cp "${0%/*}/coverage" "$store/pkg/cache/v/1a"
        \\
    ;
    const crash =
        \\mkdir -p "$store/pkg/cache/f"
        \\printf 'input' > "$store/pkg/cache/f/crash"
        \\
    ;
    const finding =
        \\mkdir -p "$store/pkg/findings"
        \\printf 'test: decode\nerror: Overflow\nfound: 0a0b\nminimal: 0a\n' > "$store/pkg/findings/decode.txt"
        \\
    ;
    // As the build's own run says it, once all it runs before the fuzzers passed (`fuzz.sayBegan`).
    const says =
        \\if [ "$PREFLIGHT_FUZZ_STEP" = ci-properties ]; then : > "$PREFLIGHT_FUZZ_BEGAN"; fi
        \\
    ;
    const first = "if [ ! -e \"${0%/*}/again\" ]; then\n: > \"${0%/*}/again\"\n" ++ says ++ runs ++ "exit 0\nfi\n";
    const left: []const u8 = switch (leaves) {
        .nothing => "",
        .unsaid => runs,
        .runs => says ++ runs,
        .crash => runs ++ crash,
        .finding => runs ++ finding,
        .second_not_begun => first,
        .second_unsaid => first ++ "cp \"${0%/*}/coverage\" \"$store/pkg/cache/v/2b\"\n",
    };
    try dir.writeFile(io, .{ .sub_path = "fuzzer.sh", .data = try std.mem.concat(a, u8, &.{ script, left, "sleep 600\n" }) });
    return a.dupe([]const u8, &.{ "/bin/sh", try dir.realPathFileAlloc(io, "fuzzer.sh", a), "--step", "ci-properties" });
}

test "a session whose build failed before it fuzzed fails the job, though the budget's end interrupted it and its fuzzers ran" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var held: std.Io.Writer.Allocating = .init(a);
    var env = try std.testing.environ.createMap(a);
    var c: src.Context = .{ .a = a, .io = std.testing.io, .held = &held, .environ_map = &env };
    try run(&c, .literal("3s"), try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(c.io, ".", a), "store" }), try standIn(a, tmp.dir, .unsaid));
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, held.written(), "ci-fuzz: the build of ci-properties in session 1, which the budget's end interrupted, failed before it fuzzed") != null);
}

test "a later session the budget's end interrupts passes where its fuzzers had not begun, and fails where they ran after a failure" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Leaves{ .second_not_begun, .second_unsaid }, [_]usize{ 0, 1 }, [_][]const u8{
        "spent during session 2, which was ended there, before its fuzzers ran an input; 2 session(s), 7 runs: no finding",
        "ci-fuzz: the build of ci-properties in session 2, which the budget's end interrupted, failed before it fuzzed",
    }) |leaves, errors, said| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var held: std.Io.Writer.Allocating = .init(a);
        var env = try std.testing.environ.createMap(a);
        var c: src.Context = .{ .a = a, .io = std.testing.io, .held = &held, .environ_map = &env };
        try inSessions(&c, .literal("4s"), .literal("0s"), try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(c.io, ".", a), "store" }), try standIn(a, tmp.dir, leaves));
        errdefer std.debug.print("{s}\n", .{held.written()});
        try std.testing.expectEqual(errors, c.errors);
        try std.testing.expect(std.mem.find(u8, held.written(), said) != null);
    }
}

test "a session the budget's end interrupts is ended, its processes with it, and passes" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var held: std.Io.Writer.Allocating = .init(a);
    var env = try std.testing.environ.createMap(a);
    var c: src.Context = .{ .a = a, .io = std.testing.io, .held = &held, .environ_map = &env };
    const began: std.Io.Clock.Timestamp = .now(c.io, .awake);
    try run(&c, .literal("3s"), try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(c.io, ".", a), "store" }), try standIn(a, tmp.dir, .runs));
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try std.testing.expect(std.mem.find(u8, held.written(), "spent during session 1, which was ended there; 1 session(s), 7 runs: no finding") != null);
    // Ended at the deadline, not at the stand-in's ten minutes.
    try std.testing.expect(elapsed(&c, began).compare(.literal("30s")) == .lt);
}

test "a finding written before the budget's end fails the job, printed with its shrunk tape" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var held: std.Io.Writer.Allocating = .init(a);
    var env = try std.testing.environ.createMap(a);
    var c: src.Context = .{ .a = a, .io = std.testing.io, .held = &held, .environ_map = &env };
    try run(&c, .literal("1s"), try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(c.io, ".", a), "store" }), try standIn(a, tmp.dir, .finding));
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, held.written(), "minimal: 0a\nkeep it: add \"0a\"") != null);
    try std.testing.expect(std.mem.find(u8, held.written(), "which the budget's end interrupted") != null);
}

test "an input the fuzzer kept before the budget's end fails the job, though no finding of it is written" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var held: std.Io.Writer.Allocating = .init(a);
    var env = try std.testing.environ.createMap(a);
    var c: src.Context = .{ .a = a, .io = std.testing.io, .held = &held, .environ_map = &env };
    try run(&c, .literal("3s"), try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(c.io, ".", a), "store" }), try standIn(a, tmp.dir, .crash));
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, held.written(), "which the budget's end interrupted, failed on an input the fuzzer kept at ") != null);
}

test "a budget that ends before the fuzzer ran an input fails the job, whatever runs an earlier job left counted" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var held: std.Io.Writer.Allocating = .init(a);
    var env = try std.testing.environ.createMap(a);
    var c: src.Context = .{ .a = a, .io = std.testing.io, .held = &held, .environ_map = &env };
    const store = try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(c.io, ".", a), "store" });
    const fuzzer = try standIn(a, tmp.dir, .nothing);
    // The store as the Actions cache restores it: an earlier job's runs in its coverage file.
    try tmp.dir.createDirPath(c.io, "store/pkg/cache/v");
    const header: std.Build.abi.fuzz.SeenPcsHeader = .{ .n_runs = 3224, .unique_runs = 1, .pcs_len = 1 };
    try tmp.dir.writeFile(c.io, .{ .sub_path = "store/pkg/cache/v/1a", .data = std.mem.asBytes(&header) });
    try run(&c, .literal("1s"), store, fuzzer);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, held.written(), "spent during session 1 before the fuzzer ran an input") != null);
}

test "the budget is the flag, else the dispatched minutes, else the configuration's, else what a nightly job holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    var c: src.Context = .{ .a = a, .io = std.testing.io, .environ_map = &env, .held = null };
    var held: std.Io.Writer.Allocating = .init(a);
    c.held = &held;
    const empty: src.Value = .{ .object = &.{} };
    const five = try src.parseValue(a, "{\"fuzz_minutes\":5}");
    try std.testing.expectEqual(matrix.max_fuzz_minutes, try minutes(&c, null, empty));
    try std.testing.expectEqual(@as(usize, 5), try minutes(&c, null, five));
    // A dispatch that leaves the minutes empty takes the configuration's.
    try env.put("PREFLIGHT_FUZZ_MINUTES", "");
    try std.testing.expectEqual(@as(usize, 5), try minutes(&c, null, five));
    try env.put("PREFLIGHT_FUZZ_MINUTES", "60");
    try std.testing.expectEqual(@as(usize, 60), try minutes(&c, null, five));
    try std.testing.expectEqual(@as(usize, 2), try minutes(&c, 2, five));
    try std.testing.expectError(error.CheckFailed, minutes(&c, 331, five));
    try env.put("PREFLIGHT_FUZZ_MINUTES", "an hour");
    try std.testing.expectError(error.CheckFailed, minutes(&c, null, five));
    const wrong = try src.parseValue(a, "{\"fuzz_minutes\":400}");
    _ = env.swapRemove("PREFLIGHT_FUZZ_MINUTES");
    try std.testing.expectError(error.CheckFailed, minutes(&c, null, wrong));
}

test "a failed session prints every finding the store holds; a new run clears the old ones and an old crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var held: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = std.testing.io, .held = &held };
    try tmp.dir.createDirPath(c.io, "store/uplink/findings");
    try tmp.dir.createDirPath(c.io, "store/uplink/cache/f");
    try tmp.dir.writeFile(c.io, .{ .sub_path = "store/uplink/findings/wire-frame.txt", .data = "test: wire frame\nerror: Overflow\nfound: 0a0b\nminimal: 0a\n" });
    try tmp.dir.writeFile(c.io, .{ .sub_path = "store/uplink/cache/f/corpus", .data = "kept" });
    try tmp.dir.writeFile(c.io, .{ .sub_path = "store/uplink/cache/f/crash", .data = "an earlier run's" });
    const root = try tmp.dir.realPathFileAlloc(c.io, "store", a);
    try std.testing.expectEqual(@as(usize, 1), try printFindings(&c, root));
    try std.testing.expect(std.mem.find(u8, held.written(), "minimal: 0a\nkeep it: add \"0a\"") != null);
    // A file that is not one is counted, named and not printed.
    try tmp.dir.writeFile(c.io, .{ .sub_path = "store/uplink/findings/odd.txt", .data = "test: x\n\x1b[2Jerror: y\n" });
    try std.testing.expectEqual(@as(usize, 2), try printFindings(&c, root));
    try std.testing.expect(std.mem.find(u8, held.written(), "odd.txt: not a finding shakedown-fuzz writes") != null);
    try std.testing.expect(std.mem.find(u8, held.written(), "\x1b") == null);
    try std.testing.expect((try crashed(&c, root)) != null);
    try clearEarlier(&c, root);
    try std.testing.expectEqual(@as(usize, 0), try printFindings(&c, root));
    // An earlier run's crash input is not reported as this run's.
    try std.testing.expect((try crashed(&c, root)) == null);
    // The corpora stay.
    try std.testing.expectEqualStrings("kept", try tmp.dir.readFileAlloc(c.io, "store/uplink/cache/f/corpus", a, .limited(16)));
}

test "a compile apart of the fuzz job builds each session's build twice, plain and instrumented, compiling only, on the session's cache under the store" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const here = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", a);
    const builds = try sessionCompiles(a, io, "/c/preflight-fuzz", &.{ "/s/shakedown-fuzz", "--package", ".", "--bay", "/b/bay", "--step", "ci-properties", "--build-arg", "-Dci-fuzzing=true", "--build-arg", "-Dci-compile-only=true" });
    const cache = try std.Io.Dir.path.join(a, &.{ "/c/preflight-fuzz", std.Io.Dir.path.basename(here), "cache" });
    for (builds, [_][]const []const u8{ &.{}, &.{"-Dci-fuzz-instrumented=true"} }) |build, extra| {
        try std.testing.expectEqualStrings(here, build.cwd);
        const want = try std.mem.concat(a, []const u8, &.{ &.{ "/b/bay", "dev", "ci-properties", "--cache-dir", cache, "-Dci-fuzzing=true", "-Dci-compile-only=true" }, extra });
        try std.testing.expectEqual(want.len, build.argv.len);
        for (want, build.argv) |w, got| try std.testing.expectEqualStrings(w, got);
    }
    try std.testing.expectError(error.UnknownFuzzerArgument, sessionCompiles(a, io, "/c", &.{ "/s/shakedown-fuzz", "--zig", "/z/zig" }));
    try std.testing.expectError(error.UnknownFuzzerArgument, sessionCompiles(a, io, "/c", &.{ "/s/shakedown-fuzz", "--zig", "/z/zig", "--step", "t", "--limit", "1K" }));
    // The store: the one given, else under the carried caches, else the package's.
    var environ: std.process.Environ.Map = .init(a);
    try std.testing.expectEqualStrings(default_store, try storeFor(a, &environ, default_store));
    try environ.put("PREFLIGHT_CACHE_ROOT", "/tmp/preflight-zig");
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(a, &.{ "/tmp/preflight-zig", "preflight-fuzz" }), try storeFor(a, &environ, default_store));
    try std.testing.expectEqualStrings("/s", try storeFor(a, &environ, "/s"));
}
