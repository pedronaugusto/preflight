//! Build-only CI checks. Consumers never acquire the checker's dependencies.
const std = @import("std");
const configure = @import("configure.zig");
const objects = @import("objects.zig");
const compiled = @import("compiled.zig");
const record = @import("record.zig");
const run_bound = @import("runs.zig");
pub const consumer = @import("consumer.zig");
pub const nested = @import("nested.zig");
const bench = @import("bench.zig");
const fuzz = @import("fuzz.zig");
const coverage = @import("coverage.zig");
const apidocs = @import("apidocs.zig");
const hardened = @import("hardened.zig");
const held = @import("held.zig");
const vm = @import("vm.zig");
const chosen = @import("chosen.zig");
const dealt = @import("dealt.zig");
const reach = @import("reach.zig");
const compiling = @import("compiling.zig");
const recording = @import("recording.zig");
const seen_step = @import("seen.zig");
const own_options = @import("own_options.zig");
const family = @import("family.zig");
const Tool = @import("tool.zig").Tool;

pub const Config = struct {
    tests: *std.Build.Step,
    layers: []const u8 = "ci/layers.zig",
    config: []const u8 = "ci/preflight.json",
    /// The watchdog: one test, its Io teardown included, fails by name,
    /// phase and seed once it makes no progress this long (its process tree
    /// uses no CPU time), in local runs too.
    test_timeout: TestTimeout = .default,
    /// The watchdog on each run of `tests` that is no test (an example, a generator, a
    /// benchmark's smoke run): once its tree makes no progress (uses no CPU time) for 300
    /// seconds (`runs.default_limit`), or its own bound named here with its reason, the run is
    /// ended and fails naming its step and its command, in local runs too. A run is named by its step's name (`run exe example`).
    run_bounds: []const RunBound = &.{},
    /// The `std.log` level a test prints at. Zig's runner prints `.warn`
    /// and above; a library that logs what it does can ask for `.info`.
    test_log_level: std.log.Level = .warn,
    /// The programs in `bench/`: `zig build bench` builds each in ReleaseFast
    /// under `zig-out/bench` and runs the timed ones one after another, and
    /// `zig build test` runs each once with `--smoke`. A repository with a `bench/`
    /// directory and none given fails its tests.
    bench: ?Bench = null,
    /// The hardened profile, which every package runs (aegis's design §7): its tests with
    /// runtime safety on, a fuzz campaign and ThreadSanitizer. Null only in a configuration
    /// that runs no native tests (a freestanding target), and visibly so.
    hardened: ?Hardened = .{},
    /// Installed artifacts the build makes ReleaseFast or ReleaseSmall although the caller
    /// chose no mode, each with the measurement that says why: under the family's policy
    /// (`ci/preflight.json`) any other one fails the lint, since what the family ships is
    /// ReleaseSafe.
    release_fast: []const ReleaseFast = &.{},
    /// Continuous fuzzing: the step `zig build fuzz` and the fuzz job (`ci-fuzz`)
    /// fuzz, one with a `check` property or a fuzz test, since the fuzzer refuses
    /// a step with none. It runs the package's own shakedown, whose properties the
    /// tests are written with. Null fuzzes the step the hardened run fuzzes, and
    /// where that is the tests, the package's own property tests alone
    /// (`ci-properties`: the runs of its test binaries that import shakedown, no
    /// other run of the tests' graph), in a package that declares shakedown; one
    /// that declares none has no `fuzz` step, and one with no such run yet has a
    /// fuzz job with nothing to run, which the lint reports. Naming a step
    /// requires shakedown.
    fuzz_step: ?[]const u8 = null,
    /// Alpine Linux packages the tests need on the riscv64 machine (`-Dci-vm`)
    /// beside its minimal system, by Alpine's names (`openssl`, `bash`). Alpine's
    /// `apk` installs them on the machine when the build makes it, from the
    /// release's own repositories, verified by the release's own keys; a build
    /// that runs nothing on the machine fetches nothing. A tagged repository
    /// (`@edge`) is refused: edge drops the build a pin names. The package's held
    /// git (`git` in ci/workflow.json) is on the machine already, built from git's
    /// own release, and `git` beside it is refused.
    vm_packages: []const []const u8 = &.{},
    /// Trees put under `/usr/local` on each machine (`-Dci-vm`), by machine (`.riscv64`,
    /// `.freebsd`), after the package's held git, each as it is laid out (`bin/<program>`,
    /// which the machine's path has first): a program the tests need at a release the
    /// machine's system does not carry (relic's git-lfs 3.8.0, which its LFS comparisons are
    /// held to, where Alpine's is 3.7.1 and FreeBSD's runtime has none). A tree is the
    /// package's to make for its machine's target, from a lazy dependency on the release's own
    /// build for it, so a build that runs nothing on the machine fetches nothing. A machine is
    /// given its own trees and no other's; one this type does not name is no machine of
    /// preflight's. The step `vm-trees` builds them all, so the lint and `ci-check` read a
    /// program of the package's own in one, whether or not a machine runs.
    vm_trees: vm.Trees = .{},
    /// Test binaries that run whole, on shard 1/n of a sharded job, and not at all on the others:
    /// tests that answer each other or a step of the host's beside the run, which a split would
    /// leave waiting on a side that never ran. A host step of such a binary runs where its
    /// tests do: on shard 1/n, or where `PREFLIGHT_SHARD` is unset.
    unsharded: []const *std.Build.Step.Compile = &.{},
    /// The order a job that compiles the suite apart (`compile_timeout_minutes` in
    /// ci/workflow.json) starts its compiles in: the suite's, `first`, as the job does, and the
    /// rest in chains beside them, `then`'s ahead, longest first. Zig's own order is shuffled, so
    /// a suite's compile began minutes late behind small ones (`compiling.zig`).
    compiles: Compiles = .{},
    /// The project's own compiled glint rules: a module whose root declares
    /// `pub const rules: []const glint.ProjectRule`, given preflight's glint as its `glint`
    /// import. The lint and `fix` run them in the same glint run as glint's rules and those
    /// the packages declare, each at `gate` by default, named in `glint.json`'s `rules` to set it
    /// otherwise. They are compiled into a program of preflight's lint alone, so a build that gives
    /// them compiles that program for its lint, where a hosted job holds a whole preflight prebuilt
    /// (`-Dci-checks`) that has none.
    lint_rules: ?*std.Build.Module = null,
};

pub const Bench = bench.Bench;
/// The target a package builds a tool the build runs for (`compiled.toolTarget`).
pub const toolTarget = compiled.toolTarget;
pub const Hardened = hardened.Profile;
pub const Compiles = compiling.Compiles;
pub const ReleaseFast = struct { artifact: []const u8, reason: []const u8 };

pub const TestTimeout = record.TestTimeout;
pub const RunBound = run_bound.RunBound;

/// The preflight program's root module from `pkg`'s sources, built in `b` for `target`:
/// ReleaseSafe with gantry and glint, and ensign for its command line. `project_rules` is a
/// project's compiled glint rules (`Config.lint_rules`), given this glint, and the program is then
/// the lint alone (`lint_alone`, src/main.zig), about two thirds of the whole one to compile; null
/// compiles in none, and every command.
/// Null while a lazy dependency is still to be fetched.
pub fn programModule(b: *std.Build, pkg: *std.Build, target: std.Build.ResolvedTarget, project_rules: ?*std.Build.Module) ?*std.Build.Module {
    const gantry = (pkg.dependencyLazy("gantry", .{ .target = target, .optimize = .safe }) catch return null).module("gantry");
    const glint = pkg.dependencyLazy("glint", .{ .target = target, .optimize = .safe }) catch return null;
    const ensign = pkg.dependencyLazy("ensign", .{ .target = target, .optimize = .safe }) catch return null;
    const conduit = pkg.dependencyLazy("conduit", .{ .target = target, .optimize = .safe }) catch return null;
    const strand = pkg.dependencyLazy("strand", .{ .target = target, .optimize = .safe }) catch return null;
    // The site's docs archive (`checks/pages.zig`): the family's tar and gzip.
    const hold = pkg.dependencyLazy("hold", .{ .target = target, .optimize = .safe }) catch return null;
    const warp = pkg.dependencyLazy("warp", .{ .target = target, .optimize = .safe }) catch return null;
    // CHANGELOG.md read as bay, which releases from it, reads it.
    const bay = pkg.dependencyLazy("bay", .{ .target = target, .optimize = .safe }) catch return null;
    // preflight's own aegis (its whole-file read): bay selects one for the whole graph.
    const aegis = pkg.dependency("aegis", .{ .target = target, .optimize = .safe }).module("aegis");
    const almanac = pkg.dependency("almanac", .{ .target = target, .optimize = .safe }).module("almanac");
    // A project's rules are written against the glint that runs them: this one.
    const rules = project_rules orelse b.createModule(.{ .root_source_file = pkg.path("src/project_rules.zig") });
    rules.addImport("glint", glint.module("glint"));
    // What the program leaves out follows from this alone.
    const options = b.addOptions();
    options.addOption(bool, "lint_alone", project_rules != null);
    return b.createModule(.{
        .root_source_file = pkg.path("src/main.zig"),
        .target = target,
        .optimize = .safe,
        // A failure names where it came from: the error's return trace beside its name, as a
        // Debug build prints it. A hosted job's "error: Unexpected" alone named nothing
        // (`api-docs` on Linux).
        .error_tracing = true,
        // The planner weighs tests as the runner does, through its order module, which links std alone.
        .imports = &.{ .{ .name = "gantry", .module = gantry }, .{ .name = "glint", .module = glint.module("glint") }, .{ .name = "ensign", .module = ensign.module("ensign") }, .{ .name = "conduit", .module = conduit.module("conduit") }, .{ .name = "strand", .module = strand.module("strand") }, .{ .name = "hold", .module = hold.module("hold") }, .{ .name = "warp", .module = warp.module("warp") }, .{ .name = "changelog", .module = bay.module("changelog") }, .{ .name = "aegis", .module = aegis }, .{ .name = "almanac", .module = almanac }, .{ .name = "preflight_order", .module = b.createModule(.{ .root_source_file = pkg.path("src/order.zig") }) }, .{ .name = "preflight_project_rules", .module = rules }, .{ .name = "preflight_program_options", .module = options.createModule() } },
    });
}

