//! preflight's command line: each command, what it takes and its help, read from
//! this declaration by ensign. The build's steps and the generated workflows call
//! these commands with fixed forms (the tests below hold each); a command's own
//! defaults are the hosted job's paths.
const std = @import("std");
const ensign = @import("ensign");
const matrix = @import("checks/matrix.zig");

pub const Cli = struct {
    command: union(enum) {
        plan: Plan,
        generate: Generate,
        facts: Facts,
        lint: Lint,
        surface: Surface,
        gate: Gate,
        targets: Targets,
        options: Options,
        setup,
        prepare: Prepare,
        fetch: Fetch,
        run,
        skip: Skip,
        runners,
        toolchains: Toolchains,
        fuzz_campaign: Campaign,
        fuzz_began: FuzzBegan,
        fuzz_budget: Budget,
        coverage: Coverage,
        instrument: Instrument,
        api_docs: ApiDocs,
        pages: Pages,
        held_git: HeldGit,
        held_git_pin: HeldGitPin,
        pin: Pin,
        measured: Measured,
        unsharded: Unsharded,
        test_arguments: TestArguments,
        counts: Counts,
        ran: Ran,
        cache: Cache,
        maker: Maker,
        machine: Machine,
        compiled: Compiled,
        recorded: Recorded,
        save: Save,
        docs: Docs,
        sources: Sources,
        extra_checks: ExtraChecks,
        snippets: Snippets,
        poisoned: Poisoned,
        remove_objects: RemoveObjects,
    },

    pub const spec: ensign.Spec(@This()) = .{
        .name = "preflight",
        .about = "CI and checks for Zig packages: the hosted jobs and what a release must pass",
        .description = "A package runs these through its build (bay generate, bay gate, ...), which passes the Zig and the modules it exports; the hosted workflows call the rest.",
        .commands = .{
            .setup = .{ .help = "A hosted job's setup: the macOS SDK and Zig's global cache, written to the job's environment" },
            .run = .{ .help = "Run a hosted job: STEP with BUILD_ARGS, its setup first, timed" },
            .runners = .{ .help = "The run's jobs GitHub never gave a runner, each named with its minutes queued, read from the Actions API with GITHUB_TOKEN: the run's last job fails on any" },
        },
    };
};

/// The Zig the build runs, which a command builds and reads the package with.
const zig_exe: ensign.Option = .{ .value_name = "PATH", .hint = .command, .help = "The Zig the package builds with; zig on the path by default" };
/// A module the package exports, as the build passes them, and its `build.zig`.
const module: ensign.Option = .{ .value_name = "NAME=ROOT", .help = "A module the package exports and its root file, repeated: the public surface a release must not break unannounced" };
const working_directory: ensign.Option = .{ .value_name = "DIR", .hint = .directory, .help = "Where the planned jobs run, when not the repository's root (preflight's own gate runs its sample there)" };
const workflow_config: ensign.Option = .{ .value_name = "FILE", .hint = .file, .help = "The workflow configuration; ci/workflow.json of the working directory by default" };
const build_option: ensign.Option = .{ .value_name = "-DNAME=VALUE", .help = "An option the build was configured with, repeated, so the configured graph is the build's" };

pub const Prepare = struct {
    held_git: bool = false,
    find_git: bool = false,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Set up the job's external tools: the held git ci/workflow.json names (ci-held-git), then the package's setup step, when it has one",
        .options = .{
            .held_git = .{ .negatable = false, .help = "The held git alone, which a hosted job holds in a step of its own; a hosted job's setup step leaves it to that step" },
            .find_git = .{ .negatable = false, .help = "Whether the job's git must be built, and nothing built: the runner's own, where it is the held release or newer, named in PREFLIGHT_GIT and `build=false` written to the step's outputs, else `build=true`" },
        },
    };
};

pub const Fetch = struct {
    graph: bool = false,
    zig_exe: ?[]const u8 = null,
    global_cache: ?[]const u8 = null,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Fetch the package's dependencies, retried: what the build asks for with the arguments in BUILD_ARGS, what each build the lint configures asks for where the step STEP runs the lint, and for a package whose build has the step check-consumer the graph that check reads",
        .options = .{
            .graph = .{ .negatable = false, .help = "The graph check-consumer reads alone: every package plain zig build fetches for a consumer, at the revision each manifest pins" },
            .zig_exe = zig_exe,
            .global_cache = .{ .value_name = "DIR", .hint = .directory, .help = "Zig's global cache, where the packages are kept; ZIG_GLOBAL_CACHE_DIR, else the one zig env names, by default" },
        },
    };
};

pub const Plan = struct {
    zig_exe: ?[]const u8 = null,
    config: ?[]const u8 = null,
    tier: matrix.Tier = .ci,
    output: ?[]const u8 = null,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The jobs of a tier as the hosted caller's matrices",
        .options = .{
            .zig_exe = zig_exe,
            .config = .{ .value_name = "FILE", .hint = .file, .help = "The workflow configuration; ci/workflow.json by default" },
            .tier = .{ .help = "The tier whose jobs are planned" },
            .output = .{ .value_name = "FILE", .hint = .file, .help = "Append the matrices to this file; GITHUB_OUTPUT, else standard output, by default" },
        },
    };
};

