const std = @import("std");
const builtin = @import("builtin");
const ci = @import("src/build.zig");
const vm = @import("src/vm.zig");
const toolchain_name = @import("src/toolchain_name.zig");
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
/// The target a package builds a tool its build runs for, in place of `b.graph.host`: the
/// host's in every configuration but the lint's compiled roots, where it is x86_64 Linux, so the
/// tool's sites are decided on every host. `b` is the build that calls `addCi`.
pub const toolTarget = ci.toolTarget;
/// Builds, tests and runs a repository check program as one step.
pub const addCheck = ci.addCheck;
/// Adds `check-consumer`: a project that depends on the package with nothing fetched; and
/// `fetch-consumer`, which fetches the packages it reads.
pub const addConsumerCheck = ci.addConsumerCheck;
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
    const toolchain_runners = b.option([]const u8, "toolchain-runners", "The runners to build the checks and bay for, space-separated (linux linux-arm macos windows windows-arm macos-intel, each also as <runner>-zig-<version>, built only by that Zig); every one when not given") orelse "";
    // A package that depends on preflight builds nothing of it here: its gate
    // installs the tools through addCi.
    if (b.pkg_hash.len != 0) return;
    // The hosted runner's preflight of this commit (`-Dci-checks`), which the runner's commands
    // run in place of the program compiled here; unset, as at hand, the build compiles it.
    const controls = ci.declareCiOptions(b);
    if (controls.checks) |path| {
        if (!addToolchain(b, toolchain_runners)) return;
        return addCommands(b, .{ .prebuilt = path }, repo_root orelse ".");
    }
    const executable = program(b, b, ci.ciTarget(b)) orelse return;
    b.installArtifact(executable);
    if (!addToolchain(b, toolchain_runners)) return;
    addCommands(b, .{ .compiled = executable }, repo_root orelse ".");
}

