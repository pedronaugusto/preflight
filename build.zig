const std = @import("std");
const ci = @import("src/build.zig");
const vm = @import("src/vm.zig");
/// Adds preflight's gate to a build, over a package: from `dev` with bay, or from `build`.
pub const addCi = ci.addCi;
/// What `addCi` checks and how its tests run.
pub const Config = ci.Config;
/// The benchmarks `addCi` builds, runs and smoke-tests.
pub const Bench = ci.Bench;
/// Opt-in native safety, fuzzer and ThreadSanitizer checks.
pub const Hardened = ci.Hardened;
/// The watchdog's bound on one test: the default, another with its reason, or none.
pub const TestTimeout = ci.TestTimeout;
/// Builds, tests and runs a repository check program as one step.
pub const addCheck = ci.addCheck;
/// Adds `check-consumer`: a project that depends on the package with nothing fetched.
pub const addConsumerCheck = ci.consumer.add;
/// What `addConsumerCheck` builds.
pub const ConsumerOptions = ci.consumer.Options;
/// Assembles a build nested in the package under the cache, its manifest written from the
/// package's own pins, and runs it.
pub const addNestedBuild = ci.nested.add;
/// What `addNestedBuild` assembles and runs.
pub const NestedBuild = ci.nested.Options;

/// What a package that depends on preflight, and the hosted runner, build: the
/// preflight program, built from gantry and glint, and the commands the runner
/// calls in the repository it checks. preflight's own tests and gate are `dev`'s.
pub fn build(b: *std.Build) void {
    // Declared before the lazy gantry can end the script, so the first
    // pass on an empty package cache accepts it.
    const repo_root = b.option([]const u8, "repo-root", "Repository checked by the hosted runner");
    // The runners `toolchain` builds for, which the planner lists beside the tier's matrix
    // (`<tier>-runners` in the caller): declared here for the same reason, as the hosted
    // toolchain job's first pass on an empty package cache ends before `addToolchain`.
    const toolchain_runners = b.option([]const u8, "toolchain-runners", "The runners to build the checks and bay for, space-separated (linux linux-arm macos windows windows-arm); every one when not given") orelse "";
    // A package that depends on preflight builds nothing of it here: its gate
    // installs the tools through addCi.
    if (b.pkg_hash.len != 0) return;
    // The hosted runner's preflight of this commit (`-Dci-checks`), which the runner's commands
    // run in place of the program compiled here; unset, as at hand, the build compiles it.
    const controls = ci.declareCiOptions(b);
    // Fetched only by a build that asks for the machine.
    if (b.option(bool, "vm-freebsd-probe", "Add vm-freebsd-probe: run the FreeBSD test machine's own tests on it (qemu-system-x86_64 and KVM on a Linux host)") orelse false) {
        const probe = b.step("vm-freebsd-probe", "Run the FreeBSD test machine's own tests on it, through -Dci-vm's path");
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/vm/freebsd/probe_test.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .freebsd }),
            .link_libc = true,
        }) });
        probe.dependOn(&b.addRunArtifact(tests).step);
        const machine_tool = program(b, b, ci.ciTarget(b)) orelse return;
        vm.add(b, probe, b, b, .{ .compiled = machine_tool }, b.graph.host, &.{});
    }
    if (controls.checks) |path| {
        if (!addToolchain(b, toolchain_runners)) return;
        return addCommands(b, .{ .prebuilt = path }, repo_root orelse ".");
    }
    const executable = program(b, b, ci.ciTarget(b)) orelse return;
    b.installArtifact(executable);
    if (!addToolchain(b, toolchain_runners)) return;
    addCommands(b, .{ .compiled = executable }, repo_root orelse ".");
}