pub const Generate = struct {
    zig_exe: ?[]const u8 = null,
    config: ?[]const u8 = null,
    manifest: []const u8 = "build.zig.zon",
    working_directory: ?[]const u8 = null,
    self: bool = false,
    drop: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The caller workflow made again for the package's pins and configuration, where it is; .github/workflows/ci.yml when there is none",
        .options = .{
            .zig_exe = zig_exe,
            .config = .{ .value_name = "FILE", .hint = .file, .help = "The workflow configuration; the caller's, else ci/workflow.json, by default" },
            .manifest = .{ .value_name = "FILE", .hint = .file, .help = "The manifest whose preflight pin the caller names" },
            .working_directory = working_directory,
            .self = .{ .negatable = false, .help = "preflight's own caller: pinned to the commit under test" },
            .drop = .{ .value_name = "JOB", .help = "A job of the old caller to let go, repeated" },
        },
    };
};

pub const Facts = struct {
    zig_exe: ?[]const u8 = null,
    build_option: []const []const u8 = &.{},
    options: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The configured build's modules, steps and test roots, as JSON",
        .options = .{
            .zig_exe = zig_exe,
            .build_option = build_option,
            .options = .{ .positional = true, .raw = true, .value_name = "-DNAME=VALUE", .help = "Further options to configure the build with" },
        },
    };
};

/// The lint's halves: the compiled roots and glint's lint over them, bound by compiling (`types`),
/// and every other source check, bound by configuring the build (`source`).
pub const Half = enum { both, source, types };

pub const Lint = struct {
    config: []const u8 = "ci/preflight.json",
    zig_exe: ?[]const u8 = null,
    zig_std: ?[]const u8 = null,
    build_option: []const []const u8 = &.{},
    test_step: []const []const u8 = &.{},
    fix: bool = false,
    release: bool = false,
    half: Half = .both,
    module: []const []const u8 = &.{},
    build_scripts: ?[]const u8 = null,
    compiled: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The caller workflow as generate makes it, the source checks over the repository's files, then the check on the configured build's revisions",
        .options = .{
            .config = .{ .value_name = "FILE", .hint = .file, .help = "The source checks' configuration" },
            .zig_exe = zig_exe,
            .zig_std = .{ .value_name = "DIR", .hint = .directory, .help = "The standard library the package builds with, for the lint's types" },
            .build_option = build_option,
            .module = module,
            .build_scripts = .{ .value_name = "FILE", .hint = .file, .help = "The build scripts the package's build.zig reaches and the dependency scripts each imports by name, as JSON: the build passes it, so lint reads a build script's imports as Zig binds them" },
            .test_step = .{ .value_name = "STEP", .help = "A top-level step CI runs tests under, repeated: a test root is a root file a run under one of them runs; ci by default" },
            .fix = .{ .negatable = false, .help = "Apply glint's deterministic fixes to the sources first (zig build fix): the report is the run before them" },
            .release = .{ .negatable = false, .help = "The release tier's bar: every shipped ban's finding fails (P007, P008, P009 and the rules the packages declare), those the package's profile reports included, which every lint holds under the family's policy; and types are read from the code of every system the package names, the ones an everyday lint leaves included" },
            .half = .{ .value_name = "HALF", .help = "both; source, every check but the compiled roots and glint's lint (what a build with -Dci-lint=false runs); or types, the compiled roots and glint's lint alone (the lint-types step): the hosted plan runs the two halves in two jobs" },
            .compiled = .{ .value_name = "BINARY", .hint = .file, .help = "A compiled root the build made with Zig's self-hosted x86_64 backend (a test root, or the root of the exported modules' public declarations), repeated: glint decides a site by a type where one holds its function" },
        },
    };
};

pub const Surface = struct {
    zig_exe: ?[]const u8 = null,
    since: ?[]const u8 = null,
    module: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The public declarations of the modules the package exports, a line per declaration",
        .options = .{
            .zig_exe = zig_exe,
            .since = .{ .value_name = "REVISION", .help = "What changed since this revision: - before a line removed or changed, + before one added" },
            .module = module,
        },
    };
};

pub const Gate = struct {
    zig_exe: ?[]const u8 = null,
    config: ?[]const u8 = null,
    working_directory: ?[]const u8 = null,
    module: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{
        .about = "What a release needs beside its hosted release run: the caller plan generates, the version the CHANGELOG's newest release, and the public API's changes named there",
        .options = .{ .zig_exe = zig_exe, .config = workflow_config, .working_directory = working_directory, .module = module },
    };
};

pub const Targets = struct {
    zig_exe: ?[]const u8 = null,
    config: []const u8 = "ci/workflow.json",
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Compile the package for every configured target, as the release tier's cross-compile jobs do, without linking or running; zig build check runs it",
        .options = .{ .zig_exe = zig_exe, .config = workflow_config },
    };
};

