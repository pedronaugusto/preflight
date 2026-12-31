//! What a run of the tests is asked to run of each test binary, and how: options of the build that
//! add an argument to each run of a binary, never to its compile, so nothing compiles again.
//!
//! Each binary's tests go to workers (`runner/dispatch.zig`): Zig's build runner asks a binary
//! for its tests one at a time, so one run of a binary used one core of a machine's. The run the
//! build talks to hands each worker the next test as it finishes one, so the
//! cores stay busy until the last test, however long each takes. A hosted job has a worker per core;
//! at the desk a binary has its share of the build's jobs, which the run finds out itself, as they
//! are in no configuration. `-Dci-workers=1` runs each binary in one process. `shards` stays the
//! count of jobs. Tests that collide when they run at once on one
//! machine are isolation bugs of their package's, at the desk as in a job.
//!
//! `-Dci-unpassed` runs only the tests that have not passed since the last whole run
//! (`passed.zig`), and `-Dci-repeat` runs each test many times. A run that chose proves nothing of
//! the package: `preflight run` refuses it (`own_options.at_the_desk`).
const std = @import("std");
const vm = @import("vm.zig");
const Run = std.Build.Step.Run;

/// The build option that names how many workers a binary hands its tests to.
pub const workers_option = "ci-workers";

/// The build option that runs only what has not passed since the last whole run.
pub const unpassed_option = "ci-unpassed";

/// The build option that runs each test many times.
pub const repeat_option = "ci-repeat";

/// The build option that names where each run writes what its tests did (`results.zig`).
pub const results_option = "ci-results";

/// How often a test runs: a number of times, or again until a number of seconds has passed.
pub const Repeat = union(enum) {
    times: u64,
    seconds: u32,

    /// Reads `100` or `30s`; null for anything else, none and once among it.
    pub fn parse(text: []const u8) ?Repeat {
        const of_time = std.mem.endsWith(u8, text, "s");
        const digits = if (of_time) text[0 .. text.len - 1] else text;
        if (digits.len == 0 or digits[0] == '0') return null;
        for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
        if (of_time) return .{ .seconds = std.fmt.parseUnsigned(u32, digits, 10) catch return null };
        const times = std.fmt.parseUnsigned(u64, digits, 10) catch return null;
        return if (times == 1) null else .{ .times = times };
    }
};

test "a repeat is a number of runs or of seconds, and nothing else" {
    try std.testing.expectEqual(Repeat{ .times = 100 }, Repeat.parse("100").?);
    try std.testing.expectEqual(Repeat{ .seconds = 30 }, Repeat.parse("30s").?);
    for ([_][]const u8{ "", "s", "0", "0s", "1", "-1", "+5", "1_000", "30m", "1.5s", "99999999999999999999", "true" }) |text| try std.testing.expectEqual(null, Repeat.parse(text));
}

/// What a build asks of the runs of its test binaries.
pub const Chosen = struct {
    /// The workers each hands its tests to (`workers_option`), one being the run itself; null
    /// leaves it to the run (`parent.workers`).
    workers: ?u32 = null,
    /// Whether it runs only the tests that have not passed (`unpassed_option`).
    unpassed: bool = false,
    /// How often it runs each (`repeat_option`); null once.
    repeat: ?Repeat = null,
    /// The directory each run writes what its tests did in (`results_option`).
    results: ?std.Build.LazyPath = null,

    /// The option the build gives that preflight's runner alone knows, and that makes a run of the
    /// past no answer: what has passed is no input Zig knows of, a test repeated is run for its
    /// runs, and what a run writes is there only once it has run.
    fn asking(chosen: Chosen) ?[]const u8 {
        if (chosen.unpassed) return unpassed_option;
        if (chosen.repeat != null) return repeat_option;
        return if (chosen.results != null) results_option else null;
    }
};

/// The runner's argument that names where a run writes what its tests did, `results.flag`; a test
/// holds the two the same.
pub const results_flag = "--preflight-results=";

/// The runner's arguments that name how often a run's tests run, `order.repeat_flag` and
/// `order.repeat_seconds_flag`; a test holds them the same.
pub const repeat_flag = "--preflight-repeat=";
pub const repeat_seconds_flag = "--preflight-repeat-seconds=";

/// The runner's arguments that name a run's file of what has passed and ask for the rest alone,
/// `passed.flag` and `passed.unpassed_flag`; a test holds them the same.
pub const passed_flag = "--preflight-passed=";
pub const unpassed_flag = "--preflight-unpassed";

/// The runner's argument naming a run's part of its job's tests, `order.part_flag`. order.zig is
/// a module of the runner's, and the build helper does not import the runner's modules; a test
/// holds the two the same.
pub const flag = "--preflight-part=";

/// The runner's argument naming the workers a run dispatches its tests to,
/// `dispatch.workers_flag`: no worker starts where the two differ, which the dispatch's test counts.
pub const workers_flag = "--preflight-workers=";

/// The runner's argument naming how many test binaries share the build's jobs,
/// `dispatch.binaries_flag`, held to it as the workers' is.
pub const binaries_flag = "--preflight-binaries=";

/// The runner's argument naming where a run writes its count of tests, `order.records_flag`; a
/// test holds the two the same.
pub const records_flag = "--preflight-records=";

