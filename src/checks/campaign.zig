//! A bounded native fuzz campaign, judged. Under `--fuzz=<limit>` Zig 0.17's
//! build runner prints a failure the fuzzer finds and still exits 0, so the
//! campaign is judged on what the fuzzer leaves in the cache it ran on
//! (`fuzzed.zig`).
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const src = @import("source.zig");
const jobs_given = @import("../jobs.zig");
const budget = @import("budget.zig");
const deadline = @import("deadline.zig");
const fuzzed = @import("fuzzed.zig");

/// What a campaign leaves of the job's deadline for its own end: the fuzzers asked to end, and
/// ended outright the budget's grace later (10 s at most), the build runner's exit, and the
/// judging of what the fuzzers left, which reads their coverage files: under a second on the Mac
/// (the integration test's campaign exited in the second its own deadline came). The gate's bound ends
/// the job's build at the deadline itself, a hard stop for a hang: a campaign that ran to it
/// was killed there with the build and failed as a job out of time, as warp's hardened fuzz
/// campaign was on its nightly (46968648297), where it is meant to pass on what it fuzzed.
pub const ending_margin: budget.Span = .literal("30s");

/// Runs `argv`, a build of a step with `--fuzz=<limit>`, in `cwd` on the local
/// cache `cache`, and fails `c` unless the build passed, the fuzzer ran inputs
/// and saved no crash. One the job's deadline ends has no exit: the build `step` was asked
/// of says it passed up to its fuzzers (`fuzzed.Began`).
pub fn run(c: *src.Context, cache_path: []const u8, cwd: []const u8, step: []const u8, argv: []const []const u8) !void {
    const absolute = try std.Io.Dir.cwd().realPathFileAlloc(c.io, cache_path, c.a);
    var cache = try std.Io.Dir.cwd().openDir(c.io, absolute, .{});
    defer cache.close(c.io);
    const before = try fuzzed.state(c.io, cache);
    // Where the test binaries claim their fuzz tests' names (the runner's
    // `FuzzNames`): a directory of this campaign's own.
    var id: [8]u8 = undefined;
    c.io.random(&id);
    var names_buffer: [64]u8 = undefined;
    const names = try std.mem.print(&names_buffer, "tmp/preflight-fuzz-names-{x}", .{&id});
    try cache.createDirPath(c.io, names);
    // A directory left in the cache's tmp holds only names: the campaign's verdict stands, and the
    // run says what it left.
    defer cache.deleteTree(c.io, names) catch |err| c.report("fuzz campaign: {s}/{s} is left in the cache ({s})\n", .{ absolute, names, @errorName(err) });
    var env = try (c.environ_map orelse return error.EnvironmentUnknown).clone(c.a);
    try env.put("PREFLIGHT_FUZZ_NAMES", try std.Io.Dir.path.join(c.a, &.{ absolute, names }));
    const began: fuzzed.Began = try .ask(c.io, &env, step, try c.a.print("{s}{c}{s}-began", .{ absolute, std.Io.Dir.path.sep, names }));
    defer began.forget(c.io) catch |err| c.report("fuzz campaign: {s} is left in the cache ({t})\n", .{ began.path, err });
    const build = try jobs_given.held(c.a, try std.mem.concat(c.a, []const u8, &.{ argv, &.{ "--cache-dir", absolute } }), c.jobs);
    // `--fuzz` counts runs, never time: a hosted job's campaign ends `ending_margin` before the
    // job's deadline (`PREFLIGHT_DEADLINE`, the job's limit less its report), whatever its runs
    // cost, and is judged on what the fuzzer ran by then (warp's, chronicle's and strand's
    // campaigns were cancelled at their 20 minutes, 43783174223, 43783866546).
    const given = env.get("PREFLIGHT_DEADLINE");
    const job = deadline.left(c.io, given) catch |err| switch (err) {
        error.InvalidDeadline => {
            c.fail("fuzz campaign: PREFLIGHT_DEADLINE is {s}, not whole seconds since the epoch", .{given.?});
            return error.CheckFailed;
        },
        else => return err,
    };
    const left = if (job) |until| until.saturatingSub(ending_margin) else null;
    var expired = false;
    if (left != null and builtin.target.os.tag != .windows) {
        if (left.?.compare(.literal("0s")) != .gt) return c.fail("fuzz campaign: the job's deadline (PREFLIGHT_DEADLINE), less the {f} its end takes, passed before the campaign began", .{ending_margin});
        switch (try budget.bounded(c, .{ .argv = build, .cwd = .{ .path = cwd }, .environ_map = &env }, left.?)) {
            .passed => {},
            .failed => return c.fail("fuzz campaign: the build failed", .{}),
            .expired => expired = true,
        }
    } else {
        if (!try c.runChild(.{ .name = "fuzz campaign", .argv = build, .cwd = .{ .path = cwd }, .environ_map = &env })) return c.fail("fuzz campaign: the build failed", .{});
    }
    const after = try fuzzed.state(c.io, cache);
    switch (fuzzed.judge(before, after)) {
        .ran => if (expired and !try began.passed(c.io)) {
            c.fail("fuzz campaign: the build of {s} failed before it fuzzed, on a test run once unfuzzed or on a compile, each named above; the fuzzers it started all the same ran until the job's deadline", .{step});
        } else if (expired) c.report("fuzz campaign: ended at the job's deadline after {d} runs with no crash saved: it passes on what it fuzzed\n", .{after.runs - before.runs}),
        .crashed => c.fail("fuzz campaign: the fuzzer found a failing input, saved to {s}/f/crash", .{absolute}),
        .idle => if (expired)
            c.fail("fuzz campaign: the job's deadline came before the fuzzer ran an input, its build having taken the job's time: compile it in a job of its own (`compile_timeout_minutes` in ci/workflow.json), or make it quicker", .{})
        else
            c.fail("fuzz campaign: the fuzzer ran no input; a fuzz test that never starts fails as one that crashes", .{}),
    }
}