/// preflight's development: the regression suites, which take shakedown's test
/// doubles, and preflight's gate over its own sources with the checks it ships.
pub fn dev(b: *std.Build, _: type) void {
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this") orelse &.{};
    const package = b.dependency("preflight", .{}).builder;
    const target = ci.ciTarget(b);
    const gantry_dep = package.dependencyLazy("gantry", .{ .target = target, .optimize = .debug }) catch return pending(b);
    const gantry = ci.dependencyModule(gantry_dep, "gantry") orelse return pending(b);
    const gantry_zig = ci.dependencyModule(gantry_dep, "gantry.zig") orelse return pending(b);
    // Code rules are glint's; the checks import it as a library. A module that
    // sets no optimize mode takes its importer's, so the tests, which build
    // aegis in Debug for themselves, take glint in Debug and share it.
    const glint = (package.dependencyLazy("glint", .{ .target = target, .optimize = .debug }) catch return pending(b)).module("glint");
    // The command line's tests hold the forms the build and the workflows call it with.
    const ensign = (package.dependencyLazy("ensign", .{ .target = target, .optimize = .debug }) catch return pending(b)).module("ensign");
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = .debug }).module("shakedown");
    // preflight's own aegis: bay selects one for the whole graph.
    const aegis = package.dependency("aegis", .{ .target = target, .optimize = .debug }).module("aegis");
    const test_step = b.step("test", "Run the shared check regression suite");
    // The integration tests run fixture packages the way their authors do: through bay; and
    // the checks read CHANGELOG.md with bay's reader of it.
    const bay = package.dependencyLazy("bay", .{ .optimize = .safe }) catch return pending(b);
    // The hosted runner's preflight and bay of this commit (`-Dci-checks`, `-Dci-bay`), which the
    // tests, the warm runs and every fixture's build take in place of compiling them: then a
    // shard spends its minutes on its tests. Unset, as at hand, the build compiles them.
    const held_checks = ci.prebuilt(b, ci.prebuilt_checks);
    const held_bay = ci.prebuilt(b, ci.prebuilt_bay);
    const bay_program: std.Build.LazyPath = if (held_bay) |path| .{ .cwd_relative = path } else bay.artifact("bay").getEmittedBin();
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = package.path("src/checks.zig"),
        .target = target,
        .optimize = .debug,
        .imports = &.{ .{ .name = "gantry", .module = gantry }, .{ .name = "gantry.zig", .module = gantry_zig }, .{ .name = "glint", .module = glint }, .{ .name = "ensign", .module = ensign }, .{ .name = "shakedown", .module = shakedown }, .{ .name = "changelog", .module = bay.module("changelog") }, .{ .name = "aegis", .module = aegis } },
    }), .filters = test_filters });
    const options = b.addOptions();
    options.addOptionPathUntracked("root", package.path("."));
    options.addOptionPathUntracked("zig_std", b.graph.path(.zig_lib, "std"));
    // The run's global Zig cache, for a test whose `HOME` is a directory of its own: Zig finds its
    // global cache under `HOME`, which would leave the test's builds one that is empty.
    options.addOptionPathUntracked("zig_global_cache", b.graph.path(.global_cache, "."));
    options.addOptionPath("bay", bay_program);
    // The gate's tests run the preflight program as its user does, and the facts' tests a
    // stand-in for a bay that cannot locate the development build.
    const executable = program(b, package, target) orelse return;
    options.addOptionPath("preflight", if (held_checks) |path| .{ .cwd_relative = path } else executable.getEmittedBin());
    // What a fixture's build is handed (`-Dci-checks`), where the run holds it.
    options.addOption(?[]const u8, "checks", held_checks);
    const fake = b.addExecutable(.{ .name = "bay", .root_module = b.createModule(.{ .root_source_file = package.path("src/testing/bay.zig"), .target = target, .optimize = .debug }) });
    options.addOptionPath("fake_bay", fake.getEmittedBin());
    // The bound's tests run its program as the build puts it before a run: Debug, as there.
    const bound = b.addExecutable(.{ .name = "preflight-bound", .root_module = b.createModule(.{ .root_source_file = package.path("src/bound.zig"), .target = target, .optimize = .debug }) });
    options.addOptionPath("bound", bound.getEmittedBin());
    // The fetch tests run the Zig the build runs, as the consumer check does.
    options.addOption([]const u8, "zig", b.graph.zig_exe);
    // The sample as every fixture takes it (src/testing/fixture_shape.zig), written before the
    // suite at one place, which each fixture copies and the ThreadSanitizer warm run builds.
    const fixture_shape = package.path(".zig-cache/fixtures/shape");
    options.addOptionPathUntracked("fixture_shape", fixture_shape);
    const shape = b.addRunArtifact(b.addExecutable(.{ .name = "preflight-fixture-shape", .root_module = b.createModule(.{ .root_source_file = package.path("src/testing/fixture_shape.zig"), .target = target, .optimize = .debug }) }));
    shape.step.name = "shape the fixtures' sample";
    shape.addDirectoryArg2(package.path("sample"), .{});
    shape.addDirectoryArg2(fixture_shape, .{});
    shape.addDirectoryArg2(package.path("."), .{});
    shape.has_side_effects = true;
    shape.expectExitCode(0);
    // The package developed with bay that the warm run below writes and builds, at one place.
    const developed = package.path(".zig-cache/fixtures/developed");
    options.addOptionPathUntracked("developed", developed);
    tests.root_module.addOptions("test_options", options);
    // The gate below gives every test here preflight's runner, as it does a
    // consumer's tests: the order module's and the watchdog's tests import
    // them as the runner does, so they run under it too.
    const suite_run = b.addRunArtifact(tests);
    // The integration tests build fixture packages, a heavy leg the nightly tier runs, as it
    // runs riscv64 and FreeBSD: a run without them (the release tier's, the ci tier's smoke)
    // leaves out their tests and the warm runs below, which took most of a ci run's ten minutes
    // before any test ran (push run 46035883604).
    const fixtures = b.option(bool, "fixtures", "Run the integration tests, which build fixture packages, and warm their fixtures first; false leaves both out (the release tier's run)") orelse true;
    options.addOption(bool, "fixture_tests", fixtures);
    // The fixtures' builds share one cache (integration.zig's fixtureCache), and the first lint
    // in it compiles preflight's checks, runner and tools from cold: here, before any test's
    // watchdog, by the sample's own lint, where it was the cost of whichever test met it first
    // (preflight's own suite on Windows, release run 44384954419, past its 300 s).
    const warm = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "--cache-dir" });
    // Named for its bound (`run_bounds` below): Zig names a command's run by its path.
    warm.step.name = "warm the fixtures' cache";
    warm.addDirectoryArg2(package.path(".zig-cache/fixtures"), .{});
    warm.addArg("lint");
    // And the consumers' global cache (consumer.zig's), where a cold consumer build spends
    // most of its time, by the sample's own consumer check: an integration test's consumer
    // builds then compile their own programs alone.
    warm.addArg("check-consumer");
    if (held_checks) |path| warm.addArg(b.fmt("-D{s}={s}", .{ ci.prebuilt_checks, path }));
    warm.setCwd(package.path("sample"));
    warm.expectExitCode(0);
    if (fixtures) suite_run.step.dependOn(&warm.step);
    if (fixtures) suite_run.step.dependOn(&shape.step);
    // And the package build's program, which the hosted runner's tests build (`--build-file`
    // this build.zig, as the runner does): another executable than the gate's
    // `preflight-checks`, so the sample's lint leaves it cold, and its compile (3.5 min at load
    // 51) fell inside the bound of whichever test met it first while the others waited on it.
    // Installed under the cache, where nothing reads it.
    const warm_program = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "--cache-dir" });
    warm_program.step.name = "warm the fixtures' cache with the program";
    warm_program.addDirectoryArg2(package.path(".zig-cache/fixtures"), .{});
    warm_program.addArg("--build-file");
    warm_program.addFileArg2(package.path("build.zig"), .{});
    warm_program.addArg("--prefix");
    warm_program.addDirectoryArg2(package.path(".zig-cache/fixtures/program"), .{});
    warm_program.setCwd(package.path("sample"));
    warm_program.expectExitCode(0);
    // A run that holds the program builds none: the tests that build the package take it.
    const program_warmed = fixtures and held_checks == null;
    if (program_warmed) suite_run.step.dependOn(&warm_program.step);
    // And a package developed with bay (`src/testing/developed.zig`), which its integration test
    // runs: a development build compiles from a root of its own, where Zig keys the packages
    // unpacked beside the package by their full paths, so the test's package, made afresh in a
    // temporary directory, compiled preflight's checks, its build runner and the benchmarks from
    // cold inside its bound (200 to 290 s at rest; past 300 s under load). Written at one place
    // and built here, the test finds them compiled.
    const warm_developed = b.addRunArtifact(b.addExecutable(.{ .name = "preflight-developed", .root_module = b.createModule(.{ .root_source_file = package.path("src/testing/developed.zig"), .target = target, .optimize = .debug }) }));
    warm_developed.step.name = "warm the fixtures' cache with a package developed with bay";
    warm_developed.addDirectoryArg2(developed, .{});
    warm_developed.addDirectoryArg2(package.path("."), .{});
    warm_developed.addFileArg2(bay_program, .{});
    warm_developed.addDirectoryArg2(package.path(".zig-cache/fixtures"), .{});
    warm_developed.addArg(held_checks orelse "");
    warm_developed.has_side_effects = true;
    warm_developed.expectExitCode(0);
    if (fixtures) suite_run.step.dependOn(&warm_developed.step);
    // And ThreadSanitizer's runtime, which a TSan test compiles from cold (C++ the size of a
    // package: 17 s of the consumer test's 33 s on a Mac at rest, most of its 149 s on a hosted
    // macOS runner, nightly run 46172530602), by the sample's own hardened ThreadSanitizer run:
    // here, beside the compile of the suite, where it was the test's own time. On the hosts
    // whose TSan the test runs.
    const host = b.graph.host.result;
    if (fixtures and (host.os.tag == .linux or host.os.tag == .macos) and (host.cpu.arch == .x86_64 or host.cpu.arch == .aarch64)) {
        const warm_tsan = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "--cache-dir" });
        warm_tsan.step.name = "warm the fixtures' cache with ThreadSanitizer";
        warm_tsan.addDirectoryArg2(package.path(".zig-cache/fixtures"), .{});
        warm_tsan.addArg("hardened-tsan");
        if (held_checks) |path| warm_tsan.addArg(b.fmt("-D{s}={s}", .{ ci.prebuilt_checks, path }));
        // In the fixtures' own shape, whose build the test's is: the sample's own build is
        // another runner and another graph, and shared only the runtime (the test still 24 s).
        warm_tsan.setCwd(fixture_shape);
        warm_tsan.step.dependOn(&shape.step);
        warm_tsan.expectExitCode(0);
        suite_run.step.dependOn(&warm_tsan.step);
    }
    const suite = &suite_run.step;
    const order = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = package.path("src/order_test.zig"), .target = target, .optimize = .debug }), .filters = test_filters });
    const order_run = b.addRunArtifact(order);
    test_step.dependOn(suite);
    test_step.dependOn(&order_run.step);
    // The process tree's CPU time, by the module name the gate gives every test: a file the
    // runner imports is the runner module's, and a test root naming it by path would hold it twice.
    const cputime = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = package.path("src/cputime_test.zig"), .target = target, .optimize = .debug }), .filters = test_filters });
    test_step.dependOn(&b.addRunArtifact(cputime).step);
    const watch = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = package.path("src/watchdog_test.zig"),
        .target = target,
        .optimize = .debug,
        .imports = &.{.{ .name = "shakedown", .module = shakedown }},
    }), .filters = test_filters });
    const watch_run = &b.addRunArtifact(watch).step;
    test_step.dependOn(watch_run);
    // A run whose arguments are the build's Zig and its library, which runs that Zig: under
    // -Dci-vm, the machine's own Zig (vm.zig's guestZig).
    const zig_argument = b.addRunArtifact(b.addExecutable(.{ .name = "preflight-zig-argument", .root_module = b.createModule(.{
        .root_source_file = package.path("src/vm/zig_argument.zig"),
        .target = target,
        .optimize = .debug,
    }) }));
    zig_argument.addFileArg2(.zig_exe, .{});
    zig_argument.addDirectoryArg2(.zig_lib, .{});
    zig_argument.expectExitCode(0);
    test_step.dependOn(&zig_argument.step);
    const profile = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = package.path("src/profile_test.zig"),
        .target = target,
        .optimize = .debug,
        .imports = &.{ .{ .name = "gantry", .module = gantry }, .{ .name = "shakedown", .module = shakedown }, .{ .name = "aegis", .module = aegis } },
    }) });
    b.step("profile-tests", "Native protocol fuzzer and concurrent tests").dependOn(&b.addRunArtifact(profile).step);
    // Before addCi, which adds the other targets' compile to it.
    const check = b.step("check", "Compile the shared checks and runner without running tests");
    check.dependOn(&tests.step);
    check.dependOn(&order.step);
    check.dependOn(&executable.step);
    // What preflight ships that its own gate builds on no path: the structure check over the
    // default layers (a consumer that declares none takes it). Compiled here, it is built, and
    // linted, on every host. The test machines' programs join every `check` in addCi.
    check.dependOn(&ci.structureChecker(b, package, package.path(ci.default_layers), gantry, gantry_zig, aegis).step);
    // preflight gates its own sources with the checks it ships: the preflight
    // the gate finds among this build's dependencies is this package.
    // A warm run's bound, each named for its run, which only a run with the fixtures has.
    const warm_bounds = [_]ci.RunBound{ .{ .step = "warm the fixtures' cache", .limit = .fromSeconds(1800), .reason = "the sample's whole lint and its consumer check, which compile preflight's checks, runner and tools and the consumers' global cache from cold" }, .{ .step = "warm the fixtures' cache with a package developed with bay", .limit = .fromSeconds(1800), .reason = "a development build's checks, build runner and benchmarks, compiled from cold: 200 to 290 s at rest" }, .{ .step = "warm the fixtures' cache with the program", .limit = .fromSeconds(1800), .reason = "the package build's preflight program, compiled from cold: 3.5 min at load 51" } };
    ci.addCi(b, package, .{ .tests = test_step, .test_timeout = .{ .bound = .{ .limit = .fromSeconds(300), .reason = "an integration test may compile the checks a fixture's gate runs from cold, before the shared fixture cache is warm" } }, .run_bounds = if (!fixtures) &.{} else if (program_warmed) &warm_bounds else warm_bounds[0..2], .hardened = .{ .fuzz_step = "profile-tests", .tsan_step = "profile-tests", .fuzz_iterations = 1000 }, .bench = .{
        .programs = &.{ .{ .name = "source", .source = "bench/source.zig" }, .{ .name = "workflow", .source = "bench/workflow.zig" }, .{ .name = "configuration", .source = "bench/configuration.zig" } },
        .imports = &bench_imports,
        .target = target,
        .optimize = .debug,
    } });
    const verify = b.step("verify", "Check format, sources, checker regressions and the hosted runner");
    verify.dependOn(&b.top_level_steps.get("ci").?.step);
    verify.dependOn(&b.addFmt(.{ .paths = package.pathList(&.{"."}), .check = true }).step);
    // The program the run holds was compiled from this commit by the toolchain job.
    if (held_checks == null) verify.dependOn(&executable.step);
}