/// The processes a run's binary runs as: the count its `--preflight-part=i/n` names, else 1.
/// A run that dispatches to workers is one process to the build, its records one.
pub fn countOf(run: *const Run) usize {
    for (run.argv.items) |arg| switch (arg) {
        .bytes => |text| if (std.mem.startsWith(u8, text, flag)) {
            const slash = std.mem.findScalar(u8, text, '/') orelse return 1;
            return std.fmt.parseUnsigned(usize, text[slash + 1 ..], 10) catch 1;
        },
        else => {},
    };
    return 1;
}

/// Asks each run of a test binary under `tests` for `chosen`: to dispatch its tests to workers, to
/// run only what has not passed, to run each many times. A binary whose runner is the package's own
/// knows none of it, and is refused where the build asks for one of the last two, or for the results. A binary in
/// `unsharded` runs in one process, as it does across jobs: its tests answer each other. A run
/// that names an output of its own or captures one stays whole: its step owns what it writes.
/// A run on a machine (`-Dci-vm`) has its workers inside it, on the cores the machine was given,
/// where its CPU is the host's (`vm.Kind.isEmulated`).
pub fn ask(b: *std.Build, tests: *std.Build.Step, chosen: Chosen, unsharded: []const *std.Build.Step.Compile) void {
    var walk: Walk = .{ .b = b, .chosen = chosen, .unsharded = unsharded };
    walk.visit(tests);
    var binaries: usize = 0;
    for (walk.runs.items) |run| binaries += @intFromBool(walk.dispatches(run));
    for (walk.runs.items) |run| walk.ask(run, binaries);
}

const Walk = struct {
    b: *std.Build,
    chosen: Chosen,
    unsharded: []const *std.Build.Step.Compile,
    seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,
    runs: std.ArrayList(*Run) = .empty,

    /// Whether `run`'s binary hands its tests to workers.
    fn dispatches(walk: *const Walk, run: *const Run) bool {
        const artifact = served(run) orelse return false;
        return !walk.isWhole(artifact) and !emulated(artifact, walk.b.graph.host.result);
    }

    fn isWhole(walk: *const Walk, artifact: *const std.Build.Step.Compile) bool {
        for (walk.unsharded) |each| if (each == artifact) return true;
        return false;
    }

    fn ask(walk: *Walk, run: *Run, binaries: usize) void {
        const chosen = walk.chosen;
        const artifact = served(run) orelse {
            if (chosen.asking()) |name| if (ownRunner(run)) |own| {
                run.step.dependOn(&walk.b.addFail(walk.b.fmt("{s}: a test runner of its own knows no -D{s}: run the tests without it", .{ own.name, name })).step);
            };
            return;
        };
        if (walk.dispatches(run)) run.addArg(if (chosen.workers) |count| walk.b.fmt("{s}{d}", .{ workers_flag, count }) else walk.b.fmt("{s}{d}", .{ binaries_flag, binaries }));
        // Tests that answer each other run whole, those that passed among them.
        if (!walk.isWhole(artifact) and chosen.unpassed) run.addArg(unpassed_flag);
        if (chosen.repeat) |repeat| switch (repeat) {
            .times => |times| run.addArg(walk.b.fmt("{s}{d}", .{ repeat_flag, times })),
            .seconds => |long| run.addArg(walk.b.fmt("{s}{d}", .{ repeat_seconds_flag, long })),
        };
        if (chosen.results) |directory| run.addDirectoryArg2(directory, .{ .prefix = results_flag, .make_absolute = true });
        if (chosen.asking() != null) run.has_side_effects = true;
    }

    fn visit(walk: *Walk, step: *std.Build.Step) void {
        const entry = walk.seen.getOrPut(walk.b.allocator, step) catch @panic("OOM");
        if (entry.found_existing) return;
        if (step.cast(Run)) |run| walk.runs.append(walk.b.allocator, run) catch @panic("OOM");
        for (step.dependencies.items) |child| walk.visit(child);
    }
};

/// The test binary of `run` whose runner is the package's own; null for any other.
fn ownRunner(run: *const Run) ?*std.Build.Step.Compile {
    if (run.argv.items.len == 0 or run.argv.items[0] != .artifact) return null;
    const artifact = run.argv.items[0].artifact.artifact;
    return if (artifact.kind == .@"test" and artifact.test_runner != null) artifact else null;
}

/// The test binary of `run`, a plain run of one preflight's runner serves; null for any other.
fn served(run: *const Run) ?*std.Build.Step.Compile {
    if (run.argv.items.len == 0 or run.argv.items[0] != .artifact) return null;
    const artifact = run.argv.items[0].artifact.artifact;
    // A test runner of the package's own knows none of the runner's arguments: its binary runs whole.
    // Here, before `record.add`, a runner set is never preflight's.
    if (artifact.kind != .@"test" or artifact.test_runner != null) return null;
    if (run.captured_stdout != null or run.captured_stderr != null) return null;
    for (run.argv.items) |arg| switch (arg) {
        .output_file, .output_file_dep, .output_directory => return null,
        else => {},
    };
    return switch (run.stdio) {
        .zig_test => artifact,
        else => null,
    };
}

/// Whether `artifact` runs on a machine whose CPU is emulated.
fn emulated(artifact: *std.Build.Step.Compile, host: std.Target) bool {
    const kind = vm.machineFor(artifact.root_module.resolved_target.?.result, host) orelse return false;
    return kind.isEmulated();
}
