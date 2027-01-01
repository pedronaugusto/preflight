const std = @import("std");
const builtin = @import("builtin");
const ensign = @import("ensign");
const strand = @import("strand");
const aegis = @import("aegis");
const glint = @import("glint");
const recorded_runs = @import("recorded.zig");
const checks = @import("checks.zig");
const src = checks.source;
const configure = @import("configure.zig");
const facts = @import("facts.zig");
const seen = @import("seen.zig");
const jobs_given = @import("jobs.zig");
const outer = @import("outer.zig");
const watchdog = @import("watchdog.zig");
const bounded = @import("bounded.zig");
const Cli = @import("cli.zig").Cli;
const Command = @FieldType(Cli, "command");
const Half = @import("cli.zig").Half;

comptime {
    if (checks.times.naming_s != watchdog.naming_s) @compileError("checks/times.zig's naming_s is watchdog.zig's");
}
/// Whether this program is the lint alone: one compiled with a project's own rules, which no other
/// command reads (`programModule`, src/build.zig).
const lint_alone = @import("preflight_program_options").lint_alone;

/// A system call's error no std mapping names is printed with its number and where it came
/// from, as a Debug build prints it; its error alone is `Unexpected`
/// (`api-docs` on Linux).
pub const std_options: std.Options = .{ .unexpected_error_tracing = true };

pub fn main(init: std.process.Init) !void {
    // Before the command line: this program started as a run's lifeline has none.
    try bounded.holdLifeline(init);
    // Help and mistakes are answered here, and the program exits.
    const cli = ensign.parseOrExit(Cli, init);
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var c: src.Context = .{ .a = a, .io = init.io, .bound = runBounded };
    c.bay = c.bayFor(init.environ_map);
    c.jobs = outer.given(init.io, a, init.environ_map) catch |err| {
        if (err == error.InvalidJobs) c.report("preflight: {s} is a count of jobs, at least 1, not {s}\n", .{ jobs_given.variable, init.environ_map.get(jobs_given.variable).? }); // safe: only a value set and unreadable is refused
        return err;
    };
    // A run the bound is not put before (the fuzz job's) hands it on here.
    if (c.jobs) |count| try init.environ_map.put(jobs_given.variable, try a.print("{d}", .{count}));
    // The rest of this function is then no part of the program.
    if (comptime lint_alone) return lintAlone(&c, init, cli.command);
    switch (cli.command) {
        .facts => |args| try exportFacts(&c, args),
        .plan => |args| try planCommand(&c, init, args),
        .generate => |args| try generateCommand(&c, args),
        .surface => |args| try surfaceCommand(&c, args),
        .gate => |args| try gateCommand(&c, args),
        .targets => |args| try targetsCommand(c, init.environ_map, args),
        .options => |args| try optionsCommand(c, init.environ_map, args),
        .cache => |args| try checks.cache.trim(c, args.path, .fromRaw(args.cap)),
        .maker => |args| try makerCommand(&c, init.environ_map, args),
        .machine => |args| try machineCommand(c, init.environ_map, args),
        .compiled => |args| try compiledCommand(c, args),
        .recorded => |args| try checks.replay.write(c, args.out, args.spec_json, args.given),
        .save => |args| try saveCommand(c, init.environ_map, args),
        .counts => |args| try checks.counts.check(&c, args.records, args.expect, environment(init.environ_map, "PREFLIGHT_SHARD") orelse "", args.parts, environment(init.environ_map, checks.counts.summary_variable)),
        .ran => |args| try ranCommand(&c, init.environ_map, args),
        .unsharded => |args| if (environment(init.environ_map, "PREFLIGHT_SHARD") != null) {
            c.fail("{s}: a test runner of its own runs every shard's tests; drop the shards or the runner", .{args.name});
        },
        .test_arguments => |args| if (args.given.len != 0) {
            c.fail("the tests take no arguments after `--` (given: {s}): Zig filters tests as it compiles them; name them with -Dtest-filter=NAME", .{try std.mem.join(a, " ", args.given)});
        },
        .setup => try setup(c, init.environ_map),
        .prepare => |args| try prepareCommand(&c, init.environ_map, args),
        .runners => {
            c.summary_path = init.environ_map.get("GITHUB_STEP_SUMMARY");
            try checks.runners.check(&c, init.environ_map);
        },
        .fetch => |args| try fetchCommand(c, init.environ_map, args),
        .fuzz_campaign => |args| {
            c.environ_map = init.environ_map;
            try checks.campaign.run(&c, args.cache, args.cwd, args.step, args.build);
        },
        .fuzz_began => |args| try checks.fuzzed.Began.say(c.io, init.environ_map, args.step),
        .fuzz_budget => |args| {
            c.environ_map = init.environ_map;
            c.summary_path = init.environ_map.get("GITHUB_STEP_SUMMARY");
            if (args.once) return checks.budget.once(&c, args.fuzzer);
            const store = try checks.budget.storeFor(c.a, init.environ_map, args.store);
            if (args.compile_only) return checks.budget.compile(&c, store, args.fuzzer);
            const minutes = try checks.budget.minutes(&c, args.minutes, try c.options("ci/workflow.json"));
            try checks.budget.run(&c, checks.budget.Span.literal("1m").saturatingMul(minutes), store, args.fuzzer);
        },
        .coverage => |args| try coverageCommand(&c, init, args),
        .instrument => |args| try checks.instrument.writeTree(&c, args.package, args.cache, args.out, args.root),
        .api_docs => |args| try apiDocsCommand(&c, init.environ_map, args),
        .pages => |args| try pagesCommand(&c, init, args),
        .held_git => |args| try heldGitCommand(&c, init.environ_map, args),
        .toolchains => |args| {
            c.environ_map = init.environ_map;
            const named = try src.parseValue(a, environment(init.environ_map, "PREFLIGHT_TOOLCHAINS") orelse return error.MissingToolchains);
            const text = try checks.heldtoolchain.hashesOf(&c, args.archives, try src.strings(a, named));
            try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = args.out, .data = text });
        },
        .held_git_pin => |args| try checks.heldgit.pin(&c, args.config, args.version),
        .pin => |args| {
            try checks.workflow.checkPin(&c, args.manifest, args.config, args.ref);
            // And each git pin is one its remote keeps: a branch or a tag holds it.
            var work = try c.makeScratch("preflight-pins");
            defer c.removeScratch(&work);
            try checks.heldpins.check(&c, args.manifest, work.path, args.release);
        },
        .measured => |args| try measuredCommand(&c, args),
        .run => try runGate(c, init.environ_map),
        .skip => |args| try skipCommand(&c, init.environ_map, args),
        .docs => |args| {
            const config = try c.options(args.config);
            if (args.zig_exe) |zig| c.zig = zig;
            const generator = src.get(src.get(config, "docs"), try a.print("zig build docs -- {s}", .{args.region}));
            if (generator == .null_value) return error.UnknownDocumentationRegion;
            try stdout(c, try checks.docs.generate(c, generator));
        },
        .sources => |args| if (try checks.lint_policy.read(&c, .refusals)) |policy| {
            try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = args.out, .data = try src.writeJson(a, .{ .sources = policy.sources(), .test_paths = policy.testPaths() }, .{}) });
        },
        .extra_checks => |args| try extraChecksCommand(&c, init, args),
        .snippets => |args| {
            if (args.zig_exe) |zig| c.zig = zig;
            try checks.docs.check(&c, try c.options(args.config));
        },
        .poisoned => |args| try poisonedCommand(&c, args),
        .remove_objects => |args| try checks.cache.removeObjects(&c, .cwd(), args.folders),
        .lint => |args| try lintReported(&c, init, args),
    }
    if (c.errors != 0) return error.CheckFailed;
}

/// The lint and nothing else: the program compiled with a project's own rules (`lint_alone`).
/// Its build asks the whole preflight for every other command, which this one refuses by name.
fn lintAlone(c: *src.Context, init: std.process.Init, command: Command) !void {
    switch (command) {
        .lint => |args| try lintReported(c, init, args),
        else => {
            const name = try c.a.dupe(u8, @tagName(command));
            std.mem.replaceScalar(u8, name, '_', '-');
            c.fail("preflight: `{s}` is no command of this program, which is the lint alone, compiled with the project's own rules (Config.lint_rules): run it with preflight itself", .{name});
        },
    }
    if (c.errors != 0) return error.CheckFailed;
}

/// `lint`, in either program. A passing lint prints its phases, and all it held where some of
/// that is there to be seen (`notes`); a failing one prints all it found. A hosted job keeps it in
/// the summary either way.
fn lintReported(c: *src.Context, init: std.process.Init, args: @FieldType(Command, "lint")) !void {
    var held: std.Io.Writer.Allocating = .init(c.a);
    c.held = &held;
    const outcome = lintCommand(c, init, args);
    c.held = null;
    if (c.summary_path) |path| if (held.written().len != 0) {
        // The summary is a copy for the hosted job; the outcome below is the check's.
        append(c.*, path, try c.a.print("<details><summary>lint</summary>\n\n```\n{s}```\n</details>\n", .{held.written()})) catch |err| c.report("preflight: lint: the job's summary {s} was not written ({t})\n", .{ path, err });
    };
    // What is said without failing (`notes`) is shown: it is there to be seen.
    if (std.meta.isError(outcome) or c.errors != 0 or c.notes != 0) c.report("{s}", .{held.written()});
    const waiting = try outcome;
    if (c.errors == 0 and waiting.len != 0) c.report("lint: the code of {s} alone is read at the release tier's bar, not here: lint -Dci-release reads it\n", .{try std.mem.join(c.a, ", ", waiting)});
}

/// `prepare`: the job's git and the package's setup step. The hosted workflow owns the attempt
/// deadlines and retries.
fn prepareCommand(c: *src.Context, environ: *std.process.Environ.Map, args: @FieldType(Command, "prepare")) !void {
    // The held git first: a setup step of the package's may run git itself. A hosted
    // job holds it in a step of its own (`--held-git`), whose deadline is a build's,
    // and only where it runs tests; on the machine at hand `prepare` does both. The
    // machine's own git, where it is the release or newer, is the job's, and nothing is
    // configured, fetched or built for it.
    const hosted = std.mem.eql(u8, environ.get("GITHUB_ACTIONS") orelse "", "true");
    // A hosted job asks first (`--find-git`), and restores, builds and saves the store
    // only where the step's output says it builds.
    const config = try c.options("ci/workflow.json");
    const names_git = src.get(config, "git") != .null_value;
    var build = false;
    if (names_git and (args.held_git or args.find_git or !hosted)) {
        const held = checks.heldgit.parse(config) catch null;
        const machine = if (held) |h| try checks.heldgit.machineGit(c, environ, h.version) else null;
        if (if (machine) |git| git.serves else false) {
            const git = machine.?;
            c.report("held-git: the machine's git ({s}, {s}) is git {s} or newer: the job runs it\n", .{ git.path, git.said, held.?.version });
            if (environ.get("GITHUB_ENV")) |env_file| try append(c.*, env_file, try c.a.print("PREFLIGHT_GIT={s}\n", .{git.path}));
        } else if (args.find_git) {
            build = true;
        } else if (if (held) |h| try checks.heldgit.withoutBuild(c, environ, h, builtin.target, try checks.heldgit.defaultStore(c, environ)) else null) |on| {
            // Kept in the store, or Git for Windows' release: no build of the package.
            try firstOnPath(c, environ, on.bin, on.program);
        } else {
            // Minutes of a job, so said before it starts and timed: a replaying job runs no other
            // build. A configuration `parse` refuses is refused by the step, by name.
            const label = if (held) |h| try checks.heldgit.MachineGit.building(c.a, h.version, machine) else "build the held git";
            c.report("held-git: {s}\n", .{label});
            const timer = checks.phases.Timer.begin(c.*, label);
            defer timer.end(c.*, .init(environ));
            try checks.command.execute(c.*, "ci-held-git", try c.buildOf(&.{"ci-held-git"}));
        }
    }
    if (args.find_git) {
        if (environ.get("GITHUB_OUTPUT")) |outputs| try append(c.*, outputs, if (build) "build=true\n" else "build=false\n");
        return;
    }
    if (args.held_git) return;
    if (try setupStep(c.*, environ)) |step| {
        // A suite compiled apart replays the step's runs its compile recorded, with no Zig.
        if (replaying(environ)) {
            var env = try environ.clone(c.a);
            _ = try checks.replay.replay(c.*, &env, try recordedDir(c.*, environ, 0, "setup"));
        } else try checks.command.execute(c.*, step, try c.buildOf(&.{step}));
    }
}

/// `coverage`: the coverage job's report of what its tests ran, in the job's summary too.
fn coverageCommand(c: *src.Context, init: std.process.Init, args: @FieldType(Command, "coverage")) !void {
    c.environ_map = init.environ_map;
    c.summary_path = init.environ_map.get("GITHUB_STEP_SUMMARY");
    try checks.coverage.run(c, args.package, args.cache, args.build);
}

/// `pages`: the package's site, assembled for the run's pages job, which says so in its summary,
/// and whether the job deploys it (GITHUB_OUTPUT's deploy): where the repository publishes a
/// site (`pages.deploys`).
fn pagesCommand(c: *src.Context, init: std.process.Init, args: @FieldType(Command, "pages")) !void {
    c.environ_map = init.environ_map;
    c.summary_path = init.environ_map.get("GITHUB_STEP_SUMMARY");
    const made = try checks.pages.assemble(c, args.tier, args.input, args.out, args.repository, init.environ_map.get("GITHUB_SHA") orelse "", &checks.command.backoff);
    const outputs = init.environ_map.get("GITHUB_OUTPUT");
    if (c.errors != 0) return;
    // A site, or none for the job to upload (`assemble` says why).
    if (outputs) |to| try append(c.*, to, if (made) "site=true\n" else "site=false\n");
    if (!made) return;
    const repository = args.repository orelse return;
    const path = outputs orelse return;
    const deploys = try checks.pages.deploys(c, repository, &checks.command.backoff);
    try append(c.*, path, if (deploys) "deploy=true\n" else "deploy=false\n");
    if (!deploys and c.errors == 0) {
        try stdout(c.*, try c.a.print("::notice title=GitHub Pages::{s} has not enabled GitHub Pages; the site was built and not deployed\n", .{repository}));
        if (c.summary_path) |summary| try append(c.*, summary, try c.a.print("pages: {s} has not enabled GitHub Pages (Settings, Pages, source GitHub Actions): the site was built and not deployed\n", .{repository}));
    }
}

/// `api-docs`: the package's API docs gathered for its site (`pages.apiDocs`), and whether there
/// are any (GITHUB_OUTPUT's docs): a package that exports no module has none, and its release
/// job offers no archive.
fn apiDocsCommand(c: *src.Context, env: *std.process.Environ.Map, args: @FieldType(Command, "api_docs")) !void {
    // The run names the repository and the commit `site.json` gives (`release_data`).
    c.environ_map = env;
    const imports = try c.a.alloc(checks.page_sources.Import, args.import.len);
    for (args.import, imports) |text, *each| each.* = checks.page_sources.parseImport(text, args.root.len) orelse {
        c.fail("api-docs: --import={s} is not I:J:NAME, two of the {d} roots' indices and the name the first imports the second as", .{ text, args.root.len });
        return;
    };
    for (args.left_out) |each| {
        const equals = std.mem.findScalar(u8, each, '=') orelse {
            c.fail("api-docs: --left-out={s} is not NAME=DEPENDENCY", .{each});
            return;
        };
        c.report("api-docs: module `{s}` is the package {s}'s, which documents it: left out\n", .{ each[0..equals], each[equals + 1 ..] });
    }
    const written = try checks.pages.apiDocs(c, args.out, .{ .documented = args.module, .roots = args.root, .imports = imports });
    if (c.errors != 0) return;
    if (env.get("GITHUB_OUTPUT")) |outputs| try append(c.*, outputs, if (written != null) "docs=true\n" else "docs=false\n");
    if (written) |archive| if (env.get("GITHUB_STEP_SUMMARY")) |summary| try append(c.*, summary, try c.a.print("- API docs: {s}, {d:.2} MB, {d} modules\n", .{ checks.pages.docs_archive, @as(f64, @floatFromInt(archive.bytes)) / 1e6, archive.modules }));
}

/// `poisoned`: the declarations the API root leaves unnamed, and the files read for them,
/// absolute, for the build's cache.
fn poisonedCommand(c: *src.Context, args: @FieldType(Command, "poisoned")) !void {
    const imports = try c.a.alloc(checks.poisoned.Import, args.import.len);
    for (args.import, imports) |text, *each| each.* = checks.poisoned.parseImport(text, args.roots.len) orelse {
        c.fail("poisoned: --import={s} is not I:J:NAME, two of the {d} roots' indices and the name the first imports the second as", .{ text, args.roots.len });
        return;
    };
    const found = try checks.poisoned.scan(c.a, c.io, .cwd(), args.roots, imports);
    const here = try std.process.currentPathAlloc(c.io, c.a);
    const files = try c.a.alloc([]const u8, found.files.len);
    for (found.files, files) |file, *absolute| absolute.* = try std.Io.Dir.path.resolveAlloc(c.a, &.{ here, file });
    try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = args.out, .data = try checks.poisoned.render(c.a, found.names) });
    try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = args.depfile, .data = try checks.poisoned.depfile(c.a, args.out, files) });
}

/// `skip`: whether a pull request changes documentation alone, which its ci run does not test.
fn skipCommand(c: *src.Context, env: *std.process.Environ.Map, args: @FieldType(Command, "skip")) !void {
    // A release candidate keeps the whole gate, docs-only or not.
    const only_docs = std.mem.eql(u8, env.get("PREFLIGHT_TIER") orelse "ci", "ci") and try checks.paths.run(c.*, environment(env, "PREFLIGHT_BASE"));
    if (env.get("GITHUB_OUTPUT")) |path| try append(c.*, path, if (only_docs) "docs_only=true\n" else "docs_only=false\n");
    if (only_docs) {
        const config = try c.options(args.config);
        try checks.docs.check(c, config);
    }
}

/// What a caller reads of the package's build (`checks.caller.Build`).
const build_reads: checks.caller.Build = .{ .facts = buildFacts, .options = buildOptions };

/// `c` at work in `directory`, where the gate runs, whose build is developed with bay or not on
/// its own account (preflight's sample is not).
fn gateContext(c: src.Context, directory: aegis.own.Unowned(std.Io.Dir)) src.Context {
    var gate = c;
    gate.dir = directory;
    gate.bay = if (gate.developedWithBay()) c.bay orelse "bay" else null;
    return gate;
}