/// preflight's integration tests in the seven fixed parts its nightly jobs run (`-Dsuite-part`):
/// Windows each part a job, the sixth inside the sample's Windows ReleaseSafe suite and the seventh
/// with the project developed with bay after it; Linux in four jobs (`1-2/7` in hardened-tsan,
/// `3/7` in hardened-fuzz, `4-5/7` in the release legs' job, `6-7/7` in the musl Debug suite).
///
/// Dealt by each test's time on Windows in one nightly, brought to the slowest runner the
/// jobs met there, a znver3. The runners' processors take the same tests in different times
/// (Windows, about 600 tests in four nightlies): znver5 1.00, graniterapids 1.12, znver4 1.20,
/// emeraldrapids 1.23, znver3 1.41, icelake_server 1.45.
///
/// A part's tests are in two binaries that run at once, each its tests one after another: `beside`
/// is the second. A test alone keeps about one core busy of a runner's four. By those times no
/// binary's tests are over 7.5 minutes. Each has a cache of its own for its fixtures' builds
/// (`beside_cache`). Each job's build runs with `-j64` (`ci/workflow.json`): with the default three
/// slots of a runner, the thread that ran the first binary could be the one to start the second's
/// warm run, which then waited for the first's end (hardened-tsan).
///
/// A test added to integration.zig joins a part here, which a test in checks.zig holds every one of
/// them to. A warm run that serves one test runs only in the part that holds it.
const SuitePart = struct { name: []const u8, part: u8, beside: bool = false };
const suite_parts = [_]SuitePart{
    .{ .part = 6, .name = "two lints of one package at once each read compiled roots of their own", .beside = true },
    .{ .part = 4, .name = "a fixture's cleanup removes its link to the packages and leaves the packages", .beside = true },
    .{ .part = 1, .name = "structure runner rejects undeclared imports, production reaching tests and duplicate layer owners" },
    .{ .part = 7, .name = "an option the build passes a dependency that the dependency does not declare fails the tests' step by name", .beside = true },
    .{ .part = 3, .name = "-Dci-lint=false leaves out glint's lint alone: an import of the tests from production still fails the tests' step", .beside = true },
    .{ .part = 4, .name = "arguments after `--` to the tests are refused by name, never a whole run in their place", .beside = true },
    .{ .part = 3, .name = "structure runner walks every configured source root" },
    .{ .part = 3, .name = "format checks owned sources and ignores extracted dependency packages", .beside = true },
    .{ .part = 3, .name = "lint reads each module shape a build makes: options naming paths, an embedded root, a name bound to two files, a negative fixture, copied roots, a runner of the package's own, translate-c's and a Run step's outputs, and a harness owed no run" },
    .{ .part = 6, .name = "glint reads the public surface from the package's exported roots: a type reached through a private alias is no part of it", .beside = true },
    .{ .part = 4, .name = "lint names once a selected file no module of the build compiles, where it imports a module", .beside = true },
    .{ .part = 4, .name = "the lint judges the package and not a run's selection: under -Dsuite=quick it reads the build at the package's defaults and reports as it does without" },
    .{ .part = 1, .name = "the namespace layout leaves out a file the build roots a module at: a directory of module roots needs no entry, files it imports still do", .beside = true },
    .{ .part = 1, .name = "a run of the tests that is no test and never ends is ended at its bound, failing by its step and command, one that makes a module's source too; a bound naming no run is refused", .beside = true },
    .{ .part = 7, .name = "a test run another run of the tests waits for takes preflight's runner, on each of a job's shards", .beside = true },
    .{ .part = 5, .name = "the lint takes a bound that names a run of the tests, in the graph read with no bound program in it" },
    .{ .part = 5, .name = "lint reads the configured graph as the build wrote it: identical to the graph with the bound off, the bound program in none of it" },
    .{ .part = 6, .name = "the cross job's checks take the preflight that runs them, and compile none" },
    .{ .part = 6, .name = "the semantic check compiles each C source of a target once, in Debug, and none beside a check that does" },
    .{ .part = 2, .name = "a file a dependency's build generates is made once, whichever of the build's steps reach it: two instances of the dependency compile one source" },
    .{ .part = 3, .name = "the cross check gives a module's C libc where every compile of the module links it: a public module's own compile does only where the module says so", .beside = true },
    .{ .part = 6, .name = "the semantic check catches an error only a target's or a mode's analysis reaches, and emits nothing" },
    .{ .part = 3, .name = "the count after a run names each test that skipped itself, in one process and from workers" },
    .{ .part = 5, .name = "lint decides a typed ban's site from the build's compiled roots, and counts a site no root holds as not reached", .beside = true },
    .{ .part = 5, .name = "lint-types reads the everyday systems' code alone and says at its end which it left; at the release bar it decides every system's: a module only Windows' build adds, one only a Mac's does, named for arm64 alone, and a branch only Windows compiles, each named with its system; a system with none is named", .beside = true },
    .{ .part = 6, .name = "the lint's halves divide it: lint-types compiles the roots and decides glint's sites alone, and lint -Dci-lint=false runs every other check and compiles no root", .beside = true },
    .{ .part = 7, .name = "lint-types decides a tool the host chooses the target of only where the host is x86_64 Linux, names it elsewhere, and makes no graph again for it; one built for a named other system is no root" },
    .{ .part = 2, .name = "lint-types decides a tool built for toolTarget, and a check program of addCheck, on every host, through the graph its build makes for x86_64 Linux; a root it generates is refused by name where it cannot run; toolTarget is the host's without the roots' option", .beside = true },
    .{ .part = 2, .name = "the lint reads each part of a suite its build splits by a text option, and names a test it reads as another's" },
    .{ .part = 2, .name = "a test module the build gives no mode is run and counted as the Debug one Zig compiles" },
    .{ .part = 5, .name = "the compiled roots hold a program of the package from another instance of it than the lint's: decided where it is built for x86_64 Linux, named where another host chose its target; a package of the same name at another root is none" },
    .{ .part = 3, .name = "the compiled roots compile a test two steps share once, and a test of a module the build makes again alike" },
    .{ .part = 3, .name = "the compiled roots wait on no program a test's options name: each path option compiles as a placeholder", .beside = true },
    .{ .part = 1, .name = "the compiled API roots reach a type function's instance as a type: its methods compile where called, as some refuse its arguments" },
    .{ .part = 6, .name = "the compiled API roots share a compile where their files are apart: programs that each make their own copy of a module compile it once", .beside = true },
    .{ .part = 1, .name = "the compiled roots reach the package's own module as it is: a module an import reaches back, with a flag of its own, is never made again over its file", .beside = true },
    .{ .part = 2, .name = "the compiled roots join the step a build gives glint its own roots by, none in another's place", .beside = true },
    .{ .part = 7, .name = "the compiled roots compile a module that links libc with libc: the module's own flags, never a copy's without them" },
    .{ .part = 7, .name = "the compiled roots keep the libc a module has through a library it links alone, at any depth, and give a program without libc none", .beside = true },
    .{ .part = 5, .name = "the compiled API roots name a test file's declarations in a test build, where alone its code compiles, and a program's in none", .beside = true },
    .{ .part = 2, .name = "lint-types names each system whose code does not all compile, with its first error: a note where ci/workflow.json names no such x86_64 target, and the lint's end where it does", .beside = true },
    .{ .part = 2, .name = "the compiled API roots never share a compile between two modules of one written file: steps alike write one file, which Zig refuses two modules of a compile", .beside = true },
    .{ .part = 3, .name = "the compiled roots hold no module the package exports for another target: one for this host and one for another CPU are left out and named, and a build for no x86_64 system is refused by name before a root compiles", .beside = true },
    .{ .part = 2, .name = "lint refuses by name a build with no target option, which cannot compile the tests for x86_64-linux", .beside = true },
    .{ .part = 1, .name = "the sample's tests shuffle reproducibly with an explicit seed", .beside = true },
    .{ .part = 4, .name = "a red lint and a failing unit test are each reported: the suite runs whatever the lint gives" },
    .{ .part = 3, .name = "without the strict policy a shipped ban only reports, in a release's run too, the CHANGELOG is the project's own, a program installed ReleaseFast is its choice, and a policy misspelt is refused", .beside = true },
    .{ .part = 2, .name = "the strict policy fails each gated finding at its site: a debug print (P005), runtime safety switched off, a shipped ban's old escape form and a pointer made of an integer (P007), a deprecated std function (Z011)", .beside = true },
    .{ .part = 6, .name = "the sample's clean code passes the gate, beside a style rule reported at its site and a shipped ban's site a suppression names" },
    .{ .part = 2, .name = "a project's compiled glint rules run in its lint beside glint's, at the level its configuration names" },
    .{ .part = 6, .name = "a key ci/preflight.json does not hold fails the lint by name, with where it belongs or the nearest key" },
    .{ .part = 4, .name = "a job whose step holds the lint fetches first what each build the lint configures asks for: the lint then runs with no network", .beside = true },
    .{ .part = 4, .name = "the lint alone fetches what another system's build or another job's asks for, and names a build that returns before addCi with every package there", .beside = true },
    .{ .part = 5, .name = "a check that runs a step the lint sits under, or that the build has no step for, is refused by name before any runs" },
    .{ .part = 5, .name = "the steps `checks` names and the consumer check are one build after the lint" },
    .{ .part = 1, .name = "the lint fails on each program and test a build declares after addCi, by name, and on none declared before it", .beside = true },
    .{ .part = 6, .name = "the lint refuses what a tier's hosted job would refuse: a step the build fails by name, a step it has none of, an option it does not declare, and one it takes once given twice", .beside = true },
    .{ .part = 6, .name = "a program for this machine that imports the package's modules is no part of ci-check for another target, and the consumer's program is built for the target its modules are" },
    .{ .part = 6, .name = "a manifest whose version is not the changelog's newest release fails the lint by name", .beside = true },
    .{ .part = 2, .name = "a package with a release behind it passes the lint: the module its build exports is the one its build.zig names, on every host", .beside = true },
    .{ .part = 4, .name = "ci-check compiles the package, a program only a step of its own runs among it, and none of preflight's own program, which the steps its check holds run", .beside = true },
    .{ .part = 2, .name = "a package's step of a name preflight's gate runs fails, by that name, whoever asks for it" },
    .{ .part = 5, .name = "a test binary run by hand names each test that failed, by an error it logged as by one it returned", .beside = true },
    .{ .part = 5, .name = "tests of one group never run together, in one binary's workers or in two binaries, a wait past the watchdog's limit is no stall, and one that crashes lets the next go on", .beside = true },
    .{ .part = 5, .name = "a test that says how many errors it logs passes on that many alone, by hand, under the build and from workers, and a line of another test is none of them", .beside = true },
    .{ .part = 1, .name = "tests whose own watchdog cannot end them are ended by their supervisor as the job's time runs out, and it says so; tests whose turn comes after it are not run, in one line" },
    .{ .part = 5, .name = "a test the default build compiles ReleaseFast passes the lint, and a program it installs ReleaseFast fails it by name", .beside = true },
    .{ .part = 7, .name = "a program the package's build installs ReleaseFast fails the lint of its development build, and passes once Config.release_fast names it" },
    .{ .part = 7, .name = "hosted output appends to existing records" },
    .{ .part = 4, .name = "the lint reads each target's build with the options its entry gives: a module only those add is read", .beside = true },
    .{ .part = 7, .name = "compiled caches never skip a second CI execution" },
    .{ .part = 2, .name = "the lint holds the build to the jobs generate plans: a macOS job of the package's own in ci fits beside its macOS suite, its links on Linux where its build links no framework", .beside = true },
    .{ .part = 2, .name = "compile-only test graph builds foreign binaries without executing failing tests" },
    .{ .part = 7, .name = "the compile check reaches the code a consumer's libc build selects, where Zig ships the target's libc" },
    .{ .part = 5, .name = "the compile check compiles a module's assembly sources for COFF, each to an object of its own", .beside = true },
    .{ .part = 3, .name = "the compile check compiles a C library of several sources and no Zig root for COFF, its first source its own object's", .beside = true },
    .{ .part = 4, .name = "the compile check compiles an installed C library of several sources and no Zig root for COFF, which the tests step depends on" },
    .{ .part = 1, .name = "check leaves no object in the cache, compiles none again while nothing changes, and every build after it finds or makes what it reads" },
    .{ .part = 1, .name = "check compiles the tests for every target of the ci tier, where a test behind another system's branch fails" },
    .{ .part = 4, .name = "shards split the tests once between them by name", .beside = true },
    .{ .part = 3, .name = "a sharded job runs each run that holds no test on one shard, and its other shards leave it out", .beside = true },
    .{ .part = 7, .name = "a hosted run's runner writes each slow test and its binary's time to its progress file as they end, and every test's time to its timings", .beside = true },
    .{ .part = 5, .name = "a hosted run's runner names a test that runs on, and one its watchdog ends, in its progress file while the build holds their output" },
    .{ .part = 2, .name = "a hosted job's tests are dispatched to a worker per core, each the next test as it is free, counted once; the desk's run in one process, or in as many as -Dci-workers says", .beside = true },
    .{ .part = 6, .name = "a path the run gives the tests (--preflight-env) is in their environment, absolute, in one process and in each worker" },
    .{ .part = 7, .name = "a run gives its tests as many and as long arguments as the system takes, in one process and in each worker", .beside = true },
    .{ .part = 3, .name = "two packages built at once in one cache each keep their own count of tests and their own consumer, though their binaries share a name" },
    .{ .part = 2, .name = "a compile apart's build starts the suite's compile at once, no more others beside it than it has chains, and four of the tools it runs" },
    .{ .part = 1, .name = "the ThreadSanitizer run's build deals the compiles of the step it runs, the package's own or the tests, each to one of its compile jobs" },
    .{ .part = 3, .name = "a compile apart of the fuzz runs builds their tests plain and as Zig's --fuzz rebuilds them, so the campaigns compile no test" },
    .{ .part = 4, .name = "the fuzz job's sessions run on the store a compile apart carried, packed and unpacked as a hosted run carries it, though no archive holds a cache's scratch directory", .beside = true },
    .{ .part = 3, .name = "the hardened-fuzz compile job and its campaign's job, carried as a hosted run carries them: the compile fuzzes nothing and leaves no report, the campaign compiles no test and leaves its report" },
    .{ .part = 3, .name = "a suite compiled in two jobs deals its binaries one to each and the rest in turn, each recording its own binaries' runs, and the two every run of the suite's once" },
    .{ .part = 4, .name = "a compile the order names that the tests do not reach, or that it names twice, fails the tests by its name" },
    .{ .part = 6, .name = "-Dci-unpassed runs what failed, crashed or was cut off in whichever run it last was, and nothing that has passed since, in one process and from workers", .beside = true },
    .{ .part = 6, .name = "-Dci-repeat runs each test as often as it says or as its time holds, and ends at the first failure, naming the run and its seed, in one process and from workers", .beside = true },
    .{ .part = 5, .name = "-Dci-results writes what each test did as JUnit's XML and as JSON, a crash's with what it wrote, whatever the run gives", .beside = true },
    .{ .part = 1, .name = "each failed test is reported with all it wrote and no other's words, in one process and from workers" },
    .{ .part = 3, .name = "a failed test that prints memory's bytes is named with their count, its text whole, in one process and in a worker", .beside = true },
    .{ .part = 6, .name = "a dispatched test that crashes its worker fails alone, with what it wrote, and every other test runs once" },
    .{ .part = 3, .name = "a step other than the tests step that runs the tests' run runs every test in a hosted job" },
    .{ .part = 3, .name = "a hosted job's campaign finds the fuzz test of the tests' run its step names", .beside = true },
    .{ .part = 1, .name = "a task that logs with its cancel pending has its line written and its cancel kept, and its test passes", .beside = true },
    .{ .part = 6, .name = "a run records no stack trace per allocation, still fails a leak, and runs the leaking test again to show where it allocated; one of named tests at the desk records them", .beside = true },
    .{ .part = 2, .name = "a crash fails its test alone, and the process the build starts again runs the tests after it", .beside = true },
    .{ .part = 7, .name = "a test's environment holds none of preflight's controls, so a build it starts runs all of its own tests" },
    .{ .part = 1, .name = "the watchdog fails a stalled test by name and phase" },
    .{ .part = 7, .name = "the watchdog names a stalled test that holds the stderr lock, as a hung crash handler does, and ends its process though an exit would hang" },
    .{ .part = 1, .name = "the watchdog names a stalled test that has put a file at its process's stderr" },
    .{ .part = 6, .name = "a test's process holds the same descriptors while the watchdog reads its tree, and a child it starts holds none of the runner's" },
    .{ .part = 4, .name = "the watchdog names the Io teardown of a test that leaves a task running" },
    .{ .part = 3, .name = "a process a test leaves holding the tests' output is named at once, and a crash's report still reaches the build" },
    .{ .part = 1, .name = "a test the watchdog ends leaves no process it started running" },
    .{ .part = 4, .name = "the watchdog ends a test that deadlocks, by name, and lets a test a throttle slows run on far past its limit" },
    .{ .part = 5, .name = "the watchdog ends a test that spins, by name, once it has used its CPU time", .beside = true },
    .{ .part = 6, .name = "the tests' process ends with the runner the build kills" },
    .{ .part = 5, .name = "the consumer check builds the package as a dependency with nothing fetched" },
    .{ .part = 1, .name = "the consumer check calls the functions of the package's build.zig that make a module, and names one that makes none" },
    .{ .part = 1, .name = "a package whose build asks for a lazy dependency is refused by the consumer check, by name, and one that asks in its function passes", .beside = true },
    .{ .part = 1, .name = "the consumer check gives the consumer's build every package the package's manifest depends on, which no list names", .beside = true },
    .{ .part = 6, .name = "a package wired without bay, as sample/zero is, asks its consumers to fetch no preflight", .beside = true },
    .{ .part = 4, .name = "a test runner of its own fails by name while the watchdog is on", .beside = true },
    .{ .part = 4, .name = "a test runner of its own runs with the watchdog off, and fails by name when the tests are sharded", .beside = true },
    .{ .part = 6, .name = "a test's pending cancel survives a stack capture under preflight's runner, and is lost under std's" },
    .{ .part = 3, .name = "a single-threaded build fails by name while the watchdog is on" },
    .{ .part = 6, .name = "a test run with an environment of the build's fails by name", .beside = true },
    .{ .part = 6, .name = "the test log level is a preflight option", .beside = true },
    .{ .part = 3, .name = "an error one test logs fails that test alone, and a fuzz test after it runs" },
    .{ .part = 4, .name = "a fuzz test that skips in the fuzzing build fails the campaign by name instead of being selected forever", .beside = true },
    .{ .part = 5, .name = "a fuzz test two test runs of one campaign hold is named before the fuzzers contend for its corpus", .beside = true },
    .{ .part = 3, .name = "a fuzz input's group tasks on std.testing.io are freed before its leaks are counted" },
    .{ .part = 2, .name = "a fuzzing build refuses a test binary its fuzzed step runs more than once, by name, before Zig's fuzzer races on it" },
    .{ .part = 5, .name = "the semantic check analyzes each public module's API: a public function nothing calls, refused on one target, fails that target's check alone" },
    .{ .part = 4, .name = "the semantic check leaves unnamed a public declaration a target conditional refuses with a @compileError branch, so the target it refuses passes", .beside = true },
    .{ .part = 3, .name = "the semantic check passes a freestanding target: the API root is an object and the tests are named by a runner that needs no system, both analyzed", .beside = true },
    .{ .part = 2, .name = "check analyzes the builds the hardened, fuzzing, ThreadSanitizer and coverage runs make: a file two modules of the hardened build hold fails it, where the plain build passes", .beside = true },
    .{ .part = 2, .name = "check holds the builds it analyzes side by side to the jobs of the build it is in, where the package has a check of its own", .beside = true },
    .{ .part = 4, .name = "the hardened campaign on the tests fuzzes the package's property tests alone, as the fuzz job does, and runs no other test of the suite, not even one beside a property" },
    .{ .part = 4, .name = "a fuzzing build compiles only the property tests the configure-time scan names, in place of a binary's own filters: a test beside them, a binary of none and a second part alike are never analysed" },
    .{ .part = 5, .name = "a fuzzing build runs each binary that compiles otherwise than another of its root: one whose options differ below what the root imports is no copy, and one alike all through is", .beside = true },
    .{ .part = 3, .name = "the fuzz job fails on an input the fuzzer finds failing, and keeps it" },
    .{ .part = 4, .name = "a test that breaks only under a configuration's option fails the package's check in that configuration, as its ci job runs it" },
    .{ .part = 7, .name = "check compiles each value of the package's options, and fails naming an option value that does not compile" },
    .{ .part = 7, .name = "a configuration naming an option the package does not declare fails its check, naming the configuration", .beside = true },
    .{ .part = 7, .name = "a configuration's modules are its options' own: one the default build does not export is checked by that configuration's consumer", .beside = true },
    .{ .part = 1, .name = "a dispatched run compares the branch with main, so a docs-only last commit keeps the gate" },
    .{ .part = 6, .name = "structure runner reads the namespaces' re-exports from ci/layers.zig", .beside = true },
    .{ .part = 5, .name = "the bench contract: ReleaseFast under zig-out/bench, and each program run once by the tests" },
    .{ .part = 5, .name = "ci-link links each benchmark in Debug for its target, never the ReleaseFast one, and no program of this machine's" },
    .{ .part = 4, .name = "a package with benchmarks configures on a branch git keeps packed, its directory pruned, and again once the branch has a loose ref" },
    .{ .part = 7, .name = "without shakedown a stranger's benchmarks are built, smoke-run and run, with nothing compared; the strict policy refuses them" },
    .{ .part = 7, .name = "on Windows C's stdout is no part of the build's protocol, and a test that redirects it leaves the run whole", .beside = true },
    .{ .part = 7, .name = "owner cross objects retain SDK declarations and validate every artifact", .beside = true },
    .{ .part = 6, .name = "a helper program a test names by path is compiled to an object, not linked, for a foreign target" },
    .{ .part = 4, .name = "owner caller regeneration replaces stale pin without a consumer planner" },
    .{ .part = 3, .name = "the plan links the macOS targets on a Mac when one of their builds links a framework", .beside = true },
    .{ .part = 6, .name = "toolchain measuring builds without executing and injects shakedown for a consumer" },
    .{ .part = 2, .name = "a package developed with bay runs the gate from dev, and its consumers fetch none of it", .beside = true },
    .{ .part = 4, .name = "toolchain hardened preserves test allocator ownership and detects write after free", .beside = true },
    .{ .part = 2, .name = "the hardened run backs the test allocator with shakedown's quarantine: a read after free faults at the line" },
    .{ .part = 7, .name = "without shakedown a stranger's hardened run is on std's allocator; the strict policy refuses it", .beside = true },
    .{ .part = 2, .name = "toolchain facts come from the configured build including options and generated test roots", .beside = true },
    .{ .part = 3, .name = "toolchain TSan executes a native consumer and detects an intentional race" },
    .{ .part = 3, .name = "toolchain hosted runner forwards its benchmark control exactly once" },
    .{ .part = 2, .name = "toolchain hosted runner passes the SDK only to a build that declares it" },
    .{ .part = 1, .name = "toolchain hosted runner runs a job folded into the job after its step, in the folded job's directory", .beside = true },
    .{ .part = 4, .name = "a campaign longer than its budget ends before the job's deadline and passes with its run count", .beside = true },
    .{ .part = 4, .name = "toolchain hosted runner refuses a test that joined the tests after addCi read them" },
    .{ .part = 2, .name = "lint fails a test artifact compiled and never run, and passes a root compiled again beside the run that runs it", .beside = true },
    .{ .part = 5, .name = "lint counts the tests a job runs within another as run" },
    .{ .part = 6, .name = "lint takes a test root kept beside the package, in ci, without shipping it", .beside = true },
    .{ .part = 5, .name = "the tests step fails a run root that holds no test", .beside = true },
    .{ .part = 7, .name = "a test artifact two runs run takes preflight's runner in both", .beside = true },
    .{ .part = 3, .name = "toolchain hosted runner prints the tests counted per root" },
    .{ .part = 5, .name = "toolchain canonical sample declares its benchmark artifacts" },
    .{ .part = 1, .name = "toolchain hardened selects LLVM for the native fuzz rebuild", .beside = true },
    .{ .part = 6, .name = "toolchain a fuzzing build builds the fuzz step's tests with LLVM, and only a fuzzing build" },
    .{ .part = 2, .name = "toolchain hardened leaves a module that takes its artifact's mode taking it", .beside = true },
    .{ .part = 2, .name = "every option preflight's build declares, a runner's first configure on an empty cache declares too", .beside = true },
    .{ .part = 6, .name = "owner cross objects preserve expected compile failure diagnostics without an emitted binary" },
    .{ .part = 7, .name = "the coverage job reports each line and arm the tests ran as run, and each they never reach as not, per file", .beside = true },
    .{ .part = 1, .name = "a coverage build runs the tests the package gives preflight alone: no other test of its `test` step, and no source check", .beside = true },
    .{ .part = 1, .name = "a coverage build compiles a test its coverage leg never runs with the plain runner: a ThreadSanitizer step's binary that `check` compiles" },
    .{ .part = 6, .name = "a test whose root a step writes as the build runs is refused by the lint by name: the test and the step", .beside = true },
    .{ .part = 7, .name = "a coverage build compiles a branch where Zig evaluates at compile time by syntax, a declaration's type, `@call`'s modifier or an assembly template, and counts the arms of one beside `++` that runs" },
    .{ .part = 7, .name = "a coverage build compiles a loop that takes the whole default branch quota, at compile time and unrolled at run time: a counter costs none of it", .beside = true },
    .{ .part = 7, .name = "a project bay new makes takes up the gate by the README's own steps, and shakedown before its first property" },
    .{ .part = 7, .name = "a tool whose program is made of what another tool writes is held behind it in a compile apart, one that only a module needs among the four", .beside = true },
    .{ .part = 7, .name = "a compile apart orders a program that makes a module's source ahead of the test that imports it, and takes one named that only a module needs", .beside = true },
    .{ .part = 7, .name = "a program whose module's source a test's run makes is run by every shard, as one that waits for a test is", .beside = true },
    .{ .part = 7, .name = "what follows -- reaches every timed benchmark program, each argument whole and in order" },
    .{ .part = 6, .name = "a benchmark finds the program it drives from the empty directory it runs in, timed and in the smoke run" },
    .{ .part = 7, .name = "a fuzz input gives back every block it freed when it ends, so a campaign holds no more for each input it runs", .beside = true },
    .{ .part = 2, .name = "the step a package names for ThreadSanitizer runs its tests under preflight's runner, one neither its tests nor its fuzz step hold too", .beside = true },
    .{ .part = 3, .name = "a suite job replays its compile's runs with no Zig: the tests, a program their run names by path and one another run names in its arguments, from the caches the compile carried" },
    .{ .part = 4, .name = "the Linux legs' job replays each leg its compiles recorded, the hardened and coverage legs' too, with no Zig, and a leg that fails fails the job once the others ran", .beside = true },
    .{ .part = 3, .name = "the ThreadSanitizer job replays the runs its compile recorded, with no Zig, as a suite job does, where its step is the tests and where it is a step of the package's own" },
    .{ .part = 4, .name = "a compile for a machine's target records its run on the runner that boots it: the machine's host side for the runner, the image made in the compile, the tests as built", .beside = true },
    .{ .part = 1, .name = "a compile for another machine records the setup step's program and the tests of it built for the machine its tests run on, not the compiling one", .beside = true },
    .{ .part = 5, .name = "a compile for a machine's target records its run through the runner's prebuilt host side, by its path, as the toolchain carries preflight-vm", .beside = true },
    .{ .part = 5, .name = "a module's API docs open on its own root and hold the package's committed files it reaches, though a module of it is rooted at the repository's top", .beside = true },
    .{ .part = 5, .name = "a program's package, which exports no module, passes the release tier's API docs step with none to publish and no archive to offer", .beside = true },
    .{ .part = 1, .name = "a module the package exports that is another package's is named and left out of its API docs, and one whose root its own build makes is refused" },
    .{ .part = 2, .name = "a compile for its runner kind's CPU records the setup step's program built for that CPU, not the compiling machine's" },
    .{ .part = 4, .name = "the lint refuses on every host a test run that a suite compiled apart cannot replay, and none where no suite is" },
    .{ .part = 4, .name = "the lint configures a hosted job's build with every value it gives a list option, its own step's and those of a build within it" },
    .{ .part = 4, .name = "a package whose suites compile apart lints on a machine of another architecture than its runners', whose CPU the plan names" },
    .{ .part = 6, .name = "a job that builds the held git says why before it starts, and times the build in its summary" },
    .{ .part = 3, .name = "a compile refuses a run that names a path no suite's job is sure to have, by the run and the path", .beside = true },
    .{ .part = 1, .name = "the build of the lint's checks takes the preflight the lint's was given, and compiles none" },
    .{ .part = 1, .name = "a prebuilt preflight lists what the API roots leave unnamed in one cached run for the roots that reach the same files, and again when a source changes" },
    .{ .part = 2, .name = "a compiled root and an API doc hold their modules' Zig alone: no library, object, C or framework they link is built or looked for" },
    .{ .part = 4, .name = "the lint configures the nightly machines' jobs and asks for none of a machine's packages: no kernel, image or Zig of its own", .beside = true },
    .{ .part = 1, .name = "toolchain hosted runner runs a job folded into a sharded suite's job whole, on whichever shard holds it", .beside = true },
    .{ .part = 3, .name = "a run the tests' run waits for and reads nothing of, though it names an output, runs in the compile job and fails it", .beside = true },
    .{ .part = 3, .name = "a replayed Windows test finds the DLL its build made, in the caches", .beside = true },
    .{ .part = 5, .name = "a process a crashed test leaves writing to the tests' output is named two seconds later, however often it writes" },
    .{ .part = 5, .name = "a module an option adds is the ordinary consumer's to import, not that of the project that gives no option", .beside = true },
    .{ .part = 4, .name = "the lint fails where the build for a system the package runs on cannot be configured, and names the key for one that system alone builds", .beside = true },
    .{ .part = 1, .name = "ci-check compiles an exported module that names no target for the tests' target, its C among it, and the lint reads it" },
};

