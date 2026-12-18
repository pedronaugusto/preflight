//! The hardened profile every package runs: its tests with runtime safety on over the
//! quarantine allocator, a bounded fuzz campaign and ThreadSanitizer; source-site safety rules
//! belong to glint.
const std = @import("std");
const configure = @import("configure.zig");
const compiling = @import("compiling.zig");
const builtin = @import("builtin");
const zig_version = @import("zig_version.zig");
const Tool = @import("tool.zig").Tool;

pub const Profile = struct {
    /// A step containing real std.testing.fuzz targets; null for a package with nothing to
    /// fuzz, which says so here.
    fuzz_step: ?[]const u8 = "test",
    fuzz_iterations: u64 = 10000,
    /// A step executing concurrent tests, not a compile-only step.
    tsan_step: []const u8 = "test",
};
pub const Options = struct {
    active: bool,
    tsan: bool,
    /// `-Dci-fuzzing`: this build is a fuzzing session's, which the fuzz steps ask for by name.
    fuzzing: bool = false,
    /// `-Dci-coverage`: this build is the coverage job's, which `ci-coverage` asks for by name.
    coverage: bool = false,
    /// `-Dci-fuzz-instrumented`: a fuzzing build's tests as `--fuzz` rebuilds them, each test's
    /// root module instrumented for the fuzzer (`fuzz`), which a compile apart builds beside the
    /// plain ones (`fuzzCompiles`) so that the campaign's rebuild finds them compiled.
    fuzz_instrumented: bool = false,

    /// Whether this build is one run again for a hardened, ThreadSanitizer, fuzzing or coverage
    /// run of the tests (`again`): it runs the tests alone, whatever step it is asked for. The
    /// source checks are the source checks job's: a step that holds the package's tests step
    /// (bay's `test`, holding its `test-ci`) ran them again in each, and a coverage build's,
    /// whose test roots are the tree `preflight instrument` writes as it runs, refused them.
    pub fn runAgain(options: Options) bool {
        return options.active or options.tsan or options.fuzzing or options.coverage;
    }
};

pub fn declare(b: *std.Build) Options {
    return .{
        .active = b.option(bool, "ci-hardened", "Runtime safety enabled for this opt-in test configuration") orelse false,
        .tsan = b.option(bool, "ci-tsan", "Execute native x86_64 or aarch64 Linux or macOS tests with ThreadSanitizer") orelse false,
        .fuzzing = b.option(bool, "ci-fuzzing", "A fuzzing session's build, as the fuzz, ci-fuzz and hardened-fuzz steps ask for it: the tests the fuzz step runs are built with LLVM, whose coverage Zig's fuzzer reads") orelse false,
        .coverage = b.option(bool, "ci-coverage", "The coverage job's build, as ci-coverage asks for it: the package's modules compiled from its sources instrumented with counters, each run dumping the ones it set") orelse false,
        .fuzz_instrumented = b.option(bool, instrumented_option, "A fuzzing build's tests as Zig's --fuzz rebuilds them, each test's root module instrumented for the fuzzer: what a compile apart of a fuzz job compiles beside the plain build; not a package's to set") orelse false,
    };
}

/// The option of a fuzzing build that builds its tests as `--fuzz` rebuilds them (`Options.fuzz_instrumented`).
pub const instrumented_option = "ci-fuzz-instrumented";