/// CI tools use a stable CPU target across hosted runner models.
pub fn ciTarget(b: *std.Build) std.Build.ResolvedTarget {
    const host = b.graph.host.result;
    return b.resolveTargetQuery(.{
        .cpu_arch = host.cpu.arch,
        .cpu_model = .baseline,
        .os_tag = host.os.tag,
        .abi = host.abi,
    });
}

/// Adds preflight's gate to `b`, over `package`. `b` is the build the steps and
/// their `-D` options belong to, and finds `preflight` and `shakedown` among its
/// dependencies; `package` is the package checked, whose sources, manifest,
/// installed artifacts and modules the gate reads. In a package developed with
/// bay, `dev` passes its development build and the package as a dependency of
/// it; without bay, `build` passes its own builder as both.
/// Call it last, after every program and test of the package and after `addConsumerCheck`: it
/// reads what the build has declared by then, and the lint fails on a program declared later.
pub fn addCi(b: *std.Build, package: *std.Build, config: Config) void {
    if (b.pkg_hash.len != 0) return;
    const steps: Steps = .create(b, config);
    defer configure.refuseTaken(b, package, &.{ config.tests, steps.tests_only });
    configure.refuseUndeclaredOptions(b, package, &.{ config.tests, steps.lint });
    // The gate reruns its tests with its own options, which only `b` declares.
    if (config.tests.owner != b) config.tests.dependOn(&b.addFail("addCi .tests: the tests the gate runs are a step of the build that calls addCi; with bay, define them in dev").step);
    const tools = configure.lazy(b, "preflight", .{}) orelse return;
    steps.install(b, package, tools.builder, config);
    // After every walk of it: what the build declares from here on, the lint names.
    seen_step.add(b, package, steps.read.items);
}

/// The program that runs the checks: `held`, the binary the runner holds, or the checks
/// compiled here (`programModule`). Null while a lazy dependency is still to be fetched.
fn checksTool(held_program: ?[]const u8, b: *std.Build, pkg: *std.Build, host: std.Build.ResolvedTarget) ?Tool {
    if (held_program) |path| return .{ .prebuilt = path };
    return .{ .compiled = b.addExecutable(.{ .name = "preflight-checks", .root_module = programModule(b, pkg, host, null) orelse return null }) };
}

/// Adds `check-consumer` to `b`, over `package` (as `addCi` takes them): a project that depends
/// on the package, built with nothing fetched, and, for a package with a lazy dependency, one that
/// calls none of its functions, built with none of its lazy packages there; and `fetch-consumer`,
/// which fetches what the check reads and which it waits on (`consumer.zig`). Call it before
/// `addCi`, whose lint runs it and reads its program with the package's own.
pub fn addConsumerCheck(b: *std.Build, package: *std.Build, options: consumer.Options) void {
    if (b.pkg_hash.len != 0) return;
    const pkg = (configure.lazy(b, "preflight", .{}) orelse return).builder;
    const tool = checksTool(prebuilt(b, prebuilt_checks), b, pkg, ciTarget(b)) orelse return;
    consumer.add(b, package, pkg, tool, options);
}

/// Builds and runs a repository check program of `package` and its tests as one
/// step of `b`. The program runs from the repository root. It is built for
/// `toolTarget(b)`, so the lint decides its sites on every host; what the caller
/// adds to its imports is built for `toolTarget(b)` too.
pub fn addCheck(b: *std.Build, package: *std.Build, name: []const u8, source: []const u8) *std.Build.Step.Compile {
    const module = b.createModule(.{ .root_source_file = package.path(source), .target = toolTarget(b), .optimize = .debug });
    const executable = b.addExecutable(.{ .name = name, .root_module = module });
    const tests = b.addTest(.{ .root_module = module });
    const run = b.addRunArtifact(executable);
    run.setCwd(package.path("."));
    const step = b.step(name, "Run repository CI checks and their regressions");
    step.dependOn(&b.addRunArtifact(tests).step);
    step.dependOn(&run.step);
    return executable;
}

/// The planned options job's step (`optionsCompile`).
pub const options_step = "ci-options";

/// The option naming the preflight the hosted runner holds, built from this commit (`-Dci-checks`).
pub const prebuilt_checks = @import("tool.zig").option;
/// The option naming the bay the hosted runner holds beside it (`-Dci-bay`).
pub const prebuilt_bay = "ci-bay";

/// What `-D<name>` gives the build, read before `addCi` declares the option: a build of its
/// own takes the hosted runner's preflight and bay (`prebuilt_checks`, `prebuilt_bay`) in place
/// of compiling them, and compiles them where they are unset, as a local run leaves them.
pub fn prebuilt(b: *std.Build, name: []const u8) ?[]const u8 {
    return switch (b.user_input_options.get(name) orelse return null) {
        .scalar => |path| path,
        else => null,
    };
}

/// Declare the same CI controls when a root script must return early to
/// discover its own lazy dependencies, before it can construct test steps.
pub fn declareCiOptions(b: *std.Build) CiOptions {
    return .{
        .profile_options = hardened.declare(b),
        .smoke = b.option(bool, "ci-bench-smoke", "Smoke benchmark rows in local tests (hosted CI compiles only)") orelse true,
        .sdk = b.option([]const u8, "ci-sdk", "Native macOS SDK root, supplied by the hosted runner"),
        .lint_enabled = b.option(bool, "ci-lint", "Run glint's lint beside the tests; false leaves it out, and only it: the other source checks run either way") orelse true,
        .release = b.option(bool, "ci-release", "The release tier's source checks: every shipped ban's finding fails, the reported ones included, as every lint does under the family's policy, and the lint reads the code of every system the package names, the ones an everyday lint leaves included") orelse false,
        .checks = b.option([]const u8, prebuilt_checks, "Path of a preflight built from this commit, which the hosted runner holds, in place of compiling the checks"),
        .bay = b.option([]const u8, prebuilt_bay, "Path of the bay built beside it, which the hosted runner holds, in place of compiling bay"),
        .bound = b.option(bool, run_bound.option, "Run every run of preflight's steps under its bound; false only for reading the configured graph, which then holds each run as the build wrote it") orelse true,
        .vm = b.option(bool, "ci-vm", "Run what is built for riscv64 Linux or x86_64 FreeBSD on its own kernel under QEMU (qemu-system-riscv64, or qemu-system-x86_64 with KVM on an x86_64 Linux host, on PATH)") orelse false,
        .unpassed = b.option(bool, chosen.unpassed_option, "Run only the tests that have not passed since the last whole run: those that failed, crashed or never had their turn, and new ones. It does not see what code changed since; a whole run does, and nothing else proves the package") orelse false,
        .results = b.option([]const u8, chosen.results_option, "A directory each run of a test binary writes what its tests did in, whatever they did: a JUnit XML file, which CI services show, and a JSON one. A fuzzing build writes none"),
        .repeat = b.option([]const u8, chosen.repeat_option, "Run each test many times, 100 for a hundred, 30s for as often as thirty seconds hold, each on a seed of its own; the first failure ends the run. Meant beside a test filter"),
        .workers = b.option(u32, chosen.workers_option, "The processes each test binary's tests run in at once: 1 runs them one after another. Unset, one at the desk; in a hosted job, one per core"),
        .semantic = b.option(bool, "ci-semantic", "ci-check analyzes each object without emitting it (-fno-emit-bin), as the release tier's cross job checks every target") orelse false,
        .sources = b.option(bool, "ci-sources", "Under -Dci-semantic, compile the C and assembly sources, each once, in Debug; false in the cross job's ReleaseSmall check, whose target's Debug check compiles them; not a package's to set") orelse true,
        .compile_only = b.option(bool, compile_only_option, "The planned job that compiles another runner's tests: ci-test compiles everything the tests run and runs none of it, and the runner's own jobs take what it compiled; not a package's to set") orelse false,
        .options_part = b.option([]const u8, options_part_option, "The planned options job's part of the values, i/n, where its tier deals them into n jobs (`preflight options --part`); not a package's to set"),
        .options_tier = b.option([]const u8, options_tier_option, "The planned options job's tier, whose plan leaves a value past its job alone (`preflight options --tier`); not a package's to set"),
        .compile_part = b.option([]const u8, compile_part_option, "The planned compile job's share of its suite's compiles, i/n, where the suite compiles in n jobs: the suite's binaries dealt one a job, the rest after them, and the runs of its own binaries recorded; not a package's to set"),
        .shard = b.option([]const u8, dealt.option, "preflight run's own, for a sharded hosted job's tests (its PREFLIGHT_SHARD, i/n or i/n@seed): each run of the tests that holds no test binary is dealt to one shard, and ci-test leaves it out on the others; not a package's to set"),
        .recorded_setup = b.option([]const u8, recording.setup_option, "The planned compile job's: the package's setup step, whose runs it records beside the tests' (-Dci-recorded); not a package's to set"),
        .recorded = b.option([]const u8, recording.option, "The planned compile job's: where under the caches' root it records the runs of the tests, which its suite's jobs replay with no Zig; not a package's to set"),
        .roots_target = b.option(bool, compiled.target_option, "The lint's compiled roots: toolTarget(b) is x86_64 Linux, so a tool the package builds for it is analyzed as on a hosted runner on every host; the lint's own, not a package's to set") orelse false,
        .roots_together = b.option(bool, compiled.together_option, "The lint's compiled roots: the API roots share a compile where their modules' files are apart, read as the build configures; the lint's own, not a package's to set") orelse false,
    };
}