pub const Options = struct {
    zig_exe: ?[]const u8 = null,
    config: []const u8 = "ci/workflow.json",
    planned: bool = false,
    part: ?[]const u8 = null,
    tier: ?[]const u8 = null,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Compile the package once in each value of each boolean and enum option it declares that no configuration gives it, by Zig's analysis alone, side by side; zig build check runs it",
        .options = .{
            .zig_exe = zig_exe,
            .config = workflow_config,
            .planned = .{ .negatable = false, .help = "Run in a planned job too, the options job the plan gives it (ci-options); any other planned job leaves it" },
            .part = .{ .value_name = "I/N", .help = "Compile only the I-th of N parts of the values, dealt by their measured seconds (options_seconds in ci/preflight.lock.json), as a tier's planned options jobs do where it deals them into N" },
            .tier = .{ .value_name = "TIER", .help = "Leave the values the tier's plan leaves, each measured past its options job alone (ci, release), as that tier's planned options jobs do; they compile in a tier with room" },
        },
    };
};

pub const Skip = struct {
    config: []const u8 = "ci/preflight.json",
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Whether the change is documentation alone, which a fast run does not test",
        .options = .{ .config = .{ .value_name = "FILE", .hint = .file, .help = "The source checks' configuration, whose documentation a docs-only change is checked against" } },
    };
};

pub const Measured = struct {
    zig_exe: ?[]const u8 = null,
    config: []const u8 = "ci/workflow.json",
    artifacts: []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The planner's sizes (setup_seconds, legs_seconds, options_seconds, shards) written into ci/preflight.lock.json from a hosted run's timings artifacts, as gh run download leaves them, from the jobs that ran cold; each change printed, and each step left out named with why",
        .options = .{
            .zig_exe = zig_exe,
            .config = workflow_config,
            .artifacts = .{ .positional = true, .value_name = "DIR", .hint = .directory, .help = "Where the run's timings-* artifacts are: gh run download RUN -p 'timings-*' -D DIR" },
        },
    };
};

pub const Pin = struct {
    ref: []const u8,
    manifest: []const u8 = "build.zig.zon",
    config: []const u8 = "ci/workflow.json",
    release: bool = false,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Whether the package's manifest pins the preflight its caller runs, the toolchain recorded is the pinned release's, and each git pin is held by a branch or tag of its remote: a hosted run's first check, so a caller not made again at a re-pin never runs an older preflight than the build calls, and no pin is to a commit its host may collect",
        .options = .{
            .ref = .{ .value_name = "COMMIT", .help = "The preflight commit the caller runs (its preflight-ref)" },
            .release = .{ .negatable = false, .help = "The release tier's check: on a commit that releases the package (the CHANGELOG's newest release is the manifest's version, nothing waits under Unreleased, and no earlier commit has its tag) each git pin also names a tag of its remote, `?ref=<tag>#<commit>`, whose commit is the pin's; on any other, each that does not is named and passes" },
            .manifest = .{ .value_name = "FILE", .hint = .file, .help = "The manifest whose preflight pin is compared" },
            .config = .{ .value_name = "FILE", .hint = .file, .help = "The workflow configuration whose toolchain record is compared" },
        },
    };
};

pub const Sources = struct {
    out: []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The package's source directories and the patterns of its test code, as its glint.json gives them, written as JSON for the structure check",
        .options = .{ .out = .{ .value_name = "FILE", .hint = .file, .help = "Where they are written" } },
    };
};

pub const ExtraChecks = struct {
    config: []const u8 = "ci/preflight.json",
    zig_exe: ?[]const u8 = null,
    /// The preflight and the bay the lint's build was given in place of compiling them.
    checks: ?[]const u8 = null,
    bay: ?[]const u8 = null,
    step: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Run the package's own checks after the lint: one build of the steps the configuration's checks name and those --step does",
        .options = .{
            .config = .{ .value_name = "FILE", .hint = .file, .help = "The source checks' configuration, whose `checks` names the steps" },
            .zig_exe = zig_exe,
            .checks = .{ .value_name = "PATH", .hint = .file, .help = "The preflight their build takes in place of compiling one (its -Dci-checks)" },
            .bay = .{ .value_name = "PATH", .hint = .file, .help = "The bay it takes in place of compiling one (its -Dci-bay)" },
            .step = .{ .value_name = "STEP", .help = "A step to run beside them, repeated: the build passes check-consumer where it has it" },
        },
    };
};

pub const Snippets = struct {
    config: []const u8 = "ci/preflight.json",
    zig_exe: ?[]const u8 = null,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Check the documented snippets alone: a lint that fails, or refuses its configuration, never hides a broken one",
        .options = .{ .config = .{ .value_name = "FILE", .hint = .file, .help = "The source checks' configuration, whose `docs` names the snippets" }, .zig_exe = zig_exe },
    };
};

pub const FuzzBegan = struct {
    step: []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "A fuzzing build's word that all STEP runs before its fuzzers start passed, to the campaign or session that asked for it; the build's own, whose end Zig waits for the fuzzers to say",
        .options = .{ .step = .{ .positional = true, .value_name = "STEP", .help = "The step whose runs passed" } },
    };
};

pub const Campaign = struct {
    cache: []const u8,
    step: []const u8,
    cwd: []const u8 = ".",
    build: []const []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "A fuzzing campaign run and judged on what the fuzzer leaves in the cache",
        .options = .{
            .cache = .{ .value_name = "DIR", .hint = .directory, .help = "The build cache the campaign runs on" },
            .step = .{ .value_name = "STEP", .help = "The step the build fuzzes, which says that what it runs before its fuzzers passed" },
            .cwd = .{ .value_name = "DIR", .hint = .directory, .help = "Where the campaign's build runs" },
            .build = .{ .positional = true, .raw = true, .value_name = "BUILD", .help = "The campaign's build command, after --: the build, its step and --fuzz=<limit>" },
        },
    };
};