/// `campaign`: the step the fuzz campaign fuzzes, the profile's `fuzz_step` as the fuzz job reads
/// it (`fuzz.properties`); null where the profile names none. `tool` is preflight's program,
/// which judges the fuzz campaign. `compile_only`: the build is a
/// compile apart's (`-Dci-compile-only`), whose hardened-fuzz compiles the campaign's tests and
/// runs nothing (`fuzzCompiles`).
pub fn add(b: *std.Build, package: *std.Build, tests: *std.Build.Step, profile: ?Profile, campaign: ?[]const u8, options: Options, tool: Tool, compile_only: bool) void {
    const given = profile orelse {
        if (options.active or options.tsan) tests.dependOn(&b.addFail("hardened: this configuration runs no native tests (Config.hardened is null)").step);
        return;
    };
    _ = zig_version.require() catch {
        tests.dependOn(&b.addFail(b.fmt("hardened: supported only with {s}, not Zig {s}", .{ zig_version.supported, builtin.zig_version_string })).step);
        return;
    };
    if (options.active or options.tsan) {
        var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
        var modules: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
        apply(b, tests, options, &seen, &modules);
        for ([_]?[]const u8{ given.fuzz_step, given.tsan_step }) |chosen| {
            const name = chosen orelse continue;
            const selected = b.top_level_steps.get(name) orelse {
                tests.dependOn(&b.addFail(b.fmt("hardened: configured step {s} is absent", .{name})).step);
                continue;
            };
            apply(b, &selected.step, options, &seen, &modules);
        }
    }
    for ([_]?[]const u8{ given.fuzz_step, given.tsan_step }) |chosen| {
        const selected = b.top_level_steps.get(chosen orelse continue) orelse continue;
        var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
        if (!executesTests(b, &selected.step, &seen)) {
            tests.dependOn(&b.addFail(b.fmt("hardened: {s} must execute native tests, not compile only", .{chosen.?})).step);
        }
    }
    const normal = again(b, package, &.{ "ci-test", "-Dci-hardened=true", "-Dci-lint=false", "-Dci-bench-smoke=false" });
    forward(b, normal);
    normal.setCwd(package.path("."));
    normal.has_side_effects = true;
    configure.claim(b, "hardened", "Execute opt-in safety-on tests using the existing std.testing allocator").dependOn(&normal.step);
    // Zig exits 0 from a campaign whose fuzzer crashed or never started; preflight
    // judges it on what the fuzzer leaves in the cache the campaign runs on.
    const fuzz = tool.run(b);
    fuzz.addArgs(&.{ "fuzz-campaign", "--cache" });
    fuzz.addDirectoryArg2(std.Build.LazyPath.cache_root, .{});
    fuzz.addArg("--cwd");
    fuzz.addDirectoryArg2(package.path("."), .{});
    fuzz.addArg("--");
    fuzz.addArgs(configure.rerun(b, package));
    // What the fuzz job fuzzes (`campaign`, `fuzz.properties`): where the step is the package's
    // tests, the runs of its own test binaries that import shakedown, and no other Run step of
    // the tests' graph. The hardened leg runs the suite.
    const fuzzed = if (given.fuzz_step != null) testsAlone(b, tests, campaign.?) else "ci-test";
    // A fuzzing session's build, as the fuzz job's is: each test binary one run of one process,
    // whatever `-Dci-parts` this build forwards (`oneRunEach`).
    fuzz.addArgs(&.{ fuzzed, "-Dci-hardened=true", "-Dci-fuzzing=true", "-Dci-lint=false", "-Dci-bench-smoke=false", b.fmt("--fuzz={d}", .{given.fuzz_iterations}) });
    forward(b, fuzz);
    fuzz.has_side_effects = true;
    const fuzz_step = configure.claim(b, "hardened-fuzz", "Execute a bounded native Zig fuzzer campaign; Zig retains cache corpus and coverage");
    if (given.fuzz_step == null) {
        // Nothing to fuzz, as the package's profile says: the campaign has nothing to run.
    } else if (given.fuzz_iterations == 0) {
        fuzz_step.dependOn(&b.addFail("hardened-fuzz: needs a positive campaign limit").step);
    } else if (b.graph.host.result.os.tag == .windows or @bitSizeOf(usize) != 64) {
        fuzz_step.dependOn(configure.hostRefusal(b, "hardened-fuzz: needs native 64-bit non-Windows Zig fuzzer support"));
    } else if (compile_only) {
        const build: []const []const u8 = &.{ fuzzed, "-Dci-hardened=true", "-Dci-fuzzing=true", "-Dci-lint=false", "-Dci-bench-smoke=false" };
        fuzz_step.dependOn(fuzzCompiles(b, package, build, std.Build.LazyPath.cache_root));
    } else fuzz_step.dependOn(&fuzz.step);
    const tsan = again(b, package, &.{ testsAlone(b, tests, given.tsan_step), "-Dci-hardened=true", "-Dci-tsan=true", "-Dci-lint=false", "-Dci-bench-smoke=false" });
    forward(b, tsan);
    tsan.setCwd(package.path("."));
    tsan.has_side_effects = true;
    const tsan_step = configure.claim(b, "hardened-tsan", "Execute native x86_64 or aarch64 Linux or macOS tests with LLVM ThreadSanitizer");
    if (!sanitized(b.graph.host.result)) {
        tsan_step.dependOn(configure.hostRefusal(b, "hardened-tsan: unsupported target; requires native x86_64 or aarch64 Linux or macOS"));
    } else tsan_step.dependOn(&tsan.step);
}