/// The option of the planned job that compiles the tests a macOS runner runs, on Linux
/// (`-Dci-compile-only`): `ci-test` compiles and runs nothing.
pub const compile_only_option = "ci-compile-only";
/// The option giving a compile job its share of its suite's compiles (`-Dci-compile-part=i/n`).
pub const compile_part_option = "ci-compile-part";

/// The planned options job's part of the option values (`matrix.optionsTier`).
pub const options_part_option = "ci-options-part";
/// The planned options job's tier, where its plan leaves values (`matrix.optionsOfTier`).
pub const options_tier_option = "ci-options-tier";
/// Controls accepted during a root script's lazy-discovery pass.
pub const CiOptions = struct {
    profile_options: hardened.Options,
    smoke: bool,
    sdk: ?[]const u8,
    lint_enabled: bool,
    release: bool,
    checks: ?[]const u8,
    bay: ?[]const u8,
    vm: bool,
    /// Whether the runs of preflight's steps run under their bound (`runs.zig`).
    bound: bool,
    /// Whether each test binary runs only what has not passed (`chosen.zig`).
    unpassed: bool = false,
    /// How often each test runs, as it was given (`chosen.Repeat.parse`).
    repeat: ?[]const u8 = null,
    /// Where each run writes what its tests did, under the package or absolute (`results.zig`).
    results: ?[]const u8 = null,
    /// The workers each test binary hands its tests to (`chosen.zig`); null leaves it to the run.
    workers: ?u32 = null,
    /// Whether `ci-check` analyzes its objects without emitting them (`objects.zig`).
    semantic: bool,
    /// Whether that analysis compiles the C and assembly sources too (`objects.zig`).
    sources: bool,
    /// The planned options job's part of the values, `i/n` (`options_part_option`); null for one
    /// job of all of them.
    options_part: ?[]const u8 = null,
    /// The planned options job's tier (`options_tier_option`), where its plan leaves values past
    /// its job; null where it leaves none.
    options_tier: ?[]const u8 = null,
    /// Whether `ci-test` compiles the tests and runs none (`compile_only_option`).
    compile_only: bool,
    /// The compile job's share of its suite's compiles, `i/n` (`compile_part_option`).
    compile_part: ?[]const u8 = null,
    /// A sharded hosted job's shard, `i/n` or `i/n@seed` (`dealt.zig`); null for every other build.
    shard: ?[]const u8,
    /// Whether the API roots share compiles (`compiled.zig`, the lint's).
    roots_together: bool,
    /// Whether `toolTarget` is x86_64 Linux (`compiled.zig`, the lint's): read by `toolTarget`
    /// from the options as given, declared here so the build takes it.
    roots_target: bool,
    /// Where the compile job records the tests' runs (`recording.zig`); null for every other build.
    recorded: ?[]const u8,
    /// The setup step whose runs it records too.
    recorded_setup: ?[]const u8,
};