/// preflight's development: the regression suites, which take shakedown's test
/// doubles, and preflight's gate over its own sources with the checks it ships.
pub fn dev(b: *std.Build, _: type) void {
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this") orelse &.{};
    const package = b.dependency("preflight", .{}).builder;
    // The tests' target: this machine's, or x86_64 Linux for the lint's compiled roots.
    const target = b.standardTargetOptions(.{ .default_target = ci.ciTarget(b).query });
    const gantry = (package.dependencyLazy("gantry", .{ .target = target, .optimize = .debug }) catch return pending(b)).module("gantry");
    // Code rules are glint's; the checks import it as a library. A module that
    // sets no optimize mode takes its importer's, so the tests, which build
    // aegis in Debug for themselves, take glint in Debug and share it.
    const glint = (package.dependencyLazy("glint", .{ .target = target, .optimize = .debug }) catch return pending(b)).module("glint");
    // The command line's tests hold the forms the build and the workflows call it with.
    const ensign = (package.dependencyLazy("ensign", .{ .target = target, .optimize = .debug }) catch return pending(b)).module("ensign");
    // The child processes the checks and their tests run.
    const conduit = (package.dependencyLazy("conduit", .{ .target = target, .optimize = .debug }) catch return pending(b)).module("conduit");
    // The JSON and YAML the checks and their tests read and write.
    const strand = (package.dependencyLazy("strand", .{ .target = target, .optimize = .debug }) catch return pending(b)).module("strand");
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = .debug }).module("shakedown");
    // preflight's own aegis: bay selects one for the whole graph.
    const aegis = package.dependency("aegis", .{ .target = target, .optimize = .debug }).module("aegis");
    const almanac = package.dependency("almanac", .{ .target = target, .optimize = .debug }).module("almanac");
    // The machines' codecs (vm/gzip.zig, vm/freebsd.zig), which the suite tests.
    const warp = (package.dependencyLazy("warp", .{ .target = target, .optimize = .debug }) catch return pending(b)).module("warp");
    const hold = (package.dependencyLazy("hold", .{ .target = target, .optimize = .debug }) catch return pending(b)).module("hold");
    const test_step = b.step("test", "Run the shared check regression suite");
    // The integration tests run fixture packages the way their authors do: through bay; and
    // the checks read CHANGELOG.md with bay's reader of it.
    const bay = package.dependencyLazy("bay", .{ .optimize = .safe }) catch return pending(b);
    // bay's reader of CHANGELOG.md as the suite builds: its aegis is then the suite's own, one
    // module, where the program's (ReleaseSafe, for this machine) would be a second over its files.
    const changelog = (package.dependencyLazy("bay", .{ .target = target, .optimize = .debug }) catch return pending(b)).module("changelog");
    // The hosted runner's preflight and bay of this commit (`-Dci-checks`, `-Dci-bay`), which the
    // tests, the warm runs and every fixture's build take in place of compiling them: then a
    // shard spends its minutes on its tests. Unset, as at hand, the build compiles them.
    const held_checks = ci.prebuilt(b, ci.prebuilt_checks);
    const held_bay = ci.prebuilt(b, ci.prebuilt_bay);
    const bay_program: std.Build.LazyPath = if (held_bay) |path| b.graph.cwdRelativePath(path) else bay.artifact("bay").getEmittedBin();
    const suite_imports: []const std.Build.Module.Import = &.{ .{ .name = "gantry", .module = gantry }, .{ .name = "glint", .module = glint }, .{ .name = "ensign", .module = ensign }, .{ .name = "shakedown", .module = shakedown }, .{ .name = "changelog", .module = changelog }, .{ .name = "aegis", .module = aegis }, .{ .name = "almanac", .module = almanac }, .{ .name = "warp", .module = warp }, .{ .name = "hold", .module = hold }, .{ .name = "conduit", .module = conduit }, .{ .name = "strand", .module = strand } };
    // The integration tests build fixture packages, a heavy leg the nightly tier runs, as it
    // runs riscv64 and FreeBSD: a run without them (the release tier's, the ci tier's smoke)
    // leaves out their tests and the warm runs below, which took most of a ci run's ten minutes
    // before any test ran.
    const fixtures = b.option(bool, "fixtures", "Run the integration tests, which build fixture packages, and warm their fixtures first; false leaves both out (the release tier's run)") orelse true;
    // One fixed part of them (`suite_parts`), as a nightly job runs it: the suite compiled with
    // that part's names, and the units in a binary of their own beside the first part.
    const part = b.option(Part, "suite-part", "Run fixed parts of the integration tests, one of seven (1/7 to 7/7), the fourth and fifth or the last two (4-5/7, 6-7/7) or the first two (1-2/7), or about half of them (1-3/7, 4-7/7), and the units with the first");
    const tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = package.path("src/checks.zig"), .target = target, .optimize = .debug, .imports = suite_imports }), .filters = if (part) |given| partNames(b, given, false) else test_filters });
    tests.root_module.addOptions("suite_options", suiteOptions(b, fixtures, fixtures_cache));
    // The part's second binary (`SuitePart.beside`).
    const beside_names: []const []const u8 = if (part) |given| partNames(b, given, true) else &.{};
    const beside: ?*std.Build.Step.Compile = if (beside_names.len != 0) b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = package.path("src/checks.zig"), .target = target, .optimize = .debug, .imports = suite_imports }), .filters = beside_names }) else null;
    if (beside) |compiled| compiled.root_module.addOptions("suite_options", suiteOptions(b, fixtures, beside_cache));
    // The units and the runner's own tests run once: with every test, or with the first part.
    const with_units = if (part) |given| given.holds(1) else true;
    const units: ?*std.Build.Step.Compile = if (part != null and with_units) b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = package.path("src/checks.zig"), .target = target, .optimize = .debug, .imports = suite_imports }), .filters = test_filters }) else null;
    if (units) |compiled| compiled.root_module.addOptions("suite_options", suiteOptions(b, false, fixtures_cache));
    // What the integration tests read of the build, and with it the programs only the units run,
    // which a part without the units compiles none of.
    const fixture_options = b.addOptions();
    const unit_options = b.addOptions();
    const read = [_]*std.Build.Step.Options{ fixture_options, unit_options };
    // The package's root, resolved: bay's development build names it as
    // `<checkout>/.zig-cache/bay/../..`, which Zig keeps as written, and a replayed suite job,
    // where bay never made `.zig-cache/bay`, could not open it (relic's arm replay, FileNotFound).
    const package_root = std.Io.Dir.path.resolveAlloc(b.allocator, &.{ package.root.root_dir.path orelse ".", package.root.sub_path }) catch @panic("OOM");
    for (read) |options| options.addOptionPathUntracked("root", b.graph.cwdRelativePath(package_root));
    for (read) |options| options.addOptionPathUntracked("zig_std", b.graph.path(.zig_lib, "std"));
    // The run's global Zig cache, for a test whose `HOME` is a directory of its own: Zig finds its
    // global cache under `HOME`, which would leave the test's builds one that is empty.
    for (read) |options| options.addOptionPathUntracked("zig_global_cache", b.graph.path(.global_cache, "."));
    for (read) |options| options.addOptionPath("bay", bay_program);
    // The gate's tests run the preflight program as its user does, and the facts' tests a
    // stand-in for a bay that cannot locate the development build.
    const executable = program(b, package, target) orelse return;
    for (read) |options| options.addOptionPath("preflight", if (held_checks) |path| b.graph.cwdRelativePath(path) else executable.getEmittedBin());
    // What a fixture's build is handed (`-Dci-checks`), where the run holds it.
    for (read) |options| options.addOption(?[]const u8, "checks", held_checks);
    const fake = b.addExecutable(.{ .name = "bay", .root_module = b.createModule(.{ .root_source_file = package.path("src/testing/bay.zig"), .target = target, .optimize = .debug, .imports = &.{.{ .name = "ensign", .module = ensign }} }) });
    unit_options.addOptionPath("fake_bay", fake.getEmittedBin());
    // The bound's tests run its program as the build puts it before a run: Debug, as there.
    const bound = b.addExecutable(.{ .name = "preflight-bound", .root_module = b.createModule(.{ .root_source_file = package.path("src/bound.zig"), .target = target, .optimize = .debug }) });
    unit_options.addOptionPath("bound", bound.getEmittedBin());
    // The machines' QEMU's tests run a program that starts it as preflight-vm does.
    const qemu = b.addExecutable(.{ .name = "preflight-qemu", .root_module = b.createModule(.{ .root_source_file = package.path("src/testing/qemu.zig"), .target = target, .optimize = .debug, .imports = &.{.{ .name = "preflight_qemu", .module = b.createModule(.{ .root_source_file = package.path("src/vm/qemu.zig"), .target = target, .optimize = .debug, .imports = &.{ .{ .name = "aegis", .module = aegis }, .{ .name = "conduit", .module = conduit } } }) }} }) });
    unit_options.addOptionPath("qemu", qemu.getEmittedBin());
    // The held toolchain's tests run the program the toolchain job runs (`zig run`): Debug, as there.
    const held_fetch = b.addExecutable(.{ .name = "preflight-held-fetch", .root_module = b.createModule(.{ .root_source_file = package.path("src/held_fetch.zig"), .target = target, .optimize = .debug }) });
    unit_options.addOptionPath("held_fetch", held_fetch.getEmittedBin());
    const packages_fetch = b.addExecutable(.{ .name = "preflight-packages-fetch", .root_module = b.createModule(.{ .root_source_file = package.path("src/packages_fetch.zig"), .target = target, .optimize = .debug }) });
    unit_options.addOptionPath("packages_fetch", packages_fetch.getEmittedBin());
    const kept_maker = b.addExecutable(.{ .name = "preflight-kept-maker", .root_module = b.createModule(.{ .root_source_file = package.path("src/kept_maker.zig"), .target = target, .optimize = .debug }) });
    unit_options.addOptionPath("kept_maker", kept_maker.getEmittedBin());
    // The programs every hosted job carries its toolchain with (`zig run`), and the one the
    // toolchain job takes preflight's published toolchain with: Debug, as there.
    const carry = b.addExecutable(.{ .name = "preflight-carry", .root_module = b.createModule(.{ .root_source_file = package.path("src/carry.zig"), .target = target, .optimize = .debug }) });
    for (read) |options| options.addOptionPath("carry", carry.getEmittedBin());
    const published_fetch = b.addExecutable(.{ .name = "preflight-published-fetch", .root_module = b.createModule(.{ .root_source_file = package.path("src/published_fetch.zig"), .target = target, .optimize = .debug }) });
    unit_options.addOptionPath("published_fetch", published_fetch.getEmittedBin());
    // The consumer check's program, which a test runs as its build does: Debug, as there.
    const consumer = b.addExecutable(.{ .name = "preflight-consumer", .root_module = b.createModule(.{ .root_source_file = package.path("src/consumer.zig"), .target = target, .optimize = .debug, .imports = &.{ .{ .name = "aegis", .module = aegis }, .{ .name = "ensign", .module = ensign }, .{ .name = "conduit", .module = conduit } } }) });
    unit_options.addOptionPath("consumer", consumer.getEmittedBin());
    // The fetch tests run the Zig the build runs, as `preflight fetch` does.
    for (read) |options| options.addOption([]const u8, "zig", b.graph.zig_exe);
    // The sample as every fixture takes it (src/testing/fixture_shape.zig), written before the
    // suite at one place, which each fixture copies and the ThreadSanitizer warm run builds.
    const fixture_shape = package.path(".zig-cache/fixtures/shape");
    for (read) |options| options.addOptionPathUntracked("fixture_shape", fixture_shape);
    const shape = b.addRunArtifact(b.addExecutable(.{ .name = "preflight-fixture-shape", .root_module = b.createModule(.{ .root_source_file = package.path("src/testing/fixture_shape.zig"), .target = target, .optimize = .debug, .imports = &.{.{ .name = "ensign", .module = ensign }} }) }));
    shape.step.name = "shape the fixtures' sample";
    shape.addDirectoryArg2(package.path("sample"), .{});
    shape.addDirectoryArg2(fixture_shape, .{});
    shape.addDirectoryArg2(package.path("."), .{});
    shape.has_side_effects = true;
    shape.expectExitCode(0);
    // The package developed with bay that the warm run below writes and builds, at one place.
    const developed = package.path(".zig-cache/fixtures/developed");
    for (read) |options| options.addOptionPathUntracked("developed", developed);
    tests.root_module.addOptions("test_options", if (part == null) unit_options else fixture_options);
    if (beside) |compiled| compiled.root_module.addOptions("test_options", fixture_options);
    if (units) |compiled| compiled.root_module.addOptions("test_options", unit_options);
    // The gate below gives every test here preflight's runner, as it does a
    // consumer's tests: the order module's and the watchdog's tests import
    // them as the runner does, so they run under it too.
    const suite_run = b.addRunArtifact(tests);
    const beside_run: ?*std.Build.Step.Run = if (beside) |compiled| b.addRunArtifact(compiled) else null;
    // The fixtures' builds share one cache (integration.zig's fixtureCache), and the first lint
    // in it compiles preflight's checks, runner and tools from cold: here, before any test's
    // watchdog, by the sample's own lint, where it was the cost of whichever test met it first
    // (preflight's own suite on Windows, past its 300 s).
    // Named for its bound (`run_bounds` below): Zig names a command's run by its path.
    const warm = warmLint(b, package, package_root, fixtures_cache, "warm the fixtures' cache", held_checks);
    // A run that holds the program builds none: the tests that build the package take it.
    const program_warmed = fixtures and held_checks == null;
    if (fixtures) {
        suite_run.step.dependOn(&warm.step);
        suite_run.step.dependOn(&shape.step);
        if (program_warmed) suite_run.step.dependOn(&warmProgram(b, package, fixtures_cache, warm_program).step);
        if (beside_run) |run| {
            run.step.dependOn(&warmLint(b, package, package_root, beside_cache, warm_beside, held_checks).step);
            run.step.dependOn(&shape.step);
            if (program_warmed) run.step.dependOn(&warmProgram(b, package, beside_cache, warm_program_beside).step);
        }
    }
    // And the consumers' global cache (consumer.zig's), where a cold consumer build spends most of
    // its time, by the sample's own consumer check: an integration test's consumer builds then
    // compile their own programs alone. Beside the tests, most of which build no consumer: one
    // that does before this ends waits for the compile it needs, as Zig holds each once.
    const warm_consumer = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "--cache-dir" });
    warm_consumer.step.name = "warm the consumers' cache";
    warm_consumer.addDirectoryArg2(package.path(".zig-cache/fixtures"), .{});
    warm_consumer.addArg("check-consumer");
    if (held_checks) |path| warm_consumer.addArg(b.fmt("-D{s}={s}", .{ ci.prebuilt_checks, path }));
    warm_consumer.setEnvironmentVariable("ZIG_LOCAL_CACHE_DIR", b.pathJoin(&.{ package_root, ".zig-cache", fixtures_cache }));
    warm_consumer.setCwd(package.path("sample"));
    warm_consumer.expectExitCode(0);
    warm_consumer.step.dependOn(&warm.step);
    if (fixtures) test_step.dependOn(&warm_consumer.step);
    // And a package developed with bay (`src/testing/developed.zig`), which its integration test
    // runs: a development build compiles from a root of its own, where Zig keys the packages
    // unpacked beside the package by their full paths, so the test's package, made afresh in a
    // temporary directory, compiled preflight's checks, its build runner and the benchmarks from
    // cold inside its bound (200 to 290 s at rest; past 300 s under load). Written at one place
    // and built here, the test finds them compiled.
    const warm_developed = b.addRunArtifact(b.addExecutable(.{ .name = "preflight-developed", .root_module = b.createModule(.{ .root_source_file = package.path("src/testing/developed.zig"), .target = target, .optimize = .debug, .imports = &.{ .{ .name = "ensign", .module = ensign }, .{ .name = "conduit", .module = conduit } } }) }));
    warm_developed.step.name = "warm the fixtures' cache with a package developed with bay";
    warm_developed.addDirectoryArg2(developed, .{});
    warm_developed.addDirectoryArg2(package.path("."), .{});
    warm_developed.addFileArg2(bay_program, .{});
    // In the cache of the binary that holds its test.
    const with_developed = holding(part, developed_test, suite_run, beside_run);
    warm_developed.addDirectoryArg2(package.path(b.fmt(".zig-cache/{s}", .{if (with_developed) |held| held.cache else fixtures_cache})), .{});
    warm_developed.addArg(held_checks orelse "");
    warm_developed.has_side_effects = true;
    warm_developed.expectExitCode(0);
    if (fixtures) if (with_developed) |held| held.run.step.dependOn(&warm_developed.step);
    // And ThreadSanitizer's runtime, which a TSan test compiles from cold (C++ the size of a
    // package: 17 s of the consumer test's 33 s on a Mac at rest, most of its 149 s on a hosted
    // macOS runner), by the sample's own hardened ThreadSanitizer run:
    // here, beside the compile of the suite, where it was the test's own time. On the hosts
    // whose TSan the test runs.
    const host = b.graph.host.result;
    if (holding(part, tsan_test, suite_run, beside_run)) |held| if (fixtures and (host.os.tag == .linux or host.os.tag == .macos) and (host.cpu.arch == .x86_64 or host.cpu.arch == .aarch64)) {
        const warm_tsan = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "--cache-dir" });
        warm_tsan.step.name = "warm the fixtures' cache with ThreadSanitizer";
        warm_tsan.addDirectoryArg2(package.path(b.fmt(".zig-cache/{s}", .{held.cache})), .{});
        warm_tsan.addArg("hardened-tsan");
        if (held_checks) |path| warm_tsan.addArg(b.fmt("-D{s}={s}", .{ ci.prebuilt_checks, path }));
        // In the fixtures' own shape, whose build the test's is: the sample's own build is
        // another runner and another graph, and shared only the runtime (the test still 24 s).
        warm_tsan.setCwd(fixture_shape);
        warm_tsan.step.dependOn(&shape.step);
        warm_tsan.expectExitCode(0);
        held.run.step.dependOn(&warm_tsan.step);
    };
    const suite = &suite_run.step;
    const order = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = package.path("src/order_test.zig"), .target = target, .optimize = .debug }), .filters = test_filters });
    const order_run = b.addRunArtifact(order);
    test_step.dependOn(suite);
    if (beside_run) |run| test_step.dependOn(&run.step);
    if (units) |compiled| test_step.dependOn(&b.addRunArtifact(compiled).step);
    if (with_units) test_step.dependOn(&order_run.step);
    // The process tree's CPU time, by the module name the gate gives every test: a file the
    // runner imports is the runner module's, and a test root naming it by path would hold it twice.
    const cputime = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = package.path("src/cputime_test.zig"), .target = target, .optimize = .debug }), .filters = test_filters });
    if (with_units) test_step.dependOn(&b.addRunArtifact(cputime).step);
    const watch = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = package.path("src/watchdog_test.zig"),
        .target = target,
        .optimize = .debug,
        .imports = &.{.{ .name = "shakedown", .module = shakedown }},
    }), .filters = test_filters });
    const watch_run = &b.addRunArtifact(watch).step;
    if (with_units) test_step.dependOn(watch_run);
    // A run whose arguments are the build's Zig and its library, which runs that Zig: under
    // -Dci-vm, the machine's own Zig (vm.zig's guestZig).
    const zig_argument = b.addRunArtifact(b.addExecutable(.{ .name = "preflight-zig-argument", .root_module = b.createModule(.{
        .root_source_file = package.path("src/vm/zig_argument.zig"),
        .target = target,
        .optimize = .debug,
        .imports = &.{ .{ .name = "ensign", .module = ensign }, .{ .name = "conduit", .module = conduit } },
    }) }));
    zig_argument.addFileArg2(.zig_exe, .{});
    zig_argument.addDirectoryArg2(.zig_lib, .{});
    zig_argument.expectExitCode(0);
    if (with_units) test_step.dependOn(&zig_argument.step);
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
    // Where it runs: the gate gives a test's modules to those the tests step runs.
    if (with_units) check.dependOn(&order.step);
    check.dependOn(&executable.step);
    // What preflight ships that its own gate builds on no path: the structure check over the
    // default layers (a consumer that declares none takes it). Compiled here, it is built, and
    // linted, on every host. So are the test machines' programs, which no package's check builds.
    check.dependOn(&ci.structureChecker(b, package, target, package.path(ci.default_layers), gantry, aegis, ensign, conduit, strand).step);
    vm.addCheck(b, package, check);
    // preflight gates its own sources with the checks it ships: the preflight
    // the gate finds among this build's dependencies is this package.
    // A warm run's bound, each named for its run, which only a run with the fixtures has.
    // A bound for each warm run this build has: a bound naming a run it lacks is refused.
    var warm_bounds: std.ArrayList(ci.RunBound) = .empty;
    if (fixtures) warm_bounds.append(b.allocator, .{ .step = "warm the fixtures' cache", .limit = .fromSeconds(1800), .reason = "the sample's whole lint, which compiles preflight's checks, runner and tools from cold" }) catch @panic("OOM");
    if (fixtures and beside_run != null) warm_bounds.append(b.allocator, .{ .step = warm_beside, .limit = .fromSeconds(1800), .reason = "the sample's whole lint, as the fixtures' cache's" }) catch @panic("OOM");
    if (fixtures) warm_bounds.append(b.allocator, .{ .step = "warm the consumers' cache", .limit = .fromSeconds(1800), .reason = "the sample's consumer check, which compiles the consumers' global cache from cold" }) catch @panic("OOM");
    if (fixtures and with_developed != null) warm_bounds.append(b.allocator, .{ .step = "warm the fixtures' cache with a package developed with bay", .limit = .fromSeconds(1800), .reason = "a development build's checks, build runner and benchmarks, compiled from cold: 200 to 290 s at rest" }) catch @panic("OOM");
    if (program_warmed) warm_bounds.append(b.allocator, .{ .step = warm_program, .limit = .fromSeconds(1800), .reason = "the package build's preflight program, compiled from cold: 3.5 min at load 51" }) catch @panic("OOM");
    if (program_warmed and beside_run != null) warm_bounds.append(b.allocator, .{ .step = warm_program_beside, .limit = .fromSeconds(1800), .reason = "the package build's preflight program, as the fixtures' cache's" }) catch @panic("OOM");
    // Each of the suite's binaries runs in one process in a hosted job, never on the job's workers
    // (`chosen.zig`): a binary's tests share one fixtures' cache, and in one cache four at once took
    // 16 to 22 times each one's time alone (Windows' "lint takes a test root kept beside the
    // package" 24 s alone, 549 s among four, in two nightly runs; Linux's 7 s
    // and 117 s): `beside_cache` says why. The units of a part's job, a binary of their own, still
    // take the workers.
    const unsharded: []const *std.Build.Step.Compile = if (beside) |compiled| b.allocator.dupe(*std.Build.Step.Compile, &.{ tests, compiled }) catch @panic("OOM") else &.{tests};
    ci.addCi(b, package, .{ .tests = test_step, .unsharded = unsharded, .test_timeout = .{ .bound = .{ .limit = .fromSeconds(300), .reason = "an integration test may compile the checks a fixture's gate runs from cold, before the shared fixture cache is warm" } }, .run_bounds = warm_bounds.items, .hardened = .{ .fuzz_step = "profile-tests", .tsan_step = "profile-tests", .fuzz_iterations = 1000 }, .bench = .{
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

/// Parts of `suite_parts` (`-Dsuite-part`): one, the first or last two, or the first or last three. Any other value is
/// no value of the option's, so Zig refuses the build before it runs a step: a step that failed
/// by name left the rest of the suite to run whole first.
const Part = enum {
    @"1/7",
    @"2/7",
    @"3/7",
    @"4/7",
    @"5/7",
    @"6/7",
    @"7/7",
    @"1-2/7",
    @"4-5/7",
    @"6-7/7",
    @"1-3/7",
    @"4-7/7",

    /// Whether these parts hold part `index` (from 1).
    fn holds(part: Part, index: u8) bool {
        return switch (part) {
            .@"1-2/7" => index <= 2,
            .@"4-5/7" => index == 4 or index == 5,
            .@"6-7/7" => index >= 6,
            .@"1-3/7" => index <= 3,
            .@"4-7/7" => index >= 4,
            else => @as(u8, @backingInt(part)) + 1 == index,
        };
    }
};

/// The integration tests a warm run serves alone, which only the part holding them runs.
const developed_test = "a package developed with bay runs the gate from dev, and its consumers fetch none of it";
const tsan_test = "toolchain TSan executes a native consumer and detects an intentional race";

/// The run of a binary of the suite, and the cache its fixtures' builds share.
const Held = struct { run: *std.Build.Step.Run, cache: []const u8 };

/// The binary of `part` that holds the integration test `name`, `suite` or the one beside it; with
/// no part asked for, `suite` holds every one. Null where another part does.
fn holding(part: ?Part, name: []const u8, suite: *std.Build.Step.Run, beside: ?*std.Build.Step.Run) ?Held {
    const first: Held = .{ .run = suite, .cache = fixtures_cache };
    const given = part orelse return first;
    for (suite_parts) |entry| if (std.mem.eql(u8, entry.name, name)) {
        if (!given.holds(entry.part)) return null;
        return if (entry.beside) .{ .run = beside.?, .cache = beside_cache } else first; // safe: a part that holds a test beside has that binary (`partNames`)
    };
    @panic("a warm run names a test suite_parts does not hold");
}

/// The names of `part`'s integration tests, those that run beside its others or those that do not
/// (`SuitePart.beside`), as Zig filters them.
fn partNames(b: *std.Build, part: Part, beside: bool) []const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (suite_parts) |entry| if (part.holds(entry.part) and entry.beside == beside) names.append(b.allocator, entry.name) catch @panic("OOM");
    return names.items;
}

/// The Zig cache the integration tests' builds share, under the package's own.
const fixtures_cache = "fixtures";

/// The one those of the second binary share (`SuitePart.beside`). Zig records a compiled build script by its path from
/// the build's root, `build.zig` in every fixture, so one cache holds the record of one script at a
/// time: two fixtures configured in turn each compile theirs again at every configure, and a lint
/// configures its build many times. Tests that run at once are therefore apart.
const beside_cache = "fixtures-beside";

/// The run that warms `beside_cache`, by the name its bound gives.
const warm_beside = "warm the fixtures' cache of the tests beside";

/// The runs that warm each cache with the package build's program (`warmProgram`).
const warm_program = "warm the fixtures' cache with the program";
const warm_program_beside = "warm the fixtures' cache of the tests beside with the program";

/// The sample's own lint, as the run `name`, in `cache` under the package's cache.
fn warmLint(b: *std.Build, package: *std.Build, package_root: []const u8, cache: []const u8, name: []const u8, held_checks: ?[]const u8) *std.Build.Step.Run {
    const warm = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "--cache-dir" });
    warm.step.name = name;
    warm.addDirectoryArg2(package.path(b.fmt(".zig-cache/{s}", .{cache})), .{});
    warm.addArg("lint");
    if (held_checks) |path| warm.addArg(b.fmt("-D{s}={s}", .{ ci.prebuilt_checks, path }));
    // The builds the lint starts are in that cache too, as the tests' are (`buildFixture`).
    warm.setEnvironmentVariable("ZIG_LOCAL_CACHE_DIR", b.pathJoin(&.{ package_root, ".zig-cache", cache }));
    warm.setCwd(package.path("sample"));
    warm.expectExitCode(0);
    return warm;
}