pub const Budget = struct {
    minutes: ?u32 = null,
    store: []const u8 = ".zig-cache/preflight-fuzz",
    compile_only: bool = false,
    once: bool = false,
    fuzzer: []const []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The fuzz job: the package's properties fuzzed for a budget of minutes, in shakedown-fuzz sessions, the first finding failing it with its shrunk tape",
        .options = .{
            .minutes = .{ .value_name = "N", .help = "The minutes to fuzz for; else PREFLIGHT_FUZZ_MINUTES, else ci/workflow.json's fuzz_minutes, else 15" },
            .store = .{ .value_name = "DIR", .hint = .directory, .help = "Where the corpora and findings are kept, per package" },
            .compile_only = .{ .negatable = false, .help = "A compile apart of the fuzz job: build each session's build, plain and as --fuzz rebuilds it, compiling only, and fuzz nothing" },
            .once = .{ .negatable = false, .help = "The fuzz step's, at the desk: run FUZZER as it is given, for as long as it runs, with no budget and no store of the job's" },
            .fuzzer = .{ .positional = true, .raw = true, .value_name = "FUZZER", .help = "shakedown-fuzz and its --package, --bay or --zig, and --step, after --" },
        },
    };
};

pub const Coverage = struct {
    package: []const u8 = ".",
    cache: []const u8 = ".zig-cache",
    build: []const []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The coverage job: the tests run in a coverage build, then the package's lines and arms they ran, per file, from the counters each run dumps",
        .options = .{
            .package = .{ .value_name = "DIR", .hint = .directory, .help = "The package's directory: its files are those reported" },
            .cache = .{ .value_name = "DIR", .hint = .directory, .help = "The build's cache: the runs' records go under it" },
            .build = .{ .positional = true, .raw = true, .value_name = "BUILD", .help = "The tests' build in a coverage build, after --: the build, its step and -Dci-coverage=true" },
        },
    };
};

pub const Instrument = struct {
    package: []const u8,
    cache: []const u8,
    out: []const u8,
    root: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The coverage build's sources: the package's module roots' directories copied, each file they import instrumented, with the counters module and its map",
        .options = .{
            .package = .{ .value_name = "DIR", .hint = .directory, .help = "The package's directory" },
            .cache = .{ .value_name = "DIR", .hint = .directory, .help = "The build's cache, which holds no source of the package, wherever it is" },
            .out = .{ .value_name = "DIR", .hint = .directory, .help = "Where the instrumented tree is written, emptied first" },
            .root = .{ .value_name = "PATH", .help = "A module's root, under the package, repeated" },
        },
    };
};

pub const ApiDocs = struct {
    out: []const u8,
    module: []const []const u8 = &.{},
    root: []const []const u8 = &.{},
    import: []const []const u8 = &.{},
    left_out: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Gather each exported module's autodoc into the site's api-docs tree, with its archive; with no module, record that the package exports none",
        .options = .{
            .out = .{ .value_name = "DIR", .hint = .directory, .help = "Where the site's parts go: api-docs/ and api-docs.tar.gz, or api-docs.none" },
            .module = .{ .value_name = "NAME=DIR", .help = "A module's name and the directory autodoc wrote for it, repeated; none for a package that exports no module" },
            .root = .{ .value_name = "FILE", .hint = .file, .help = "The root file of a module of the package's own, repeated: each --module's, in their order, then those they import" },
            .import = .{ .value_name = "I:J:NAME", .help = "The module of --root I imports the one of --root J as NAME (each counted from 0), repeated" },
            .left_out = .{ .value_name = "NAME=DEPENDENCY", .help = "A module the package exports that is another package's, which documents it, repeated: named and left out" },
        },
    };
};

pub const Pages = struct {
    tier: @import("checks/pages.zig").Tier,
    input: []const u8,
    out: []const u8,
    repository: ?[]const u8 = null,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The package's site for GitHub Pages: the run's own part (a release's API docs, a nightly's coverage) and the other's last, with site.json",
        .options = .{
            .tier = .{ .value_name = "TIER", .help = "The run's tier: release or nightly" },
            .input = .{ .value_name = "DIR", .hint = .directory, .help = "The run's part, as its artifact holds it" },
            .out = .{ .value_name = "DIR", .hint = .directory, .help = "Where the site is written" },
            .repository = .{ .value_name = "OWNER/REPO", .help = "Where the other part's last one is fetched from, through gh, and whose Pages the site deploys to: in a job, GITHUB_OUTPUT's deploy says whether it has enabled them" },
        },
    };
};