const Steps = struct {
    lint: *std.Build.Step,
    /// The tests alone, which the hosted test jobs run: the source checks are the source
    /// checks job's, once, where `test` and `ci` here run them beside the tests.
    tests_only: *std.Build.Step,
    ci: *std.Build.Step,
    objects: *std.Build.Step,
    links: *std.Build.Step,
    lint_enabled: bool,
    release: bool,
    sdk: ?[]const u8,
    checks: ?[]const u8,
    smoke: bool,
    vm: bool,
    bound: bool,
    unpassed: bool,
    repeat: ?[]const u8,
    results: ?[]const u8,
    workers: ?u32,
    semantic: bool,
    sources: bool,
    roots_together: bool,
    options_part: ?[]const u8,
    options_tier: ?[]const u8,
    compile_only: bool,
    compile_part: ?[]const u8,
    recorded: ?[]const u8,
    recorded_setup: ?[]const u8,
    /// The runs a sharded hosted job's other shards run (`dealt.zig`), read before any walk of
    /// the tests changes their runs; none for every other build.
    away_runs: std.AutoHashMapUnmanaged(*std.Build.Step, void),
    profile_options: hardened.Options,
    /// Each compile a compiled root or `ci-check` reads, for `ci-seen` (`seen.zig`).
    read: *std.ArrayList(*std.Build.Step),

    fn create(b: *std.Build, config: Config) Steps {
        const controls = declareCiOptions(b);
        const shard: ?dealt.Shard = if (controls.shard) |text| dealt.Shard.parse(text) orelse refused: {
            config.tests.dependOn(&b.addFail(b.fmt("-D{s}={s}: " ++ dealt.form, .{ dealt.option, text })).step);
            break :refused null;
        } else null;
        const lint = configure.claim(b, "lint", "Check format, structure and Zig policy");
        const ci = configure.claim(b, "ci", "Run source checks, then the tests");
        const tests_only = configure.claim(b, "ci-test", "Run the tests alone, as the hosted test jobs do: the source checks are the source checks job's");
        ci.dependOn(config.tests);
        var forced: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
        var walked: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
        forceTests(b, config.tests, &walked, &forced);
        const objects_step = configure.claim(b, "ci-check", "Compile root, test, benchmark (Debug) and helper objects without linking or executing");
        const links_step = configure.claim(b, "ci-link", "Link tests, benchmarks and helpers on a runner with its native SDK");
        const read = b.allocator.create(std.ArrayList(*std.Build.Step)) catch @panic("OOM");
        read.* = .empty;
        return .{ .read = read, .lint = lint, .tests_only = tests_only, .ci = ci, .objects = objects_step, .links = links_step, .lint_enabled = controls.lint_enabled, .release = controls.release, .sdk = controls.sdk, .checks = controls.checks, .smoke = controls.smoke, .vm = controls.vm, .bound = controls.bound, .unpassed = controls.unpassed, .repeat = controls.repeat, .results = controls.results, .workers = controls.workers, .semantic = controls.semantic, .sources = controls.sources, .roots_together = controls.roots_together, .options_part = controls.options_part, .options_tier = controls.options_tier, .compile_only = controls.compile_only, .compile_part = controls.compile_part, .recorded = controls.recorded, .recorded_setup = controls.recorded_setup, .away_runs = dealt.away(b, config.tests, shard), .profile_options = controls.profile_options };
    }

    /// The program the lint runs: the checks', or, where the project gives its own glint rules
    /// (`Config.lint_rules`), the lint alone compiled with them, prebuilt checks or not.
    fn lintTool(b: *std.Build, pkg: *std.Build, host: std.Build.ResolvedTarget, checks: Tool, project_rules: ?*std.Build.Module) ?Tool {
        const given = project_rules orelse return checks;
        return .{ .compiled = b.addExecutable(.{ .name = "preflight-lint", .root_module = programModule(b, pkg, host, given) orelse return null }) };
    }

    /// Asks the runs of the tests for what the build's options choose, refusing by name what none can
    /// give. Before every walk of the tests: each walk reads a binary's parts as runs of their own.
    /// A run in a machine dispatches inside it (`chosen.ask`). A fuzzing session's build is the
    /// fuzzer's to run.
    fn askRuns(steps: Steps, b: *std.Build, package: *std.Build, config: Config) void {
        const fuzzing = steps.profile_options.fuzzing;
        if ((steps.unpassed or steps.repeat != null) and fuzzing) config.tests.dependOn(&b.addFail(b.fmt("-D{s}: a fuzzing build's tests are its fuzzers' to run: give it to the tests' own", .{if (steps.unpassed) chosen.unpassed_option else chosen.repeat_option})).step);
        const repeat = if (steps.repeat) |text| chosen.Repeat.parse(text) orelse refused: {
            config.tests.dependOn(&b.addFail(b.fmt("-D{s}={s}: a number of runs from 2, as 100, or of seconds, as 30s", .{ chosen.repeat_option, text })).step);
            break :refused null;
        } else null;
        if (steps.workers == 0) config.tests.dependOn(&b.addFail("-D" ++ chosen.workers_option ++ "=0: the tests run in one process at least").step);
        if (fuzzing) return;
        chosen.ask(b, config.tests, .{
            .workers = steps.workers,
            .unpassed = steps.unpassed,
            .repeat = repeat,
            .results = if (steps.results) |path| if (std.Io.Dir.path.isAbsolute(path)) b.graph.cwdRelativePath(path) else package.path(path) else null,
        }, config.unsharded);
    }

    /// `package` is the package checked; `pkg` is the preflight whose sources and tools the gate runs.
    fn install(steps: Steps, b: *std.Build, package: *std.Build, pkg: *std.Build, config: Config) void {
        const host = ciTarget(b);
        vm.holdTrees(b, config.vm_trees);
        const gantry = (configure.lazy(pkg, "gantry", .{ .target = host, .optimize = .debug }) orelse return).module("gantry");
        // The structure program reads its configuration through preflight's own aegis, its
        // command line with ensign, and runs what the checks' context runs with conduit.
        const aegis = pkg.dependency("aegis", .{ .target = host, .optimize = .debug }).module("aegis");
        const ensign = (configure.lazy(pkg, "ensign", .{ .target = host, .optimize = .debug }) orelse return).module("ensign");
        // Its configuration's checks run their children with conduit and read JSON with strand.
        const conduit = (configure.lazy(pkg, "conduit", .{ .target = host, .optimize = .debug }) orelse return).module("conduit");
        const strand = (configure.lazy(pkg, "strand", .{ .target = host, .optimize = .debug }) orelse return).module("strand");
        const executable = checksTool(steps.checks, b, pkg, host) orelse return;
        const linter = lintTool(b, pkg, host, executable, config.lint_rules) orelse return;
        // What the project holds itself to, from its configuration: a policy misspelt is refused,
        // and held to the family's meanwhile, so nothing it would have caught passes.
        const policy = configure.policy(package, config.config) orelse refused: {
            config.tests.dependOn(&b.addFail(b.fmt("{s}: {s}", .{ config.config, family.refusal })).step);
            break :refused .family;
        };
        const timeout = config.test_timeout.duration() orelse fail: {
            config.tests.dependOn(&b.addFail("test_timeout: a bound needs its reason and must fit u64 nanoseconds; off needs its reason").step);
            break :fail std.Io.Duration.zero;
        };
        // ThreadSanitizer, and a machine QEMU emulates instruction by instruction, run a
        // test several times slower: the bound a test is held to scales with them, so a
        // heavy test there is not taken for a hang.
        var visited: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
        const sanitizer: i96 = if (steps.profile_options.tsan or hardened.sanitizesThreads(b, config.tests, &visited)) hardened.tsan_slowdown else 1;
        const emulation: i96 = if (steps.vm) vm.slowdown else 1;
        const slowdown = sanitizer * emulation;
        const timeout_ns = timeout.toNanoseconds();
        const bounded: std.Io.Duration = .fromNanoseconds(timeout_ns *| slowdown);
        // One way to fuzz, in every package: its properties, by the step it names, else
        // the one its hardened run fuzzes, else its tests. Its tests take the runner as
        // the tests do: a fuzzing build is the runner's to serve (`runner.zig`).
        const profile: Hardened = config.hardened orelse .{ .fuzz_step = null };
        const fuzzed = config.fuzz_step orelse profile.fuzz_step orelse "test";
        var roots_buffer: [2]*std.Build.Step = .{ config.tests, config.tests };
        if (b.top_level_steps.get(fuzzed)) |top| roots_buffer[1] = &top.step;
        const roots: []const *std.Build.Step = &roots_buffer;
        steps.askRuns(b, package, config);
        const counted = record.add(b, package, &underRunner(b, roots_buffer, profile), pkg, executable, .{ .test_timeout = bounded, .test_log_level = config.test_log_level, .quarantine = steps.profile_options.active, .policy = policy, .unsharded = config.unsharded, .coverage = if (steps.profile_options.coverage) coverage.tested(b, roots) else .empty, .fuzz_tests = fuzzTests(b, package, roots, steps.profile_options.fuzzing) });
        const bench_build = bench.add(b, package, pkg, config.tests, config.bench, steps.smoke, policy);
        if (steps.profile_options.fuzzing) hardened.fuzzing(b, roots, steps.profile_options.fuzz_instrumented);
        coverage.add(b, package, if (steps.profile_options.coverage) roots else null, executable);
        apidocs.add(b, package, executable);
        fuzz.add(b, package, config.tests, fuzzed, config.fuzz_step != null, executable, steps.compile_only);
        held.add(b, package, pkg, executable);
        const campaign = if (config.hardened) |given| fuzz.campaign(b, package, config.tests, given.fuzz_step) else null;
        hardened.add(b, package, config.tests, config.hardened, campaign, steps.profile_options, executable, steps.compile_only);
        // `check` compiles, running nothing: here, all `ci-check` does (the tests, the programs
        // they run, an example among them, the installed artifacts, the public modules and the
        // benchmarks in Debug), so a broken benchmark fails it and not only a smoke run of
        // `test`; and what the release tier's cross-compile jobs do, for each configured target, so a
        // test behind a target's branch (a Linux-only body, compiled nowhere on a Mac) fails on
        // the machine at hand, not first in the hosted run. The build's own `check` takes it
        // where it has one, else preflight's is the step. A build that takes no `-Dtarget` and
        // `-Doptimize`, both of which each target's compile passes (preflight's own takes only
        // the target, for glint's compiled roots; its jobs run in its sample), has no other target.
        const own_check: ?*std.Build.Step = if (b.top_level_steps.get("check")) |own| &own.step else null;
        const check = own_check orelse configure.claim(b, "check", "Compile, without linking or running, the tests, the programs they run, the benchmarks and the public modules, and the package for every configured target");
        if (b.available_options_map.contains("target") and b.available_options_map.contains("optimize")) {
            const run = executable.run(b);
            run.addArgs(&.{ "targets", "--zig-exe", b.graph.zig_exe });
            run.setCwd(package.path("."));
            run.has_side_effects = true;
            check.dependOn(&run.step);
        }
        consumer.refuse(b, check);
        steps.optionsCompile(b, package, executable, check);
        const graphs = hardened.checkGraphs(b, package, config.hardened, steps.profile_options, check);
        const removed = objects.add(b, package, config.tests, steps.sdk, .{ .objects = steps.objects, .links = steps.links, .bench = bench_build, .program = pkg.path("src/main.zig"), .analysis_runner = pkg.path("src/runner/analysis.zig"), .check = own_check, .semantic = steps.semantic, .sources = steps.sources, .tool = executable }, steps.read);
        // After the projection read `check`, so it never reads its own objects back.
        check.dependOn(steps.objects);
        if (removed) |step| check.dependOn(step);
        addCommandSteps(b, package, executable, config);
        const source = steps.addLint(b, package, pkg, config, executable, linter, gantry, aegis, ensign, conduit, strand, testSteps(b, config, fuzzed), removed orelse steps.objects);
        if (policy == .family) releaseModes(b, package, config);
        record.counts(b, package, config.tests, executable, counted);
        // After every run of the tests is a step's: the fuzzing sessions' build says which passed.
        if (steps.profile_options.fuzzing and !steps.compile_only) fuzz.sayBegan(b, config.tests, &.{ fuzzed, configure.properties_step, campaign orelse fuzzed }, executable);
        // Last, so that every run the gate added is in front of the machine too.
        // preflight-vm and the machines' first processes beside the prebuilt checks, which the
        // toolchain builds for each Linux runner, the hosts that boot the machines.
        const vm_programs: vm.Programs = if (steps.checks) |checks| (if (host.result.os.tag == .linux) .{ .prebuilt = std.Io.Dir.path.dirname(checks) orelse "." } else .compiled) else .compiled;
        if (steps.vm) vm.add(b, config.tests, package, pkg, executable, vm_programs, host, config.vm_packages, config.vm_trees, steps.bound);
        // `ci-test`, the hosted test jobs' step, is the tests as every walk above left them;
        // only then do the source checks join `test` and `ci` here, beside the tests, not before
        // them: a red one still runs the suite, and the step reports and fails on each.
        // `-Dci-lint=false` leaves out glint's lint alone; the rest of the checks run either way.
        // What a suite's job runs, which a compile apart records for it (`Recorded`).
        const replayed: Recorded = .of(b, config, steps.profile_options);
        const kept = testsOnly(b, steps.tests_only, config, steps.compile_only, steps.compile_part, replayed.step, &steps.away_runs);
        if (!steps.profile_options.runAgain()) for ([_]*std.Build.Step{ config.tests, steps.ci }) |step| for (source) |source_check| step.dependOn(source_check);
        // `zig build test -- --test-filter X` named tests the runs never saw: Zig filters tests
        // when it compiles them, so the tests take no arguments after `--`, and a run of the
        // whole suite in their place is refused by name. Only the build's runs see what follows
        // `--`, so a run of preflight's reads it. `test`, `ci-test` and `ci` refuse; the steps
        // that pass `--` on (`fix`, `gate`, `plan` and the rest) keep their arguments.
        const arguments = executable.run(b);
        arguments.addArgs(&.{ "test-arguments", "--" });
        arguments.addPassthruArgs();
        for ([_]*std.Build.Step{ config.tests, steps.tests_only, steps.ci }) |step| step.dependOn(&arguments.step);
        // Last, after every walk above read the runs as the build wrote them: every run of
        // preflight's steps under its bound, the package's runs of the tests their own.
        run_bound.declare(b, pkg, steps.bound);
        var others: std.ArrayList(*std.Build.Step) = .empty;
        // The fuzz steps' sessions end at their budget's end (`checks/budget.zig`); a compile apart
        // of theirs is a build as any other.
        for (configure.claimedSteps(b)) |step| if (steps.compile_only or std.mem.find(u8, step.name, "fuzz") == null) others.append(b.allocator, step) catch @panic("OOM");
        run_bound.add(b, config.tests, others.items, graphs, config.run_bounds, slowdown, executable);
        // Last of all, the runs as the build will run them.
        steps.recordRuns(b, package, executable, replayed, &arguments.step, kept);
    }

    /// The steps CI runs tests under, whose runs make a file a test root: `ci` holds the tests,
    /// and the fuzzer (`fuzzed`) and the hardened profile run the steps they name.
    /// A fuzzing session's tests (`fuzz.scanned`), which its binaries alone compile
    /// (`hardened.fuzzFilters`), set before the runner reads each binary's filters; null for any
    /// other build.
    fn fuzzTests(b: *std.Build, package: *std.Build, roots: []const *std.Build.Step, fuzzing: bool) ?[]const []const u8 {
        if (!fuzzing) return null;
        const names = fuzz.scanned(b, package);
        hardened.fuzzFilters(b, roots, names);
        return names;
    }

    fn testSteps(b: *std.Build, config: Config, fuzzed: []const u8) []const []const u8 {
        var test_steps: std.ArrayList([]const u8) = .empty;
        test_steps.append(b.allocator, "ci") catch @panic("OOM");
        const named: []const []const u8 = if (config.hardened) |given| &.{ fuzzed, configure.properties_step, given.fuzz_step orelse fuzzed, given.tsan_step } else &.{ fuzzed, configure.properties_step };
        for (named) |name| if (b.top_level_steps.contains(name)) for (test_steps.items) |kept| {
            if (std.mem.eql(u8, kept, name)) break;
        } else test_steps.append(b.allocator, name) catch @panic("OOM");
        return test_steps.items;
    }

    /// In a compile job (`-Dci-recorded`), records the runs of `recorded` and of `arguments`, and
    /// the setup step's, for its suite's jobs to replay with no Zig (`recording.zig`), each by a
    /// run the step the compile job's build runs depends on (`Recorded.step`).
    /// `kept`: this compile job's share of its suite's compiles (`-Dci-compile-part`), whose runs
    /// alone it records, its first share the rest's and the setup step's too.
    fn recordRuns(steps: Steps, b: *std.Build, package: *std.Build, executable: Tool, recorded: Recorded, arguments: *std.Build.Step, kept: ?recording.Kept) void {
        if (!steps.compile_only) return;
        const dir = steps.recorded orelse return;
        const step = recorded.step orelse steps.tests_only;
        const roots = std.mem.concat(b.allocator, *std.Build.Step, &.{ recorded.tests, &.{arguments} }) catch @panic("OOM");
        const machine = recording.add(b, package, step, roots, executable, b.pathJoin(&.{ dir, "tests" }), null, kept);
        if (kept) |share| if (share.index != 0) return;
        const name = steps.recorded_setup orelse return;
        const setup = b.top_level_steps.get(name) orelse {
            step.dependOn(&b.addFail(b.fmt("-D{s}={s}: the build has no such step", .{ recording.setup_option, name })).step);
            return;
        };
        _ = recording.add(b, package, step, &.{&setup.step}, executable, b.pathJoin(&.{ dir, "setup" }), machine, null);
    }

    /// The source checks' steps, which `addCi` sets beside the tests once `ci-test` has them:
    /// the lint (glint's and the rest), or the rest alone with `-Dci-lint=false`, and the snippets.
    fn addLint(steps: Steps, b: *std.Build, package: *std.Build, pkg: *std.Build, config: Config, executable: Tool, linter: Tool, gantry: *std.Build.Module, aegis: *std.Build.Module, ensign: *std.Build.Module, conduit: *std.Build.Module, strand: *std.Build.Module, test_steps: []const []const u8, removed: *std.Build.Step) [2]*std.Build.Step {
        // A package that declares no structure is held to none.
        const checker = structureChecker(b, pkg, ciTarget(b), if (configure.exists(package, config.layers)) package.path(config.layers) else pkg.path(default_layers), gantry, aegis, ensign, conduit, strand);
        var format_paths: std.ArrayList([]const u8) = .empty;
        var format_excluded: std.ArrayList(std.Build.LazyPath) = .empty;
        for ([_][]const u8{ "build.zig", "build.zig.zon" }) |path| {
            if (configure.exists(package, path)) format_paths.append(b.allocator, path) catch @panic("OOM");
        }
        for ([_][]const u8{ "src", "examples", "ci", "conformance", "bench" }) |path| {
            if (!configure.exists(package, path)) continue;
            format_paths.append(b.allocator, path) catch @panic("OOM");
            // A build of its own in one of these keeps its packages and
            // outputs beside its manifest.
            format_excluded.appendSlice(b.allocator, configure.buildDirectoriesUnder(package, path)) catch @panic("OOM");
        }
        const format = b.addFmt(.{ .paths = package.pathList(format_paths.items), .exclude_paths = format_excluded.items, .check = true });
        const structure = b.addRunArtifact(checker);
        const sources = packageSources(b, package, executable);
        structure.addArgs(&.{ "--config", config.config });
        structure.addFileArg2(sources, .{ .prefix = "--sources=" });
        structure.setCwd(package.path("."));
        configure.claim(b, "check-imports", "Check declared source structure").dependOn(&structure.step);
        structure.addPassthruArgs();
        const lint_structure = b.addRunArtifact(checker);
        lint_structure.addArgs(&.{ "--config", config.config });
        lint_structure.addFileArg2(sources, .{ .prefix = "--sources=" });
        lint_structure.setCwd(package.path("."));
        lint_structure.step.dependOn(&format.step);
        // glint's run, with the project's own rules where it gives them (`lintTool`).
        const checks = linter.run(b);
        checks.addArgs(&.{ "lint", "--config", config.config, "--zig-exe", b.graph.zig_exe, "--zig-std" });
        checks.addDirectoryArg2(b.graph.path(.zig_lib, "std"), .{});
        if (steps.release) checks.addArg("--release");
        for (test_steps) |name| checks.addArgs(&.{ "--test-step", name });
        // What the CHANGELOG must name of the public API since the last tag.
        exported(b, package, checks);
        buildScripts(b, package, checks);
        lintOptions(b, checks);
        checks.setCwd(package.path("."));
        checks.step.dependOn(&lint_structure.step);
        const lint_extras = extraChecks(b, package, config, executable, &checks.step);
        // The same checks less glint's lint, for a build with `-Dci-lint=false`: formatting,
        // the declared structure, namespace layout and package paths still run.
        const source = executable.run(b);
        source.addArgs(&.{ "lint", "--half", "source", "--config", config.config, "--zig-exe", b.graph.zig_exe, "--zig-std" });
        source.addDirectoryArg2(b.graph.path(.zig_lib, "std"), .{});
        for (test_steps) |name| source.addArgs(&.{ "--test-step", name });
        exported(b, package, source);
        buildScripts(b, package, source);
        lintOptions(b, source);
        source.setCwd(package.path("."));
        source.step.dependOn(&lint_structure.step);
        const source_extras = extraChecks(b, package, config, executable, &source.step);
        // `lint` is the whole lint, or with `-Dci-lint=false` its source half: the hosted plan's
        // source checks job runs that, and the other half, `lint-types`, in a job of its own.
        steps.lint.dependOn(if (steps.lint_enabled) &lint_extras.step else &source_extras.step);
        // The types half: the compiled roots and glint's lint over them, what compiling binds
        // (relic's cold compiled roots took 146 s of a hosted job's lint).
        const types = linter.run(b);
        types.addArgs(&.{ "lint", "--half", "types", "--config", config.config, "--zig-exe", b.graph.zig_exe, "--zig-std" });
        types.addDirectoryArg2(b.graph.path(.zig_lib, "std"), .{});
        if (steps.release) types.addArg("--release");
        for (test_steps) |name| types.addArgs(&.{ "--test-step", name });
        exported(b, package, types);
        buildScripts(b, package, types);
        lintOptions(b, types);
        types.setCwd(package.path("."));
        configure.claim(b, "lint-types", "The lint's types half alone: the compiled roots and glint's lint over them (lint -Dci-lint=false runs the rest)").dependOn(&types.step);
        // `fix`: glint's deterministic fixes written into the sources, then the lint's report.
        const fixing = linter.run(b);
        fixing.addArgs(&.{ "lint", "--fix", "--config", config.config, "--zig-exe", b.graph.zig_exe, "--zig-std" });
        fixing.addDirectoryArg2(b.graph.path(.zig_lib, "std"), .{});
        // At the release tier's bar it fixes what only another system's code holds too.
        if (steps.release) fixing.addArg("--release");
        for (test_steps) |name| fixing.addArgs(&.{ "--test-step", name });
        buildScripts(b, package, fixing);
        lintOptions(b, fixing);
        fixing.setCwd(package.path("."));
        fixing.has_side_effects = true;
        // What glint takes its types from: the tests and the exported API, compiled for it.
        // The API docs' objects are preflight's own: a package cannot give one of them another target.
        // `removed` waits for the objects `ci-check` makes, and is no more the package's than they are.
        const made = [_]*std.Build.Step{ steps.objects, removed, if (b.top_level_steps.get(apidocs.step_name)) |docs| &docs.step else steps.objects };
        compiled.add(b, package, config.tests, executable, .{ .together = steps.roots_together, .made = &made }, steps.read);
        configure.claim(b, "fix", "Apply glint's deterministic fixes to the sources, then report what is left").dependOn(&fixing.step);
        // The documented snippets alone: a lint that fails, or refuses its configuration,
        // never hides a broken one, and the hosted plan runs them as a job of their own.
        const snippets = executable.run(b);
        snippets.addArgs(&.{ "snippets", "--config", config.config, "--zig-exe", b.graph.zig_exe });
        snippets.setCwd(package.path("."));
        const snippets_step = configure.claim(b, "snippets", "Check the documented snippets, each region as zig build docs renders it");
        snippets_step.dependOn(&snippets.step);
        return .{ steps.lint, snippets_step };
    }

    /// The package's source directories and test patterns for the structure check, which holds no
    /// glint: read by the checks' program, whose policy is the lint's, so a hosted job that holds
    /// that program built fetches no glint for a structure check compiled there.
    fn packageSources(b: *std.Build, package: *std.Build, executable: Tool) std.Build.LazyPath {
        const run = executable.generate(b);
        run.addArg("sources");
        const written = run.addOutputFileArg2("sources.json", .{ .prefix = "--out=" });
        for ([_][]const u8{ "glint.json", "build.zig.zon" }) |path| if (configure.exists(package, path)) run.addFileInput(package.path(path));
        run.setCwd(package.path("."));
        return written;
    }

    /// `check`'s compile of each value of each boolean and enum option the package declares
    /// that no configuration gives it, once (`preflight options`): a value no build compiled
    /// rots unseen. Outside a planned job always; a planned job leaves it to the options jobs
    /// the plan gives it (`ci-options`).
    fn optionsCompile(steps: Steps, b: *std.Build, package: *std.Build, executable: Tool, check: *std.Build.Step) void {
        const run = executable.run(b);
        run.addArgs(&.{ "options", "--zig-exe", b.graph.zig_exe });
        run.setCwd(package.path("."));
        run.has_side_effects = true;
        check.dependOn(&run.step);
        // The planned options job (`ci-options`): the compile of each value alone, in a job of
        // its own; beside a job's work it ran that job out of its minutes
        // (glint's ci).
        const alone = executable.run(b);
        alone.addArgs(&.{ "options", "--zig-exe", b.graph.zig_exe, "--planned" });
        // A tier that deals them into parts: this job's part of them; one that leaves values
        // past its job: its tier, which leaves them.
        if (steps.options_part) |part| alone.addArgs(&.{ "--part", part });
        if (steps.options_tier) |tier| alone.addArgs(&.{ "--tier", tier });
        alone.setCwd(package.path("."));
        alone.has_side_effects = true;
        configure.claim(b, options_step, "The planned options job: compile each value of the package's options that no configuration gives it, and nothing else").dependOn(&alone.step);
    }

    /// The steps the configuration's `checks` name, and `check-consumer` where the build has it
    /// (`consumer.join`), run after `lint`, the lint's run, as a step of their own: one build of
    /// them all, which Zig's build runner runs side by side, never one after another inside the
    /// lint.
    fn extraChecks(b: *std.Build, package: *std.Build, config: Config, executable: Tool, lint: *std.Build.Step) *std.Build.Step.Run {
        const extras = executable.run(b);
        extras.addArgs(&.{ "extra-checks", "--config", config.config, "--zig-exe", b.graph.zig_exe });
        // Their builds take what this one was given, or each compiles preflight anew.
        if (prebuilt(b, prebuilt_checks)) |path| extras.addArg(b.fmt("--checks={s}", .{path}));
        if (prebuilt(b, prebuilt_bay)) |path| extras.addArg(b.fmt("--bay={s}", .{path}));
        extras.setCwd(package.path("."));
        extras.step.dependOn(lint);
        consumer.join(b, extras);
        return extras;
    }
};