/// The package build's program, as the run `name`, in `cache` under the package's cache: the hosted
/// runner's tests build it (`--build-file` this build.zig, as the runner does). It is another
/// executable than the gate's `preflight-checks`, so the sample's lint leaves it cold, and its
/// compile (3.5 min at load 51) fell inside the bound of whichever test met it first while the
/// others waited on it. Installed under the cache, where nothing reads it.
fn warmProgram(b: *std.Build, package: *std.Build, cache: []const u8, name: []const u8) *std.Build.Step.Run {
    const warm = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "--cache-dir" });
    warm.step.name = name;
    warm.addDirectoryArg2(package.path(b.fmt(".zig-cache/{s}", .{cache})), .{});
    warm.addArg("--build-file");
    warm.addFileArg2(package.path("build.zig"), .{});
    warm.addArg("--prefix");
    warm.addDirectoryArg2(package.path(b.fmt(".zig-cache/{s}/program", .{cache})), .{});
    warm.setCwd(package.path("sample"));
    warm.expectExitCode(0);
    return warm;
}

/// What the suite's binary is compiled with: whether it holds the integration tests, the cache
/// under the package's own their fixtures' builds share, and the parts `suite_parts` writes,
/// `<part>\t<name>`, which checks.zig's test holds to them.
fn suiteOptions(b: *std.Build, fixture_tests: bool, fixture_cache: []const u8) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption([]const u8, "fixture_cache", fixture_cache);
    options.addOption(bool, "fixture_tests", fixture_tests);
    var entries: std.ArrayList([]const u8) = .empty;
    for (suite_parts) |entry| entries.append(b.allocator, b.fmt("{d}\t{s}", .{ entry.part, entry.name })) catch @panic("OOM");
    options.addOption([]const []const u8, "parts", entries.items);
    return options;
}

