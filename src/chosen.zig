//! What a run of the tests is asked to run of each test binary, and how: options of the build that
//! add an argument to each run of a binary, never to its compile, so nothing compiles again.
//!
//! A hosted job's test step dispatches each binary's tests to workers, one per core of
//! the runner (`--preflight-workers`, `runner/dispatch.zig`): Zig's build runner asks a binary
//! for its tests one at a time, so one run of a binary used one core of a runner's three or
//! four. The run the build talks to hands each worker the next test as it finishes one, so the
//! cores stay busy until the last test, however long each takes. `preflight run` asks for it
//! (`-Dci-parts`, its own option, not a package's); a local run runs each binary in one
//! process. `shards` stays the count of jobs. Tests that collide when they run at once on one
//! machine are isolation bugs of their package's.
//!
//! `-Dci-unpassed` runs only the tests that have not passed since the last whole run
//! (`passed.zig`). A run that chose proves nothing of the package: `preflight run` refuses it.
const std = @import("std");
const vm = @import("vm.zig");
const Run = std.Build.Step.Run;

/// The build option that asks for workers: `preflight run`'s, for a hosted job's tests.
pub const option = "ci-parts";

/// The build option that runs only what has not passed since the last whole run.
pub const unpassed_option = "ci-unpassed";

/// What a build asks of the runs of its test binaries.
pub const Chosen = struct {
    /// The workers each hands its tests to; one is the run itself.
    workers: usize = 1,
    /// Whether it runs only the tests that have not passed (`unpassed_option`).
    unpassed: bool = false,

    fn anything(chosen: Chosen) bool {
        return chosen.workers > 1 or chosen.unpassed;
    }
};

/// The runner's arguments that name a run's file of what has passed and ask for the rest alone,
/// `passed.flag` and `passed.unpassed_flag`; a test holds them the same.
pub const passed_flag = "--preflight-passed=";
pub const unpassed_flag = "--preflight-unpassed";

/// The runner's argument naming a run's part of its job's tests, `order.part_flag`. order.zig is
/// a module of the runner's, and the build helper does not import the runner's modules; a test
/// holds the two the same.
pub const flag = "--preflight-part=";

/// The runner's argument naming the workers a run dispatches its tests to,
/// `dispatch.workers_flag`; a test holds the two the same.
pub const workers_flag = "--preflight-workers=";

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

/// The workers a job dispatches each test binary's tests to here: the host's CPU count.
pub fn count() usize {
    return @max(1, std.Thread.getCpuCount() catch 1);
}

/// Asks each run of a test binary under `tests` for `chosen`: to dispatch its tests to workers, to
/// run only what has not passed. A binary whose runner is the package's own knows neither, and is
/// refused where a run would leave tests out by it. A binary in
/// `unsharded` runs in one process, as it does across jobs: its tests answer each other. A run
/// that names an output of its own or captures one stays whole: its step owns what it writes.
/// A run on a machine (`-Dci-vm`) has its workers inside it, on the cores the machine was given,
/// where its CPU is the host's (`vm.Kind.isEmulated`).
pub fn ask(b: *std.Build, tests: *std.Build.Step, chosen: Chosen, unsharded: []const *std.Build.Step.Compile) void {
    if (!chosen.anything()) return;
    var walk: Walk = .{ .b = b, .chosen = chosen, .unsharded = unsharded };
    walk.visit(tests);
}

const Walk = struct {
    b: *std.Build,
    chosen: Chosen,
    unsharded: []const *std.Build.Step.Compile,
    seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,

    fn visit(walk: *Walk, step: *std.Build.Step) void {
        const entry = walk.seen.getOrPut(walk.b.allocator, step) catch @panic("OOM");
        if (entry.found_existing) return;
        if (step.cast(Run)) |run| if (splittable(run, walk.unsharded, walk.b.graph.host.result)) {
            if (walk.chosen.workers > 1) run.addArg(walk.b.fmt("{s}{d}", .{ workers_flag, walk.chosen.workers }));
            if (walk.chosen.unpassed) {
                run.addArg(unpassed_flag);
                // What has passed is no input Zig knows of: a run of the past answers nothing.
                run.has_side_effects = true;
            }
        } else if (walk.chosen.unpassed) if (ownRunner(run)) |artifact| {
            step.dependOn(&walk.b.addFail(walk.b.fmt("{s}: a test runner of its own keeps nothing of what passed, so -D" ++ unpassed_option ++ " cannot leave its tests out; run the tests without it", .{artifact.name})).step);
        };
        for (step.dependencies.items) |child| walk.visit(child);
    }
};

/// The test binary of `run` whose runner is the package's own; null for any other.
fn ownRunner(run: *const Run) ?*std.Build.Step.Compile {
    if (run.argv.items.len == 0 or run.argv.items[0] != .artifact) return null;
    const artifact = run.argv.items[0].artifact.artifact;
    return if (artifact.kind == .@"test" and artifact.test_runner != null) artifact else null;
}

/// Whether `run` is a plain run of a test binary preflight's runner serves, which dispatches.
fn splittable(run: *const Run, unsharded: []const *std.Build.Step.Compile, host: std.Target) bool {
    if (run.argv.items.len == 0 or run.argv.items[0] != .artifact) return false;
    const artifact = run.argv.items[0].artifact.artifact;
    if (artifact.kind != .@"test") return false;
    // A test runner of the package's own knows no `--preflight-workers`: its binary runs whole.
    // Here, before `record.add`, a runner set is never preflight's.
    if (artifact.test_runner != null) return false;
    if (std.mem.findScalar(*std.Build.Step.Compile, unsharded, artifact) != null) return false;
    if (vm.machineFor(artifact.root_module.resolved_target.?.result, host)) |kind| if (kind.isEmulated()) return false;
    if (run.captured_stdout != null or run.captured_stderr != null) return false;
    for (run.argv.items) |arg| switch (arg) {
        .output_file, .output_file_dep, .output_directory => return false,
        else => {},
    };
    return switch (run.stdio) {
        .zig_test => true,
        else => false,
    };
}