/// The steps that run one of the checks program's commands over `package`: the caller's plan
/// and its regeneration, the build's facts and public surface, the release gate, the cache's
/// pruning, the documentation regions and the deprecation codemod.
fn addCommandSteps(b: *std.Build, package: *std.Build, executable: Tool, config: Config) void {
    const plan = executable.run(b);
    plan.addArg("plan");
    plan.addArgs(&.{ "--zig-exe", b.graph.zig_exe });
    plan.addPassthruArgs();
    plan.setCwd(package.path("."));
    configure.claim(b, "plan", "Plan a tier's matrices for the hosted caller").dependOn(&plan.step);
    // The planner's sizes from a run's timings: a person runs it on downloaded artifacts.
    const measured = executable.run(b);
    measured.addArgs(&.{ "measured", "--zig-exe", b.graph.zig_exe });
    measured.addPassthruArgs();
    measured.setCwd(package.path("."));
    measured.has_side_effects = true;
    configure.claim(b, "measured", "Write setup_seconds, legs_seconds, options_seconds and shards into ci/preflight.lock.json from a run's timings artifacts: -- DIR, where gh run download RUN -p 'timings-*' -D DIR left them").dependOn(&measured.step);
    // The caller made again for the pins: bay runs it after a train moves them.
    const generate = executable.run(b);
    generate.addArgs(&.{ "generate", "--zig-exe", b.graph.zig_exe });
    generate.addPassthruArgs();
    generate.setCwd(package.path("."));
    generate.has_side_effects = true;
    configure.claim(b, "generate", "Make the caller workflow again for the package's pins and ci/workflow.json, where it is (.github/workflows/ci.yml when there is none)").dependOn(&generate.step);
    const facts = executable.run(b);
    facts.addArgs(&.{ "facts", "--zig-exe", b.graph.zig_exe });
    configurationOptions(b, facts);
    facts.addPassthruArgs();
    facts.setCwd(package.path("."));
    facts.has_side_effects = true;
    configure.claim(b, "facts", "Read modules, steps and test roots from the Zig 0.17 configured build").dependOn(&facts.step);
    const surface = executable.run(b);
    // The build's modules, configured by this Zig, are what a facade is read through.
    surface.addArgs(&.{ "surface", "--zig-exe", b.graph.zig_exe });
    exported(b, package, surface);
    surface.addPassthruArgs();
    surface.setCwd(package.path("."));
    surface.has_side_effects = true;
    configure.claim(b, "surface", "List the public declarations of the modules the package exports; -- --since <tag> lists what changed").dependOn(&surface.step);
    // The gate a release runs (`bay release`): what a release needs beside its hosted
    // release run, in seconds. Releasing is bay's; preflight verifies.
    const gate = executable.run(b);
    gate.addArgs(&.{ "gate", "--zig-exe", b.graph.zig_exe });
    exported(b, package, gate);
    gate.addPassthruArgs();
    gate.setCwd(package.path("."));
    gate.has_side_effects = true;
    configure.claim(b, "gate", "What a release needs beside its hosted release run: the caller, the version and the CHANGELOG").dependOn(&gate.step);
    const cache = executable.run(b);
    cache.addArgs(&.{ "cache", "--path", ".zig-cache" });
    cache.setCwd(package.path("."));
    configure.claim(b, "cache", "Prune compiled products while preserving packages and tools").dependOn(&cache.step);
    const docs = executable.run(b);
    docs.addArgs(&.{ "docs", "--config", config.config, "--zig-exe", b.graph.zig_exe });
    docs.addPassthruArgs();
    docs.setCwd(package.path("."));
    configure.claim(b, "docs", "Render a configured documentation region").dependOn(&docs.step);
}