/// The preflight program of `package`, built in `b` (`ci.programModule`). Null
/// while a lazy dependency is still to be fetched.
fn program(b: *std.Build, package: *std.Build, target: std.Build.ResolvedTarget) ?*std.Build.Step.Compile {
    return b.addExecutable(.{ .name = "preflight", .root_module = ci.programModule(b, package, target, null) orelse return pendingNull(b) });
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

/// The hosted runners the toolchain builds for. Linux's are musl, linked statically: conduit
/// links libc, and a static build runs on every runner model, where a glibc one needs the
/// runner's own.
const runners = [_]struct { name: toolchain_name.Runner, query: std.Target.Query }{
    .{ .name = .linux, .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl, .cpu_model = .baseline } },
    .{ .name = .@"linux-arm", .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl, .cpu_model = .baseline } },
    .{ .name = .macos, .query = .{ .cpu_arch = .aarch64, .os_tag = .macos, .cpu_model = .baseline } },
    .{ .name = .windows, .query = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu, .cpu_model = .baseline } },
    .{ .name = .@"windows-arm", .query = .{ .cpu_arch = .aarch64, .os_tag = .windows, .abi = .gnu, .cpu_model = .baseline } },
    .{ .name = .@"macos-intel", .query = .{ .cpu_arch = .x86_64, .os_tag = .macos, .cpu_model = .baseline } },
};