pub const HeldGit = struct {
    zig_exe: ?[]const u8 = null,
    config: []const u8 = "ci/workflow.json",
    store: ?[]const u8 = null,
    target: ?[]const u8 = null,
    zlib: ?[]const u8 = null,
    libressl: ?[]const u8 = null,
    nghttp2: ?[]const u8 = null,
    curl: ?[]const u8 = null,
    sdk: ?[]const u8 = null,
    copy_to: ?[]const u8 = null,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The held git ci/workflow.json names, in the store: Git for Windows' release unpacked from its portable build, else git built from its release tarball with zig cc and the pinned sources; put first on a hosted job's path",
        .options = .{
            .zig_exe = zig_exe,
            .config = .{ .value_name = "FILE", .hint = .file, .help = "The workflow configuration naming the held git" },
            .store = .{ .value_name = "DIR", .hint = .directory, .help = "Where builds are kept, by release, recipe and target; PREFLIGHT_GIT_STORE, else preflight-git in Zig's global cache" },
            .target = .{ .value_name = "TRIPLE", .help = "The target to build for, as riscv64-linux-musl; this machine's by default" },
            .zlib = .{ .value_name = "DIR", .hint = .directory, .help = "zlib's pinned source" },
            .libressl = .{ .value_name = "DIR", .hint = .directory, .help = "LibreSSL's pinned source" },
            .nghttp2 = .{ .value_name = "DIR", .hint = .directory, .help = "nghttp2's pinned source, which curl speaks HTTP/2 through" },
            .curl = .{ .value_name = "DIR", .hint = .directory, .help = "curl's pinned source" },
            .sdk = .{ .value_name = "DIR", .hint = .directory, .help = "The macOS SDK a macOS build links the base libraries and frameworks of" },
            .copy_to = .{ .value_name = "DIR", .hint = .directory, .help = "Copy the build here as well (the riscv64 machine's image takes it)" },
        },
    };
};

pub const Toolchains = struct {
    archives: []const u8,
    out: []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Write the package hash of each toolchain a preflight release carries, by its runner, of the archives its run offers: one for each of PREFLIGHT_TOOLCHAINS, a JSON list",
        .options = .{
            .archives = .{ .positional = true, .value_name = "DIR", .hint = .directory, .help = "Where the run's toolchain-<runner>.tar.gz archives are" },
            .out = .{ .positional = true, .value_name = "FILE", .hint = .file, .help = "The file to write, which the release carries as toolchains.json" },
        },
    };
};

pub const HeldGitPin = struct {
    version: []const u8,
    config: []const u8 = "ci/workflow.json",
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Name a git release as the package's held git: its tarball's and Git for Windows portable builds' hashes, fetched and written to ci/workflow.json for the diff to show",
        .options = .{
            .version = .{ .positional = true, .value_name = "VERSION", .help = "The release, as 2.56.0" },
            .config = .{ .value_name = "FILE", .hint = .file, .help = "The workflow configuration to write it to" },
        },
    };
};

pub const Unsharded = struct {
    name: []const u8 = "test",
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Fail when the job runs one shard of the tests, which a test runner of the package's own cannot",
        .options = .{ .name = .{ .positional = true, .help = "The test artifact named in the failure" } },
    };
};

pub const TestArguments = struct {
    given: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Fail when a test step is given arguments after --: Zig filters tests as it compiles them, so the runs would never see them",
        .options = .{ .given = .{ .positional = true, .raw = true, .value_name = "ARG", .help = "What followed -- on the zig build command line" } },
    };
};

pub const Ran = struct {
    artifacts: []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Fail a nightly on a test block of the package's sources that no job of it ran, read from the timings its jobs uploaded; the jobs are the matrices in PREFLIGHT_GATE_MATRIX, PREFLIGHT_COMPILE_MATRIX and PREFLIGHT_COMPILED_MATRIX",
        .options = .{
            .artifacts = .{ .positional = true, .value_name = "DIR", .hint = .directory, .help = "Where the run's timings-* artifacts are, a directory each" },
        },
    };
};
pub const Counts = struct {
    records: []const u8 = ".zig-cache/preflight-counts",
    expect: []const []const u8 = &.{},
    parts: []const usize = &.{},
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Count the tests per root after the tests' runs, from the records preflight's runner wrote; fail a run with no record or a binary with no test",
        .options = .{
            .records = .{ .value_name = "DIR", .hint = .directory, .help = "Where the runner wrote the records" },
            .expect = .{ .value_name = "NAME", .help = "The record of a root module the tests ran, repeated" },
            .parts = .{ .value_name = "N", .help = "The processes the binary of the `--expect` before it ran as, each its part, whose records are summed; 1 where none is given" },
        },
    };
};

pub const Cache = struct {
    path: []const u8 = ".zig-cache",
    cap: u64 = 1 << 30,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Prune compiled products, keeping packages and tools",
        .options = .{
            .path = .{ .value_name = "DIR", .hint = .directory, .help = "The cache pruned" },
            .cap = .{ .value_name = "BYTES", .help = "The most the cache may hold, 1 GiB where none is given: past it, every compiled product goes" },
        },
    };
};

pub const Docs = struct {
    config: []const u8 = "ci/preflight.json",
    zig_exe: ?[]const u8 = null,
    region: []const u8 = "usage",
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Render a documentation region its configuration names",
        .options = .{
            .config = .{ .value_name = "FILE", .hint = .file, .help = "The configuration naming each region's generator" },
            .zig_exe = zig_exe,
            .region = .{ .positional = true, .help = "The region, as zig build docs -- <region> names it" },
        },
    };
};

