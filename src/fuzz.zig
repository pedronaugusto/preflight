//! Continuous fuzzing, off the landing path: the `fuzz` step runs
//! shakedown's runner over the package's `check` properties, and `ci-fuzz`,
//! the nightly tier's fuzz job and the dispatched fuzz tier's, runs it for a budget of minutes (`budget.zig`).
//! The fuzzing, the corpora kept outside the package and the shrinking of what
//! it finds are shakedown's; this wires the steps, as `bench` wires measuring.
const std = @import("std");
const configure = @import("configure.zig");
const hardened = @import("hardened.zig");
const Tool = @import("tool.zig").Tool;
const tool_option = @import("tool.zig").option;
const fuzz_calls = @import("fuzz/calls.zig");

/// `named`: the package named the step, and so must declare shakedown; else a package that
/// declares none has no `fuzz` step, as it has no properties, and no `ci-fuzz`, so the planner
/// gives it no fuzz job; and where `step` is the package's tests, the steps fuzz its own
/// property tests alone (`properties`). A package with none yet has a fuzz job with nothing to
/// run, which the lint says each time. `tool` is preflight's program, which runs the fuzzer and
/// spends the fuzz job's budget.
pub fn add(b: *std.Build, package: *std.Build, tests: *std.Build.Step, step: []const u8, named: bool, tool: Tool, compile_only: bool) void {
    if (!configure.declares(b, "shakedown")) {
        if (!named) return;
        tests.dependOn(&b.addFail("addCi .fuzz_step: the fuzzer is shakedown's, as are the properties it fuzzes; declare shakedown: a dev dependency with bay, else a lazy one").step);
        return;
    }
    // The package's own property tests, where it names no step and the hardened run fuzzes its tests.
    const fuzzed = if (named) step else properties(b, package, tests, step) orelse {
        // Asked for by name, it fails by name; the job waits for the first property.
        configure.claim(b, "fuzz", fuzz_about).dependOn(&b.top_level_steps.get(configure.properties_step).?.step); // safe: `properties` made the step
        _ = configure.claim(b, "ci-fuzz", job_about);
        return;
    };
    const dep = configure.lazy(b, "shakedown", .{ .target = b.graph.host, .optimize = .safe }) orelse return;
    const fuzzer = dep.artifact("shakedown-fuzz");
    // Through preflight's program, which gives the fuzzer's builds this one's jobs (`outer.zig`).
    const run = tool.run(b);
    run.addArgs(&.{ "fuzz-budget", "--once", "--" });
    run.addArtifactArg2(fuzzer, .{});
    run.addArg("--package");
    run.addDirectoryArg2(package.path("."), .{});
    // The runner builds the step itself, as this same build: `bay dev` under bay, else zig build.
    if (configure.bay(b, package)) |bay| run.addArgs(&.{ "--bay", bay }) else run.addArgs(&.{ "--zig", b.graph.zig_exe });
    run.addArgs(&.{ "--step", fuzzed });
    // A fuzzing build, asked for by name: its tests are built as the fuzzer reads them.
    run.addArgs(&.{ "--build-arg", "-Dci-fuzzing=true" });
    switch (tool) {
        .compiled => tool.hand(run, &.{"--build-arg"}),
        .prebuilt => |path| run.addArgs(&.{ "--build-arg", b.fmt("-D{s}={s}", .{ tool_option, path }) }),
    }
    run.addPassthruArgs();
    run.has_side_effects = true;
    configure.claim(b, "fuzz", fuzz_about).dependOn(&run.step);
    // The fuzz job: the same properties for the job's minutes, in the package's store, the
    // tests alone where the step is the package's tests (the source checks are their own job's).
    // A compile apart (`-Dci-compile-only`) builds what the sessions build and fuzzes nothing
    // (`budget.compile`), its builds compiling only as this one.
    const job = tool.run(b);
    job.addArgs(if (compile_only) &.{ "fuzz-budget", "--compile-only", "--" } else &.{ "fuzz-budget", "--" });
    job.addArtifactArg2(fuzzer, .{});
    job.addArg("--package");
    job.addDirectoryArg2(package.path("."), .{});
    if (configure.bay(b, package)) |bay| job.addArgs(&.{ "--bay", bay }) else job.addArgs(&.{ "--zig", b.graph.zig_exe });
    job.addArgs(&.{ "--step", hardened.testsAlone(b, tests, fuzzed), "--build-arg", "-Dci-fuzzing=true" });
    // Each session's build is given this one's options, as the hardened campaign's is: the
    // CPU a compile apart builds for (`-Dcpu`) among them, and its `-Dci-compile-only`.
    if (hardened.forwarded(b)) |given| {
        for (given) |arg| job.addArgs(&.{ "--build-arg", arg });
    } else job.step.dependOn(&b.addFail("ci-fuzz: unsupported non-CLI configuration option").step);
    if (!compile_only) tool.hand(job, &.{"--build-arg"});
    job.setCwd(package.path("."));
    job.has_side_effects = true;
    configure.claim(b, "ci-fuzz", job_about).dependOn(&job.step);
}