/// What a compile apart records for its suite's job (`Steps.recordRuns`), read before `testsOnly`
/// leaves the step its compiles alone: the runs of the step the build runs, and that step, where
/// it is not `ci-test` (null). The ThreadSanitizer run's build (`-Dci-tsan`) runs the package's
/// own step for it in place of `ci-test` where it names one (`Hardened.tsan_step`,
/// `hardened.testsAlone`). Its compile recorded `ci-test`'s runs, which that build never ran:
/// parley's `unit` compile recorded nothing, and its job found no runs to replay,
/// where strand's, whose step is its tests, replayed.
const Recorded = struct {
    step: ?*std.Build.Step,
    tests: []const *std.Build.Step,

    fn of(b: *std.Build, config: Config, options: hardened.Options) Recorded {
        const given: ?Hardened = if (options.tsan) config.hardened else null;
        const top = if (given) |profile| b.top_level_steps.get(profile.tsan_step) else null;
        const own: ?*std.Build.Step = if (top) |found| (if (&found.step == config.tests) null else &found.step) else null;
        return .{ .step = own, .tests = b.allocator.dupe(*std.Build.Step, (own orelse config.tests).dependencies.items) catch @panic("OOM") };
    }
};

/// The steps whose tests run under preflight's runner, with its bound, shards and records: the
/// tests and the fuzz step (`roots`), and the step the ThreadSanitizer run takes, which may hold
/// tests of its own: a hosted job refuses a test run without it.
fn underRunner(b: *std.Build, roots: [2]*std.Build.Step, profile: Hardened) [3]*std.Build.Step {
    const threads = if (b.top_level_steps.get(profile.tsan_step)) |top| &top.step else roots[0];
    return .{ roots[0], roots[1], threads };
}