/// Fills in what the planner reads from the build in `directory`, where the gate runs:
/// the macOS targets whose build links a framework, `sdk_targets` (only their links need a
/// Mac, with Apple's SDK; Zig links any other macOS target on Linux), each read from the build
/// configured for that target, so a framework linked for macOS alone counts: the configured
/// targets, and, for a package that compiles apart (`matrix.compileMinutes`), the macOS runner's
/// own (`matrix.macos_target`), whose suites are compiled on Linux where it links none: no other
/// plan reads it, and a build configured for it alone fetched what a package's development
/// pins, which a gate needs nothing of (the gate tests' fixture pins a preflight that is not
/// there); and whether the
/// build has the fuzz job's step, `fuzzed`: it has when its manifest declares shakedown,
/// read there without configuring the build.
fn buildFacts(c: *src.Context, inputs: *checks.matrix.Inputs, directory: []const u8) anyerror!void {
    const config = inputs.config;
    if (config != .object) return;
    var job_dir: src.OwnedDir = .init(try c.directory().openDir(c.io, directory, .{}));
    defer job_dir.deinit(c.io);
    var gate = gateContext(c.*, .of(job_dir.borrow().*));
    var linking: std.ArrayList([]const u8) = .empty;
    for (try macBuilds(c.a, config)) |each| {
        const options = each.options orelse {
            try linking.append(c.a, each.name);
            continue;
        };
        const snapshot = try facts.read(gate, c.zig, options);
        if (try facts.linksFramework(c.a, snapshot)) try linking.append(c.a, each.name);
    }
    inputs.facts.sdk_targets = linking.items;
    inputs.facts.fuzzed = try checks.manifest.declares(&gate, "shakedown");
}

/// The build of a target: its name, and what configures it, null where one other system alone does.
const TargetBuild = struct { name: []const u8, options: ?[]const []const u8 };

/// The builds `buildFacts` reads: each macOS target's.
fn macBuilds(a: std.mem.Allocator, config: src.Value) ![]const TargetBuild {
    var builds: std.ArrayList(TargetBuild) = .empty;
    const configured = try src.items(src.get(config, "targets"));
    const runner_own: src.Value = .{ .string = checks.matrix.macos_target };
    // A compile_timeout_minutes the planner refuses is refused there, by name.
    const apart = (checks.matrix.compileMinutes(a, config) catch null) != null;
    const read_own = apart and for (configured) |target| {
        if (std.mem.eql(u8, try checks.matrix.targetName(target), checks.matrix.macos_target)) break false;
    } else true;
    for ([_][]const src.Value{ configured, if (read_own) &.{runner_own} else &.{} }) |targets| for (targets) |target| {
        const options = try checks.matrix.crossOptions(a, config, target);
        const name = try checks.matrix.targetName(target);
        const query = std.Target.Query.parse(.{ .arch_os_abi = name }) catch return error.InvalidCrossTarget;
        if (query.os_tag != .macos) continue;
        // One that a single system builds is configured on no other, and needs what that one
        // alone holds: a Mac's own, its SDK.
        try builds.append(a, .{ .name = name, .options = if (checks.matrix.builtOn(target) != null) null else options });
    };
    return builds.items;
}

/// Each option value the build in `directory` declares and no configuration of `config` gives it,
/// by its name: what `generate` lists in the lock.
fn buildOptions(c: *src.Context, config: src.Value, directory: []const u8) anyerror![]const []const u8 {
    var job_dir: src.OwnedDir = .init(try c.directory().openDir(c.io, directory, .{}));
    defer job_dir.deinit(c.io);
    const gate = gateContext(c.*, .of(job_dir.borrow().*));
    return declaredOptionValues(gate, try facts.read(gate, c.zig, try optionsBase(c.a, config)), config);
}

/// `gate`: what a release needs beside its hosted release run, before `bay release` asks
/// for that run: the caller as `plan` generates it, the manifest's version as the
/// CHANGELOG's newest release, and the CHANGELOG naming what the public API changed since
/// the last tag. Each refusal names its fix. The jobs are the hosted tiers': a push runs the
/// ci tier, and bay releases a head once every job of its release tier (`ci/plan.json`) ran
/// green there, in any run; `bay ci` is the ci tier's checks here (the source checks and this machine's tests).
///
/// `--working-directory <dir>` reads the caller of a package whose planned jobs run in
/// `dir` (preflight's own runs its sample there); `--config` defaults to `dir`'s.
fn gateCommand(c: *src.Context, args: @FieldType(Command, "gate")) !void {
    if (args.zig_exe) |zig| c.zig = zig;
    // A caller other than plan generates would have the hosted runs check another release
    // than the one gated here.
    const called = checks.caller.currentCaller(c, args.working_directory, args.config, build_reads) catch |err| switch (err) {
        // Reported where it failed.
        error.CallerRefused => return error.CheckFailed,
        else => return err,
    };
    if (checks.release.held(c, src.policy(try c.options("ci/preflight.json")))) {
        try checks.release.versionAgrees(c);
        try checks.installs.check(c);
        try checks.release.releasesKept(c);
        var builds: checks.release.Builds = .{ .c = c, .configure = configuredModules };
        try checks.release.changelogNamesChanges(c, try modules(c.a, args.module), &builds);
    }
    if (c.errors != 0) return error.CheckFailed;
    try stdout(c.*, if (called) "gate: the caller, the version and the CHANGELOG hold; bay releases a head once every job of its release tier ran green there\n" else try c.a.print("gate: the version and the CHANGELOG hold; the package has no caller, so no hosted run checks it: `{s}` makes one, and bay releases a head once every job of its release tier ran green there\n", .{c.stepCommand("generate")}));
}

/// `generate`: the caller made again for the package's pins and configuration, where it
/// is, or at `.github/workflows/ci.yml` when the package has none, and the lock it is planned
/// with (`checks.lock`).
fn generateCommand(c: *src.Context, args: @FieldType(Command, "generate")) !void {
    errdefer if (checks.matrix.problem.len != 0) c.report("ci/workflow.json: refused: {s}\n", .{checks.matrix.problem});
    if (args.zig_exe) |zig| c.zig = zig;
    const path = checks.caller.generate(c, .{ .working_directory = args.working_directory, .config = args.config, .own = args.self, .manifest = args.manifest, .drops = args.drop }, build_reads) catch |err| switch (err) {
        error.CallerRefused => return error.CheckFailed,
        else => return err,
    };
    c.report("generate: {s} is current\n", .{path});
}

/// `ran`: a nightly judged by the tests its jobs ran (`checks.ran`), the package this directory's.
fn ranCommand(c: *src.Context, env: *std.process.Environ.Map, args: @FieldType(Command, "ran")) !void {
    const a = c.a;
    const policy = (try checks.lint_policy.read(c, .all)) orelse return;
    var jobs: std.ArrayList(checks.ran.Planned) = .empty;
    for ([_][]const u8{ "PREFLIGHT_GATE_MATRIX", "PREFLIGHT_COMPILE_MATRIX", "PREFLIGHT_COMPILED_MATRIX" }) |name| {
        const text = environment(env, name) orelse continue;
        const matrix = strand.json.parseLeaky(struct { include: []const checks.ran.Planned }, a, text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                c.fail("ran: {s} is no matrix of the run's jobs", .{name});
                return;
            },
        };
        try jobs.appendSlice(a, matrix.include);
    }
    if (jobs.items.len == 0) {
        c.fail("ran: the matrices given (PREFLIGHT_GATE_MATRIX, PREFLIGHT_COMPILE_MATRIX, PREFLIGHT_COMPILED_MATRIX) name no job: the nightly's plan says which timings to expect", .{});
        return;
    }
    var timings: std.ArrayList(checks.ran.Timings) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(c.io, args.artifacts, .{ .iterate = true });
    defer dir.close(c.io);
    var entries = dir.iterate();
    while (try entries.next(c.io)) |entry| {
        if (entry.kind != .directory) continue;
        const given = checks.measured.named(entry.name) orelse continue;
        if (given.tier != .nightly) continue;
        try timings.append(a, .{
            .key = try a.dupe(u8, given.key),
            .steps = (try jsonLines(c, dir, entry.name, checks.times.steps_file, checks.times.Ran)).len,
            .tests = try jsonLines(c, dir, entry.name, checks.times.job_file, checks.times.Line),
        });
    }
    const here = try c.directory().realPathFileAlloc(c.io, ".", a);
    try checks.ran.judge(c, checks.times.placeIn(env.get("GITHUB_WORKSPACE"), here), try src.collect(c.*, policy.sources()), jobs.items, timings.items);
}

/// `measured`: the planner's sizes from a run's timings artifacts, written into the lock beside
/// the configuration as the package's plan reads them (`checks.measured`), each change printed.
fn measuredCommand(c: *src.Context, args: @FieldType(Command, "measured")) !void {
    const a = c.a;
    errdefer if (checks.matrix.problem.len != 0) c.report("{s}: refused: {s}\n", .{ args.config, checks.matrix.problem });
    if (args.zig_exe) |zig| c.zig = zig;
    // Planned as the run's caller plans, with the build's facts.
    var inputs = try checks.workflow.inputs(c.*, args.config, .whole);
    try buildFacts(c, &inputs, ".");
    var plans: std.ArrayList(checks.measured.Plan) = .empty;
    for ([_]checks.matrix.Tier{ .ci, .release, .nightly }) |tier| try plans.append(a, .{ .tier = tier, .jobs = try checks.matrix.plan(a, inputs, tier) });
    var artifacts: std.ArrayList(checks.measured.Artifact) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(c.io, args.artifacts, .{ .iterate = true });
    defer dir.close(c.io);
    // One run's artifacts, or a folder of them for each of several runs.
    var walker = try dir.walkSelectively(a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| {
        if (entry.kind != .directory) continue;
        const given = checks.measured.named(entry.basename) orelse {
            if (entry.depth() == 1) try walker.enter(c.io, entry);
            continue;
        };
        const artifact = try a.dupe(u8, entry.path);
        try artifacts.append(a, .{
            .tier = given.tier,
            .key = try a.dupe(u8, given.key),
            .steps = try jsonLines(c, dir, artifact, checks.times.steps_file, checks.times.Ran),
            .tests = try jsonLines(c, dir, artifact, checks.times.job_file, checks.times.Line),
        });
    }
    if (artifacts.items.len == 0) {
        c.fail("measured: {s} holds no timings-<tier>-<key> artifact: gh run download RUN -p 'timings-*' -D {s}", .{ args.artifacts, args.artifacts });
        return error.CheckFailed;
    }
    const written = try checks.measured.writable(a, inputs, plans.items, artifacts.items, try checks.measured.measure(a, inputs, plans.items, artifacts.items));
    const sizes = written.sizes;
    for (sizes.left) |why| c.report("measured: left out: {s}\n", .{why});
    // How old the seed in force has grown, for whoever runs this to see, beside what another gives.
    const in_force = checks.matrix.shardsSeed(inputs.lock);
    for (sizes.deals) |deal| {
        c.report("measured: {s}, {t}, {d} shards: the heaviest has {d}.{d:0>3} of an even share of its tests' time with {s}", .{ deal.name, deal.tier, deal.shards, deal.now / 1000, deal.now % 1000, try seedName(a, in_force) });
        if (deal.chosen) |by| c.report(", {d}.{d:0>3} with {s}", .{ by / 1000, by % 1000, try seedName(a, sizes.seed.?) });
        c.report("\n", .{});
    }
    if (written.refused != null) c.report("measured: a tier's plan refuses the sizes measured, and none is written; the shards' seed adds no job, and is kept or written alone\n", .{});
    const changed = try checks.measured.apply(a, inputs, plans.items, sizes);
    const path = try checks.lock.path(a, args.config);
    var any = false;
    for (checks.lock.sizes) |key| {
        const before = try src.writeJson(a, inputs.lock.size(key), .{});
        const after = try src.writeJson(a, changed.size(key), .{});
        if (std.mem.eql(u8, before, after)) continue;
        any = true;
        c.report("measured: {s}: {s} -> {s}\n", .{ key, before, after });
    }
    if (any) _ = try checks.lock.write(c.*, args.config, changed);
    if (written.refused) |err| return err;
    inputs.lock = changed;
    for ([_]checks.matrix.Tier{ .release, .nightly }) |tier| {
        const budget = checks.matrix.legsBudget(changed, tier);
        for (try checks.matrix.plan(a, inputs, tier)) |job| {
            const took = checks.matrix.legsTake(changed, job);
            if (took > checks.matrix.withRoom(budget)) c.report("measured: {t}: {s} takes {d} s, and up to {d} on a slower runner, past the {d} s a job gives its legs: split a leg with `shards` in ci/workflow.json, or give the tier a job more (`at_most`)\n", .{ tier, job.name, took, took * checks.matrix.slowest_runner / 100, budget });
        }
    }
    if (!any) c.report("measured: {s} is current for the {d} jobs measured\n", .{ path, artifacts.items.len });
}

/// A shards' seed as `measured` says it.
fn seedName(a: std.mem.Allocator, seed: u32) ![]const u8 {
    return if (seed == 0) "no seed" else a.print("seed {d}", .{seed});
}

/// Each whole line of `name` in the artifact `artifact` of `dir` that reads as a `T`; none
/// where the job wrote no such file. A line that does not read is left out: the times are
/// evidence a job wrote as it ran.
fn jsonLines(c: *src.Context, dir: std.Io.Dir, artifact: []const u8, name: []const u8, comptime T: type) ![]const T {
    const text = checks.input.packageFile(c.io, dir, try std.Io.Dir.path.join(c.a, &.{ artifact, name }), c.a) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    var out: std.ArrayList(T) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const parsed = strand.json.parseLeaky(T, c.a, line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        try out.append(c.a, parsed);
    }
    return out.items;
}

/// `plan`: the jobs of a tier as the hosted caller's matrices.
fn planCommand(c: *src.Context, init: std.process.Init, args: @FieldType(Command, "plan")) !void {
    const a = c.a;
    errdefer if (checks.matrix.problem.len != 0) c.report("ci/workflow.json: refused: {s}\n", .{checks.matrix.problem});
    if (args.zig_exe) |zig| c.zig = zig;
    var inputs = try checks.workflow.inputs(c.*, args.config orelse "ci/workflow.json", .whole);
    try buildFacts(c, &inputs, ".");
    const jobs = try checks.matrix.plan(a, inputs, args.tier);
    c.report("plan: {s}\n", .{try checks.matrix.report(a, inputs.config, args.tier, jobs)});
    const value = try checks.matrix.include(a, jobs);
    const output = args.output orelse init.environ_map.get("GITHUB_OUTPUT");
    if (output) |path| {
        try append(c.*, path, try a.print("matrix={s}\n", .{value}));
    } else try stdout(c.*, value);
}

/// What `fix` rewrites before any build reads it: the package's sources, what the repository
/// keeps beside them, and its build script.
fn fixedSources(c: *src.Context, directories: []const []const u8) ![]const src.Source {
    var all: std.ArrayList(src.Source) = .empty;
    try all.appendSlice(c.a, try src.collect(c.*, directories));
    try all.appendSlice(c.a, try src.collectCode(c.*, directories));
    if (try c.exists("build.zig")) try all.append(c.a, try src.Source.parse(c.a, "build.zig", try c.read("build.zig")));
    return all.items;
}

/// The test roots of `run` that neither set of `walked` sources holds, the package's own (an
/// integration suite under `tests/`), read for the fuzz targets they hold: a target is a test
/// wherever the package keeps it.
fn unwalkedRoots(c: *src.Context, run: []const []const u8, walked: []const []const src.Source) ![]const src.Source {
    var tests: std.ArrayList(src.Source) = .empty;
    for (run) |root| {
        const held = for (walked) |set| {
            const found = for (set) |source| {
                if (src.samePath(root, source.path)) break true;
            } else false;
            if (found) break true;
        } else false;
        if (held or !src.ownPath(root) or !try c.exists(root)) continue;
        try tests.append(c.a, try src.Source.parse(c.a, root, try c.read(root)));
    }
    return tests.items;
}

/// `lint`: the source checks over the repository's files, then the check on the configured build's
/// revisions. The systems whose code waits for the release tier's bar (`Typed.waiting`).
fn lintCommand(c: *src.Context, init: std.process.Init, args: @FieldType(Command, "lint")) ![]const []const u8 {
    const a = c.a;
    const config = try c.options(args.config);
    try checks.keys.refuseUnknown(c, args.config, config, .preflight);
    // What a release says of the package (`site.json`): refused at the lint, not first at a release.
    checks.release_data.check(c, args.config, config);
    if (args.zig_exe) |zig| c.zig = zig;
    // What the package's sources and its test code are, and how a finding weighs: every check
    // below asks this one policy.
    var policy = (try checks.lint_policy.read(c, .all)) orelse return &.{};
    // Each stage that runs a build is a phase, as the source checks are (`lint`).
    const log = checks.phases.Log.init(init.environ_map);
    // A caller other than generate makes would have the hosted runs check other jobs than
    // ci/workflow.json declares: refused here, before a push, not first at a release's gate.
    if (args.half != .types) {
        const timer = checks.phases.Timer.begin(c.*, "the hosted caller");
        try checks.caller.lintCaller(c, build_reads);
        timer.end(c.*, log);
    }
    // `fix`: a form this Zig took out of the language does not parse, so neither the configured
    // build nor the compiled roots would read its file; glint's rewrite of it goes first.
    if (args.fix) try checks.glint.repairDropped(c, try fixedSources(c, policy.sources()), policy.vendored());
    var timer = checks.phases.Timer.begin(c.*, "the configured build");
    const snapshot = try facts.read(c.*, c.zig, args.build_option);
    timer.end(c.*, log);
    if (args.half != .types) try refuseChecks(c, args.config, config, snapshot);
    // The jobs the lint holds the build to are the ones generate and plan make: the
    // configuration with the lock and the build's facts (`buildFacts`). Read raw, it planned the macOS links a
    // package's build never makes on the Mac's runners, and visor's ci, with a macOS job of its
    // own, was refused past its two macOS runners where generate fitted it.
    var workflow = try checks.workflow.inputs(c.*, "ci/workflow.json", .whole);
    try buildFacts(c, &workflow, ".");
    // Each option value the build declares is listed, measured or not, so the plan, which
    // reads the files alone, compiles it in a job of its own (`matrix.listsOptions`).
    if (try checks.caller.plansHere(c)) if (try checks.matrix.unlistedOptions(a, try declaredOptionValues(c.*, snapshot, workflow.config), workflow.lock)) |problem| c.fail("ci/preflight.lock.json: {s}; run `{s}`, which lists them", .{ problem, c.stepCommand("generate") });
    if (args.half != .types) {
        // A configure for each set of options the hosted jobs pass: relic's cold source checks
        // spent 81 s here unnamed.
        timer = .begin(c.*, "the hosted jobs' configured builds");
        try hostedRefusals(c, snapshot, args.build_option, workflow);
        timer.end(c.*, log);
        try nothingFuzzed(c, snapshot);
    }
    timer = .begin(c.*, "the sources");
    const steps = try testSteps(c, config, args.test_step, workflow);
    const roots = try facts.testRoots(a, snapshot, steps, compiled_roots.step);
    const sources = try std.mem.concat(a, src.Source, &.{ try src.collect(c.*, policy.sources()), try facts.generatedSources(c, a, snapshot, compiled_roots.step) });
    // A test root may be in what ships or in what the repository keeps beside it (its
    // checks under ci/, its benchmarks), which is linted and never shipped.
    const code = try src.collectCode(c.*, policy.sources());
    const tests = try unwalkedRoots(c, roots.run, &.{ sources, code });
    // Zig runs a binary's tests only when a run runs it.
    if (args.half != .types) for (roots.unrun) |unrun| c.fail("{s}: its tests are compiled ({s}) and never run: no run under {s} runs a test binary of it; run it with the tests, or drop it", .{ unrun.root, try std.mem.join(a, ", ", unrun.artifacts), try std.mem.join(a, ", ", steps) });
    timer.end(c.*, log);
    c.summary_path = init.environ_map.get("GITHUB_STEP_SUMMARY");
    // The modules of the build for each target the CI builds and each system it runs the suites
    // on, beside this machine's: a module only one of them adds is linted on every run, and an
    // import of it names a module.
    var per_target: std.ArrayList([]const src.BuildModule) = .empty;
    // What stands after `addCi` in the build for this machine or for any of those targets.
    var late: std.array_hash_map.String(void) = .empty;
    try declaredLate(a, &late, snapshot);
    // Zig's library, where std is: `--zig-std` names its `std`.
    const zig_lib = if (args.zig_std) |dir| std.Io.Dir.path.dirname(dir) else null;
    try per_target.append(a, try facts.buildModules(a, snapshot, zig_lib));
    timer = .begin(c.*, "each target's configured build");
    // Those read, and those one other system alone builds: no system's build stands for either.
    var named_targets: std.ArrayList([]const u8) = .empty;
    for (try src.items(src.get(try c.options("ci/workflow.json"), "targets"))) |target| {
        const each = targetBuild(a, args.build_option, workflow.config, target) catch |err| switch (err) {
            error.InvalidTarget => {
                c.fail("lint: a target in ci/workflow.json names no target, so its build's modules are not mapped", .{});
                continue;
            },
            else => return err,
        };
        const name = each.name;
        const options = each.options orelse {
            c.progress("lint: {s} is built on {s} alone, so its build is not configured on this host, nor its modules read\n", .{ name, checks.matrix.builtOn(target).?.name }); // safe: targetBuild gives no options for one built on one system
            try named_targets.append(a, name);
            continue;
        };
        const built = readFetched(c.*, options, snapshot) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (!returnsEarly(c, name, err)) c.fail("lint: the build for {s} could not be configured ({t}), so its modules are not mapped", .{ name, err });
            continue;
        };
        try per_target.append(a, try facts.buildModules(a, built, zig_lib));
        try declaredLate(a, &late, built);
        try named_targets.append(a, name);
    }
    // A build with no target option is this machine's alone.
    if (declares(snapshot, "-Dtarget")) for (try checks.matrix.unmapped(a, workflow.config, named_targets.items, builtin.target.os.tag, builtin.target.cpu.arch)) |system| {
        const options = try systemOptions(a, args.build_option, workflow.config, system);
        const built = try systemBuild(c, system, options, snapshot) orelse continue;
        try per_target.append(a, try facts.buildModules(a, built, zig_lib));
        try declaredLate(a, &late, built);
    };
    timer.end(c.*, log);
    if (args.half != .types and late.count() != 0) c.fail("lint: call addCi last in the build, after every program and test and after addConsumerCheck: it reads what is declared by then, so glint read no types from {s}, declared after it, and ci-check did not compile {s}", .{ try std.mem.join(a, ", ", late.keys()), if (late.count() == 1) "it" else "them" });
    const configured = try facts.unionModules(a, per_target.items);
    const build_modules = if (args.build_scripts) |path| try facts.withBuildScripts(a, configured, try checks.input.document(c.io, std.Io.Dir.cwd(), path, a, .list)) else configured;
    const exported = try modules(a, args.module);
    const exported_roots = try a.alloc([]const u8, exported.len);
    for (exported_roots, exported) |*root, module| root.* = module.root;
    var roots_at: ?src.Context.Scratch = if (args.half == .source) null else try c.makeScratch(compiled_roots.step);
    defer if (roots_at) |*made| c.removeScratch(made);
    if (roots_at != null) timer = .begin(c.*, "compiled roots");
    const typed = try typedRoots(c, snapshot, args, workflow.config, if (roots_at) |made| made.path else null);
    if (roots_at != null) timer.end(c.*, log);
    try lint(c, init.gpa, config, &policy, sources, tests, .{ .modules = build_modules, .std_dir = args.zig_std, .exported = exported_roots }, exported, .{ .fix = args.fix, .release = args.release, .half = args.half, .compiled = typed.roots }, log);
    if (args.half == .types) return typed.waiting;
    // The build names its packages from its root, under bay the development build's.
    const build_root = if (c.bay) |bay| try facts.developmentRoot(c.*, bay) else ".";
    try facts.revisions.check(c, &snapshot.config, snapshot.package, build_root, try checks.manifest.name(c), try checks.manifest.coexist(c));
    try checks.manifest.nested(c);
    try checks.lazy_import.check(c);
    return typed.waiting;
}

