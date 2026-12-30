//! A hosted job's test step dispatches each test binary's tests to workers, one per core of
//! the runner (`--preflight-workers`, `runner/dispatch.zig`): Zig's build runner asks a binary
//! for its tests one at a time, so one run of a binary used one core of a runner's three or
//! four. The run the build talks to hands each worker the next test as it finishes one, so the
//! cores stay busy until the last test, however long each takes. `preflight run` asks for it
//! (`-Dci-parts`, its own option, not a package's); a local run runs each binary in one
//! process. `shards` stays the count of jobs. Tests that collide when they run at once on one
//! machine are isolation bugs of their package's.
const std = @import("std");
const vm = @import("vm.zig");
const Run = std.Build.Step.Run;

/// The build option that asks for workers: `preflight run`'s, for a hosted job's tests.
pub const option = "ci-parts";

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

/// Has each run of a test binary under `tests` dispatch its tests to `n` workers. A binary in
/// `unsharded` runs in one process, as it does across jobs: its tests answer each other. A run
/// that names an output of its own or captures one stays whole: its step owns what it writes.
/// A run on a machine (`-Dci-vm`) has its workers inside it, on the cores the machine was given,
/// where its CPU is the host's (`vm.Kind.isEmulated`).
pub fn split(b: *std.Build, tests: *std.Build.Step, n: usize, unsharded: []const *std.Build.Step.Compile) void {
    if (n <= 1) return;
    var walk: Walk = .{ .b = b, .n = n, .unsharded = unsharded };
    walk.visit(tests);
}

const Walk = struct {
    b: *std.Build,
    n: usize,
    unsharded: []const *std.Build.Step.Compile,
    seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,

    fn visit(walk: *Walk, step: *std.Build.Step) void {
        const entry = walk.seen.getOrPut(walk.b.allocator, step) catch @panic("OOM");
        if (entry.found_existing) return;
        if (step.cast(Run)) |run| if (splittable(run, walk.unsharded, walk.b.graph.host.result)) {
            run.addArg(walk.b.fmt("{s}{d}", .{ workers_flag, walk.n }));
        };
        for (step.dependencies.items) |child| walk.visit(child);
    }
};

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