/// `ci-test` (`step`): what the tests depend on, or, for the planned job that compiles a suite
/// apart (`compile_only`, `-Dci-compile-only`), every compile they reach and none of their runs:
/// the suite's jobs build the same step with the same arguments, find each compile in the
/// caches it hands them, and run. A compile apart builds the package's own ThreadSanitizer
/// step, where it is not the tests, the same way: hardened-tsan's build runs it, and takes its
/// share (`part`) of that step's compiles (`threads`, null for every other build). A sharded job's
/// leaves out the runs another shard runs (`away_runs`, `dealt.zig`).
fn testsOnly(b: *std.Build, step: *std.Build.Step, config: Config, compile_only: bool, part: ?[]const u8, threads: ?*std.Build.Step, away_runs: *const std.AutoHashMapUnmanaged(*std.Build.Step, void)) ?recording.Kept {
    // In every build, so that a name the compile job could not order fails at the desk.
    var under: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    everyStep(b, config.tests, &under);
    compiling.refuse(b, config.tests, config.compiles, &under);
    if (!compile_only) {
        dealt.dependOnDealt(b, step, config.tests, away_runs);
        return null;
    }
    var reached: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    dependOnCompiles(b, step, config.tests, &reached);
    // One the package orders that only a module of the tests needs is built either way: here it
    // is one of the compiles ordered.
    for ([_][]const *std.Build.Step.Compile{ config.compiles.first, config.compiles.then }) |list| for (list) |compile| {
        if (under.contains(&compile.step) and !reached.contains(&compile.step)) step.dependOn(&compile.step);
    };
    if (threads) |own| compilesAlone(b, own);
    const suite = threads orelse step;
    const kept: ?recording.Kept = if (part) |text| if (dealt.Shard.parse(text)) |share| compiling.deal(b, suite, config.compiles, share.index, share.count) else refused: {
        suite.dependOn(&b.addFail(b.fmt("-D{s}={s}: a compile job's share is i/n, from 1/n to n/n", .{ compile_part_option, text })).step);
        break :refused null;
    } else null;
    compiling.order(b, suite, config.compiles);
    // The package's own ThreadSanitizer and fuzz steps, and the property tests the fuzz job
    // fuzzes, where they are not the tests: what a fuzz job's compile apart builds again
    // (`fuzz.zig`, `hardened.fuzzCompiles`).
    const given: Hardened = config.hardened orelse .{ .fuzz_step = null };
    var done: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    var built: std.ArrayList(*std.Build.Step) = .empty;
    built.append(b.allocator, step) catch @panic("OOM");
    if (threads) |own| {
        done.put(b.allocator, own, {}) catch @panic("OOM");
        built.append(b.allocator, own) catch @panic("OOM");
    }
    for ([_]?[]const u8{ if (config.hardened != null) given.tsan_step else null, given.fuzz_step, config.fuzz_step, configure.properties_step }) |given_step| {
        const own = b.top_level_steps.get(given_step orelse continue) orelse continue;
        if (&own.step == config.tests or (done.getOrPut(b.allocator, &own.step) catch @panic("OOM")).found_existing) continue;
        compilesAlone(b, &own.step);
        built.append(b.allocator, &own.step) catch @panic("OOM");
    }
    compiling.holdRuns(b, built.items);
    return kept;
}

/// Every step under `step`, at any depth.
fn everyStep(b: *std.Build, step: *std.Build.Step, found: *std.AutoHashMapUnmanaged(*std.Build.Step, void)) void {
    for (reach.from(b, step)) |dependency| {
        const entry = found.getOrPut(b.allocator, dependency) catch @panic("OOM");
        if (!entry.found_existing) everyStep(b, dependency, found);
    }
}

/// `step` made to build each compile it reached and run nothing of it: a step the planned compile
/// apart builds (`-Dci-compile-only`) that is not `ci-test`.
fn compilesAlone(b: *std.Build, step: *std.Build.Step) void {
    const before = b.allocator.dupe(*std.Build.Step, step.dependencies.items) catch @panic("OOM");
    step.dependencies.clearRetainingCapacity();
    var reached: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    for (before) |dependency| {
        const entry = reached.getOrPut(b.allocator, dependency) catch @panic("OOM");
        if (entry.found_existing) continue;
        if (dependency.cast(std.Build.Step.Compile) != null) step.dependOn(dependency);
        dependOnCompiles(b, step, dependency, &reached);
    }
}

/// `step` depends on each compile `on` reaches, at any depth, and on nothing else of it.
fn dependOnCompiles(b: *std.Build, step: *std.Build.Step, on: *std.Build.Step, seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void)) void {
    for (on.dependencies.items) |dependency| {
        const entry = seen.getOrPut(b.allocator, dependency) catch @panic("OOM");
        if (entry.found_existing) continue;
        if (dependency.cast(std.Build.Step.Compile) != null) step.dependOn(dependency);
        dependOnCompiles(b, step, dependency, seen);
    }
}