pub const Poisoned = struct {
    out: []const u8,
    depfile: []const u8,
    import: []const []const u8 = &.{},
    roots: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{
        .about = "The declarations whose value is a bare @compileError in the modules rooted at each ROOT, which the generated API root (compiled-roots) leaves unnamed",
        .options = .{
            .out = .{ .value_name = "FILE", .hint = .file, .help = "Where their names are written, a Zig file the API root imports" },
            .depfile = .{ .value_name = "FILE", .hint = .file, .help = "Where the files read are written, a Makefile rule the build's cache reads" },
            .import = .{ .value_name = "I:J:NAME", .help = "The module at ROOT I imports the one at ROOT J as NAME (each counted from 0), repeated" },
            .roots = .{ .positional = true, .value_name = "ROOT", .hint = .file, .help = "A module's root file, repeated" },
        },
    };
};

pub const RemoveObjects = struct {
    folders: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Remove from Zig's cache the objects a check compiled and nothing reads, each with its folder",
        .options = .{ .folders = .{ .positional = true, .value_name = "DIR", .hint = .directory, .help = "An object's folder, o/<hash> of a Zig cache, repeated" } },
    };
};

/// The command line `args` (after the program's name) as preflight reads it.
fn parsed(arena: std.mem.Allocator, args: []const []const u8) !Cli {
    return switch (try ensign.parse(Cli, arena, args, .{})) {
        .parsed => |cli| cli,
        .help, .version, .complete => error.NotACommand,
    };
}

// Each form the build's steps and the generated workflows call, as they call it.
test "plan and generate as the build's steps call them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const generate = (try parsed(arena.allocator(), &.{ "generate", "--zig-exe", "/z/zig", "--self", "--config", "sample/ci/workflow.json", "--working-directory", "sample", "--drop", "a", "--drop", "b" })).command.generate;
    try std.testing.expectEqualStrings("/z/zig", generate.zig_exe.?);
    try std.testing.expect(generate.self);
    try std.testing.expectEqualStrings("sample", generate.working_directory.?);
    try std.testing.expectEqual(2, generate.drop.len);
    const plan = (try parsed(arena.allocator(), &.{ "plan", "--zig-exe", "/z/zig", "--tier", "nightly" })).command.plan;
    try std.testing.expectEqual(.nightly, plan.tier);
    // The caller is generate's alone.
    try std.testing.expectError(error.UnknownOption, parsed(arena.allocator(), &.{ "plan", "--workflow", ".github/workflows/ci.yml" }));
}

test "fetch as a hosted job and the consumer check's step call it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(!(try parsed(arena.allocator(), &.{"fetch"})).command.fetch.graph);
    const fetch = (try parsed(arena.allocator(), &.{ "fetch", "--graph", "--zig-exe", "/z/zig", "--global-cache=/z/cache" })).command.fetch;
    try std.testing.expect(fetch.graph);
    try std.testing.expectEqualStrings("/z/zig", fetch.zig_exe.?);
    try std.testing.expectEqualStrings("/z/cache", fetch.global_cache.?);
}

test "sources as the structure check's step calls it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("/o/sources.json", (try parsed(arena.allocator(), &.{ "sources", "--out=/o/sources.json" })).command.sources.out);
}

test "extra-checks as the lint's step calls it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const extra = (try parsed(arena.allocator(), &.{ "extra-checks", "--config", "ci/preflight.json", "--zig-exe", "/z/zig" })).command.extra_checks;
    try std.testing.expectEqualStrings("ci/preflight.json", extra.config);
    try std.testing.expectEqualStrings("/z/zig", extra.zig_exe.?);
    try std.testing.expectEqual(null, extra.checks);
    try std.testing.expectEqual(null, extra.bay);
    try std.testing.expectEqual(0, extra.step.len);
    const held = (try parsed(arena.allocator(), &.{ "extra-checks", "--checks=/held/preflight", "--bay=/held/bay", "--step=check-consumer" })).command.extra_checks;
    try std.testing.expectEqualStrings("/held/preflight", held.checks.?);
    try std.testing.expectEqualStrings("/held/bay", held.bay.?);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"check-consumer"}), held.step);
}

test "facts and lint take the build's configuration, the options keeping their dashes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const facts = (try parsed(arena.allocator(), &.{ "facts", "--zig-exe", "/z/zig", "--build-option", "-Dci-lint=false", "--build-option", "-Dx", "-Dtarget=x86_64-linux" })).command.facts;
    try std.testing.expectEqualStrings("-Dci-lint=false", facts.build_option[0]);
    try std.testing.expectEqualStrings("-Dx", facts.build_option[1]);
    try std.testing.expectEqualStrings("-Dtarget=x86_64-linux", facts.options[0]);
    const lint = (try parsed(arena.allocator(), &.{ "lint", "--config", "ci/preflight.json", "--zig-exe", "/z/zig", "--zig-std", "/z/lib/std", "--test-step", "ci", "--test-step", "profile-tests", "--build-option", "-Doptimize=Debug" })).command.lint;
    try std.testing.expectEqualStrings("/z/lib/std", lint.zig_std.?);
    try std.testing.expectEqualStrings("profile-tests", lint.test_step[1]);
    try std.testing.expectEqualStrings("-Doptimize=Debug", lint.build_option[0]);
    try std.testing.expectEqual(Half.both, lint.half);
    try std.testing.expectEqual(Half.types, (try parsed(arena.allocator(), &.{ "lint", "--half", "types" })).command.lint.half);
    try std.testing.expectEqual(Half.source, (try parsed(arena.allocator(), &.{ "lint", "--half", "source" })).command.lint.half);
}