/// `check`'s analysis of the builds the profile's runs make (`-Dci-semantic`, emitting nothing):
/// `ci-check` run again as the hardened, fuzzing, ThreadSanitizer and coverage runs run the
/// build, each where this host runs it. Each wires the tests' graphs as the plain build does
/// not, and a graph only it builds broke only its job: shakedown's hardened tests held one file
/// in two modules, its own and the quarantine the runner imports (tycho-30), which no `check`
/// compiled. `options` are this build's: a build run again is one of them, and checks nothing.
pub fn checkGraphs(b: *std.Build, package: *std.Build, profile: ?Profile, options: Options, check: *std.Build.Step) void {
    if (options.runAgain()) return;
    // An option no command line gives fails the runs `add` makes; analysis leaves it to them.
    const given = forwarded(b) orelse return;
    const host = b.graph.host.result;
    const fuzzes = if (profile) |each| each.fuzz_step != null and host.os.tag != .windows and @bitSizeOf(usize) == 64 else false;
    const Graph = struct { args: []const []const u8, runs: bool };
    for ([_]Graph{
        .{ .args = &.{"-Dci-hardened=true"}, .runs = profile != null },
        .{ .args = &.{ "-Dci-hardened=true", "-Dci-fuzzing=true" }, .runs = fuzzes },
        .{ .args = &.{ "-Dci-hardened=true", "-Dci-tsan=true" }, .runs = profile != null and sanitized(host) },
        .{ .args = &.{"-Dci-coverage=true"}, .runs = true },
    }) |graph| {
        if (!graph.runs) continue;
        const run = again(b, package, std.mem.concat(b.allocator, []const u8, &.{ &.{"ci-check"}, graph.args, &.{ "-Dci-lint=false", "-Dci-bench-smoke=false" } }) catch @panic("OOM"));
        // As this build analyzes or compiles its own objects, where it was told; else analysis.
        if (!b.user_input_options.contains("ci-semantic")) run.addArg("-Dci-semantic=true");
        for (given) |arg| run.addArg(arg);
        run.setCwd(package.path("."));
        run.has_side_effects = true;
        check.dependOn(&run.step);
    }
}

/// The step a run of the build again runs for `name`: `ci-test`, the tests alone, where `name`
/// is the package's tests step, which runs the source checks beside them; any other step as
/// named. The source checks are the source checks job's, not each hardened run's.
pub fn testsAlone(b: *std.Build, tests: *std.Build.Step, name: []const u8) []const u8 {
    const named = b.top_level_steps.get(name) orelse return name;
    return if (&named.step == tests) "ci-test" else name;
}

/// A compile apart of a fuzz campaign (`-Dci-compile-only`): the campaign's build (`build`, its
/// step and options, the same as the campaign gives it but `--fuzz`) run again twice on the
/// campaign's cache (`cache`), compiling only, as this build: plain, as the build `--fuzz` first
/// makes and runs, and instrumented (`instrumented_option`), as it then rebuilds each fuzzed
/// test, `-ffuzz` the root module's flag, which Zig's compile reads as the one `--fuzz` adds.
/// The campaign's job then finds both compiled. One after the other: two compiles of one suite
/// at once doubled the most it holds. Its last step.
pub fn fuzzCompiles(b: *std.Build, package: *std.Build, build: []const []const u8, cache: std.Build.LazyPath) *std.Build.Step {
    var previous: ?*std.Build.Step = null;
    for ([_][]const []const u8{ &.{}, &.{b.fmt("-D{s}=true", .{instrumented_option})} }) |extra| {
        const run = b.addSystemCommand(configure.rerun(b, package));
        run.addArgs(build);
        run.addArgs(extra);
        forward(b, run);
        // Each binary's time and peak memory in the job's log, as a compile job's own.
        run.addArgs(&.{ "--summary", "all", "--cache-dir" });
        run.addDirectoryArg2(cache, .{});
        run.setCwd(package.path("."));
        run.has_side_effects = true;
        if (previous) |before| run.step.dependOn(before);
        previous = &run.step;
    }
    return previous.?;
}