/// The preflight program of `package`, built in `b` (`ci.programModule`). Null
/// while a lazy dependency is still to be fetched.
fn program(b: *std.Build, package: *std.Build, target: std.Build.ResolvedTarget) ?*std.Build.Step.Compile {
    return b.addExecutable(.{ .name = "preflight", .root_module = ci.programModule(b, package, target) orelse return pendingNull(b) });
}

/// Ends a configure pass that waits for a lazy dependency, with the CI options
/// declared, so the pass on an empty package cache accepts them.
fn pending(b: *std.Build) void {
    // `build` declares them first, and an option is declared once.
    if (b.available_options_map.contains(ci.prebuilt_checks)) return;
    _ = ci.declareCiOptions(b);
}

fn pendingNull(b: *std.Build) ?*std.Build.Step.Compile {
    pending(b);
    return null;
}

/// The hosted runners the checks are built for.
const runners = [_]struct { name: []const u8, query: std.Target.Query }{
    .{ .name = "linux", .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu, .cpu_model = .baseline } },
    .{ .name = "linux-arm", .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .gnu, .cpu_model = .baseline } },
    .{ .name = "macos", .query = .{ .cpu_arch = .aarch64, .os_tag = .macos, .cpu_model = .baseline } },
    .{ .name = "windows", .query = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu, .cpu_model = .baseline } },
    .{ .name = "windows-arm", .query = .{ .cpu_arch = .aarch64, .os_tag = .windows, .abi = .gnu, .cpu_model = .baseline } },
};