/// The step the fuzz steps fuzz when the package names none and `name` is its tests: its own
/// property tests, the runs of the test binaries `tests` reaches that the package builds and
/// whose modules import shakedown, in whose `check` the properties are written, and no other
/// run. A session of Zig's fuzzer runs again every Run step its step reaches, a generator's
/// or a fixture's as much as a test's: fuzzing the tests' whole graph had each session run
/// all of it, and two of hull's table generators wrote one output path (hull 7623e71, which
/// named a step of its own until this). Any other step, as named. Null where the package has
/// no such run yet, as one that has just declared shakedown: the fuzz job and the hardened
/// campaign (`hardened.zig`), which share the one step, then have nothing to run, the lint
/// reports it (`nothingFuzzed` in `main.zig`), and the step itself fails by name.
pub fn properties(b: *std.Build, package: *std.Build, tests: *std.Build.Step, name: []const u8) ?[]const u8 {
    const top = b.top_level_steps.get(name) orelse return name;
    if (&top.step != tests) return name;
    if (properties_of) |made| if (made.b == b) return if (made.found) configure.properties_step else null;
    const step = configure.claim(b, configure.properties_step, "The package's own property tests alone, which the fuzz steps fuzz: the runs of the tests' binaries that import shakedown, and no other run");
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    const found = collect(b, package, tests, step, &seen);
    properties_of = .{ .b = b, .found = found };
    if (found) return configure.properties_step;
    step.dependOn(&b.addFail(no_property).step);
    return null;
}

/// The step the hardened campaign fuzzes, of the profile's `fuzz_step`: what the fuzz job does
/// (`properties`), where it is the tests and the package declares shakedown, the one step both
/// fuzz; else the step as named; null for none, and where the package has no property yet.
pub fn campaign(b: *std.Build, package: *std.Build, tests: *std.Build.Step, fuzz_step: ?[]const u8) ?[]const u8 {
    const name = fuzz_step orelse return null;
    return if (configure.declares(b, "shakedown")) properties(b, package, tests, name) else name;
}

/// The build whose property tests' step `properties` made, and whether it found any: the
/// configuring thread's own, as the build graph it configures is.
threadlocal var properties_of: ?struct { b: *std.Build, found: bool } = null;

/// Adds to each step a fuzzing session's build may be asked for, the tests (`ci-test`) and those
/// of `names`, a run of `tool` once all else it holds passed, which says so to whoever judges
/// the session (`checks/fuzzed.zig`'s `Began`). Under `--fuzz` Zig starts the fuzzers whatever
/// failed before them, a test or a compile, and fails the build only once they end, which a
/// session ended at its deadline never reaches.
pub fn sayBegan(b: *std.Build, tests: *std.Build.Step, names: []const []const u8, tool: Tool) void {
    var done: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    done.put(b.allocator, tests, {}) catch @panic("OOM");
    sayPassed(b, tests, "ci-test", tool);
    for (names) |name| {
        const top = b.top_level_steps.get(name) orelse continue;
        if ((done.getOrPut(b.allocator, &top.step) catch @panic("OOM")).found_existing) continue;
        sayPassed(b, &top.step, name, tool);
    }
}

fn sayPassed(b: *std.Build, step: *std.Build.Step, name: []const u8, tool: Tool) void {
    const said = tool.run(b);
    said.addArgs(&.{ "fuzz-began", name });
    said.has_side_effects = true;
    for (step.dependencies.items) |dependency| said.step.dependOn(dependency);
    step.dependOn(&said.step);
}

/// What that step fails with, and the lint reports, in a package that declares shakedown and has
/// no property.
const no_property = "ci-properties: nothing is fuzzed yet: no test binary the tests run imports shakedown, in whose `check` a property is written; the fuzz job and the hardened campaign fuzz the first one from the day it is there. Fuzz tests written without shakedown are fuzzed by the step that runs them (addCi .fuzz_step, .hardened's fuzz_step)";