/// What the lint takes types from, and the systems the package names whose code an everyday lint
/// leaves to one at the release tier's bar (`checks.glint.everyday_systems`).
const Typed = struct { roots: []const checks.glint.Root, waiting: []const []const u8 = &.{} };

/// The roots glint takes types from: those the package's build compiles below `scratch`, where one is
/// made, and those given by path, x86_64 Linux's, as what `--compiled` is given names no system.
fn typedRoots(c: *src.Context, snapshot: facts.Snapshot, args: @FieldType(Command, "lint"), config: src.Value, scratch: ?[]const u8) !Typed {
    const given = try c.a.alloc(checks.glint.Root, args.compiled.len);
    for (args.compiled, given) |path, *root| root.* = .{ .system = .linux, .path = path };
    const made: Typed = if (scratch) |at| try compiledRoots(c, snapshot, args.build_option, config, .at(args.release), at) else .{ .roots = &.{} };
    return .{ .roots = try std.mem.concat(c.a, checks.glint.Root, &.{ made.roots, given }), .waiting = made.waiting };
}

/// The build the lint reads for `target`, one of ci/workflow.json's: configured as the target's own
/// jobs build it, its `cpu`, its `args` and `build_args` among the options, since a module only
/// those add is the package's too.
fn targetBuild(a: std.mem.Allocator, build_option: []const []const u8, config: src.Value, target: src.Value) !TargetBuild {
    const name = checks.matrix.targetName(target) catch return error.InvalidTarget;
    if (checks.matrix.builtOn(target)) |system| if (!runsHere(system.runner)) return .{ .name = name, .options = null };
    return .{ .name = name, .options = try replaced(a, build_option, try checks.matrix.crossOptions(a, config, target)) };
}

/// What configures the build the lint reads for `system`, one the package runs on and names no
/// target for.
fn systemOptions(a: std.mem.Allocator, build_option: []const []const u8, config: src.Value, system: checks.matrix.System) ![]const []const u8 {
    return replaced(a, build_option, try checks.matrix.crossOptions(a, config, .{ .string = system.name }));
}

/// The build as `system`, one the package runs on, configures it, with `options`; null where it could
/// not be configured. The lint fails then: what that build alone compiles would go unchecked, or be
/// named as no build's.
fn systemBuild(c: *src.Context, system: checks.matrix.System, options: []const []const u8, snapshot: facts.Snapshot) !?facts.Snapshot {
    return readFetched(c.*, options, snapshot) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (returnsEarly(c, system.name, err)) return null;
        // `built_on` takes a system with a hosted runner. A kernel's suite is built on x86_64 Linux,
        // where the lint reads it too: another host may lack what that build needs.
        if (checks.matrix.runnerSystem(system.runner) != null) {
            c.fail("lint: the build for {s}, a system the package runs on, could not be configured ({t}), so its modules are not read; where that system alone can configure it, say so in ci/workflow.json's targets: {{\"target\": \"{s}\", \"built_on\": \"{s}\"}}", .{ system.name, err, system.name, system.name });
        } else if (builtin.target.os.tag == .linux and builtin.target.cpu.arch == .x86_64) {
            c.fail("lint: the build for {s}, a system the package runs on, could not be configured ({t}), so its modules are not read", .{ system.name, err });
        } else c.progress("lint: the build for {s} could not be configured on this host ({t}), so its modules are not read\n", .{ system.name, err });
        return null;
    };
}

/// The build configured with `options` beside `base` (`facts.readAgain`), what it asks for fetched
/// first where it was not there: on a developer's machine nothing fetched for the lint before it,
/// as a hosted job does (`fetchLint`), and a network that refused a package once is asked again.
fn readFetched(c: src.Context, options: []const []const u8, base: facts.Snapshot) !facts.Snapshot {
    return facts.readAgain(c, c.zig, options, base) catch |err| switch (err) {
        error.OptionsUndeclared, error.NetworkRefused => switch (try checks.command.fetchFor(c, try facts.optionsRead(c.a, options, &base))) {
            .fetched => facts.readAgain(c, c.zig, options, base),
            .undeclared => error.OptionsUndeclared,
            .unreached, .unconfigured => err,
        },
        else => err,
    };
}

/// Fails the lint where the build for `name` returned before `addCi`, every package it asks for
/// there: whether `err` says so. No host would configure it, so its `built_on` is no way out.
fn returnsEarly(c: *src.Context, name: []const u8, err: anyerror) bool {
    if (err != error.OptionsUndeclared) return false;
    c.fail("lint: the build for {s} declares none of preflight's options, so its modules are not read: `build` returns before it calls addCi there; `defer` the call above that return, or return only after it", .{name});
    return true;
}

/// The step of the build that compiles glint's roots, and where under its prefix it installs
/// them, as glint names both (src/compiled.zig declares it).
const compiled_roots = .{ .step = glint.Compiled.step_name, .directory = glint.Compiled.directory, .together = "ci-roots-together", .tool_target = "ci-roots-target", .notes = "compiled-roots-notes", .left_out = "left-out", .other_target = "other-target", .differing = "differing", .same = "same" };

/// The build of one system's compiled roots: the system, what configures the build for it, and
/// whether ci/workflow.json names that x86_64 target for this host to build, which the package's code
/// then compiles for.
const RootsBuild = struct { system: std.Target.Os.Tag, options: []const []const u8, named: bool };

/// Which systems' code a lint takes types from: `checks.glint.everyday_systems`', or that of every one the
/// package builds for or runs on.
const Reads = enum {
    everyday,
    every,

    fn at(release: bool) Reads {
        return if (release) .every else .everyday;
    }

    fn system(reads: Reads, tag: std.Target.Os.Tag) bool {
        return reads == .every or std.mem.findScalar(std.Target.Os.Tag, &checks.glint.everyday_systems, tag) != null;
    }
};

/// The builds the compiled roots are made in, one for each system of `reads`: x86_64 Linux's, with the
/// package's tools for it where it builds them for `toolTarget` (`-Dci-roots-target`); each other
/// system's ci/workflow.json names an x86_64 target of that this host builds, configured as that
/// target's own build is (`targetBuild`); then every other system the package builds for or runs on, as x86_64 too, with
/// the options of its entry but for the CPU: a system's code is mostly every processor's, and
/// Zig's backend for another writes nothing glint reads (`notTyped` names a system none is for).
/// None is configured as a target another system alone builds (`builtElsewhere`), nor from its entry.
/// The API roots of each share compiles where their files are apart: one analysis of what they
/// share, where a compile each paid it again (relic's cold lint, 36 API roots).
fn rootsBuilds(a: std.mem.Allocator, build_option: []const []const u8, config: src.Value, reads: Reads) ![]const RootsBuild {
    const together = "-D" ++ compiled_roots.together ++ "=true";
    var builds: std.ArrayList(RootsBuild) = .empty;
    try builds.append(a, .{ .system = .linux, .named = true, .options = try replaced(a, build_option, &.{ "-Dtarget=x86_64-linux", together, "-D" ++ compiled_roots.tool_target ++ "=true" }) });
    const systems = try declaredSystems(a, config);
    for (systems) |each| {
        if (!each.named or each.arch != .x86_64 or !reads.system(each.system) or hasRoots(builds.items, each.system)) continue;
        const own = try targetBuild(a, build_option, config, each.target);
        if (own.options) |options| try builds.append(a, .{ .system = each.system, .named = true, .options = try replaced(a, options, &.{together}) });
    }
    for (systems) |each| {
        if (!reads.system(each.system) or hasRoots(builds.items, each.system) or !hasMachines(each.system) or builtElsewhere(systems, each) != null) continue;
        var options: std.ArrayList([]const u8) = .empty;
        for (try checks.matrix.crossOptions(a, config, each.target)) |option| if (!std.mem.eql(u8, optionName(option), "cpu")) try options.append(a, option);
        const triple = try a.print("-Dtarget=x86_64{s}", .{each.name[std.mem.findScalar(u8, each.name, '-') orelse each.name.len ..]});
        try builds.append(a, .{ .system = each.system, .named = false, .options = try replaced(a, try replaced(a, build_option, options.items), &.{ triple, together }) });
    }
    return builds.items;
}

/// A system the package builds for or runs on: the target ci/workflow.json gives it, its entry
/// (`named`), or the system's own name; and the one system that builds it, where this host is not it.
const Declared = struct { name: []const u8, target: src.Value, named: bool, arch: std.Target.Cpu.Arch, system: std.Target.Os.Tag, elsewhere: ?[]const u8 };

/// The system that alone builds what `each`'s roots would be configured as, x86_64 code of its
/// system with its entry's options, where this host is not it: an entry of that system for its own
/// processor or for x86_64 says so. A build that needs what only that system holds may not even
/// configure here, and the lint passes over it by name.
fn builtElsewhere(systems: []const Declared, each: Declared) ?[]const u8 {
    return for (systems) |entry| {
        if (entry.system == each.system and (entry.arch == .x86_64 or entry.arch == each.arch)) if (entry.elsewhere) |system| break system;
    } else null;
}

/// Each target ci/workflow.json names, then each system the package runs on. An entry that names no
/// processor or no system is left out, which the lint refuses where it configures each.
fn declaredSystems(a: std.mem.Allocator, config: src.Value) ![]const Declared {
    var each: std.ArrayList(Declared) = .empty;
    var named = true;
    for ([_][]const src.Value{ try src.items(src.get(config, "targets")), try supportedTargets(a, config) }) |targets| {
        for (targets) |target| {
            const name = checks.matrix.targetName(target) catch "";
            const query = std.Target.Query.parse(.{ .arch_os_abi = name }) catch std.Target.Query{};
            const arch = query.cpu_arch orelse continue;
            try each.append(a, .{ .name = name, .target = target, .named = named, .arch = arch, .system = query.os_tag orelse continue, .elsewhere = if (checks.matrix.builtOn(target)) |system| (if (runsHere(system.runner)) null else system.name) else null });
        }
        named = false;
    }
    return each.items;
}

fn supportedTargets(a: std.mem.Allocator, config: src.Value) ![]const src.Value {
    const names = try checks.matrix.supported(a, config);
    const targets = try a.alloc(src.Value, names.len);
    for (names, targets) |name, *target| target.* = .{ .string = name };
    return targets;
}

/// Whether x86_64 machines run `system`: a root for a bare machine, a browser or firmware is none
/// the package asked for.
fn hasMachines(system: std.Target.Os.Tag) bool {
    return switch (system) {
        .freestanding, .other, .wasi, .emscripten, .uefi => false,
        else => true,
    };
}

fn hasRoots(builds: []const RootsBuild, system: std.Target.Os.Tag) bool {
    return for (builds) |build| {
        if (build.system == system) break true;
    } else false;
}

/// A system whose compiled roots did not all compile, and the errors its build printed.
const Partly = struct {
    system: std.Target.Os.Tag,
    errors: src.PrintedErrors = .{},

    fn why(partly: *const Partly) []const u8 {
        return if (partly.errors.count != 0) partly.errors.first() else "in the build's output above";
    }
};

/// Says which systems' own code has no types: each `partly`, whose roots did not all compile, and
/// each the package names that no build of `builds` is for. The first is a note of the lint's, which
/// a passing one shows and a hosted job's summary keeps: code no typed rule read is code unchecked.
/// Returns the systems this lint left and one at the release tier's bar reads here, which are said at
/// its end (`lintReported`).
fn notTyped(c: *src.Context, config: src.Value, builds: []const RootsBuild, partly: []const Partly) ![]const []const u8 {
    for (partly) |*each| {
        c.report("lint: some code of {t} alone has no types, so no rule that needs them read it: the package does not all compile for {t} on x86_64 here, and ci/workflow.json names no such target this host builds. The first error: {s}\n", .{ each.system, each.system, each.why() });
        c.notes += 1;
    }
    var without: std.array_hash_map.String(void) = .empty;
    var elsewhere: std.array_hash_map.String([]const u8) = .empty;
    var waiting: std.array_hash_map.String(void) = .empty;
    const systems = try declaredSystems(c.a, config);
    for (systems) |each| if (!hasRoots(builds, each.system)) {
        const name = @tagName(each.system);
        if (builtElsewhere(systems, each)) |system| try elsewhere.put(c.a, name, system) else if (hasMachines(each.system)) try waiting.put(c.a, name, {}) else try without.put(c.a, name, {});
    };
    for (elsewhere.keys(), elsewhere.values()) |system, on| c.progress("lint: the code of {s} alone has no types on this host: ci/workflow.json has it built on {s} alone\n", .{ system, on });
    if (without.count() != 0) c.progress("lint: the code of {s} alone has no types: glint reads x86_64 code, and no x86_64 machine runs it\n", .{try std.mem.join(c.a, ", ", without.keys())});
    return waiting.keys();
}