/// Adds `toolchain`, which builds the checks for every hosted runner under
/// `<prefix>/toolchain/<runner>/`, so that one job compiles them and the
/// others take the result. False while a lazy dependency is still to be fetched.
fn addToolchain(b: *std.Build, wanted: []const u8) bool {
    const step = b.step("toolchain", "Build the checks and bay for the Linux, macOS and Windows runners, ARM ones included, under <prefix>/toolchain");
    // A run builds the runners its jobs run on (`wanted`, every one when empty): the ci tier has
    // no ARM job, and two ARM builds kept its toolchain past ten minutes.
    var names = std.mem.tokenizeScalar(u8, wanted, ' ');
    while (names.next()) |name| {
        for (runners) |runner| {
            if (std.mem.eql(u8, runner.name, name)) break;
        } else step.dependOn(&b.addFail(b.fmt("toolchain-runners: `{s}` is no runner: linux, linux-arm, macos, windows or windows-arm", .{name})).step);
    }
    for (runners) |runner| {
        if (std.mem.trim(u8, wanted, " ").len != 0) {
            var each = std.mem.tokenizeScalar(u8, wanted, ' ');
            while (each.next()) |name| {
                if (std.mem.eql(u8, runner.name, name)) break;
            } else continue;
        }
        const target = b.resolveTargetQuery(runner.query);
        const executable = b.addExecutable(.{ .name = "preflight", .root_module = ci.programModule(b, b, target) orelse {
            pending(b);
            return false;
        } });
        step.dependOn(&b.addInstallArtifact(executable, .{ .dest_dir = .{ .override = .{ .custom = b.fmt("toolchain/{s}", .{runner.name}) } } }).step);
        // bay sits beside the checks: the runner runs a package developed with it through it.
        const bay = b.dependencyLazy("bay", .{ .target = target, .optimize = .safe }) catch {
            pending(b);
            return false;
        };
        step.dependOn(&b.addInstallArtifact(bay.artifact("bay"), .{ .dest_dir = .{ .override = .{ .custom = b.fmt("toolchain/{s}", .{runner.name}) } } }).step);
    }
    return true;
}