const fuzz_about = "Fuzz the check properties off the landing path, corpora and findings outside the package: -- --limit 10M --sessions 1 --store ~/shakedown-fuzz --filter <test>";
const job_about = "The fuzz job: the check properties fuzzed for ci/workflow.json's fuzz_minutes (PREFLIGHT_FUZZ_MINUTES), failing on the first finding with its shrunk tape; corpora and findings in .zig-cache/preflight-fuzz";

/// Sets `into` on each run of a property test that `step` reaches; whether any was found.
fn collect(b: *std.Build, package: *std.Build, step: *std.Build.Step, into: *std.Build.Step, seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void)) bool {
    if ((seen.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) return false;
    if (step.cast(std.Build.Step.Run)) |run| if (run.argv.items.len != 0 and run.argv.items[0] == .artifact) {
        const artifact = run.argv.items[0].artifact.artifact;
        const own = artifact.root_module.owner == b or artifact.root_module.owner == package;
        if (artifact.kind.isTest() and own and importsShakedown(b, artifact.root_module)) {
            into.dependOn(step);
            return true;
        }
    };
    var found = false;
    for (step.dependencies.items) |dependency| found = collect(b, package, dependency, into, seen) or found;
    return found;
}

/// Whether `root`'s module graph imports shakedown, by the name a package imports it with.
fn importsShakedown(b: *std.Build, root: *std.Build.Module) bool {
    var graph: std.array_hash_map.Auto(*std.Build.Module, void) = .empty;
    graph.put(b.allocator, root, {}) catch @panic("OOM");
    var next: usize = 0;
    while (next < graph.count()) : (next += 1) {
        const module = graph.keys()[next];
        if (module.import_table.contains("shakedown")) return true;
        for (module.import_table.values()) |imported| graph.put(b.allocator, imported, {}) catch @panic("OOM");
    }
    return false;
}

/// The tests a fuzzing build's first pass runs, by the names their compiled tests end with
/// (`fuzz_calls.qualified`): those of the package's own Zig files whose own body calls
/// `std.testing.fuzz` or shakedown's `check`, read from the files' syntax as the build
/// configures (`fuzz_calls.tests`). Zig's `--fuzz` runs every test of each binary once before it
/// fuzzes, to find the fuzz tests: relic's whole ReleaseSafe suite (136 s to 816 s) ran first and
/// left the campaign's deadline no time for an input. The runner reports
/// the rest skipped (`runner.zig`); a call the scan cannot see, in a helper, the lint refuses
/// (`checks/fuzz.zig`). Every file and directory read is declared to the configuration cache.
pub fn scanned(b: *std.Build, package: *std.Build) []const []const u8 {
    const io = b.graph.io;
    var root = package.root.openDir(io, ".", .{ .iterate = true }) catch |err| std.debug.panic("fuzz scan: {f}: {t}", .{ package.root, err });
    defer root.close(io);
    var walker = root.walkSelectively(b.allocator) catch @panic("OOM");
    defer walker.deinit();
    b.dependOnDirectoryContents(package.path("."));
    var names: std.ArrayList([]const u8) = .empty;
    while (walker.next(io) catch |err| std.debug.panic("fuzz scan: {f}: {t}", .{ package.root, err })) |entry| switch (entry.kind) {
        .directory => if (!configure.generated(entry.basename)) {
            b.dependOnDirectoryContents(package.path(entry.path));
            walker.enter(io, entry) catch |err| std.debug.panic("fuzz scan: {s}: {t}", .{ entry.path, err });
        },
        .file => if (std.mem.endsWith(u8, entry.basename, ".zig")) {
            const sub_path = b.graph.dupeString(entry.path);
            b.dependOnFileContents(package.path(sub_path));
            const text = root.readFileAllocOptions(io, sub_path, b.allocator, .unlimited, .of(u8), 0) catch |err| std.debug.panic("fuzz scan: {s}: {t}", .{ sub_path, err });
            // Only a file that names either call can make one.
            if (std.mem.find(u8, text, "fuzz") == null and std.mem.find(u8, text, "check") == null) continue;
            var tree = std.zig.Ast.parse(b.allocator, text, .{ .mode = .zig }) catch @panic("OOM");
            for (fuzz_calls.tests(b.allocator, tree) catch @panic("OOM")) |n| names.append(b.allocator, fuzz_calls.qualified(b.allocator, n) catch @panic("OOM")) catch @panic("OOM");
            tree.deinit(b.allocator);
        },
        else => {},
    };
    return names.items;
}