/// The package's compiled roots, what glint takes its types from: the build's `compiled-roots`
/// step in each of `rootsBuilds`, those of `reads`, so the package picks its modules for each system itself and every
/// host decides what CI decides. A tool built for the host is a root only where the host is x86_64
/// Linux: on another host the roots name each one left out, and the lint says so in one line
/// (`leftOut`). A root that does not compile for a target ci/workflow.json names ends the lint, as
/// it would the package's own build for it, named with its system and its first error; one for another
/// system is said so too (`notTyped`), and those that did compile are read. A build that declares no target option is refused: its
/// graph is this machine's only. They are installed below `scratch`, empty and this run's own, each
/// system's apart: a test since removed leaves no object there, and a lint of the package beside
/// this one takes none away.
fn compiledRoots(c: *src.Context, snapshot: facts.Snapshot, build_option: []const []const u8, config: src.Value, reads: Reads, scratch: []const u8) !Typed {
    if (!declares(snapshot, "-Dtarget")) {
        c.fail("lint: glint's types come from the tests compiled for each system the package declares (the build configured with -Dtarget=x86_64-linux, and so on), and the build declares no target option: declare one with `b.standardTargetOptions(.{{}})` and build the tests for it", .{});
        return .{ .roots = &.{} };
    }
    const at = try c.directory().realPathFileAlloc(c.io, scratch, c.a);
    const builds = try rootsBuilds(c.a, build_option, config, reads);
    var roots: std.ArrayList(checks.glint.Root) = .empty;
    var prefixes: std.ArrayList([]const u8) = .empty;
    var partly: std.ArrayList(Partly) = .empty;
    for (builds) |build| {
        const prefix = try std.Io.Dir.path.join(c.a, &.{ at, @tagName(build.system) });
        try prefixes.append(c.a, prefix);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(c.a, compiled_roots.step);
        try argv.appendSlice(c.a, build.options);
        try argv.appendSlice(c.a, &.{ "--prefix", prefix });
        var failed: Partly = .{ .system = build.system };
        if (!try c.runChild(.{ .name = try c.a.print("{s} for {t}", .{ compiled_roots.step, build.system }), .argv = try c.buildOf(argv.items), .cwd = c.childCwd(), .environ_map = c.environ_map, .errors = &failed.errors })) {
            if (build.named) {
                c.fail("lint: the package does not all compile for {t} on x86_64, so glint has no types for it and read nothing. The first error: {s}", .{ build.system, failed.why() });
                return error.CommandFailed;
            }
            try partly.append(c.a, failed);
        }
        for (try installedRoots(c, prefix)) |path| try roots.append(c.a, .{ .system = build.system, .path = path });
    }
    const waiting = try notTyped(c, config, builds, partly.items);
    try leftOut(c, builds, prefixes.items, waiting);
    return .{ .roots = roots.items, .waiting = waiting };
}

/// The roots installed below `prefix`, in the order of their names. A build with no test for its
/// system and no exported module has none.
fn installedRoots(c: *src.Context, prefix: []const u8) ![]const []const u8 {
    const installed = try std.Io.Dir.path.join(c.a, &.{ prefix, compiled_roots.directory });
    var dir = std.Io.Dir.cwd().openDir(c.io, installed, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(c.io);
    var paths: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(c.io)) |entry| if (entry.kind == .file) try paths.append(c.a, try std.Io.Dir.path.join(c.a, &.{ installed, entry.name }));
    std.mem.sort([]const u8, paths.items, {}, lessThan);
    return paths.items;
}

/// Says what no root of `builds`, installed at `prefixes`, read, a line for each reason: which tests
/// and tools the roots left out on this host, each built for a target the host chose
/// (`b.graph.host`) that is not x86_64 Linux here, whose sites a hosted x86_64 Linux runner decides
/// and this host does not (Linux's build says them, whose tools are the runner's); which are built
/// only for a target no build here is for, whose sites no host decides, but for one of the systems
/// `waiting` for the release tier's bar; and which tests outside the
/// tests' step have their root file read from another test, with other modules, options or filters;
/// and which tests, programs and modules are read as another that compiles to the same object.
fn leftOut(c: *src.Context, builds: []const RootsBuild, prefixes: []const []const u8, waiting: []const []const u8) !void {
    var other: std.array_hash_map.String(void) = .empty;
    var differing: std.array_hash_map.String(void) = .empty;
    var same: std.array_hash_map.String(void) = .empty;
    for (builds, prefixes) |build, prefix| {
        if (build.system == .linux) {
            const names = try noted(c, prefix, compiled_roots.left_out);
            if (names.len != 0) c.progress("lint: {d} host-chosen tool root{s} ({s}) {s} typed only on an x86_64-linux host; preflight.toolTarget(b) types them everywhere\n", .{ names.len, if (names.len == 1) "" else "s", try std.mem.join(c.a, ", ", names), if (names.len == 1) "is" else "are" });
        }
        for (try noted(c, prefix, compiled_roots.other_target)) |line| {
            // One built for a target another build here is for is read there, or at the release bar.
            const read = for (builds) |reading| {
                if (std.mem.endsWith(u8, line, try c.a.print(", x86_64-{t})", .{reading.system}))) break true;
            } else for (waiting) |system| {
                if (std.mem.endsWith(u8, line, try c.a.print(", x86_64-{s})", .{system}))) break true;
            } else false;
            if (!read) try other.put(c.a, line, {});
        }
        for (try noted(c, prefix, compiled_roots.differing)) |line| try differing.put(c.a, line, {});
        for (try noted(c, prefix, compiled_roots.same)) |line| try same.put(c.a, line, {});
    }
    if (other.count() != 0) c.progress("lint: built only for a target no compiled root is for, so typed on no host: {s}\n", .{try std.mem.join(c.a, ", ", other.keys())});
    if (differing.count() != 0) c.progress("lint: not typed, as another test of the same root file is, which has other modules, options or filters: {s}\n", .{try std.mem.join(c.a, ", ", differing.keys())});
    if (same.count() != 0) c.progress("lint: typed once, as another that compiles to the same object: {s}\n", .{try std.mem.join(c.a, ", ", same.keys())});
}

/// The lines of the roots' note `file`, none where it is not there.
fn noted(c: *src.Context, prefix: []const u8, file: []const u8) ![]const []const u8 {
    const path = try std.Io.Dir.path.join(c.a, &.{ prefix, compiled_roots.notes, file });
    const text = checks.input.packageFile(c.io, std.Io.Dir.cwd(), path, c.a) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    var names: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| try names.append(c.a, line);
    return names.items;
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

/// Says, without failing, that a package that declares shakedown has no property yet: its fuzz
/// job and hardened campaign have nothing to run until it has (`fuzz.properties`).
fn nothingFuzzed(c: *src.Context, snapshot: facts.Snapshot) !void {
    for ((try facts.refusals(c.a, snapshot, configure.properties_step)).build) |message| {
        c.report("lint: {s}\n", .{message});
        // Seen in a passing lint too, which holds the rest back.
        c.notes += 1;
    }
}

/// What a hosted run would refuse of each tier's jobs before they ran, met before the push: each
/// step a job runs of the package's build, its own or one run within it (`then`), configured with
/// its options, is the build's, gives preflight's runner every test it runs, and reaches no
/// refusal the build makes by name, nor does a step of the same build it builds again (ladar's
/// fuzz job was refused on its hosted run, which no check on the machine had asked). A refusal the configuring machine
/// decides counts only for a job that runs on a machine of this one's system.
fn hostedRefusals(c: *src.Context, base: facts.Snapshot, build_option: []const []const u8, workflow: checks.matrix.Inputs) !void {
    var refusing: Refusing = .{ .c = c, .base = base };
    try refusing.snapshots.put(c.a, try std.mem.join(c.a, " ", build_option), base);
    // Each option the build does not declare, reported at the first job that passes it, and each
    // one it takes once that a job passes again.
    var dead: std.array_hash_map.String(void) = .empty;
    var again: std.array_hash_map.String(void) = .empty;
    for (try hostedSteps(c.a, base, workflow)) |each| {
        for (each.passed) |passed| switch (passed.build) {
            .again => |given| if (!(try again.getOrPut(c.a, optionName(passed.token))).found_existing)
                c.fail("lint: the {t} tier's job `{s}` passes {s} and {s}, an option the build takes once, so its configure refuses them; give it in one place of ci/workflow.json", .{ each.job.tier, each.job.name, given, passed.token }),
            .undeclared => if (try deadOrigin(c.a, workflow.config, passed.token)) |origin| {
                if ((try dead.getOrPut(c.a, optionName(passed.token))).found_existing) continue;
                c.fail("lint: the {t} tier's job `{s}` passes {s}, which the build does not declare, so its configure refuses it; drop it from ci/workflow.json's {s}", .{ each.job.tier, each.job.name, passed.token, origin });
            },
        };
        if (each.options) |options| try refusing.step(each.job, options, each.step);
    }
}

/// A step of the package's build that a hosted job runs, as this machine configures it.
const HostedStep = struct {
    job: Refusing.Job,
    step: []const u8,
    /// Null where one system alone configures it (`built_on`), which is not this machine's.
    options: ?[]const []const u8,
    /// What the job passes that the build would refuse.
    passed: []const Refused,

    /// The build does not declare `token`, or takes it once and the job gave it before.
    const Refused = struct { token: []const u8, build: union(enum) { undeclared, again: []const u8 } };
};

/// Each step of the package's build, its own or one run within it (`then`), that each tier's jobs
/// run, configured with its options, those the build of `base` declares.
fn hostedSteps(a: std.mem.Allocator, base: facts.Snapshot, workflow: checks.matrix.Inputs) ![]const HostedStep {
    var steps: std.ArrayList(HostedStep) = .empty;
    for (std.enums.values(checks.matrix.Tier)) |tier| for (try checks.matrix.plan(a, workflow, tier)) |job| for (try checks.matrix.packageSteps(a, job)) |each| {
        // `preflight-` steps are preflight's commands, no step of the build.
        if (std.mem.startsWith(u8, each.step, "preflight-")) continue;
        // The step's options alone, as its runner configures the build. One ci/workflow.json hands
        // the job that the build does not declare is refused: the job's configure would refuse
        // it, on GitHub and nowhere before. The plan's own (`-Doptimize`, `-Dci-…`) are not the
        // package's to drop: a build without them runs its jobs elsewhere (preflight's, in its
        // sample).
        var declared: std.ArrayList([]const u8) = .empty;
        var passed: std.ArrayList(HostedStep.Refused) = .empty;
        var tokens = std.mem.tokenizeAny(u8, each.args, " \t\r\n");
        while (tokens.next()) |token| {
            // The build's jobs (`-j<N>`) are its runner's, no option of the package's.
            if (!std.mem.startsWith(u8, token, "-D")) continue;
            if (!declares(base, token)) {
                try passed.append(a, .{ .token = token, .build = .undeclared });
                continue;
            }
            // Reported, and its last value read: given twice, the build would not configure at all.
            const before = if (takesList(base, token)) null else for (declared.items) |*given| {
                if (std.mem.eql(u8, optionName(given.*), optionName(token))) break given;
            } else null;
            if (before) |given| {
                try passed.append(a, .{ .token = token, .build = .{ .again = given.* } });
                given.* = token;
            } else try declared.append(a, token);
        }
        // A compile apart records its runs, as `preflight run` has it do (`recording`): the build
        // refuses there each run its suite's jobs could not replay (`recording.zig`).
        if (job.records orelse false) {
            const tools = src.get(workflow.config, "setup_step");
            for ([_]?[]const u8{ "-Dci-recorded=.zig-cache/" ++ recorded_runs.directory, if (tools == .string) try a.print("-Dci-recorded-setup={s}", .{tools.string}) else null }) |given| {
                const option = given orelse continue;
                if (declares(base, option)) try declared.append(a, option);
            }
        }
        // One system alone configures it (`built_on`): elsewhere its options are all that is read.
        const elsewhere = if (try checks.matrix.soleTarget(a, workflow.config, each.args)) |target| !runsHere(checks.matrix.builtOn(target).?.runner) else false; // safe: soleTarget gives one built on one system
        try steps.append(a, .{
            .job = .{ .tier = tier, .name = job.name, .here = runsHere(job.os) },
            .step = each.step,
            // A job's CPU is its runner's, which this machine may be another architecture than.
            .options = if (elsewhere) null else try checks.matrix.optionsOn(a, declared.items, job.os, builtin.target.cpu.arch),
            .passed = passed.items,
        });
    };
    return steps.items;
}

/// Where ci/workflow.json hands the jobs `token`: `build_args`, a tier's `suite_args`, a target's
/// or a job's `args`; null where it does not, an option preflight's plan gives.
fn deadOrigin(a: std.mem.Allocator, workflow: src.Value, token: []const u8) !?[]const u8 {
    if (try holds(a, src.get(workflow, "build_args"), token)) return "build_args";
    const suite = src.get(workflow, "suite_args");
    if (suite == .object) for (suite.object) |member| {
        if (try holds(a, member.value, token)) return try a.print("suite_args.{s}", .{member.key});
    };
    for (try src.items(src.get(workflow, "targets"))) |target| if (target == .object and try holds(a, src.get(target, "args"), token))
        return try a.print("target {s}'s args", .{try src.string(src.get(target, "target"), "")});
    for (try src.items(src.get(workflow, "jobs"))) |job| if (job == .object and try holds(a, src.get(job, "args"), token))
        return try a.print("job {s}'s args", .{try src.string(src.get(job, "name"), "")});
    return null;
}

/// Whether the list of strings `value` holds `token`.
fn holds(a: std.mem.Allocator, value: src.Value, token: []const u8) !bool {
    if (value != .array) return false;
    for (try src.strings(a, value)) |each| if (std.mem.eql(u8, each, token)) return true;
    return false;
}

/// Whether `token` is an option `-Dname[=value]` the configured build declares.
fn declares(snapshot: facts.Snapshot, token: []const u8) bool {
    if (!std.mem.startsWith(u8, token, "-D")) return false;
    for (snapshot.config.available_options) |available| {
        if (std.mem.eql(u8, available.name.slice(&snapshot.config), optionName(token))) return true;
    }
    return false;
}

/// Whether the configured build reads the option `token` gives as a list, which Zig takes given
/// more than once, and no other.
fn takesList(snapshot: facts.Snapshot, token: []const u8) bool {
    for (snapshot.config.available_options) |available| {
        if (!std.mem.eql(u8, available.name.slice(&snapshot.config), optionName(token))) continue;
        return switch (available.type) {
            .list, .enum_list, .lazy_path_list => true,
            else => false,
        };
    }
    return false;
}

/// `later`, whole, after the `options` it does not name: an option either gives twice is a list's
/// values, each kept, and one both give is `later`'s, for Zig reads an option given twice as a
/// list, which a boolean refuses.
fn replaced(a: std.mem.Allocator, options: []const []const u8, later: []const []const u8) ![]const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    for (options) |token| {
        for (later) |given| {
            if (std.mem.eql(u8, optionName(given), optionName(token))) break;
        } else try all.append(a, token);
    }
    try all.appendSlice(a, later);
    return all.toOwnedSlice(a);
}

/// The name of an option `-Dname[=value]`.
fn optionName(token: []const u8) []const u8 {
    return token[2 .. std.mem.findScalar(u8, token, '=') orelse token.len];
}

/// Whether a hosted runner, `os`, is a machine of this one's system and CPU: a build refuses
/// a host by both (an x86_64 Linux runner's KVM machine is no aarch64 Linux host's).
fn runsHere(os: []const u8) bool {
    return checks.matrix.runsOn(os, builtin.target.os.tag, builtin.target.cpu.arch);
}

const Refusing = struct {
    c: *src.Context,
    /// The build as lint configured it first, which says what it declares.
    base: facts.Snapshot,
    /// The build configured with each set of options, by the options joined.
    snapshots: std.array_hash_map.String(facts.Snapshot) = .empty,
    /// The steps checked, by their options and name: a step the tiers share is reported once.
    checked: std.array_hash_map.String(void) = .empty,

    const Job = struct { tier: checks.matrix.Tier, name: []const u8, here: bool };

    fn step(refusing: *Refusing, job: Job, options: []const []const u8, name: []const u8) !void {
        const c = refusing.c;
        const key = try std.mem.join(c.a, " ", options);
        if ((try refusing.checked.getOrPut(c.a, try c.a.print("{s}\x00{s}", .{ key, name }))).found_existing) return;
        const held = try refusing.snapshots.getOrPut(c.a, key);
        if (!held.found_existing) held.value_ptr.* = try readFetched(c.*, options, refusing.base);
        const snapshot = held.value_ptr.*;
        if (!facts.hasStep(snapshot, name)) {
            c.fail("lint: the {t} tier's job `{s}` runs the step `{s}`, which the build ({s}) has none of", .{ job.tier, job.name, name, key });
            return;
        }
        // As the job checks it: `ci-test` is the tests as `addCi` read them, `ci` all of them.
        const inspected = if (std.mem.eql(u8, name, "ci-test")) "ci" else name;
        for (try facts.testsOutsideRunner(c.a, snapshot, inspected)) |outside| c.fail("lint: {s}: the {t} tier's job `{s}` runs it under `{s}` without preflight's runner, which the hosted job refuses: it joined the tests after addCi read them; add it to them before addCi", .{ outside, job.tier, job.name, inspected });
        const found = try facts.refusals(c.a, snapshot, name);
        for (found.build) |message| c.fail("lint: the {t} tier's job `{s}` builds `{s}`, which the build refuses: {s}", .{ job.tier, job.name, name, message });
        if (job.here) for (found.host) |message| c.fail("lint: the {t} tier's job `{s}` builds `{s}`, which this machine's build refuses: {s}", .{ job.tier, job.name, name, message });
        for (found.nested) |nested| try refusing.step(job, try replaced(c.a, options, nested.options), nested.step);
    }
};

/// The top-level steps CI runs tests under, whose runs make a file a test root: `ci`, which
/// holds the tests step; those the build names (the steps the fuzzer and the hardened profile
/// run); the steps of the package's own build that its release and nightly tiers' jobs run, their
/// own and those run within them; and the steps `checks` names, which the lint runs.
fn testSteps(c: *src.Context, config: src.Value, named: []const []const u8, workflow: checks.matrix.Inputs) ![]const []const u8 {
    var steps: std.array_hash_map.String(void) = .empty;
    try steps.put(c.a, "ci", {});
    for (named) |name| try steps.put(c.a, name, {});
    for ([_]checks.matrix.Tier{ .release, .nightly }) |tier| for (try checks.matrix.plan(c.a, workflow, tier)) |job| {
        for (try checks.matrix.packageSteps(c.a, job)) |each| try steps.put(c.a, each.step, {});
    };
    // Any other form of the list is `refuseChecks`' to name.
    const own = src.get(config, "checks");
    if (own == .array) for (own.array) |name| if (name == .string) try steps.put(c.a, name.string, {});
    return steps.keys();
}

/// `facts`: the configured build's modules, steps and test roots, as JSON.
fn exportFacts(c: *src.Context, args: @FieldType(Command, "facts")) !void {
    if (args.zig_exe) |zig| c.zig = zig;
    const snapshot = try facts.read(c.*, c.zig, try std.mem.concat(c.a, []const u8, &.{ args.build_option, args.options }));
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(c.io, &buffer);
    try facts.write(c.a, snapshot, &out.interface);
    try out.interface.flush();
}

fn environment(env: *std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const value = env.get(key) orelse return null;
    return if (value.len > 0) value else null;
}