/// The preflight program a build runs: compiled here, or the one the hosted runner holds.
const Program = union(enum) { compiled: *std.Build.Step.Compile, prebuilt: []const u8 };

/// The steps that run one of the program's subcommands in `root`.
fn addCommands(b: *std.Build, executable: Program, root: []const u8) void {
    for ([_][]const u8{ "plan", "setup", "prepare", "fetch", "run", "cache", "docs", "attest", "skip" }) |name| {
        if (b.top_level_steps.contains(name)) continue;
        const command = switch (executable) {
            .compiled => |compiled| b.addRunArtifact(compiled),
            .prebuilt => |path| b.addSystemCommand(&.{path}),
        };
        command.addArg(name);
        command.setCwd(.{ .cwd_relative = root });
        command.addPassthruArgs();
        b.step(name, name).dependOn(&command.step);
    }
}

/// The benchmarks' imports, in `b`, the development build: the checks and the
/// facts reader of this package, with gantry and glint in the benchmark's mode.
/// preflight's own benchmarks import its checks and facts; they need no state of the package's.
const bench_imports: Bench.Imports = .{ .make = benchImports };
fn benchImports(_: *const Bench.Imports, b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
    const package = b.dependency("preflight", .{}).builder;
    // Lazy, and fetched already: dev returns before addCi while gantry, glint or bay is not.
    const gantry_dep = package.dependency("gantry", .{ .target = target, .optimize = optimize });
    const gantry = gantry_dep.module("gantry");
    const glint = package.dependency("glint", .{ .target = target, .optimize = optimize }).module("glint");
    const changelog = package.dependency("bay", .{ .target = target, .optimize = optimize }).module("changelog");
    const aegis = package.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis");
    const imports: []const std.Build.Module.Import = &.{ .{ .name = "gantry", .module = gantry }, .{ .name = "gantry.zig", .module = gantry_dep.module("gantry.zig") }, .{ .name = "glint", .module = glint }, .{ .name = "changelog", .module = changelog }, .{ .name = "aegis", .module = aegis }, .{ .name = "preflight_order", .module = b.createModule(.{ .root_source_file = package.path("src/order.zig") }) } };
    return b.allocator.dupe(std.Build.Module.Import, &.{
        .{ .name = "checks", .module = b.createModule(.{ .root_source_file = package.path("src/checks.zig"), .target = target, .optimize = optimize, .imports = imports }) },
        .{ .name = "facts", .module = b.createModule(.{ .root_source_file = package.path("src/facts.zig"), .target = target, .optimize = optimize, .imports = imports }) },
    }) catch @panic("OOM");
}
