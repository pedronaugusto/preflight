//! A hosted job's test step runs each test binary as several processes at once, one per core of
//! the runner, each its part of the job's tests (`--preflight-part`, which the runner composes
//! with the job's shard: `order.within`). `preflight run` asks for it (`-Dci-parts`, its own
//! option, not a package's); a local run runs each binary whole, one summary a run. Zig's build
//! runner asks a binary for its tests one at a time, so one run of a binary used one core of a
//! runner's three or four; its parts are runs of their own, which the build runner runs side
//! by side. `shards` stays the count of jobs; the
//! parts are each job's own, counted where the build configures, never recorded. Tests that
//! collide when they run at once on one machine are isolation bugs of their package's.
const std = @import("std");
const Run = std.Build.Step.Run;

/// The build option that asks for parts: `preflight run`'s, for a hosted job's tests.
pub const option = "ci-parts";

/// The runner's argument naming a run's part, `order.part_flag`. order.zig is a module of the
/// runner's, and the build helper does not import the runner's modules; a test holds the two
/// the same.
pub const flag = "--preflight-part=";

/// The processes a run's binary runs as: the count its `--preflight-part=i/n` names, else 1.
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

/// The processes a job runs each test binary as here: the host's CPU count. The build runner's
/// `-j` bounds how many of them run at once, as it does any run.
pub fn count() usize {
    return @max(1, std.Thread.getCpuCount() catch 1);
}

/// Splits each run of a test binary under `tests` into `n` runs, each its part. A binary in
/// `unsharded` runs whole, once, as it does across jobs. A run that names an output of its own
/// or captures one stays whole: its step owns what it writes.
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
    /// Each split run's other parts, so a second step that waits for the run waits for them.
    parts: std.AutoHashMapUnmanaged(*Run, []const *Run) = .empty,

    fn visit(walk: *Walk, step: *std.Build.Step) void {
        const entry = walk.seen.getOrPut(walk.b.allocator, step) catch @panic("OOM");
        if (entry.found_existing) return;
        // The dependencies as they stand: parts added below are walked as ordinary runs.
        const children = walk.b.allocator.dupe(*std.Build.Step, step.dependencies.items) catch @panic("OOM");
        for (children) |child| {
            if (child.cast(Run)) |run| if (walk.partsOf(run)) |others| {
                for (others) |other| step.dependOn(&other.step);
                continue;
            };
            walk.visit(child);
        }
    }

    /// The other parts of `run`, made the first time it is met, or null where it stays whole.
    fn partsOf(walk: *Walk, run: *Run) ?[]const *Run {
        if (walk.parts.get(run)) |made| return made;
        if (!splittable(run, walk.unsharded)) return null;
        const b = walk.b;
        const made = b.allocator.alloc(*Run, walk.n - 1) catch @panic("OOM");
        for (made, 1..) |*part, index| part.* = clone(b, run, index, walk.n);
        const name = run.step.name;
        run.step.name = b.fmt("{s} (part 1/{d})", .{ name, walk.n });
        run.addArg(b.fmt("{s}1/{d}", .{ flag, walk.n }));
        walk.parts.put(b.allocator, run, made) catch @panic("OOM");
        return made;
    }
};

/// Whether `run` is a plain run of a test binary preflight's runner serves, in parts.
fn splittable(run: *const Run, unsharded: []const *std.Build.Step.Compile) bool {
    if (run.argv.items.len == 0 or run.argv.items[0] != .artifact) return false;
    const artifact = run.argv.items[0].artifact.artifact;
    if (artifact.kind != .@"test") return false;
    // A test runner of the package's own knows no `--preflight-part`: its binary runs whole.
    // Here, before `record.add`, a runner set is never preflight's.
    if (artifact.test_runner != null) return false;
    if (std.mem.findScalar(*std.Build.Step.Compile, unsharded, artifact) != null) return false;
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

/// Part `index` (zero-based) of `n` of `run`: the same binary, arguments, inputs and
/// dependencies, a step of its own.
fn clone(b: *std.Build, run: *const Run, index: usize, n: usize) *Run {
    const part = b.allocator.create(Run) catch @panic("OOM");
    part.* = run.*;
    part.step = .init(.{
        .tag = run.step.tag,
        .name = b.fmt("{s} (part {d}/{d})", .{ run.step.name, index + 1, n }),
        .owner = run.step.owner,
        .max_rss = run.step.max_rss,
    });
    for (run.step.dependencies.items) |dependency| part.step.dependOn(dependency);
    part.argv = run.argv.clone(b.allocator) catch @panic("OOM");
    part.file_inputs = run.file_inputs.clone(b.allocator) catch @panic("OOM");
    part.preopens = run.preopens.clone(b.allocator) catch @panic("OOM");
    part.addArg(b.fmt("{s}{d}/{d}", .{ flag, index + 1, n }));
    return part;
}