/// The modules the package exports, as the build passes them: `--module <name>=<root>`.
fn modules(a: std.mem.Allocator, pairs: []const []const u8) ![]const checks.surface.Module {
    const list = try a.alloc(checks.surface.Module, pairs.len);
    for (list, pairs) |*module, pair| {
        const equals = std.mem.findScalar(u8, pair, '=') orelse return error.InvalidModule;
        module.* = .{ .name = pair[0..equals], .root = pair[equals + 1 ..] };
    }
    return list;
}

/// The configured build's modules, whose bindings the public surface reads a facade through.
fn configuredModules(c: *src.Context) !checks.glint.assembly.Build {
    // A module rooted in Zig's library is no module of the package's own: the surface reads none.
    return .{ .modules = try facts.buildModules(c.a, try facts.read(c.*, c.zig, &.{}), null) };
}

/// `surface`: the public surface of the modules the package exports, a line per declaration;
/// with `--since <revision>`, what changed since it: `-` before a line removed or changed, `+`
/// before one added. A release refuses a removed line without a `### Breaking` entry.
fn surfaceCommand(c: *src.Context, args: @FieldType(Command, "surface")) !void {
    if (args.zig_exe) |zig| c.zig = zig;
    const exported = try modules(c.a, args.module);
    var builds: checks.release.Builds = .{ .c = c, .configure = configuredModules };
    var out: std.Io.Writer.Allocating = .init(c.a);
    if (args.since) |since| {
        // Asked for by name, a tag whose surface is unknown fails: there is nothing to compare.
        const change = switch (try checks.release.surfaceSince(c, since, exported, &builds, &.{})) {
            .change => |change| change,
            .unknown => |why| {
                c.fail("{s}: nothing to compare with", .{why});
                return;
            },
        };
        for (change.removed) |line| try out.writer.print("- {s}\n", .{line});
        for (change.added) |line| try out.writer.print("+ {s}\n", .{line});
    } else for (try checks.release.surfaceOf(c, exported, &builds)) |line| try out.writer.print("{s}\n", .{line});
    try stdout(c.*, out.written());
}

/// Gives a downloaded test executable back the permission to run that an
/// artifact upload drops.
fn lint(c: *src.Context, gpa: std.mem.Allocator, config: src.Value, policy: *checks.lint_policy.Policy, sources: []const src.Source, tests: []const src.Source, build: checks.glint.assembly.Build, exported: []const checks.surface.Module, mode: struct { fix: bool, release: bool, half: @import("cli.zig").Half = .both, compiled: []const checks.glint.Root = &.{} }, log: checks.phases.Log) !void {
    for (sources) |s| if (s.tree.errors.len > 0) {
        c.fail("{s}: invalid Zig source", .{s.path});
    };
    if (c.errors != 0) return;
    if (mode.half != .types) try checks.fuzz.summary(c, sources, tests, config, policy, c.summary_path);
    // Without glint (`-Dci-lint=false`, the source half) the rest of the source checks still
    // run; the types half is glint's alone.
    if (mode.half != .source) {
        const timer = stage(c, "glint");
        try checks.glint.check(c, .{ .gpa = gpa, .policy = policy, .held = src.policy(config), .build = build, .fix = mode.fix, .release = mode.release, .compiled = mode.compiled, .project_rules = @import("preflight_project_rules").rules });
        timer.end(c.*, log);
        if (c.errors != 0 or mode.half == .types) return;
    }
    var timer = stage(c, "namespace layout");
    try checks.policy.layout(c, sources, config, policy, build.modules);
    timer.end(c.*, log);
    if (c.errors != 0) return;
    // The documented snippets are a check of their own (`snippets`), which a lint
    // that fails here would otherwise hide.
    timer = stage(c, "package paths");
    try checks.manifest.paths(c, config, policy.sources());
    timer.end(c.*, log);
    if (c.errors != 0) return;
    if (checks.release.held(c, src.policy(config))) {
        timer = stage(c, "release version");
        try checks.release.versionAgrees(c);
        try checks.installs.check(c);
        timer.end(c.*, log);
        if (c.errors != 0) return;
        timer = stage(c, "changelog");
        try checks.release.releasesKept(c);
        var builds: checks.release.Builds = .{ .known = build };
        try checks.release.changelogNamesChanges(c, exported, &builds);
        timer.end(c.*, log);
        if (c.errors != 0) return;
    }
}

/// `extra-checks`: the steps the configuration's `checks` name and those the build adds
/// (`check-consumer`, where it has it), each once, after the lint and never inside it: one build,
/// which Zig's build runner runs side by side, timed as a phase and ended once it stalls
/// (`checks.command.extra_stall`).
fn extraChecksCommand(c: *src.Context, init: std.process.Init, args: @FieldType(Command, "extra_checks")) !void {
    if (args.zig_exe) |zig| c.zig = zig;
    var steps: std.array_hash_map.String(void) = .empty;
    for (try src.strings(c.a, src.get(try c.options(args.config), "checks"))) |name| try steps.put(c.a, name, {});
    for (args.step) |name| try steps.put(c.a, name, {});
    if (steps.count() == 0) return;
    var held: std.ArrayList([]const u8) = .empty;
    if (args.checks) |path| try held.append(c.a, try c.a.print("-Dci-checks={s}", .{path}));
    if (args.bay) |path| try held.append(c.a, try c.a.print("-Dci-bay={s}", .{path}));
    const argv = try c.buildOf(try std.mem.concat(c.a, []const u8, &.{ steps.keys(), held.items }));
    // Named by its steps, not by what it was given.
    const label = try std.mem.join(c.a, " ", try c.buildWith(null, steps.keys()));
    const timer = checks.phases.Timer.begin(c.*, label);
    defer timer.end(c.*, checks.phases.Log.init(init.environ_map));
    try checks.command.runExtra(c.*, label, argv);
}

/// Refuses, by name, each entry of the configuration's `checks` (at `path`) the lint cannot run
/// after itself: one that is no step of the configured build, and one that reaches the lint, which
/// would run the checks again, and they the lint, without end (cloak's `test`, the step its tests
/// and its lint both sit under).
fn refuseChecks(c: *src.Context, path: []const u8, config: src.Value, snapshot: facts.Snapshot) !void {
    const names = src.strings(c.a, src.get(config, "checks")) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return c.fail("{s}: checks is a list of steps of the package's build, each by its name", .{path}),
    };
    for (names) |name| {
        if (!facts.hasStep(snapshot, name)) {
            c.fail("{s}: checks: the build has no step `{s}`", .{ path, name });
        } else if (try facts.runsStep(c.a, snapshot, name, "lint")) {
            c.fail("{s}: checks: the step `{s}` runs the lint, which runs the checks, so each run would start another without end; name a step the lint does not sit under", .{ path, name });
        }
    }
}

/// Adds to `late` each program and test of the package that `snapshot` has and `addCi` did not see.
fn declaredLate(a: std.mem.Allocator, late: *std.array_hash_map.String(void), snapshot: facts.Snapshot) !void {
    for (try facts.unseen(a, snapshot, seen.step_name, seen.unread_name) orelse return) |name| try late.put(a, name, {});
}

/// Starts the timer of one source check, which `lint` names in the log.
fn stage(c: *src.Context, label: []const u8) checks.phases.Timer {
    c.report("preflight: {s}\n", .{label});
    return .begin(c.*, label);
}

fn stdout(c: src.Context, text: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    // Streaming: a positional writer, one made for each call, would write each line at the
    // start of a file standing for stdout, over the last.
    var writer = std.Io.File.stdout().writerStreaming(c.io, &buffer);
    try writer.interface.writeAll(text);
    try writer.interface.flush();
}

/// `preflight maker`: each action of the hosted jobs' Maker (`checks/maker.zig`), its outputs in
/// GITHUB_OUTPUT and what it did in the job's summary, or on standard output outside a job.
fn makerCommand(given: *src.Context, env: *std.process.Environ.Map, args: @FieldType(Command, "maker")) !void {
    const c = given.*;
    const maker = checks.maker;
    const self = try maker.machine(c.a, c.io);
    if (args.action != .machine and args.action != .carry and args.dir.len == 0) return error.MissingMakerDirectory;
    switch (args.action) {
        .carry => {
            const timer: checks.phases.Timer = .begin(c, "maker");
            // Laid out as the toolchain is, under the runner's directory, which the toolchain
            // job's published fetch joins to the toolchain it holds.
            const host = @import("toolchain_name.zig").Runner.host orelse {
                given.fail("maker: no hosted runner runs {t}, so no toolchain carries its Maker", .{builtin.target.os.tag});
                return;
            };
            const programs = try std.Io.Dir.path.join(c.a, &.{ args.into orelse return error.MissingMakerInto, host.directory() });
            try maker.carry(c, env, args.zig_exe orelse "zig", programs, self);
            try stdout(c, try c.a.print("Zig's Maker: carried beside {s}, compiled in {d} s, on {s}\n", .{ programs, @as(u64, @intFromFloat(timer.seconds(c))), self.name }));
        },
        .take => {
            const taken = try maker.take(c, try checks.roots.programs(c), args.dir, self);
            const line = switch (taken) {
                .taken => try c.a.print("- Zig's Maker: the toolchain's, on {s}\n", .{self.name}),
                .other => |other| if (other) |compiled_on| try c.a.print("- Zig's Maker: the toolchain's was compiled on {s}, this is {s}\n", .{ compiled_on.name, self.name }) else try c.a.print("- Zig's Maker: the toolchain carries none, on {s}\n", .{self.name}),
            };
            if (env.get("GITHUB_STEP_SUMMARY")) |path| try append(c, path, line);
            try stdout(c, line);
            if (env.get("GITHUB_OUTPUT")) |path| try append(c, path, if (taken == .taken) "taken=true\n" else "taken=false\n");
        },
        .machine => {
            const lines = try c.a.print("native={s}\nmachine={s}\n", .{ self.key, self.name });
            if (env.get("GITHUB_OUTPUT")) |path| try append(c, path, lines) else try stdout(c, lines);
        },
        .compile => {
            const timer: checks.phases.Timer = .begin(c, "maker");
            try maker.compile(c, env, args.zig_exe orelse "zig", args.dir);
            const line = try c.a.print("- Zig's Maker: compiled in {d} s, on {s}\n", .{ @as(u64, @intFromFloat(timer.seconds(c))), self.name });
            if (env.get("GITHUB_STEP_SUMMARY")) |path| try append(c, path, line);
            try stdout(c, line);
        },
        .place => {
            const placed = try maker.place(c, args.dir, args.into orelse return error.MissingMakerInto);
            try stdout(c, try c.a.print("Zig's Maker: {d} files into {s}\n", .{ placed, args.into.? }));
        },
    }
}

/// A hosted job's fetch: the package store kept to the dependency tree when the setup restored
/// it from an earlier key (PREFLIGHT_PACKAGES_RESTORED names it), the fetch for the job's step
/// (`STEP`) with its arguments and for every build it configures (`fetchJob`), each try bounded and
/// made again, and its seconds and what Zig's own cache held before and after it in the job's
/// summary, with the machine Zig builds for. For a package whose build has the consumer check, the
/// graph plain `zig build` fetches for it too, which the check reads and does not fetch; `--graph`,
/// the build's own step, fetches that alone. Every job of such a package fetches it: the jobs of
/// a system share one entry of the package store, saved by whichever ends first.
fn fetchCommand(given: src.Context, env: *std.process.Environ.Map, args: @FieldType(Command, "fetch")) !void {
    var c = given;
    if (args.zig_exe) |zig| c.zig = zig;
    if (args.global_cache) |cache| try env.put("ZIG_GLOBAL_CACHE_DIR", cache);
    // Its runs read the job's environment: its deadline, by which a fetch still running is
    // ended, named, before the host cancels the job, and when a quiet one is named.
    c.environ_map = env;
    if (args.graph) {
        _ = try fetchGraph(c);
        return;
    }
    const global = environment(env, "ZIG_GLOBAL_CACHE_DIR");
    const summary = environment(env, "GITHUB_STEP_SUMMARY");
    if (environment(env, "PREFLIGHT_PACKAGES_RESTORED")) |restored| if (global) |cache| {
        var roots: std.ArrayList([]const u8) = .empty;
        try roots.append(c.a, ".");
        if (environment(env, "GITHUB_WORKSPACE")) |workspace| try roots.append(c.a, try std.Io.Dir.path.join(c.a, &.{ workspace, ".preflight" }));
        const pruned = try checks.caches.prune(c, cache, roots.items);
        try summarize(c, summary, try c.a.print("- packages: {d} named by the dependency tree; {d} others pruned from the store restored under {s}\n", .{ pruned.named, pruned.pruned, restored }));
    };
    const before = if (global) |cache| try checks.caches.entries(c, cache) else 0;
    const timer: checks.phases.Timer = .begin(c, "fetch");
    const graph = try fetchJob(c, environment(env, "STEP") orelse "", env.get("BUILD_ARGS") orelse "");
    if (graph != 0) try summarize(c, summary, try c.a.print("- packages: {d} fetched that plain zig builds and bay selects another revision of, for {s}\n", .{ graph, checks.graph.step }));
    const cache = global orelse return;
    const seconds: u64 = @intFromFloat(timer.seconds(c));
    const self = try checks.maker.machine(c.a, c.io);
    try summarize(c, summary, try c.a.print("- phase `fetch`: {d} s; Zig's own cache held {d} entries before it and {d} after, on {s}\n", .{ seconds, before, try checks.caches.entries(c, cache), self.name }));
}

/// Fetches what a hosted job's builds ask for, `step` with `build_args`: the build the job runs, and
/// each other the step configures once it runs, so that none meets the network in the middle of the
/// job's checks. ztreesitter's `sanitized runtime`, whose tests hold the lint, failed with every
/// test green at a name server that gave no answer once: the lint configures each hosted job's
/// build, one of them for 280 grammars, and the fetch had asked for the job's own alone. How many
/// packages of the consumer check's graph (`checks.graph`) it fetched.
fn fetchJob(c: src.Context, step: []const u8, build_args: []const u8) !usize {
    for (try checks.command.fetches(c, build_args)) |argv| try checks.command.retry(c, "fetch", argv);
    var options: std.ArrayList([]const u8) = .empty;
    var tokens = std.mem.tokenizeAny(u8, build_args, " \t\r\n");
    while (tokens.next()) |token| if (std.mem.startsWith(u8, token, "-D")) try options.append(c.a, token);
    const built = try facts.readBuilt(c, options.items);
    for (try facts.commandRuns(c.a, built, step, "lint")) |words| fetchLint(c, try LintRun.of(c.a, words)) catch |err| switch (err) {
        error.CommandFailed, error.OutOfMemory, error.Canceled => return err,
        // What the configuration got wrong is the lint's to say, by name, and to fail on.
        else => c.report("preflight: fetch: not every build of the lint was fetched for ({t}); the lint says what is wrong\n", .{err}),
    };
    return if (facts.hasStep(built, checks.graph.step)) try fetchGraph(c) else 0;
}

/// What a run of the lint in a configured build says it configures: its half, the systems it takes
/// types from and its options.
const LintRun = struct {
    half: Half,
    reads: Reads,
    build_option: []const []const u8,

    fn of(a: std.mem.Allocator, words: []const ?[]const u8) !LintRun {
        var half: Half = .both;
        var options: std.ArrayList([]const u8) = .empty;
        for (words[0 .. words.len - 1], words[1..]) |flag, value| {
            const name = flag orelse continue;
            const given = value orelse continue;
            if (std.mem.eql(u8, name, "--half")) half = std.meta.stringToEnum(Half, given) orelse return error.UnknownHalf;
            if (std.mem.eql(u8, name, "--build-option")) try options.append(a, given);
        }
        const release = for (words) |word| {
            if (std.mem.eql(u8, word orelse continue, "--release")) break true;
        } else false;
        return .{ .half = half, .reads = .at(release), .build_option = options.items };
    }
};

/// Fetches what every build the lint configures asks for (`lintCommand`), each once and checking
/// none: what a build refuses is the lint's to say. The lint then configures each again, from what
/// Zig kept of it.
fn fetchLint(c: src.Context, run: LintRun) !void {
    var fetching: Fetching = .{ .c = c };
    if (!try fetching.build(run.build_option)) return;
    fetching.base = try facts.read(c, c.zig, run.build_option);
    var context = c;
    var workflow = try checks.workflow.inputs(c, "ci/workflow.json", .whole);
    if (workflow.config != .object) return;
    for (try macBuilds(c.a, workflow.config)) |each| if (each.options) |options| {
        _ = try fetching.build(options);
    };
    try buildFacts(&context, &workflow, ".");
    if (run.half != .types) {
        _ = try fetching.build(try optionsBase(c.a, workflow.config));
        for (try hostedSteps(c.a, fetching.base.?, workflow)) |each| if (each.options) |options| try fetching.step(options, each.step);
    }
    var named: std.ArrayList([]const u8) = .empty;
    for (try src.items(src.get(workflow.config, "targets"))) |target| {
        const each = targetBuild(c.a, run.build_option, workflow.config, target) catch |err| switch (err) {
            error.InvalidTarget => continue,
            else => return err,
        };
        if (each.options) |options| if (!try fetching.read(options)) continue;
        try named.append(c.a, each.name);
    }
    if (declares(fetching.base.?, "-Dtarget")) for (try checks.matrix.unmapped(c.a, workflow.config, named.items, builtin.target.os.tag, builtin.target.cpu.arch)) |system| {
        _ = try fetching.read(try systemOptions(c.a, run.build_option, workflow.config, system));
    };
    if (run.half != .source) for (try rootsBuilds(c.a, run.build_option, workflow.config, run.reads)) |build| {
        _ = try fetching.build(build.options);
    };
}

/// The builds fetched for, each set of options once.
const Fetching = struct {
    c: src.Context,
    /// The build as the lint configures it first, once it is read.
    base: ?facts.Snapshot = null,
    /// Whether each set of options, joined, configures the build.
    builds: std.array_hash_map.String(bool) = .empty,
    /// The steps walked, by their options and name.
    steps: std.array_hash_map.String(void) = .empty,

    /// Fetches what the build asks for configured with `options`; whether it is one the build takes.
    /// A network that never gave a package ends the fetch.
    fn build(fetching: *Fetching, options: []const []const u8) !bool {
        const c = fetching.c;
        const held = try fetching.builds.getOrPut(c.a, try std.mem.join(c.a, " ", options));
        if (!held.found_existing) held.value_ptr.* = switch (try checks.command.fetchFor(c, options)) {
            .fetched => true,
            .unreached => return error.CommandFailed,
            .unconfigured, .undeclared => refused: {
                c.report("preflight: fetch: the build could not be configured with {s}; the check that configures it says where that matters\n", .{try std.mem.join(c.a, " ", options)});
                break :refused false;
            },
        };
        return held.value_ptr.*;
    }

    /// `build` for a build the lint reads beside its first (`facts.readAgain`).
    fn read(fetching: *Fetching, options: []const []const u8) !bool {
        return fetching.build(try facts.optionsRead(fetching.c.a, options, if (fetching.base) |*base| base else null));
    }

    /// `read` for the build of a hosted job's step, and for each build a run of the step makes again
    /// (`Refusing.step`).
    fn step(fetching: *Fetching, options: []const []const u8, name: []const u8) !void {
        const c = fetching.c;
        if ((try fetching.steps.getOrPut(c.a, try c.a.print("{s}\x00{s}", .{ try std.mem.join(c.a, " ", options), name }))).found_existing) return;
        if (!try fetching.read(options)) return;
        const snapshot = try facts.readAgain(c, c.zig, options, fetching.base.?);
        for ((try facts.refusals(c.a, snapshot, name)).nested) |nested| try fetching.step(try replaced(c.a, options, nested.options), nested.step);
    }
};