test "gate, lint and surface take the build's modules before what the user passes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const gate = (try parsed(a, &.{ "gate", "--zig-exe", "/z/zig", "--module", "build.zig=build.zig", "--module", "pkg=src/root.zig", "--working-directory", "sample" })).command.gate;
    try std.testing.expectEqual(2, gate.module.len);
    try std.testing.expectEqualStrings("sample", gate.working_directory.?);
    // `check`'s compile of each option value, as the build runs it.
    try std.testing.expect((try parsed(a, &.{ "options", "--zig-exe", "/z/zig", "--planned" })).command.options.planned);
    try std.testing.expectEqualStrings("2/3", (try parsed(a, &.{ "options", "--planned", "--part", "2/3" })).command.options.part.?);
    // `check`'s compile of the other targets, as the build runs it.
    try std.testing.expectEqualStrings("ci/workflow.json", (try parsed(a, &.{ "targets", "--zig-exe", "/z/zig" })).command.targets.config);
    try std.testing.expectEqual(1, (try parsed(a, &.{ "lint", "--zig-exe", "/z/zig", "--module", "build.zig=build.zig" })).command.lint.module.len);
    try std.testing.expectEqualStrings("v0.1.0", (try parsed(a, &.{ "surface", "--module", "build.zig=build.zig", "--since", "v0.1.0" })).command.surface.since.?);
    // Releasing is bay's: preflight only verifies.
    for ([_][]const u8{ "release", "land", "ready", "publish", "version" }) |gone| try std.testing.expectError(error.UnknownCommand, parsed(a, &.{gone}));
}

test "the hosted workflows' commands" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("timings", (try parsed(a, &.{ "ran", "timings" })).command.ran.artifacts);
    for ([_][]const u8{ "skip", "runners", "prepare", "run", "fetch", "setup" }) |name| _ = try parsed(a, &.{name});
    try std.testing.expectEqualStrings("toolchains.json", (try parsed(a, &.{ "toolchains", "archives", "toolchains.json" })).command.toolchains.out);
    try std.testing.expect((try parsed(a, &.{ "prepare", "--held-git" })).command.prepare.held_git);
    try std.testing.expect(!(try parsed(a, &.{"prepare"})).command.prepare.held_git);
    try std.testing.expect((try parsed(a, &.{ "prepare", "--find-git" })).command.prepare.find_git);
    try std.testing.expect(!(try parsed(a, &.{"prepare"})).command.prepare.find_git);
    const pin = (try parsed(a, &.{ "pin", "--ref", "c2f1d775a45316a76daf72dcb750c6e343044669" })).command.pin;
    try std.testing.expectEqualStrings("build.zig.zon", pin.manifest);
}

test "the build's helper commands" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const budget = (try parsed(a, &.{ "fuzz-budget", "--", "/s/shakedown-fuzz", "--package", "/p", "--step", "wire" })).command.fuzz_budget;
    try std.testing.expectEqual(@as(?u32, null), budget.minutes);
    try std.testing.expectEqualStrings(".zig-cache/preflight-fuzz", budget.store);
    try std.testing.expectEqualStrings("wire", budget.fuzzer[4]);
    const campaign = (try parsed(a, &.{ "fuzz-campaign", "--step", "unit", "--cache", "/c", "--cwd", "/p", "--", "/z/zig", "build", "unit", "-Dci-hardened=true", "--fuzz=1000" })).command.fuzz_campaign;
    try std.testing.expectEqualStrings("/c", campaign.cache);
    try std.testing.expectEqualStrings("unit", campaign.step);
    try std.testing.expectEqualStrings("ci-properties", (try parsed(a, &.{ "fuzz-began", "ci-properties" })).command.fuzz_began.step);
    try std.testing.expectEqual(5, campaign.build.len);
    try std.testing.expectEqualStrings("--fuzz=1000", campaign.build[4]);
    try std.testing.expectEqualStrings("tests", (try parsed(a, &.{ "unsharded", "tests" })).command.unsharded.name);
    try std.testing.expectEqual(0, (try parsed(a, &.{ "test-arguments", "--" })).command.test_arguments.given.len);
    const given = (try parsed(a, &.{ "test-arguments", "--", "--test-filter", "one" })).command.test_arguments.given;
    try std.testing.expectEqual(2, given.len);
    try std.testing.expectEqualStrings("--test-filter", given[0]);
    const counts = (try parsed(a, &.{ "counts", "--records=.zig-cache/preflight-counts", "--expect", "test-macos-Debug", "--expect", "test-macos-Debug-2" })).command.counts;
    try std.testing.expectEqualStrings(".zig-cache/preflight-counts", counts.records);
    try std.testing.expectEqualStrings("test-macos-Debug-2", counts.expect[1]);
    try std.testing.expectEqual(1 << 30, (try parsed(a, &.{ "cache", "--path", ".zig-cache" })).command.cache.cap);
    try std.testing.expectEqualStrings("api", (try parsed(a, &.{ "docs", "--config", "ci/preflight.json", "--zig-exe", "/z/zig", "api" })).command.docs.region);
    try std.testing.expectEqualStrings("usage", (try parsed(a, &.{ "docs", "--config", "ci/preflight.json", "--zig-exe", "/z/zig" })).command.docs.region);
    const poisoned = (try parsed(a, &.{ "poisoned", "--out=/o/poisoned.zig", "--depfile=/o/poisoned.d", "--import=0:1:lib.tty", "src/root.zig", "/d/lib.zig" })).command.poisoned;
    try std.testing.expectEqualStrings("0:1:lib.tty", poisoned.import[0]);
    try std.testing.expectEqualStrings("/o/poisoned.zig", poisoned.out);
    try std.testing.expectEqualStrings("/o/poisoned.d", poisoned.depfile);
    try std.testing.expectEqual(2, poisoned.roots.len);
    try std.testing.expectEqualStrings("/d/lib.zig", poisoned.roots[1]);
    try std.testing.expectEqualStrings("/c/o/ab", (try parsed(a, &.{ "remove-objects", "/c/o/12", "/c/o/ab" })).command.remove_objects.folders[1]);
}