/// How many times a test's bound grows under ThreadSanitizer, which runs code
/// five to fifteen times slower: relic's heaviest tests passed under it and still
/// met the unscaled 120 s bound on a loaded machine.
pub const tsan_slowdown = 10;

/// Where ThreadSanitizer runs: Linux and macOS on x86_64 and aarch64, where Zig ships its runtime.
pub fn sanitized(target: std.Target) bool {
    return (target.os.tag == .linux or target.os.tag == .macos) and (target.cpu.arch == .x86_64 or target.cpu.arch == .aarch64);
}

/// This same build run again with `args`: the development build under bay, else zig build; on
/// this build's own cache, which a `--cache-dir` given to it names: without it the run took the
/// package's `.zig-cache`, and compiled there from cold what this build had compiled (preflight's
/// runner and checks, the tests), three to four minutes on a busy machine. Behind `args`, where
/// bay passes it on after its own and Zig takes the last one given.
pub fn again(b: *std.Build, package: *std.Build, args: []const []const u8) *std.Build.Step.Run {
    const run = b.addSystemCommand(configure.rerun(b, package));
    run.addArgs(args);
    run.addArg("--cache-dir");
    run.addDirectoryArg2(std.Build.LazyPath.cache_root, .{});
    return run;
}

fn apply(b: *std.Build, step: *std.Build.Step, options: Options, seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void), modules: *std.AutoHashMapUnmanaged(*std.Build.Module, void)) void {
    const entry = seen.getOrPut(b.allocator, step) catch @panic("OOM");
    if (entry.found_existing) return;
    if (step.cast(std.Build.Step.Compile)) |artifact| {
        if (!artifact.kind.isTest()) return;
        // Zig's native fuzz rebuild preserves this configured backend. On
        // x86_64 the self-hosted backend can produce a zero-PC coverage file.
        artifact.use_llvm = true;
        for (artifact.root_module.getGraph().modules) |module| {
            const applied = modules.getOrPut(b.allocator, module) catch @panic("OOM");
            if (applied.found_existing) continue;
            // Safety is Zig's Debug/ReleaseSafe default. Explicit measured source
            // loops can still use @setRuntimeSafety(false); glint checks reasons.
            // A module with no mode of its own takes its artifact's and keeps
            // doing so: the test runner's modules among them, and Zig gives
            // each mode its own `builtin`, so a runner module raised apart from
            // the root sees no tests to run.
            if (module.optimize) |mode| if (mode != .debug) {
                module.optimize = .safe;
            };
            if (options.tsan) {
                const target = module.resolved_target orelse artifact.root_module.resolved_target.?;
                if (!sanitized(target.result)) {
                    step.dependOn(&b.addFail("hardened-tsan: test module is not x86_64 or aarch64 Linux or macOS").step);
                    continue;
                }
                module.sanitize_thread = true;
                module.link_libc = true;
                artifact.use_llvm = true;
            }
        }
    }
    for (step.dependencies.items) |dep| apply(b, dep, options, seen, modules);
}

/// A fuzzing session's build (`-Dci-fuzzing`): every test that `roots` build is built with LLVM.
/// Zig's fuzzer reads a test's coverage from the PCs its instrumentation lists, and the
/// self-hosted x86_64 backend lists none: the fuzzer stops on an empty coverage file
/// (uplink's run 43494285972). A fuzzing build that `--fuzz` rebuilds keeps the backend.
/// `roots` are the tests' step and the step fuzzed, last, whose test binaries run once each
/// (`oneRunEach`). `instrumented`: each test's root module is built as `--fuzz` rebuilds it
/// (`Options.fuzz_instrumented`), a compile apart's alone, as such a test fails run plainly.
pub fn fuzzing(b: *std.Build, roots: []const *std.Build.Step, instrumented: bool) void {
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    for (roots) |step| llvm(b, step, &seen, instrumented);
    oneRunEach(b, roots[roots.len - 1]);
}