/// Fetches the graph the consumer check reads (`checks.graph`) into the global cache its Zig uses;
/// how many packages it fetched.
fn fetchGraph(c: src.Context) !usize {
    const path = try checks.caches.globalCache(c);
    var global: src.OwnedDir = .init(try std.Io.Dir.cwd().createDirPathOpen(c.io, path, .{}));
    defer global.deinit(c.io);
    return checks.graph.fetch(c, global.borrow().*);
}

/// What a compile apart made, packed for its suite's jobs or unpacked where they build.
fn compiledCommand(c: src.Context, args: @FieldType(Command, "compiled")) !void {
    if (args.root.len == 0) return error.MissingCacheRoot;
    switch (args.action) {
        .pack => {
            const out = args.out orelse return error.MissingCompiledOut;
            // Each Zig cache it carries, listed so unpack makes its scratch directory, which no
            // archive carries: the local and global caches, and the fuzz store's.
            var caches: std.ArrayList([]const u8) = .empty;
            for ([_][]const u8{ "local", "global" }) |cache| {
                // A cache the compile made nothing in is not there to carry.
                const stat = std.Io.Dir.cwd().statFile(c.io, try std.Io.Dir.path.join(c.a, &.{ args.root, cache }), .{}) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => |e| return e,
                };
                if (stat.kind == .directory) try caches.append(c.a, cache);
            }
            var context = c;
            try caches.appendSlice(c.a, try checks.budget.storeCaches(&context, args.root));
            const packed_files = try checks.archive.pack(c, args.root, out, caches.items);
            try stdout(c, try c.a.print("{s}: {d} files of the compile's caches\n", .{ out, packed_files }));
        },
        .unpack => {
            const from = args.from orelse return error.MissingCompiledFrom;
            const cwd = std.Io.Dir.cwd();
            var dir = try cwd.openDir(c.io, from, .{ .iterate = true });
            var names: std.ArrayList([]const u8) = .empty;
            var listing = dir.iterate();
            while (try listing.next(c.io)) |entry| {
                if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".tar")) try names.append(c.a, try c.a.dupe(u8, entry.name));
            }
            dir.close(c.io);
            if (names.items.len == 0) {
                c.report("{s}: no compile's archive was downloaded there; the job's pattern matched none: its compile failed, or made nothing\n", .{from});
                return error.NoCompiledArchive;
            }
            // A compile of the job's own suite that failed made no archive; the run's other
            // suites take theirs and run (the planner's `compiles`).
            if (args.count) |count| if (names.items.len < count) {
                c.report("{s}: {d} of the {d} compiles' archives this job takes were made: a compile of its suite failed, so its suite cannot run here\n", .{ from, names.items.len, count });
                return error.MissingCompiledArchive;
            };
            for (names.items) |name| try checks.archive.unpack(c, try std.Io.Dir.path.join(c.a, &.{ from, name }), args.root);
            try cwd.deleteTree(c.io, from);
            try stdout(c, try c.a.print("{d} compiles' caches unpacked into {s}\n", .{ names.items.len, args.root }));
        },
    }
}

/// Which of the job's caches its save keeps, written to the step's outputs: each the job made,
/// and the compile cache bounded first when it is to be saved.
fn saveCommand(c: src.Context, env: *std.process.Environ.Map, args: @FieldType(Command, "save")) !void {
    const caches = checks.caches;
    const outputs = environment(env, "GITHUB_OUTPUT") orelse return error.MissingGithubOutput;
    const global = environment(env, "ZIG_GLOBAL_CACHE_DIR") orelse return error.MissingGlobalCache;
    const tools = try std.Io.Dir.path.join(c.a, &.{ environment(env, "RUNNER_TEMP") orelse return error.MissingRunnerTemp, "preflight-tools" });
    var lines: std.ArrayList(u8) = .empty;
    try lines.print(c.a, "packages={}\nproducts={}\ntools={}\n", .{
        try caches.made(c, global, &.{"p"}),
        try caches.made(c, global, &.{ "o", "h", "z", "b" }),
        try caches.made(c, tools, &.{"."}),
    });
    if (args.compiled.len > 0) {
        const local = environment(env, "ZIG_LOCAL_CACHE_DIR") orelse return error.MissingLocalCache;
        const kept = try caches.bound(c, local, .now(c.io, .real));
        const fits = kept.bytes.compare(caches.compiled_bound) != .gt;
        if (kept.made and !fits) {
            try summarize(c, environment(env, "GITHUB_STEP_SUMMARY"), try c.a.print("- compile cache: {f}, past the {f} a save keeps, so {s} is not saved\n", .{ kept.bytes, caches.compiled_bound, args.compiled }));
        }
        try lines.print(c.a, "compiled={}\n", .{kept.made and fits});
    }
    try append(c, outputs, lines.items);
}

/// `line` in the job's summary, where it has one, and on standard output.
fn summarize(c: src.Context, summary: ?[]const u8, line: []const u8) !void {
    if (summary) |path| try append(c, path, line);
    try stdout(c, line);
}