/// Adds `toolchain`, which builds the checks for every hosted runner under
/// `<prefix>/<runner>/` (a hosted job builds them into `.preflight-bin`), with no Windows debug
/// database beside a program, so that one job compiles them and the others take the result. False while a lazy dependency is still to be fetched.
fn addToolchain(b: *std.Build, wanted: []const u8) bool {
    const step = b.step("toolchain", "Build the checks and bay for the Linux, macOS and Windows runners, ARM ones and the Intel Mac included, each under <prefix>/<runner>");
    // A run builds the runners its jobs run on (`wanted`, every one when empty): the ci tier has
    // no ARM job, and two ARM builds kept its toolchain past ten minutes.
    var chosen: std.ArrayList(@TypeOf(runners[0])) = .empty;
    if (std.mem.trim(u8, wanted, " ").len == 0) chosen.appendSlice(b.allocator, &runners) catch @panic("OOM");
    var names = std.mem.tokenizeScalar(u8, wanted, ' ');
    while (names.next()) |name| {
        // `<runner>-zig-<version>`: the runner's toolchain built with that Zig, for the jobs that
        // name it (`zig` in ci/workflow.json), which only that Zig builds; its checks go in the
        // runner's directory, and its artifact carries the whole name.
        const label = toolchain_name.parse(name) catch {
            step.dependOn(&b.addFail(b.fmt("toolchain-runners: `{s}` is no runner: linux, linux-arm, macos, windows, windows-arm or macos-intel, each alone or as `<runner>-zig-<version>`", .{name})).step);
            continue;
        };
        if (label.zig) |version| {
            if (!std.mem.eql(u8, version, builtin.zig_version_string)) step.dependOn(&b.addFail(b.fmt("toolchain-runners: `{s}` is built with Zig {s}, and this is Zig {s}", .{ name, version, builtin.zig_version_string })).step);
        }
        for (runners) |runner| if (runner.name == label.runner) chosen.append(b.allocator, runner) catch @panic("OOM");
    }
    for (chosen.items) |runner| {
        const target = b.resolveTargetQuery(runner.query);
        const executable = b.addExecutable(.{ .name = "preflight", .root_module = ci.programModule(b, b, target, null) orelse {
            pending(b);
            return false;
        } });
        step.dependOn(&b.addInstallArtifact(executable, .{ .dest_dir = .{ .override = .{ .custom = runner.name.directory() } }, .pdb_dir = .disabled }).step);
        // bay sits beside the checks: the runner runs a package developed with it through it.
        const bay = b.dependencyLazy("bay", .{ .target = target, .optimize = .safe }) catch {
            pending(b);
            return false;
        };
        step.dependOn(&b.addInstallArtifact(bay.artifact("bay"), .{ .dest_dir = .{ .override = .{ .custom = runner.name.directory() } }, .pdb_dir = .disabled }).step);
        // A Linux runner boots the test machines (`-Dci-vm`): preflight-vm and each machine's
        // first process sit beside the checks, which a package's build takes in place of
        // compiling them (src/vm.zig `Programs`).
        if (runner.query.os_tag == .linux) {
            const host = b.addExecutable(.{ .name = vm.runner_name, .root_module = vm.hostModule(b, b, target) orelse {
                pending(b);
                return false;
            } });
            step.dependOn(&b.addInstallArtifact(host, .{ .dest_dir = .{ .override = .{ .custom = runner.name.directory() } } }).step);
            for ([_]vm.Kind{ .riscv64_linux, .x86_64_freebsd }) |kind| {
                const first = b.addExecutable(.{ .name = vm.guestName(kind), .root_module = vm.guestModule(b, b, kind) orelse {
                    pending(b);
                    return false;
                } });
                step.dependOn(&b.addInstallArtifact(first, .{ .dest_dir = .{ .override = .{ .custom = runner.name.directory() } } }).step);
            }
        }
    }
    return true;
}

