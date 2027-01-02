//! The bound on every run preflight's steps make that is no test, under preflight's bound program
//! (`bound.zig`, `bounded.zig`): once it makes no progress for its bound (its tree uses no CPU
//! time), or when the hosted job's deadline comes, the run and every process it started are ended, and it fails naming its step, its command and
//! the last line it printed. Zig bounds unit tests alone (`--test-timeout`), and preflight's runner
//! bounds each test it runs; any other run had no bound but the host's, which keeps no log of it
//! (blackbox's example ran 45 hours locally; strand's cross-compile jobs and a consumer build hung
//! to GitHub's 40 minutes). The package's runs of the tests step (an example, a generator, a
//! benchmark's smoke run) have a bound of their own, `default_limit` or the one `run_bounds`
//! names, and so has a dependency's generator, whichever step reaches it; every other run
//! (preflight's checks, the hardened rerun, the consumer builds, the machine's) has the job's
//! deadline. The fuzz steps are left out: a fuzz session's end is its
//! budget's (`checks/budget.zig`), a planned end with its grace.
//!
//! Lint's reading of the configured graph (`facts.read`) configures with `-Dci-bound=false`, so it
//! reads each run as the build wrote it: the bound program is never in it, nor the machine a run
//! is booted on (`vm.zig`), whose kernel and image a reading would fetch and never boot.
const std = @import("std");
const reach = @import("reach.zig");
const Tool = @import("tool.zig").Tool;
const compiling = @import("compiling.zig");

/// A run's own bound, how long it may make no progress, where the default is too short for it,
/// and why. `step` is the run's
/// step's name, as the build names it (`run exe example`).
pub const RunBound = struct { step: []const u8, limit: std.Io.Duration, reason: []const u8 };

/// The bound of a package's run of the tests step the build names no bound for.
pub const default_limit: std.Io.Duration = .fromSeconds(300);

/// The option that leaves every run unbounded, which only the graph's reading passes.
pub const option = "ci-bound";

/// The bound program, built once for the host, while `addCi` bounds runs: null where it does not
/// (`-Dci-bound=false`), or before `addCi`.
threadlocal var program: ?*std.Build.Step.Compile = null;