fn append(c: src.Context, path: []const u8, text: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(c.io, path, .{ .truncate = false, .read = true });
    defer file.close(c.io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(c.io, &buffer);
    writer.pos = (try file.stat(c.io)).size;
    try writer.interface.writeAll(text);
    try writer.interface.flush();
}

fn setup(c: src.Context, env: *std.process.Environ.Map) !void {
    if (builtin.target.os.tag == .macos) {
        const sdk = try checks.input.run(c.a, c.io, .{ .argv = &.{ "xcrun", "--no-cache", "--sdk", "macosx", "--show-sdk-path" } }, .line);
        if (sdk.term != .exited or sdk.term.exited != 0) return error.NativeSdkUnavailable;
        const path = std.mem.trim(u8, sdk.stdout, " \t\r\n");
        if (!std.Io.Dir.path.isAbsolute(path) or std.mem.findScalar(u8, path, '\n') != null) return error.InvalidSdkPath;
        if (env.get("GITHUB_ENV")) |output| try append(c, output, try c.a.print("SDKROOT={s}\n", .{path}));
    }
    const global = try checks.caches.globalCache(c);
    if (env.get("GITHUB_OUTPUT")) |path| try append(c, path, try c.a.print("global={s}\n", .{global}));
    if (env.get("GITHUB_STEP_SUMMARY")) |path| {
        if (env.get("PREFLIGHT_PACKAGE_HIT")) |hit| try append(c, path, try c.a.print("Zig package cache hit: {s}; compiled build cache hit: {s}\n", .{ hit, env.get("PREFLIGHT_BUILD_HIT") orelse "false" }));
    }
}

/// The step that installs a job's external tools: the job's own (`setup` of a declared job,
/// passed as `PREFLIGHT_SETUP_STEP`), or the package's `setup_step`, or none.
fn setupStep(c: src.Context, env: *const std.process.Environ.Map) !?[]const u8 {
    if (env.get("PREFLIGHT_SETUP_STEP")) |step| if (step.len != 0) return step;
    const config = try c.options("ci/workflow.json");
    const step = src.get(config, "setup_step");
    return if (step == .string) step.string else null;
}

/// Makes the job's test machine ready, named in its summary, and gives what it took to the job's
/// later steps (`checks.machine.seconds_variable`).
fn machineCommand(c: src.Context, env: *const std.process.Environ.Map, args: @FieldType(Command, "machine")) !void {
    if (args.packages) {
        const line = try c.a.print("packages={s}\n", .{try checks.machine.hasPackages(c)});
        if (env.get("GITHUB_OUTPUT")) |path| try append(c, path, line);
        return stdout(c, line);
    }
    const ready = try checks.machine.prepare(c, env, args.kind);
    if (env.get("GITHUB_ENV")) |path| try append(c, path, try c.a.print("{s}={d}\n", .{ checks.machine.seconds_variable, ready.seconds }));
    try summarize(c, env.get("GITHUB_STEP_SUMMARY"), ready.said);
}

/// Runs the job `env` describes, as the hosted job runs it. One that fails once its time ran
/// out says last where the time went.
fn runGate(context: src.Context, env: *std.process.Environ.Map) !void {
    const before_tests = setupSeconds(context, env);
    runJob(context, env) catch |err| {
        // The job's runs end at this deadline, each named (`watchdog.innerDeadline`).
        const deadline = watchdog.innerDeadline(watchdog.parseDeadline(env.get("PREFLIGHT_DEADLINE")) catch return err);
        if (watchdog.bound(context.io, null, deadline).outOfTime()) if (try checks.machine.outOfTime(context.a, env, before_tests)) |line| try summarize(context, env.get("GITHUB_STEP_SUMMARY"), line);
        return err;
    };
}

/// Where a job's build writes the tests it counted per root, in the package's directory.
const counts_summary = ".zig-cache/preflight-counts/" ++ checks.counts.summary_name;

/// Runs the job `env` describes.
fn runJob(context: src.Context, env: *std.process.Environ.Map) !void {
    var c = context;
    // The plan compiles the other targets in jobs of their own: its builds' `check` leaves them
    // (`targets`). A test's environment holds none of preflight's controls, this one either.
    try env.put("PREFLIGHT_PLANNED", "true");
    c.environ_map = env;
    // The test runners end a test that runs when the job's time is up, named,
    // before the host cancels the job and says nothing of what ran.
    if (try watchdog.jobDeadline(env)) |deadline| {
        try env.put("PREFLIGHT_DEADLINE", try c.a.print("{d}", .{deadline}));
        c.environ_map = env;
    }
    const step = env.get("STEP") orelse "ci";
    const config = try c.options("ci/workflow.json");
    const log = checks.phases.Log.init(env);
    // A suite compiled apart: the tests' runs its compile recorded, replayed with no Zig. Its
    // tools were set up before, the setup step's runs replayed (`prepare`).
    if (replaying(env)) {
        if (src.get(config, "before_tests_step") == .string) {
            c.report("preflight: before_tests_step runs a build, which a replaying job has no Zig for; the plan replays no suite that names one\n", .{});
            return error.BuildInReplay;
        }
        return replayTests(c, env, log);
    }
    if (std.mem.eql(u8, env.get("PREFLIGHT_SETUP") orelse "false", "true")) {
        if (try setupStep(c, env)) |setup_step| if (!std.mem.eql(u8, env.get("PREFLIGHT_PREPARED") orelse "false", "true")) {
            const timer = checks.phases.Timer.begin(c, "install the external tools");
            defer timer.end(c, log);
            try checks.command.retry(c, setup_step, try c.buildOf(&.{setup_step}));
        };
        const before = src.get(config, "before_tests_step");
        if (before == .string) {
            const timer = checks.phases.Timer.begin(c, "before the tests");
            defer timer.end(c, log);
            try checks.command.execute(c, before.string, try c.buildOf(&.{before.string}));
        }
    }
    // Every step of the job runs whatever the ones before it did, and the job fails if any did:
    // each kind of job ends here, so that none passes over the steps the plan folded into it.
    const began = checks.phases.Timer.begin(c, step);
    const before_gate = setupSeconds(c, env);
    const own = if (std.mem.eql(u8, step, "preflight-cross-release"))
        crossCompile(c, env, config)
    else if (std.mem.eql(u8, step, "preflight-link"))
        linkTargets(c, env, log, config)
    else
        buildStep(c, env, log, step, env.get("BUILD_ARGS") orelse "");
    checks.times.ran(c, env, .{ .suite = 0, .step = step, .args = env.get("BUILD_ARGS") orelse "", .seconds = began.seconds(c), .passed = if (own) |_| true else |_| false, .setup = before_gate });
    const folded = foldedSteps(c, env, log);
    try own;
    try folded;
}

/// The seconds from the job's start (`PREFLIGHT_STARTED`, zig.yml's first step's) to now, its
/// steps before its gate; null outside a hosted job.
fn setupSeconds(c: src.Context, env: *const std.process.Environ.Map) ?f64 {
    const started = std.fmt.parseInt(i64, env.get("PREFLIGHT_STARTED") orelse return null, 10) catch return null;
    const start = JobStart.fromRaw(started).convert(.nanosecond, i96, .exact);
    const now = Now.fromIoTimestamp(.now(c.io, .real), .exact) catch return null;
    return start.saturatingDurationTo(now).toSeconds(f64);
}

/// A job's start as zig.yml writes it (`PREFLIGHT_STARTED`), whole seconds since the epoch.
const JobStart = aegis.units.Instant(std.Io.Clock.real, .second, i64);
const Now = aegis.units.Instant(std.Io.Clock.real, .nanosecond, i96);

/// Whether this job replays the runs its suite's compile recorded, the setup step's and the
/// tests' (`PREFLIGHT_REPLAY`, the plan's `replay`), with no Zig build.
fn replaying(env: *const std.process.Environ.Map) bool {
    return std.mem.eql(u8, env.get("PREFLIGHT_REPLAY") orelse "", "true");
}

/// Where the compile recorded the runs of `kind` (`tests`, or the setup step's) of the job's
/// suite `suite` (its own 0, each leg folded into it after), under the caches' root it carried
/// them at.
fn recordedDir(c: src.Context, env: *const std.process.Environ.Map, suite: usize, kind: []const u8) ![]const u8 {
    const root = env.get("PREFLIGHT_CACHE_ROOT") orelse {
        c.report("preflight: a replaying job holds its compile's caches at PREFLIGHT_CACHE_ROOT, which is unset\n", .{});
        return error.MissingCacheRoot;
    };
    return std.Io.Dir.path.join(c.a, &.{ root, recorded_runs.directory, try c.a.print("{d}", .{suite}), kind });
}

/// The suite a compile apart records (`PREFLIGHT_RECORD_SUITE`, the plan's `record_suite`): its
/// place among the suites of the job that replays it, 0 when not given.
fn recordSuite(c: src.Context, env: *const std.process.Environ.Map) !usize {
    const text = env.get("PREFLIGHT_RECORD_SUITE") orelse "";
    if (text.len == 0) return 0;
    return std.fmt.parseUnsigned(usize, text, 10) catch {
        c.report("preflight: PREFLIGHT_RECORD_SUITE={s}: a suite is its place in its job, a whole number\n", .{text});
        return error.InvalidRecordSuite;
    };
}

/// The job's suites, each replayed from what its compiles recorded (`checks/replay.zig`): its
/// own, then each leg folded into it (the Linux legs'), every one whatever the others did, the
/// job failing once all have run if any failed, naming each. Each is timed as the build's step
/// is, and counted per root as it is.
fn replayTests(c: src.Context, env: *std.process.Environ.Map, log: checks.phases.Log) !void {
    const legs: []const checks.matrix.Job.Folded = if (env.get("PREFLIGHT_THEN")) |text| if (text.len == 0 or std.mem.eql(u8, text, "null")) &.{} else try strand.json.parseLeaky([]const checks.matrix.Job.Folded, c.a, text, .{}) else &.{};
    for (legs) |leg| if (leg.directory.len != 0 or !checks.matrix.replayedStep(leg.step)) {
        c.report("preflight: a replaying job replays each step folded into it, and {s}{s}{s} is no step a replay runs; the plan folds none such into it\n", .{ leg.step, if (leg.directory.len == 0) "" else " in ", leg.directory });
        return error.FoldedStepInReplay;
    };
    var failed: usize = 0;
    replaySuite(c, env, log, 0, env.get("STEP") orelse "ci-test", env.get("BUILD_ARGS") orelse "", legs.len != 0) catch |err| {
        const step = env.get("STEP") orelse "ci-test";
        const args = env.get("BUILD_ARGS") orelse "";
        c.report("preflight: {s} {s} failed ({t})\n", .{ step, args, err });
        // A replay runs no build, so nothing before it names one that runs this shard's tests.
        if (env.get("PREFLIGHT_SHARD")) |shard| if (shard.len != 0) c.report("preflight: the same tests at the desk: {s}\n", .{try atDesk(c.a, shard, &.{ c.stepCommand(step), args, try c.a.print("-Dci-shard={s}", .{shard}) })});
        failed += 1;
    };
    // A leg has no shards of its own, so it replays whole on whichever shard holds it.
    var whole = try unshardedEnvironment(c.a, env);
    for (legs, 1..) |leg, suite| replaySuite(c, &whole, log, suite, leg.step, leg.args, true) catch |err| {
        c.report("preflight: {s} {s} failed ({t})\n", .{ leg.step, leg.args, err });
        failed += 1;
    };
    if (failed != 0) return error.FoldedStepFailed;
}

/// One suite of the job replayed (`replayTests`): the coverage leg's under the directory its
/// runs dump their counters in, then reported as `preflight coverage` reports a build's.
/// `named`: the job holds several, so each is timed by its step. Its time is added to the job's
/// steps (`times.ran`), by its place in the job, the first's with the job's steps before it.
fn replaySuite(c: src.Context, env: *std.process.Environ.Map, log: checks.phases.Log, suite: usize, step: []const u8, args: []const u8, named: bool) !void {
    const began = checks.phases.Timer.begin(c, step);
    const before_gate = if (suite == 0) setupSeconds(c, env) else null;
    // Its tests' times name it (`times.suite_variable`).
    try env.put(checks.times.suite_variable, try c.a.print("{d}", .{suite}));
    defer _ = env.swapRemove(checks.times.suite_variable);
    const replayed = replayedSuite(c, env, log, suite, step, named);
    checks.times.ran(c, env, .{ .suite = suite, .step = step, .args = args, .seconds = began.seconds(c), .passed = if (replayed) |_| true else |_| false, .setup = before_gate });
    return replayed;
}

fn replayedSuite(c: src.Context, env: *std.process.Environ.Map, log: checks.phases.Log, suite: usize, step: []const u8, named: bool) !void {
    const counted = counts_summary;
    c.directory().deleteFile(c.io, counted) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try c.directory().createDirPath(c.io, ".zig-cache/preflight-counts");
    const package = try c.directory().realPathFileAlloc(c.io, ".", c.a);
    try env.put(checks.counts.summary_variable, try std.Io.Dir.path.join(c.a, &.{ package, counted }));
    // Each test's time, for the job's timings artifact, as a build's are (`times`).
    try checks.times.prepare(c, env);
    defer checks.times.gather(c, env, step);
    var at = c;
    at.environ_map = env;
    const coverage = std.mem.eql(u8, step, "ci-coverage");
    // The coverage leg's runs dump their counters where its variable names, as its build's do.
    const dumps = if (coverage) try checks.coverage.dumpsUnder(&at, env.get("PREFLIGHT_CACHE_ROOT") orelse return error.MissingCacheRoot) else "";
    var suite_env = try env.clone(c.a);
    if (coverage) try suite_env.put(checks.coverage.variable, dumps);
    at.environ_map = &suite_env;
    const passed = passed: {
        const timer = checks.phases.Timer.begin(c, if (named) try c.a.print("replay {s}", .{step}) else "replay the tests");
        defer timer.end(c, log);
        _ = checks.replay.replay(at, &suite_env, try recordedDir(c, env, suite, "tests")) catch |err| switch (err) {
            // A run that failed still dumped what it ran: the coverage leg reports it.
            error.ReplayFailed => if (coverage) break :passed false else return err,
            else => return err,
        };
        break :passed true;
    };
    if (coverage) {
        const before = at.errors;
        try checks.coverage.reportDumps(&at, ".", dumps, passed);
        if (at.errors != before) return error.CoverageFailed;
    }
    const counts = c.read(counted) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    c.report("{s}", .{counts});
    if (env.get("GITHUB_STEP_SUMMARY")) |summary| try append(c, summary, try c.a.print("```\n{s}```\n", .{counts}));
}

/// The steps folded into this job (`PREFLIGHT_THEN`, the matrix's `then`), each after the job's
/// own step, on its runner, every one run whatever the others did: the jobs of the package's own
/// run `within` it, each built in its directory below the repository's root
/// (`GITHUB_WORKSPACE`, the directory here outside a hosted job), and the release tier's Linux
/// legs, in the job's own directory (an empty one), each with its packages fetched first and its
/// external tools installed where it takes them, timed as a phase. Fails once all have run if
/// any failed, naming each.
fn foldedSteps(c: src.Context, env: *std.process.Environ.Map, log: checks.phases.Log) !void {
    const text = env.get("PREFLIGHT_THEN") orelse return;
    if (text.len == 0 or std.mem.eql(u8, text, "null")) return;
    const folded = try strand.json.parseLeaky([]const checks.matrix.Job.Folded, c.a, text, .{});
    var failed: usize = 0;
    for (folded, 1..) |each, suite| foldedStep(c, env, log, each, suite) catch |err| {
        c.report("preflight: {s}{s}{s} failed ({t})\n", .{ each.name orelse each.step, if (each.directory.len == 0) "" else " in ", each.directory, err });
        failed += 1;
    };
    if (failed != 0) return error.FoldedStepFailed;
}

/// One step folded into the job (`foldedSteps`), its `suite`th, its time added to the job's
/// steps (`times.ran`): its fetch and setup with its build, as the job spends them. It runs whole
/// in a sharded job too: a step run `within` another has no shards of its own, so no other job
/// runs the tests this one's shard (`PREFLIGHT_SHARD`) would leave out.
fn foldedStep(c: src.Context, env: *std.process.Environ.Map, log: checks.phases.Log, each: checks.matrix.Job.Folded, suite: usize) !void {
    var dir: ?src.OwnedDir = if (each.directory.len == 0) null else .init(try c.directory().openDir(c.io, try std.Io.Dir.path.join(c.a, &.{ env.get("GITHUB_WORKSPACE") orelse ".", each.directory }), .{}));
    defer if (dir) |*held| held.deinit(c.io);
    var at = c;
    if (dir) |*held| {
        at.dir = .of(held.borrow().*);
        // Developed with bay or not on its own account, as the gate's directory is.
        at.bay = at.bayFor(env);
    }
    const began = checks.phases.Timer.begin(c, each.step);
    // Its tests' times name it (`times.suite_variable`).
    try env.put(checks.times.suite_variable, try c.a.print("{d}", .{suite}));
    defer _ = env.swapRemove(checks.times.suite_variable);
    var whole = try unshardedEnvironment(c.a, env);
    at.environ_map = &whole;
    const done = foldedBuild(c, at, &whole, log, each);
    checks.times.ran(at, env, .{ .suite = suite, .step = each.step, .args = each.args, .seconds = began.seconds(c), .passed = if (done) |_| true else |_| false });
    return done;
}

/// `env` with no shard: what a step folded into a job runs in, whichever shard of its own suite
/// the job runs.
fn unshardedEnvironment(a: std.mem.Allocator, env: *const std.process.Environ.Map) !std.process.Environ.Map {
    var whole = try env.clone(a);
    _ = whole.swapRemove("PREFLIGHT_SHARD");
    return whole;
}

/// A folded step's fetch, setup and build, in its directory (`at`).
fn foldedBuild(c: src.Context, at: src.Context, env: *std.process.Environ.Map, log: checks.phases.Log, each: checks.matrix.Job.Folded) !void {
    const label = each.name orelse if (each.directory.len == 0) try c.a.print("{s} {s}", .{ each.step, each.args }) else each.step;
    const timer = checks.phases.Timer.begin(c, if (each.directory.len == 0) label else try c.a.print("{s} in {s}", .{ label, each.directory }));
    defer timer.end(c, log);
    _ = try fetchJob(at, each.step, each.args);
    // Its own setup step, the one it names or its directory's (`setup_step`), not the job's.
    if (each.setup) {
        const general = src.get(try at.options("ci/workflow.json"), "setup_step");
        if (each.prepare orelse if (general == .string) general.string else null) |own| try checks.command.retry(at, own, try at.buildOf(&.{own}));
    }
    try buildStep(at, env, log, each.step, each.args);
}

/// Links the targets this job covers, `PREFLIGHT_TARGETS` by label, on the runner whose SDK or
/// linker they need, or on Linux for macOS's that need none: `ci-link` once per target, configured
/// for it, each named by its target and run whatever the others did, the job failing once all have
/// run if any failed. The other targets' links are steps folded into the release's Linux jobs
/// (`matrix.dealLinks`). A name the configuration
/// lacks fails the job, since the generated workflow no longer matches `ci/workflow.json`.
fn linkTargets(c: src.Context, env: *std.process.Environ.Map, log: checks.phases.Log, config: src.Value) !void {
    const covered = try namedTargets(c, try src.items(src.get(config, "targets")), env.get("PREFLIGHT_TARGETS") orelse "");
    if (covered.len == 0) return error.MissingCrossTargets;
    var failed: usize = 0;
    for (covered) |each| {
        const timer = checks.phases.Timer.begin(c, try c.a.print("link {s}", .{each.label}));
        defer timer.end(c, log);
        linkTarget(c, env, log, try checks.matrix.crossOptions(c.a, config, each.target)) catch |err| {
            c.report("preflight: link {s} failed ({t})\n", .{ each.label, err });
            failed += 1;
        };
    }
    if (failed != 0) return error.LinkFailed;
}

/// `ci-link` configured with `options`, what that build asks for fetched first.
fn linkTarget(c: src.Context, env: *std.process.Environ.Map, log: checks.phases.Log, options: []const []const u8) !void {
    if (try checks.command.fetchFor(c, options) == .unreached) return error.PackagesNotFetched;
    try buildStep(c, env, log, "ci-link", try std.mem.join(c.a, " ", options));
}

/// Runs `child` under preflight's bound (`bounded.zig`), whose bound here is the hosted job's
/// deadline (`PREFLIGHT_DEADLINE`, which `gate` sets from the job's start and limit): ended
/// before the host cancels the job, it names the child, its command and the last line it
/// printed. Outside a hosted job, nothing ends it. One that prints nothing for half a minute is
/// named while it runs (`bounded.Quiet`): its fetch, a nested build or a check, never silent for
/// minutes. Whether it exited 0.
fn runBounded(c: src.Context, child: src.Child) anyerror!bool {
    const environ = child.environ_map orelse c.environ_map;
    const deadline = if (environ) |map| try watchdog.parseDeadline(map.get("PREFLIGHT_DEADLINE")) else null;
    const quiet = try quietOf(if (environ) |map| map.get("PREFLIGHT_QUIET") else null);
    var said: bounded.Said = .{};
    const ended = try bounded.run(c.io, .{ .name = child.name, .argv = child.argv, .cwd = switch (child.cwd) {
        .inherit => .inherit,
        .dir => |dir| .{ .dir = dir.get() },
        .path => |path| .{ .path = path },
    }, .environ_map = child.environ_map, .limit = child.limit, .deadline = deadline, .quiet = quiet, .measure = c.peak != null, .whole = child.whole, .said = if (child.said != null or child.errors != null) &said else null });
    if (child.said) |slot| slot.* = try c.a.dupe(u8, said.text());
    if (child.errors) |slot| slot.* = said.errors;
    // The bound runs it with std; the context holds how it ended as conduit's runs say it.
    if (c.ended) |slot| slot.* = if (ended == .exited) switch (ended.exited.term) {
        .exited => |code| .{ .exited = code },
        .signal => |signal| .{ .signal = signal },
        .stopped => |signal| .{ .stopped = signal },
        .unknown => |code| .{ .unknown = code },
    } else null;
    if (c.peak) |slot| slot.* = if (ended == .exited) if (ended.exited.peak) |p| .{ .tree = p.tree, .single = p.single } else null else null;
    return ended.passed();
}

/// When a quiet run is named (`bounded.Quiet`): `PREFLIGHT_QUIET`, `<first>,<every>` in
/// milliseconds, where it is set (a test's, which cannot wait half a minute), else its own.
fn quietOf(given: ?[]const u8) !bounded.Quiet {
    const text = given orelse return .{};
    const comma = std.mem.findScalar(u8, text, ',') orelse return error.InvalidQuiet;
    return .{
        .first = .fromMilliseconds(std.fmt.parseInt(u32, text[0..comma], 10) catch return error.InvalidQuiet),
        .every = .fromMilliseconds(std.fmt.parseInt(u32, text[comma + 1 ..], 10) catch return error.InvalidQuiet),
    };
}

/// Runs `zig build <step> <build_args>`, or `bay <step> ...` under bay, as the hosted gate does, timed.
fn buildStep(c: src.Context, env: *std.process.Environ.Map, log: checks.phases.Log, step: []const u8, build_args: []const u8) !void {
    if (checks.command.atTheDesk(build_args)) |option| {
        c.report("preflight run: {s} chooses what the tests run, and this run stands for the package: give it to `zig build` at the desk\n", .{option});
        return error.ChosenRun;
    }
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(c.a, step);
    // A hosted job's log shows each step's time and peak memory, every compile and every run
    // beside the tests: what a shard spends before its tests, which its record holds as one.
    if (env.get("PREFLIGHT_JOB")) |job| if (job.len != 0) try argv.appendSlice(c.a, &.{ "--summary", "all" });
    const first_option = argv.items.len;
    var tokens = std.mem.tokenizeAny(u8, build_args, " \t\r\n");
    // The benchmarks' smoke run is off in a hosted job but the one the plan asks it of, the
    // release tier's Linux ReleaseFast suite (`-Dci-bench-smoke=true`). Repeating a boolean
    // turns it into a Zig list, so it is given once, below, where the build declares it.
    var smoke = false;
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, "-Dci-bench-smoke=false")) continue;
        if (std.mem.eql(u8, token, "-Dci-bench-smoke=true")) {
            smoke = true;
            continue;
        }
        try argv.append(c.a, token);
    }
    if (checks.compiling.jobsFor(build_args)) |jobs| try argv.append(c.a, jobs);
    // Custom legacy steps may not use addCi. Ask the configured compiler
    // graph whether it declares these controls instead of guessing from source.
    {
        const timer = checks.phases.Timer.begin(c, "configure the build");
        defer timer.end(c, log);
        // A flag of the build runner's own (`-fwine`, `-fqemu`) changes no configuration.
        var options: std.ArrayList([]const u8) = .empty;
        for (argv.items[first_option..]) |option_text| if (std.mem.startsWith(u8, option_text, "-D")) try options.append(c.a, option_text);
        const snapshot = try facts.read(c, c.zig, options.items);
        // A test the step runs outside preflight's runner would pass unwatched.
        // `ci-test` is the tests as `addCi` read them; one that joined after is only in `ci`,
        // which is where to look for it, so the job refuses it rather than leaving it unrun.
        const inspected = if (std.mem.eql(u8, step, "ci-test")) "ci" else step;
        const outside = try facts.testsOutsideRunner(c.a, snapshot, inspected);
        for (outside) |name| c.report("preflight: {s}: `{s}` runs it without preflight's runner, so with no watchdog, shard, timing record or riscv64 machine: it joined the tests after addCi read them; add it to them before addCi\n", .{ name, inspected });
        if (outside.len != 0) return error.TestOutsideRunner;
        for (snapshot.config.available_options) |available_option| {
            const name = available_option.name.slice(&snapshot.config);
            if (std.mem.eql(u8, name, "ci-bench-smoke")) try argv.append(c.a, if (smoke) "-Dci-bench-smoke=true" else "-Dci-bench-smoke=false");
            // A sharded job's shard, as an option: the build deals the runs its shards cannot
            // divide, one shard each (`dealt.zig`), and Zig's configuration cache keeps what a
            // build reads of the environment.
            if (std.mem.eql(u8, name, "ci-shard")) if (env.get("PREFLIGHT_SHARD")) |shard| if (shard.len != 0) try argv.append(c.a, try c.a.print("-Dci-shard={s}", .{shard}));
            // A compile apart records the runs of the tests, and of the setup step, for its
            // suite's jobs to replay with no Zig (`recording.zig`), under the caches' root
            // they are carried at, under its suite's place in the job that replays it
            // (`record_suite`); a run before this one's of that suite is gone first.
            if (std.mem.eql(u8, name, "ci-recorded")) if (try recording(c, env, build_args)) {
                const runs = try std.Io.Dir.path.join(c.a, &.{ env.get("PREFLIGHT_CACHE_ROOT").?, recorded_runs.directory, try c.a.print("{d}", .{try recordSuite(c, env)}) });
                try std.Io.Dir.cwd().deleteTree(c.io, runs);
                try argv.append(c.a, try c.a.print("-Dci-recorded={s}", .{runs}));
                if (try setupStep(c, env)) |setup_step| try argv.append(c.a, try c.a.print("-Dci-recorded-setup={s}", .{setup_step}));
            };
            // This program is the checks the build would compile, built from the same commit.
            if (std.mem.eql(u8, name, "ci-checks")) try argv.append(c.a, try heldChecks(c));
            // And the bay the toolchain built beside it, for a build that would compile one.
            if (std.mem.eql(u8, name, "ci-bay")) if (try heldBay(c)) |bay| try argv.append(c.a, try c.a.print("-Dci-bay={s}", .{bay}));
            // SDK identity is an explicit build option, so Zig configuration caches
            // cannot retain a different runner's SDKROOT environment. A build that
            // does not declare it (a nested package, a custom step) is not asked: Zig
            // refuses an option a build does not know.
            if (std.mem.eql(u8, name, "ci-sdk") and builtin.target.os.tag == .macos) {
                if (env.get("SDKROOT")) |sdk| try argv.append(c.a, try c.a.print("-Dci-sdk={s}", .{sdk}));
            }
        }
    }
    // The tests the step runs, counted per root by the build after its runs: this run's,
    // so an earlier run's count is gone first. The count is told where to write them, in
    // the package's directory: the build's cache, where its records are, can be anywhere.
    const counted = counts_summary;
    c.directory().deleteFile(c.io, counted) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try c.directory().createDirPath(c.io, ".zig-cache/preflight-counts");
    const package = try c.directory().realPathFileAlloc(c.io, ".", c.a);
    try env.put(checks.counts.summary_variable, try std.Io.Dir.path.join(c.a, &.{ package, counted }));
    // Each test's time, for the job's timings artifact, whatever the build's end.
    try checks.times.prepare(c, env);
    defer checks.times.gather(c, env, step);
    var counting = c;
    counting.environ_map = env;
    {
        // PREFLIGHT_SHARD reaches the test runners through the environment.
        const timer = checks.phases.Timer.begin(c, try c.a.print("zig build {s}", .{step}));
        defer timer.end(c, log);
        // A hosted job prints the runners' slow tests and binaries as they end: the build's
        // summary comes only at its end, which a job its deadline ends never reaches.
        var printer: checks.progress.Printer = .{ .c = c, .path = "", .started = .now(c.io, .awake) };
        const hosted = if (env.get("PREFLIGHT_JOB")) |job| job.len != 0 else false;
        const command = try c.buildOf(argv.items);
        // The job's log says how to run it at the desk, its `-j` and the options added here too.
        if (hosted) c.report("preflight: runs {s}\n", .{try atDesk(c.a, env.get("PREFLIGHT_SHARD"), command)});
        if (hosted) try printer.start(env);
        defer if (hosted) printer.stop();
        try checks.command.execute(counting, step, command);
    }
    // A step that runs no tests counts none.
    const counts = c.read(counted) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    c.report("{s}", .{counts});
    if (env.get("GITHUB_STEP_SUMMARY")) |summary| try append(c, summary, try c.a.print("```\n{s}```\n", .{counts}));
}

/// `command` as it is run at the desk for the tests of `shard`, whole: the tests' runners read
/// their shard, its seed with it, from the environment, which no argument names.
fn atDesk(a: std.mem.Allocator, shard: ?[]const u8, command: []const []const u8) ![]const u8 {
    const line = try std.mem.join(a, " ", command);
    const named = shard orelse return line;
    return if (named.len == 0) line else a.print("PREFLIGHT_SHARD={s} {s}", .{ named, line });
}

/// Whether this compile records its runs for its suite's jobs (`PREFLIGHT_RECORD`, the plan's
/// `records`). Only a compile apart (`-Dci-compile-only=true`) records, under the caches' root
/// it carries (`PREFLIGHT_CACHE_ROOT`).
fn recording(c: src.Context, env: *const std.process.Environ.Map, build_args: []const u8) !bool {
    if (!std.mem.eql(u8, env.get("PREFLIGHT_RECORD") orelse "", "true")) return false;
    var tokens = std.mem.tokenizeAny(u8, build_args, " \t\r\n");
    const apart = while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, checks.matrix.compile_only_flag ++ "=true")) break true;
    } else false;
    if (!apart) {
        c.report("preflight: PREFLIGHT_RECORD is a compile apart's, and BUILD_ARGS have no {s}=true\n", .{checks.matrix.compile_only_flag});
        return error.RecordWithoutCompile;
    }
    if (env.get("PREFLIGHT_CACHE_ROOT") == null) {
        c.report("preflight: a compile apart records its runs under PREFLIGHT_CACHE_ROOT, which is unset\n", .{});
        return error.MissingCacheRoot;
    }
    return true;
}

/// The option that gives a build this program as its checks (`-Dci-checks`), so it compiles none.
fn heldChecks(c: src.Context) ![]const u8 {
    return c.a.print("-Dci-checks={s}", .{try std.process.executablePathAlloc(c.io, c.a)});
}