/// A fuzzing session's build (`-Dci-fuzzing`, the fuzz job's and hardened-fuzz's, each pass):
/// each test binary under `roots` compiles only the tests the session runs, `names` (the
/// configure-time scan's, `fuzz.scanned`: those whose own body calls `std.testing.fuzz` or
/// shakedown's `check`), as Zig's test filters, so the rest are never analysed or built. relic's
/// ReleaseSafe build of its whole suite took 391 s and 14 GiB, of its 89 property tests 167 s and
/// 7 GiB, and its hosted hardened-fuzz compile ran out at 19 minutes. A filter matches a test
/// whose name holds it, so a test named alike compiles too, and the runner skips it as before
/// (`fuzz_only`). The scan's names replace a binary's own filters: a package's filters split its
/// suite between binaries (relic's two parts), which a fuzzing session runs whole, and kept, they
/// left relic's whole suite compiling. A filter the command line gives (`-Dtest-filter`) narrows
/// the session instead: each binary takes it, and the runner fuzzes the scanned tests it matches
/// alone. Binaries alike but for their name and filters then compile the same tests, and one alone
/// is built and run (`collapse`), the fuzzed step's (`roots`' last) before the tests'. With no
/// such test found, none is filtered.
pub fn fuzzFilters(b: *std.Build, roots: []const *std.Build.Step, names: []const []const u8) void {
    if (names.len == 0) return;
    const filters = commandFilters(b) orelse names;
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    for (roots) |step| filterTests(b, step, &seen, filters);
    var walked: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    var first: std.StringHashMapUnmanaged(*std.Build.Step.Compile) = .empty;
    // The fuzzed step's binaries are kept: cloak's `parser-fuzz` runs one alike to its tests', and
    // the session runs that step alone.
    var index = roots.len;
    while (index > 0) {
        index -= 1;
        collapse(b, roots[index], &walked, &first);
    }
}

/// The option a package's tests are selected by on the command line, the family's.
pub const test_filter_option = "test-filter";

/// The test filters the command line gives (`-Dtest-filter`), null where it gives none.
fn commandFilters(b: *std.Build) ?[]const []const u8 {
    const value = b.user_input_options.get(test_filter_option) orelse return null;
    return switch (value) {
        .scalar => |text| b.allocator.dupe([]const u8, &.{text}) catch @panic("OOM"),
        .list => |list| if (list.items.len == 0) null else list.items,
        else => null,
    };
}

fn filterTests(b: *std.Build, step: *std.Build.Step, seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void), names: []const []const u8) void {
    const entry = seen.getOrPut(b.allocator, step) catch @panic("OOM");
    if (entry.found_existing) return;
    if (step.cast(std.Build.Step.Compile)) |artifact| if (artifact.kind.isTest()) {
        artifact.filters = b.allocator.dupe([]const u8, names) catch @panic("OOM");
    };
    for (step.dependencies.items) |dep| filterTests(b, dep, seen, names);
}

/// Each run under `step` of a test binary alike to one an earlier run took (`alike`) taken out
/// of the steps that depend on it: relic's two parts, one root module made twice, are one build
/// once the scan's names are both filters.
fn collapse(b: *std.Build, step: *std.Build.Step, walked: *std.AutoHashMapUnmanaged(*std.Build.Step, void), first: *std.StringHashMapUnmanaged(*std.Build.Step.Compile)) void {
    const entry = walked.getOrPut(b.allocator, step) catch @panic("OOM");
    if (entry.found_existing) return;
    var index: usize = 0;
    while (index < step.dependencies.items.len) {
        const dep = step.dependencies.items[index];
        const artifact = if (dep.cast(std.Build.Step.Run)) |run| run.producer else null;
        if (artifact) |made| if (made.kind.isTest()) if (alike(b, made)) |key| {
            const kept = first.getOrPut(b.allocator, key) catch @panic("OOM");
            if (!kept.found_existing) kept.value_ptr.* = made else if (kept.value_ptr.* != made) {
                _ = step.dependencies.orderedRemove(index);
                continue;
            }
        };
        collapse(b, dep, walked, first);
        index += 1;
    }
}