/// Each step once (`walked`): a build's grouping steps share what they hold, layer over layer.
fn forceTests(b: *std.Build, step: *std.Build.Step, walked: *std.AutoHashMapUnmanaged(*std.Build.Step, void), waited: *std.AutoHashMapUnmanaged(*std.Build.Step, void)) void {
    if ((walked.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) return;
    if (step.cast(std.Build.Step.Run)) |run| {
        // Caches retain compiled products; a CI gate always executes its tests.
        run.has_side_effects = true;
        for (step.dependencies.items) |dependency| forceWaited(b, dependency, waited);
        return;
    }
    for (step.dependencies.items) |dependency| forceTests(b, dependency, walked, waited);
}

/// The test runs another run waits for, which execute as the tests a step holds itself do; a
/// generator's run it waits for stays Zig's to cache.
fn forceWaited(b: *std.Build, step: *std.Build.Step, waited: *std.AutoHashMapUnmanaged(*std.Build.Step, void)) void {
    if ((waited.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) return;
    if (step.cast(std.Build.Step.Run)) |run| if (dealt.testRun(run)) {
        run.has_side_effects = true;
    };
    for (step.dependencies.items) |dependency| forceWaited(b, dependency, waited);
}

fn configurationOptions(b: *std.Build, run: *std.Build.Step.Run) void {
    passOptions(b, run, .all);
}

/// `--build-option` for each of preflight's own options the build was given (`own_options`),
/// and none of the package's: the lint reads the package's build with its own options at their
/// defaults, so a run's selection (`-Dsuite=quick`) never changes what the lint judges. Under
/// relic's quick suite the lint read a build whose test root names none of the suite's files:
/// glint found every one of them in no module.
fn lintOptions(b: *std.Build, run: *std.Build.Step.Run) void {
    passOptions(b, run, .own);
}

comptime {
    for ([_][]const u8{ prebuilt_checks, prebuilt_bay, run_bound.option, chosen.workers_option, chosen.unpassed_option, chosen.repeat_option, chosen.results_option, compile_only_option, compile_part_option, options_part_option, options_tier_option, dealt.option, recording.option, recording.setup_option, hardened.instrumented_option }) |name| {
        if (!own_options.isOwn(name)) @compileError("own_options.zig lacks preflight's option " ++ name);
    }
}

fn passOptions(b: *std.Build, run: *std.Build.Step.Run, which: enum { all, own }) void {
    for (b.user_input_options.keys(), b.user_input_options.values()) |name, value| if (which == .all or own_options.isOwn(name)) switch (value) {
        .flag => run.addArgs(&.{ "--build-option", b.fmt("-D{s}", .{name}) }),
        .scalar => |text| run.addArgs(&.{ "--build-option", b.fmt("-D{s}={s}", .{ name, text }) }),
        .list => |list| for (list.items) |text| run.addArgs(&.{ "--build-option", b.fmt("-D{s}={s}", .{ name, text }) }),
        else => run.step.dependOn(&b.addFail("build facts: unsupported non-CLI configuration option; cannot reproduce configured graph").step),
    };
}

/// `--module <name>=<root>` for each module `package` exports whose root is one of its files,
/// and its `build.zig`, which a build that depends on it imports: the public surface a release
/// that removes or changes a declaration of breaks. A root is spelled with `/`, as the package's
/// `build.zig` and Git spell it: on Windows `b.path` keeps it with `\`.
fn exported(b: *std.Build, package: *std.Build, run: *std.Build.Step.Run) void {
    run.addArgs(&.{ "--module", "build.zig=build.zig" });
    for (package.modules.keys(), package.modules.values()) |name, module| {
        const root = coverage.packageRoot(b, package, module) orelse continue;
        run.addArgs(&.{ "--module", b.fmt("{s}={s}", .{ name, root }) });
    }
}

/// `--build-scripts <file>`: the build scripts the build compiles (the package's `build.zig`,
/// the root's where another's runs it, and each they reach), each with the
/// script of every dependency it imports by its name (`@import("preflight")` is preflight's
/// `build.zig`), as Zig's build runner binds them, so lint reads a build script in the module
/// Zig compiles it in. A script is named as the configuration names its package's files: the
/// package's own `build.zig`, another's under its root. A dependency Zig did not fetch, or one
/// with no build script, is none a script imports.
fn buildScripts(b: *std.Build, package: *std.Build, run: *std.Build.Step.Run) void {
    const Import = struct { name: []const u8, script: []const u8 };
    const Script = struct { script: []const u8, imports: []const Import };
    const own = package.root.toString(b.allocator) catch @panic("OOM");
    var scripts: std.ArrayList(Script) = .empty;
    var seen: std.array_hash_map.String(void) = .empty;
    if (package.pkg_hash.len != 0) seen.put(b.allocator, package.pkg_hash, {}) catch @panic("OOM");
    var pending: std.ArrayList(struct { root: []const u8, deps: []const struct { []const u8, []const u8 } }) = .empty;
    pending.append(b.allocator, .{ .root = own, .deps = package.available_deps }) catch @panic("OOM");
    // A root that is not the package's (bay's, which binds the package's `dev(b, tools)` as
    // `package.dev(b, @This())`) is a script the build runner compiles too: its binding is one
    // a generic's body is judged at.
    if (b != package) pending.append(b.allocator, .{ .root = b.root.toString(b.allocator) catch @panic("OOM"), .deps = b.available_deps }) catch @panic("OOM");
    while (pending.pop()) |at| {
        var imports: std.ArrayList(Import) = .empty;
        for (at.deps) |dependency| {
            const entry = std.Build.package_map.get(dependency[1]) orelse continue;
            if (!entry.available or entry.run_build == null) continue;
            imports.append(b.allocator, .{ .name = dependency[0], .script = scriptPath(b, own, entry.build_root) }) catch @panic("OOM");
            if ((seen.getOrPut(b.allocator, entry.hash) catch @panic("OOM")).found_existing) continue;
            pending.append(b.allocator, .{ .root = entry.build_root, .deps = entry.deps }) catch @panic("OOM");
        }
        scripts.append(b.allocator, .{ .script = scriptPath(b, own, at.root), .imports = imports.items }) catch @panic("OOM");
    }
    // std.json, not strand: this runs in the build runner, built into every package's build, which fetches strand only for the programs that read with it.
    const text = std.json.Stringify.valueAlloc(b.allocator, scripts.items, .{}) catch @panic("OOM");
    run.addArg("--build-scripts");
    run.addFileArg(b.addWriteFiles().add("build-scripts.json", text));
}

/// The build script of the package at `root`: `build.zig` for the checked package's own, whose
/// files lint names from its root; another's under that package's root.
fn scriptPath(b: *std.Build, own: []const u8, root: []const u8) []const u8 {
    const same = std.mem.eql(u8, std.Io.Dir.path.resolveAlloc(b.allocator, &.{own}) catch @panic("OOM"), std.Io.Dir.path.resolveAlloc(b.allocator, &.{root}) catch @panic("OOM"));
    return if (same) "build.zig" else b.pathJoin(&.{ root, "build.zig" });
}

/// Under the family's policy, each installed artifact the build of `package` makes ReleaseFast or ReleaseSmall
/// while the caller chose no mode fails the lint, unless `Config.release_fast` names it with its measurement; a name that
/// matches no such artifact fails too, so an exception cannot outlive its artifact. Installed is
/// what an install step below the default one copies out: a test the default build only compiles
/// in another mode (shuttle's suite again in ReleaseFast) ships nothing. Developed with bay,
/// the package's install step is its own builder's, and what `dev` installs is `b`'s: both
/// are read.
fn releaseModes(b: *std.Build, package: *std.Build, config: Config) void {
    // `-Doptimize` and `-Drelease`, or Zig's own `--release`, which is no option of the build's.
    if (b.user_input_options.contains("optimize") or b.user_input_options.contains("release") or b.graph.release_mode != .off) return;
    const lint = b.top_level_steps.get("lint") orelse return;
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    var used: std.StringHashMapUnmanaged(void) = .empty;
    var stack: std.ArrayList(*std.Build.Step) = .empty;
    for ([_]*std.Build{ package, b }) |builder| stack.append(b.allocator, builder.getInstallStep()) catch @panic("OOM");
    while (stack.pop()) |step| {
        if ((seen.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) continue;
        for (step.dependencies.items) |next| stack.append(b.allocator, next) catch @panic("OOM");
        const install = step.cast(std.Build.Step.InstallArtifact) orelse continue;
        const artifact = install.artifact;
        const mode = artifact.root_module.optimize orelse continue;
        if (mode != .fast and mode != .small) continue;
        const named = for (config.release_fast) |entry| {
            if (std.mem.eql(u8, entry.artifact, artifact.name)) break true;
        } else false;
        if (named) {
            used.put(b.allocator, artifact.name, {}) catch @panic("OOM");
        } else lint.step.dependOn(&b.addFail(b.fmt("release: {s} is installed {t} although no mode was chosen; the family ships ReleaseSafe, or Config.release_fast names it with its measurement", .{ artifact.name, mode })).step);
    }
    for (config.release_fast) |entry| {
        if (entry.reason.len == 0) lint.step.dependOn(&b.addFail(b.fmt("release: {s}: Config.release_fast needs the measurement that says why", .{entry.artifact})).step);
        if (!used.contains(entry.artifact)) lint.step.dependOn(&b.addFail(b.fmt("release: Config.release_fast names {s}, which no installed ReleaseFast or ReleaseSmall artifact is", .{entry.artifact})).step);
    }
}

/// The structure a package that declares none is held to: none (src/layers_default.zig).
pub const default_layers = "src/layers_default.zig";

/// The structure check, for the layers declared at `layers` (a package's own, or
/// `default_layers`), compiled for `target`, which the modules it is given are built for.
/// preflight's own `check` compiles it over the default, which its own gate never takes, so the
/// structure every consumer without layers gets is built and linted.
pub fn structureChecker(b: *std.Build, pkg: *std.Build, target: std.Build.ResolvedTarget, layers: std.Build.LazyPath, gantry: *std.Build.Module, aegis: *std.Build.Module, ensign: *std.Build.Module, conduit: *std.Build.Module, strand: *std.Build.Module) *std.Build.Step.Compile {
    const declared = b.createModule(.{
        .root_source_file = layers,
        .target = target,
        .imports = &.{.{ .name = "gantry", .module = gantry }},
    });
    return b.addExecutable(.{
        .name = "preflight-structure",
        .root_module = b.createModule(.{
            .root_source_file = pkg.path("src/structure.zig"),
            .target = target,
            .optimize = .debug,
            .imports = &.{ .{ .name = "gantry", .module = gantry }, .{ .name = "layers", .module = declared }, .{ .name = "aegis", .module = aegis }, .{ .name = "ensign", .module = ensign }, .{ .name = "conduit", .module = conduit }, .{ .name = "strand", .module = strand } },
        }),
    });
}