/// The bay the toolchain put beside this program, where it is there: the hosted runner's.
fn heldBay(c: src.Context) !?[]const u8 {
    const self = try std.process.executablePathAlloc(c.io, c.a);
    const bay = try std.Io.Dir.path.join(c.a, &.{ std.Io.Dir.path.dirname(self) orelse ".", if (builtin.target.os.tag == .windows) "bay.exe" else "bay" });
    std.Io.Dir.cwd().access(c.io, bay, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return bay;
}

/// The release tier's cross job: checks each target it covers, `PREFLIGHT_TARGETS` by label, by
/// Zig's analysis alone (`-Dci-semantic`), in Debug and in ReleaseSmall, and compiles each of
/// `PREFLIGHT_BUILT`, one a CPU no suite builds, to objects in Debug. The builds run side by side
/// and share the runner's cores (`PREFLIGHT_JOBS`, else its CPUs) and memory as
/// `matrix.crossDeal` deals them: as many at once as both hold, each with its share as its
/// `-j`, a build to objects a larger one than a check beside it. A name the configuration lacks fails the job, since the generated workflow no longer
/// matches `ci/workflow.json`. A build that fails is named and fails the job once every build
/// has ended. A target no job links (`matrix.unlinked`) is named.
fn crossCompile(c: src.Context, env: *std.process.Environ.Map, config: src.Value) !void {
    const cores = c.jobs orelse checks.phases.cpus();
    const targets = try checks.matrix.fastTargets(c.a, config);
    const checked = try namedTargets(c, targets, env.get("PREFLIGHT_TARGETS") orelse "");
    if (checked.len == 0) return error.MissingCrossTargets;
    for (checked) |each| if (try checks.matrix.unlinked(config, each.target)) c.report("preflight: {s} is compiled here and linked by no job: Zig ships no libc for it\n", .{each.label});
    const built = try namedTargets(c, targets, env.get("PREFLIGHT_BUILT") orelse "");
    var kinds: std.ArrayList(struct { target: NamedTarget, kind: CrossBuild }) = .empty;
    // The builds to objects first, each about four checks' time (`matrix.cross_object_weight`):
    // started last, one ran alone past the job's minutes after the checks.
    for (built) |target| try kinds.append(c.a, .{ .target = target, .kind = cross_object });
    for (checked) |target| for (cross_checks) |kind| try kinds.append(c.a, .{ .target = target, .kind = kind });
    // Memory unread runs as many at once as the cores; a build the system kills runs again alone.
    const memory = std.process.totalSystemMemory() catch null;
    const compiles = checks.matrix.crossCompiles(cores, memory);
    const jobs = checks.matrix.crossDeal(compiles, built.len, kinds.items.len - built.len);
    // The API roots' analysis runs preflight's program, which each build would compile.
    const held = try heldChecks(c);
    var builds: std.ArrayList(checks.command.SideBySide.Build) = .empty;
    for (kinds.items) |each| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(c.a, try checks.matrix.crossArgs(c.a, config, each.target.target, "ci-check", each.kind.optimize));
        try argv.append(c.a, held);
        if (each.kind.semantic) try argv.append(c.a, "-Dci-semantic=true");
        if (!each.kind.sources) try argv.append(c.a, "-Dci-sources=false");
        const own = if (each.kind.semantic) jobs.check else jobs.object;
        try builds.append(c.a, .{ .label = try c.a.print("{s} {s}", .{ each.kind.label, each.target.label }), .argv = try c.buildWith(own, argv.items), .jobs = own, .options = argv.items[1..] }); // safe: the step comes first (`matrix.crossArgs`)
    }
    var side: checks.command.SideBySide = .{ .c = c, .log = checks.phases.Log.init(env), .builds = builds.items, .ended = try c.a.alloc(checks.command.SideBySide.Ended, builds.items.len) };
    @memset(side.ended, .{});
    side.run(compiles) catch |err| {
        for (checked) |target| for (kinds.items, side.ended) |each, ended| {
            if (ended.passed or !std.mem.eql(u8, each.target.label, target.label)) continue;
            if (try checks.matrix.sdkElsewhere(c.a, target.target, builtin.target.os.tag)) |line| c.report("preflight: {s}\n", .{line});
            break;
        };
        return err;
    };
}

/// A target a planned job names, by its label (`matrix.targetLabel`).
const NamedTarget = struct { label: []const u8, target: src.Value };

/// The targets of `targets` that `text` names, space-separated; a name none is fails the job.
fn namedTargets(c: src.Context, targets: []const src.Value, text: []const u8) ![]const NamedTarget {
    var labels = std.mem.tokenizeScalar(u8, text, ' ');
    var chosen: std.ArrayList(NamedTarget) = .empty;
    while (labels.next()) |label| {
        const target = (try checks.matrix.labelledTarget(c.a, targets, label)) orelse {
            c.report("preflight: {s} is no target of ci/workflow.json; regenerate the workflow\n", .{label});
            return error.UnknownCrossTarget;
        };
        try chosen.append(c.a, .{ .label = label, .target = target });
    }
    return chosen.items;
}

/// A build of the cross job: its mode, its phase's name, and whether Zig only analyzes it.
/// `sources`: whether it compiles the C and assembly sources, which one build of a target does.
const CrossBuild = struct { optimize: []const u8, label: []const u8, semantic: bool, sources: bool = true };

/// Each target's analysis: in Debug, which compiles its C and assembly sources too, and in
/// ReleaseSmall, its one optimized mode.
const cross_checks = [_]CrossBuild{
    .{ .optimize = "debug", .label = "check", .semantic = true },
    .{ .optimize = "small", .label = "check ReleaseSmall", .semantic = true, .sources = false },
};

// The planner deals the cross job's targets by what these builds weigh (`matrix.crossWeight`).
comptime {
    std.debug.assert(cross_checks.len == checks.matrix.cross_checks_per_target);
}

/// A CPU's one build to objects, which alone compiles its inline assembly.
const cross_object: CrossBuild = .{ .optimize = "debug", .label = "compile", .semantic = false };

/// `zig build check`'s other targets, as the release tier's cross job builds them: every
/// configured target by Zig's analysis, so that a test behind a target's branch (a Linux-only
/// body on a Mac) fails on the machine at hand rather than first in the hosted run, and to
/// objects one of each CPU the machine's own tests do not compile (`matrix.deskObjects`). What
/// code generation alone refuses on another target of a CPU is the hosted suites' to find:
/// relic's seven targets to objects took 18.5 GB a check, for objects no step reads; so, 4.1 GB. A planned job
/// (`PREFLIGHT_PLANNED`, hosted or `gate`'s) leaves it to the release tier's cross-compile jobs.
fn targetsCommand(context: src.Context, environ: *std.process.Environ.Map, args: @FieldType(Command, "targets")) !void {
    var c = context;
    if (environ.get("PREFLIGHT_PLANNED") != null) return;
    if (args.zig_exe) |zig| c.zig = zig;
    const config = try c.options(args.config);
    const log = checks.phases.Log.init(environ);
    const targets = try checks.matrix.fastTargets(c.a, config);
    var here: std.ArrayList(src.Value) = .empty;
    var labels: std.ArrayList([]const u8) = .empty;
    for (targets, 0..) |target, index| {
        const label = try checks.matrix.targetLabel(c.a, targets, index);
        if (checks.matrix.builtOn(target)) |system| if (!runsHere(system.runner)) {
            c.progress("targets: {s} is built on {s} alone, and not compiled on this host\n", .{ label, system.name });
            continue;
        };
        try here.append(c.a, target);
        try labels.append(c.a, label);
    }
    const objects = try checks.matrix.deskObjects(c.a, here.items, builtin.target.cpu.arch);
    for (here.items, labels.items, objects) |target, label, object| {
        try compileTarget(c, log, config, .{ .label = label, .target = target }, if (object) cross_object else cross_checks[0]);
    }
}

/// What each option value's compile builds with beside its value: the package's `build_args`.
fn optionsBase(a: std.mem.Allocator, config: src.Value) ![]const []const u8 {
    return std.mem.concat(a, []const u8, &.{ &.{"-Dci-lint=false"}, try checks.matrix.buildArgList(a, config) });
}

/// Each value of each boolean and enum option the configured build `snapshot` declares that no
/// configuration of `config` gives it, or the builds that hold them together
/// (`option_values.builds`), by name. A configuration refused is said.
fn declaredOptionValues(c: src.Context, snapshot: facts.Snapshot, config: src.Value) ![]const []const u8 {
    var declared: std.ArrayList(checks.option_values.Declared) = .empty;
    for (snapshot.config.available_options) |available| {
        try declared.append(c.a, .{ .name = available.name.slice(&snapshot.config), .kind = switch (available.type) {
            .bool => .flag,
            .@"enum" => .{ .choice = tags: {
                const names = available.enum_options.slice(&snapshot.config) orelse &.{};
                const tags = try c.a.alloc([]const u8, names.len);
                for (names, tags) |name, *tag| tag.* = name.slice(&snapshot.config);
                break :tags tags;
            } },
            else => .other,
        } });
    }
    return checks.option_values.builds(c.a, declared.items, config) catch |err| {
        if (err == error.InvalidOptionValues) c.report("ci/workflow.json: refused: {s}\n", .{checks.option_values.problem});
        return err;
    };
}

/// `zig build check`'s compile of the package's options: each value of each boolean and enum
/// option the configured build declares that no configuration gives it (`option_values.builds`),
/// one build each of `ci-check` on this machine's target by Zig's analysis alone
/// (`-Dci-semantic`), side by side as the cross job's builds run, sharing the cores. A value
/// that does not compile fails it, the build named by its option and value. A planned job
/// leaves it but for the options job the plan gives the package (`ci-options`, `--planned`).
fn optionsCommand(context: src.Context, environ: *std.process.Environ.Map, args: @FieldType(Command, "options")) !void {
    var c = context;
    if (environ.get("PREFLIGHT_PLANNED") != null and !args.planned) return;
    if (args.zig_exe) |zig| c.zig = zig;
    const part: ?checks.matrix.OptionsPart = if (args.part) |text| checks.matrix.OptionsPart.parse(text) catch {
        c.fail("options: --part {s}: a part is I/N, from 1/N to N/N", .{text});
        return error.CheckFailed;
    } else null;
    const tier: ?checks.matrix.Tier = if (args.tier) |text| (for (checks.matrix.options_tiers) |each| {
        if (std.mem.eql(u8, @tagName(each), text)) break each;
    } else {
        c.fail("options: --tier {s}: a tier that compiles the option values, ci or release", .{text});
        return error.CheckFailed;
    }) else null;
    const config = try c.options(args.config);
    const base = try optionsBase(c.a, config);
    const declared_values = try declaredOptionValues(c, try facts.read(c, c.zig, base), config);
    const lock = try checks.lock.read(c, args.config, .whole);
    checks.matrix.checkLock(c.a, lock) catch |err| {
        if (checks.matrix.problem.len != 0) c.report("{s}: refused: {s}\n", .{ try checks.lock.path(c.a, args.config), checks.matrix.problem });
        return err;
    };
    // A planned options job of a tier that leaves values past its job: the others alone.
    const all = if (tier) |given| try checks.matrix.optionsOfTier(c.a, declared_values, lock, given) else declared_values;
    if (tier) |given| if (all.len < declared_values.len) c.report("preflight: options in the {t} tier: {d} of {d} values, the others past its options job alone\n", .{ given, all.len, declared_values.len });
    // A planned options job of a tier that deals them into parts: its part alone, which it names.
    const values = if (part) |each| try checks.matrix.optionPart(c.a, all, lock, each) else all;
    if (part) |each| c.report("preflight: options part {d}/{d}: {d} of {d} values\n", .{ each.index, each.count, values.len, all.len });
    if (values.len == 0) return;
    const cores = c.jobs orelse checks.phases.cpus();
    const memory = std.process.totalSystemMemory() catch null;
    const shares = checks.matrix.crossShares(cores, memory, values.len);
    const held = try heldChecks(c);
    var builds: std.ArrayList(checks.command.SideBySide.Build) = .empty;
    for (values) |value| {
        // The value in place of one `build_args` gives the option: Zig reads an option given twice as a list.
        const own = try checks.option_values.arguments(c.a, value);
        const given = try replaced(c.a, try std.mem.concat(c.a, []const u8, &.{ base, &.{ "-Dci-semantic=true", held } }), own);
        const argv = try c.buildWith(shares.jobs, try std.mem.concat(c.a, []const u8, &.{ &.{"ci-check"}, given }));
        try builds.append(c.a, .{ .label = try c.a.print("check {s}", .{try std.mem.join(c.a, " ", own)}), .argv = argv, .options = given, .jobs = shares.jobs });
    }
    var side: checks.command.SideBySide = .{ .c = c, .log = checks.phases.Log.init(environ), .builds = builds.items, .ended = try c.a.alloc(checks.command.SideBySide.Ended, builds.items.len) };
    @memset(side.ended, .{});
    const built = side.run(shares.at_once * shares.jobs);
    // Each value's compile, by `name=value` as `options_seconds` keys it, among the job's steps.
    for (values, side.ended) |value, ended| checks.times.ran(c, environ, .{ .suite = 0, .step = "options", .args = try std.mem.join(c.a, " ", try checks.option_values.arguments(c.a, value)), .value = value, .seconds = ended.seconds, .passed = ended.passed, .cut = ended.cut });
    return built;
}

/// One target's build in Debug, timed: what `zig build check` does of each other target, to
/// objects or by Zig's analysis alone, which compiles its C and assembly sources too (`kind`).
fn compileTarget(c: src.Context, log: checks.phases.Log, config: src.Value, target: NamedTarget, kind: CrossBuild) !void {
    const name = try c.a.print("{s} {s}", .{ kind.label, target.label });
    // This program is that build's too, which removes each object once it is compiled (`objects.add`).
    const semantic: []const []const u8 = if (kind.semantic) &.{"-Dci-semantic=true"} else &.{};
    const argv = try c.buildOf(try std.mem.concat(c.a, []const u8, &.{ try checks.matrix.crossArgs(c.a, config, target.target, "ci-check", kind.optimize), &.{try heldChecks(c)}, semantic }));
    // The compile's tree at its most, with the jobs it ran at once, in the job's summary.
    // Zig's default is a job per CPU.
    var peak: ?src.Peak = null;
    var measured = c;
    measured.peak = &peak;
    const timer = checks.phases.Timer.begin(c, name);
    defer timer.endWith(c, log, if (peak) |p| checks.phases.Memory.sampled(p.tree, p.single, c.jobs orelse checks.phases.cpus()) else null);
    checks.command.execute(measured, name, argv) catch |err| {
        if (try checks.matrix.sdkElsewhere(c.a, target.target, builtin.target.os.tag)) |line| c.report("preflight: {s}\n", .{line});
        return err;
    };
}

/// `held-git`: the held git the configuration names, installed (Windows) or built into the
/// store, and on a hosted job put first on the path of the steps after it.
fn heldGitCommand(c: *src.Context, environ: *const std.process.Environ.Map, args: @import("cli.zig").HeldGit) !void {
    const heldgit = checks.heldgit;
    if (args.zig_exe) |zig| c.zig = zig;
    const held = (heldgit.parse(try c.options(args.config)) catch {
        c.fail("held-git: {s}: {s}", .{ args.config, heldgit.problem });
        return error.CheckFailed;
    }) orelse {
        c.fail("held-git: {s} names no held git (`preflight held-git-pin <version>` names one)", .{args.config});
        return error.CheckFailed;
    };
    const store = args.store orelse try heldgit.defaultStore(c, environ);
    const target = if (args.target) |text| try std.zig.system.resolveTargetQuery(c.io, try std.Target.Query.parse(.{ .arch_os_abi = text })) else builtin.target;
    if (target.os.tag == .windows) {
        if (args.target != null or builtin.target.os.tag != .windows) {
            c.fail("held-git: Git for Windows is installed on the Windows machine that runs it, not built", .{});
            return error.CheckFailed;
        }
        const dir = try heldgit.installWindows(c, environ, held, builtin.target.cpu.arch, store);
        return firstOnPath(c, environ, try std.Io.Dir.path.join(c.a, &.{ dir, "cmd" }), "git.exe");
    }
    const p = heldgit.platform(target) orelse {
        c.fail("held-git: no held git is built for {s}-{s}-{s}", .{ @tagName(target.cpu.arch), @tagName(target.os.tag), @tagName(target.abi) });
        return error.CheckFailed;
    };
    const sdk = args.sdk orelse if (p.kind == .macos) (environ.get("SDKROOT") orelse sdk: {
        const said = try checks.input.run(c.a, c.io, .{ .argv = &.{ "xcrun", "--show-sdk-path" } }, .line);
        if (!checks.command.succeeded(said)) {
            c.fail("held-git: a macOS build links the SDK's base libraries; name it with --sdk or SDKROOT", .{});
            return error.CheckFailed;
        }
        break :sdk std.mem.trimEnd(u8, said.stdout, "\r\n");
    }) else null;
    const missing = for ([_]?[]const u8{ args.zlib, args.libressl, args.nghttp2, args.curl }) |dir| {
        if (dir == null) break true;
    } else false;
    if (missing) {
        c.fail("held-git: the pinned sources are the build's to pass (--zlib, --libressl, --nghttp2, --curl): run `zig build ci-held-git`", .{});
        return error.CheckFailed;
    }
    const out = try heldgit.build(c, environ, held, p, .{ .zig = c.zig, .zlib = args.zlib.?, .libressl = args.libressl.?, .nghttp2 = args.nghttp2.?, .curl = args.curl.?, .sdk = sdk, .jobs = c.jobs orelse checks.phases.cpus() }, store);
    if (args.copy_to) |to| {
        try std.Io.Dir.cwd().createDirPath(c.io, to);
        try checks.command.execute(c.*, "copy the held git", &.{ "cp", "-R", try c.a.print("{s}/.", .{out}), to });
    }
    if (args.target != null) return;
    return firstOnPath(c, environ, try std.Io.Dir.path.join(c.a, &.{ out, "bin" }), "git");
}

/// On a hosted job, puts `bin` first on the path of the steps after this one, its `program`
/// named by PREFLIGHT_GIT.
fn firstOnPath(c: *src.Context, environ: *const std.process.Environ.Map, bin: []const u8, program: []const u8) !void {
    if (environ.get("GITHUB_PATH")) |path_file| try append(c.*, path_file, try c.a.print("{s}\n", .{bin}));
    if (environ.get("GITHUB_ENV")) |env_file| try append(c.*, env_file, try c.a.print("PREFLIGHT_GIT={s}\n", .{try std.Io.Dir.path.join(c.a, &.{ bin, program })}));
    c.report("held-git: {s} first on the path\n", .{bin});
}