/// What makes two test binaries build the same, under one set of filters: their kind, root source,
/// target, mode and each import's name and root source. Null for one whose root is no file of a
/// package's, which is never taken for another.
fn alike(b: *std.Build, artifact: *std.Build.Step.Compile) ?[]const u8 {
    const module = artifact.root_module;
    var key: std.Io.Writer.Allocating = .init(b.allocator);
    const out = &key.writer;
    const target = module.resolved_target orelse return null;
    out.print("{t} {s} {s} {t} {?}\x00", .{ artifact.kind, target.result.zigTriple(b.allocator) catch @panic("OOM"), target.result.cpu.model.name, module.optimize orelse .debug, artifact.use_llvm }) catch @panic("OOM");
    if (!source(out, module.root_source_file orelse return null)) return null;
    for (module.import_table.keys(), module.import_table.values()) |name, imported| {
        out.print("\x00{s}=", .{name}) catch @panic("OOM");
        if (!source(out, imported.root_source_file orelse return null)) return null;
    }
    return key.written();
}

/// `path` written to `out` as it names one file, where it does: false for a path no file of a
/// package's names.
fn source(out: *std.Io.Writer, path: std.Build.LazyPath) bool {
    switch (path) {
        .src_path => |given| out.print("src {x} {s}", .{ @intFromPtr(given.owner), given.sub_path }) catch @panic("OOM"),
        .generated => |given| out.print("generated {d} {d} {s}", .{ @backingInt(given.index), given.up, given.sub_path }) catch @panic("OOM"),
        .dependency => |given| out.print("dependency {x} {s}", .{ @intFromPtr(given.dependency), given.sub_path }) catch @panic("OOM"),
        else => return false,
    }
    return true;
}

/// A fuzzing session's build reaches each test binary through one run under `fuzzed`, the step
/// the session runs. Zig 0.17's fuzzer rebuilds every run's binary at once (`Fuzz.init`), and
/// two runs of one binary rebuild one executable side by side: two passed silently while the
/// fuzzer aborted, and conduit's campaign ended in "reached unreachable code" with the parts
/// `-Dci-parts` made of one test binary under its fuzz step. A binary run more than once is named, and the step fails
/// before the campaign starts.
fn oneRunEach(b: *std.Build, fuzzed: *std.Build.Step) void {
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    var runs: std.array_hash_map.Auto(*std.Build.Step.Compile, usize) = .empty;
    countRuns(b, fuzzed, &seen, &runs);
    for (runs.keys(), runs.values()) |artifact, count| if (count > 1) {
        fuzzed.dependOn(&b.addFail(b.fmt("fuzzing: the test binary {s} has {d} runs under {s}, and Zig 0.17's fuzzer rebuilds each run's binary at once, racing on one binary's two: run it once", .{ artifact.name, count, fuzzed.name })).step);
    };
}

fn countRuns(b: *std.Build, step: *std.Build.Step, seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void), runs: *std.array_hash_map.Auto(*std.Build.Step.Compile, usize)) void {
    const entry = seen.getOrPut(b.allocator, step) catch @panic("OOM");
    if (entry.found_existing) return;
    if (step.cast(std.Build.Step.Run)) |run| if (run.argv.items.len > 0 and run.argv.items[0] == .artifact and run.argv.items[0].artifact.artifact.kind == .@"test") {
        const count = runs.getOrPut(b.allocator, run.argv.items[0].artifact.artifact) catch @panic("OOM");
        count.value_ptr.* = if (count.found_existing) count.value_ptr.* + 1 else 1;
    };
    for (step.dependencies.items) |dep| countRuns(b, dep, seen, runs);
}