/// Builds the bound program from `pkg`'s sources, unless `-Dci-bound=false` (`enabled`, which
/// `declareCiOptions` declares) leaves every run unbounded.
pub fn declare(b: *std.Build, pkg: *std.Build, enabled: bool) void {
    program = null;
    if (!enabled) return;
    program = b.addExecutable(.{ .name = "preflight-bound", .root_module = b.createModule(.{
        .root_source_file = pkg.path("src/bound.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    }) });
}

/// Bounds the runs of `tests` and of `others` (preflight's steps), `slowdown` times longer, as the
/// tests' bound is under a sanitizer or an emulated machine. A package's run of `tests` has its
/// own bound, and so has a dependency's generator wherever it is reached (`generates`); a run of
/// `checker` (preflight's), any other run only `others` reach, and a run whose bound the job's
/// deadline is, have the job's. Left out: test runs, which preflight's runner bounds;
/// a program the host runs only through an emulator (`-fqemu`, `-fwine`), which Zig starts
/// itself and only as a run's first argument. `bounds` names a run's own bound, each with its
/// reason; one naming no package run of `tests` is refused. `beside`: the runs that build this build
/// again side by side, under a step that may be the package's own (`check`), whose other runs are its
/// own to bound; each is dealt its share of this build's jobs.
pub fn add(b: *std.Build, tests: *std.Build.Step, others: []const *std.Build.Step, beside: []const *std.Build.Step, bounds: []const RunBound, slowdown: i96, checker: Tool) void {
    const used = b.allocator.alloc(bool, bounds.len) catch @panic("OOM");
    @memset(used, false);
    for (bounds) |given| {
        if (std.mem.trim(u8, given.reason, " ").len == 0 or given.limit.nanoseconds <= 0 or given.limit.nanoseconds *| slowdown > std.math.maxInt(u64))
            tests.dependOn(&b.addFail(b.fmt("run_bounds: `{s}`: a bound is above zero, fits u64 nanoseconds, and says why the run needs it", .{given.step})).step);
    }
    var walk: Walk = .{ .b = b, .bounds = bounds, .used = used, .slowdown = slowdown, .checker = checker, .own = true, .beside = beside };
    walk.visit(tests);
    walk.own = false;
    for ([_][]const *std.Build.Step{ others, beside }) |steps| for (steps) |step| walk.visit(step);
    for (bounds, used) |given, named| if (!named) tests.dependOn(&b.addFail(b.fmt("run_bounds: `{s}` names no run of the tests step that is no test: remove it, or name the run by its step's name", .{given.step})).step);
}

/// Bounds `run`, one of preflight's own, by the job's deadline.
pub fn job(b: *std.Build, run: *std.Build.Step.Run) void {
    const bound = program orelse return;
    wrap(b, bound, run, 0, 1, &.{});
}

const Walk = struct {
    b: *std.Build,
    bounds: []const RunBound,
    used: []bool,
    slowdown: i96,
    checker: Tool,
    /// Whether the steps walked are the tests', whose package runs have their own bound.
    own: bool,
    /// The builds that start side by side.
    beside: []const *std.Build.Step,
    seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,

    fn visit(walk: *Walk, step: *std.Build.Step) void {
        const entry = walk.seen.getOrPut(walk.b.allocator, step) catch @panic("OOM");
        if (entry.found_existing) return;
        // What the bound program is made of runs before it: none of it can run under it.
        if (program) |bound| if (step == &bound.step) return;
        // A generator's run, which a test's compile waits for, is a run of the step too, one that
        // makes a module's source among them.
        for (reach.from(walk.b, step)) |child| walk.visit(child);
        const run = step.cast(std.Build.Step.Run) orelse return;
        if (run.argv.items.len == 0) return;
        switch (run.stdio) {
            // A test binary's run, which preflight's runner bounds test by test.
            .zig_test, .protocol => return,
            else => {},
        }
        var compiled: ?*std.Build.Step.Compile = null;
        var own = walk.own or walk.generates(run);
        switch (run.argv.items[0]) {
            .artifact => |first| {
                const artifact = first.artifact;
                if (program) |bound| if (artifact == bound) return;
                if (artifact.kind == .@"test") return;
                if (walk.checker == .compiled and walk.checker.compiled == artifact) own = false;
                compiled = artifact;
            },
            .bytes => |first| if (walk.checker == .prebuilt and std.mem.eql(u8, walk.checker.prebuilt, first)) {
                own = false;
            },
            else => {},
        }
        // Before what leaves a run unbounded: a bound names a run of the package's in the graph's
        // reading and on a target the host emulates too, where nothing is put before it.
        var nanoseconds: u64 = 0;
        if (own) {
            var limit = default_limit;
            for (walk.bounds, walk.used) |given, *used| if (std.mem.eql(u8, given.step, run.step.name)) {
                limit = given.limit;
                used.* = true;
            };
            nanoseconds = @intCast(std.math.clamp(limit.nanoseconds *| walk.slowdown, 0, std.math.maxInt(u64)));
        }
        const bound = program orelse return;
        var libraries: []const *std.Build.Step.Compile = &.{};
        if (compiled) |artifact| {
            if (!native(walk.b, artifact)) return;
            if (artifact.rootModuleTarget().os.tag == .windows) libraries = artifact.getCompileDependencies(true);
        }
        const among = if (std.mem.findScalar(*std.Build.Step, walk.beside, step) != null) walk.beside.len else 1;
        wrap(walk.b, bound, run, nanoseconds, among, libraries);
    }

    /// Whether `run` makes a file of a dependency's: a build may hold two instances of one package
    /// (the tests' in Debug, the benchmarks' in ReleaseFast), each with this run. The bound is an
    /// argument, and Zig names an output's folder by the command that makes it: under two bounds,
    /// one file was made twice, and all that reads it compiled twice (canopy's HarfBuzz, in each
    /// target's check). preflight's own runs are all `b`'s.
    fn generates(walk: *const Walk, run: *const std.Build.Step.Run) bool {
        return run.step.owner != walk.b and compiling.makes(run);
    }
};

/// Puts the bound program before `run`'s command: its first argument the program, then the
/// bound (0 for the job's deadline alone), the step's name, how many builds start side by side where
/// it is one of them, the directories of the build's DLLs
/// `libraries` holds (Windows looks for them on `PATH`), and `--`.
fn wrap(b: *std.Build, bound: *std.Build.Step.Compile, run: *std.Build.Step.Run, nanoseconds: u64, among: usize, libraries: []const *std.Build.Step.Compile) void {
    const command = run.argv.items.len;
    run.addArtifactArg2(bound, .{});
    run.addArg(b.fmt("{d}", .{nanoseconds}));
    run.addArg(run.step.name);
    if (among > 1) run.addArg(b.fmt("--among={d}", .{among}));
    for (libraries) |library| if (library.isDynamicLibrary() and library.rootModuleTarget().os.tag == .windows)
        run.addDirectoryArg2(library.getEmittedBinDirectory(), .{ .prefix = "--path=" });
    run.addArg("--");
    // The bound's arguments, appended, go before the command.
    std.mem.rotate(std.Build.Step.Run.Arg, run.argv.items, command);
}

/// Whether the host runs `artifact` itself, not through an emulator Zig starts.
fn native(b: *std.Build, artifact: *std.Build.Step.Compile) bool {
    const host = b.graph.host.result;
    const target = artifact.rootModuleTarget();
    return switch (std.zig.system.getExternalExecutor(b.graph.io, &target, .{
        .host_cpu_arch = host.cpu.arch,
        .host_os_tag = host.os.tag,
        .link_mode = artifact.linkage orelse .static,
        .link_libc = artifact.root_module.link_libc orelse false,
    })) {
        .native, .rosetta => true,
        else => false,
    };
}