pub const Machine = struct {
    kind: @import("checks/machine.zig").Kind,
    packages: bool = false,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "A hosted job's test machine made ready on its x86_64 Linux runner: QEMU's system emulation for it, the one package installed and named in the job's summary, and for freebsd /dev/kvm opened to the job by a udev rule",
        .options = .{
            .kind = .{ .positional = true, .value_name = "MACHINE", .help = "riscv64 or freebsd, as the job's matrix names it" },
            .packages = .{ .negatable = false, .help = "Make nothing ready: write the name of the packages the runner has (GITHUB_OUTPUT's packages), which the job keeps the machine's own under" },
        },
    };
};

pub const Maker = struct {
    action: @import("checks/maker.zig").Action,
    dir: []const u8 = "",
    into: ?[]const u8 = null,
    zig_exe: ?[]const u8 = null,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Zig's Maker for the machine a hosted job runs on: `machine` writes its key and name (GITHUB_OUTPUT's native and machine), `carry` compiles its Maker into --into, under this runner's directory, for preflight's run to publish, `take` puts the carried one in --dir when compiled on this machine (GITHUB_OUTPUT's taken), `compile` compiles its Maker into --dir, `place` moves it into Zig's global cache, --into",
        .options = .{
            .action = .{ .positional = true, .value_name = "ACTION", .help = "machine, carry, take, compile or place" },
            .dir = .{ .value_name = "DIR", .hint = .directory, .help = "The Maker's directory, laid out as Zig's global cache" },
            .into = .{ .value_name = "DIR", .hint = .directory, .help = "Zig's global cache, for place; where carry lays out the Maker it compiles" },
            .zig_exe = zig_exe,
        },
    };
};

pub const Compiled = struct {
    action: enum { pack, unpack },
    root: []const u8 = "",
    out: ?[]const u8 = null,
    from: ?[]const u8 = null,
    count: ?usize = null,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "What a compile apart made, for its suite's jobs: `pack` writes Zig's caches under --root (global/ and local/, less their scratch directories) as the tar --out, each file with its mode and time; `unpack` unpacks every tar in --from into --root, refusing a directory that holds none, or fewer than --count, and removes it",
        .options = .{
            .action = .{ .positional = true, .value_name = "ACTION", .help = "pack or unpack" },
            .root = .{ .value_name = "DIR", .hint = .directory, .help = "Where Zig's caches are for a suite compiled apart (PREFLIGHT_CACHE_ROOT)" },
            .out = .{ .value_name = "FILE", .hint = .file, .help = "The tar pack writes" },
            .from = .{ .value_name = "DIR", .hint = .directory, .help = "Where the compiles' artifacts were downloaded, for unpack" },
            .count = .{ .value_name = "N", .help = "The compiles' archives the job takes (the planner's `compiles`), for unpack: fewer means a compile of its suite failed, and the job fails naming it" },
        },
    };
};

pub const Recorded = struct {
    out: []const u8 = "",
    spec_json: []const u8 = "",
    given: []const []const u8 = &.{},
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Write a run of the tests as the build resolved it, for a suite compiled apart's jobs to replay with no Zig: the build helper's, each argument after -- with its role (arg=, cwd=, stdin=, cache=)",
        .options = .{
            .out = .{ .value_name = "FILE", .hint = .file, .help = "Where the run is written" },
            .spec_json = .{ .value_name = "JSON", .help = "The run's name, how it talks, its checks and its environment, as the build configured it" },
            .given = .{ .positional = true, .raw = true, .value_name = "ARG", .help = "The run's arguments, each with its role" },
        },
    };
};

pub const Save = struct {
    compiled: []const u8 = "",
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Which of a hosted job's caches its save keeps (GITHUB_OUTPUT's packages, products and tools: each the job made), and with --compiled the package's compile cache bounded for its save (compiled): what no run made in 14 days goes, and one past 2 GiB is not saved, named in the summary",
        .options = .{
            .compiled = .{ .value_name = "KEY", .help = "The compile cache's key, when it is to be saved (it did not come back under it); empty leaves it as it is" },
        },
    };
};