fn llvm(b: *std.Build, step: *std.Build.Step, seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void), instrumented: bool) void {
    const entry = seen.getOrPut(b.allocator, step) catch @panic("OOM");
    if (entry.found_existing) return;
    if (step.cast(std.Build.Step.Compile)) |artifact| if (artifact.kind.isTest()) {
        artifact.use_llvm = true;
        if (instrumented) artifact.root_module.fuzz = true;
    };
    for (step.dependencies.items) |dep| llvm(b, dep, seen, instrumented);
}

pub fn forward(b: *std.Build, run: *std.Build.Step.Run) void {
    for (forwarded(b) orelse {
        run.step.dependOn(&b.addFail("hardened: unsupported non-CLI configuration option").step);
        return;
    }) |arg| run.addArg(arg);
}

/// What a build run again for the profile's runs is given of this one's (`forward`): each option
/// as it was given but the profile's own, which each run sets as it needs, and a compile apart's
/// jobs. Null where an option is no command line's.
pub fn forwarded(b: *std.Build) ?[]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (b.user_input_options.keys(), b.user_input_options.values()) |name, value| {
        var control = false;
        for ([_][]const u8{ "ci-hardened", "ci-tsan", "ci-fuzzing", "ci-coverage", "ci-lint", "ci-bench-smoke", instrumented_option }) |key| if (std.mem.eql(u8, name, key)) {
            control = true;
        };
        if (control) continue;
        switch (value) {
            .flag => out.append(b.allocator, b.fmt("-D{s}", .{name})) catch @panic("OOM"),
            .scalar => |text| out.append(b.allocator, b.fmt("-D{s}={s}", .{ name, text })) catch @panic("OOM"),
            .list => |list| for (list.items) |text| out.append(b.allocator, b.fmt("-D{s}={s}", .{ name, text })) catch @panic("OOM"),
            else => return null,
        }
    }
    // The build run again compiles apart as this one does, in the same order, and needs its jobs.
    if (b.user_input_options.get("ci-compile-only")) |value| if (value == .scalar) {
        if (compiling.jobsFor(b.fmt("-Dci-compile-only={s}", .{value.scalar}))) |jobs| out.append(b.allocator, jobs) catch @panic("OOM");
    };
    return out.items;
}

/// Whether a test that `step` builds is built with ThreadSanitizer, whoever
/// asked for it: this profile's `-Dci-tsan`, or a package's own option that
/// sets a module's `sanitize_thread`. What a test's bound scales by.
pub fn sanitizesThreads(b: *std.Build, step: *std.Build.Step, seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void)) bool {
    const entry = seen.getOrPut(b.allocator, step) catch @panic("OOM");
    if (entry.found_existing) return false;
    if (step.cast(std.Build.Step.Compile)) |artifact| if (artifact.kind.isTest()) {
        var modules: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
        if (modulesSanitize(b, artifact.root_module, &modules)) return true;
    };
    for (step.dependencies.items) |dep| if (sanitizesThreads(b, dep, seen)) return true;
    return false;
}

/// Whether `module` or one it imports sets `sanitize_thread`. Walked by
/// hand: `Module.getGraph` keeps the graph it makes, and asked this early,
/// before preflight's runner imports are added, it would keep one without
/// them.
fn modulesSanitize(b: *std.Build, module: *std.Build.Module, seen: *std.AutoHashMapUnmanaged(*std.Build.Module, void)) bool {
    const entry = seen.getOrPut(b.allocator, module) catch @panic("OOM");
    if (entry.found_existing) return false;
    if (module.sanitize_thread orelse false) return true;
    for (module.import_table.values()) |imported| if (modulesSanitize(b, imported, seen)) return true;
    return false;
}

fn executesTests(b: *std.Build, step: *std.Build.Step, seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void)) bool {
    const entry = seen.getOrPut(b.allocator, step) catch @panic("OOM");
    if (entry.found_existing) return false;
    if (step.cast(std.Build.Step.Run)) |run| {
        if (run.argv.items.len > 0 and run.argv.items[0] == .artifact and run.argv.items[0].artifact.artifact.kind == .@"test") return true;
    }
    for (step.dependencies.items) |dep| if (executesTests(b, dep, seen)) return true;
    return false;
}