/// The preflight program a build runs: compiled here, or the one the hosted runner holds.
const Program = union(enum) { compiled: *std.Build.Step.Compile, prebuilt: []const u8 };

/// The steps that run one of the program's subcommands in `root`.
fn addCommands(b: *std.Build, executable: Program, root: []const u8) void {
    for ([_][]const u8{ "plan", "setup", "prepare", "fetch", "run", "cache", "docs", "skip", "maker", "save", "machine" }) |name| {
        if (b.top_level_steps.contains(name)) continue;
        const command = switch (executable) {
            .compiled => |compiled| b.addRunArtifact(compiled),
            .prebuilt => |path| b.addSystemCommand(&.{path}),
        };
        command.addArg(name);
        command.setCwd(b.graph.cwdRelativePath(root));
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
    const gantry = package.dependency("gantry", .{ .target = target, .optimize = optimize }).module("gantry");
    const glint = package.dependency("glint", .{ .target = target, .optimize = optimize }).module("glint");
    const changelog = package.dependency("bay", .{ .target = target, .optimize = optimize }).module("changelog");
    const aegis = package.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis");
    const almanac = package.dependency("almanac", .{ .target = target, .optimize = optimize }).module("almanac");
    const conduit = package.dependency("conduit", .{ .target = target, .optimize = optimize }).module("conduit");
    const strand = package.dependency("strand", .{ .target = target, .optimize = optimize }).module("strand");
    const imports: []const std.Build.Module.Import = &.{ .{ .name = "gantry", .module = gantry }, .{ .name = "glint", .module = glint }, .{ .name = "changelog", .module = changelog }, .{ .name = "aegis", .module = aegis }, .{ .name = "almanac", .module = almanac }, .{ .name = "conduit", .module = conduit }, .{ .name = "strand", .module = strand }, .{ .name = "preflight_order", .module = b.createModule(.{ .root_source_file = package.path("src/order.zig") }) } };
    return b.allocator.dupe(std.Build.Module.Import, &.{
        .{ .name = "checks", .module = b.createModule(.{ .root_source_file = package.path("src/checks.zig"), .target = target, .optimize = optimize, .imports = imports }) },
        .{ .name = "facts", .module = b.createModule(.{ .root_source_file = package.path("src/facts.zig"), .target = target, .optimize = optimize, .imports = imports }) },
        // The configuration loader the benchmark measures is gantry's.
        .{ .name = "gantry", .module = gantry },
    }) catch @panic("OOM");
}
