//! Build and execution wiring. Measuring and comparison belong to shakedown.
const std = @import("std");
const configure = @import("configure.zig");
const policies = @import("policies.zig");
const input = @import("build/input.zig");

/// A repository's benchmark programs and their package modules.
pub const Bench = struct {
    programs: []const Program,
    /// The package's own modules the programs import, made where they are built (`Imports`).
    imports: ?*const Imports = null,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    link_libc: ?bool = null,
    /// A program, and the memory its compile claims (`max_rss`, bytes; 0 claims none), which Zig
    /// holds beside the build's other claimed steps: relic's two 2 GB benchmark compiles,
    /// unclaimed beside its claimed suite parts, took a 16 GB runner past its memory.
    pub const Program = struct { name: []const u8, source: []const u8, timed: bool = true, max_rss: u64 = 0 };
    /// What the benchmarks import beside shakedown, made for each mode they are built in. A package
    /// embeds it in its own state and gets that state back with `@fieldParentPtr`, so what the
    /// modules need is held there, never in a container-level variable.
    pub const Imports = struct {
        make: *const fn (*const Imports, *std.Build, std.Build.ResolvedTarget, std.lang.Optimize) []const std.Build.Module.Import,
    };

    /// What makes a package's modules for one mode, from what it is built for and nothing else.
    pub const MakeImports = fn (*std.Build, std.Build.ResolvedTarget, std.lang.Optimize) []const std.Build.Module.Import;

    /// The hook for imports that need no state: `.imports = tools.preflight.Bench.importsFrom(benchImports)`.
    /// Each function given has one hook of its own, made at compile time, which calls it.
    pub fn importsFrom(comptime make: MakeImports) *const Imports {
        return &struct {
            const hook: Imports = .{ .make = call };
            fn call(_: *const Imports, b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
                return make(b, target, optimize);
            }
        }.hook;
    }

    /// The module of `options`, as its own `createModule` makes it, with every path in it
    /// (`addOptionPath` and its like) absolute: `.module = tools.preflight.Bench.absolute(programs)`.
    /// Each run of a benchmark has an empty directory of its own, and Zig writes an option's path
    /// from the directory the build was started in, so a benchmark that is told by one where the
    /// program it drives is finds it only so. Called once the options are all given.
    pub fn absolute(options: *std.Build.Step.Options) *std.Build.Module {
        const b = options.step.owner;
        // Fetched lazily: until it is, this configure pass ends and nothing reads the module.
        const pkg = (b.dependencyLazy("preflight", .{}) catch return options.createModule()).builder;
        const values = b.addOptions();
        values.contents.appendSlice(b.allocator, options.contents.items) catch @panic("OOM");
        const program = b.addExecutable(.{ .name = "preflight-absolute", .root_module = b.createModule(.{
            .root_source_file = pkg.path("src/absolute.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }) });
        const run = b.addRunArtifact(program);
        const made = run.addOutputFileArg2("options.zig", .{});
        run.addFileArg2(values.getOutput(), .{});
        run.addArg(std.Io.Dir.cwd().realPathFileAlloc(b.graph.io, b.root.toString(b.allocator) catch @panic("OOM"), b.allocator) catch @panic("the package's directory is unavailable"));
        for (options.files.items) |named| {
            run.addArg(b.graph.wip_configuration.stringSlice(named.name));
            run.addFileArg2(named.path, .{ .make_absolute = true });
        }
        for ([_][]const std.Build.Step.Options.NamedPath{ options.directories.items, options.untracked_paths.items }) |given| for (given) |named| {
            run.addArg(b.graph.wip_configuration.stringSlice(named.name));
            run.addDirectoryArg2(named.path, .{ .make_absolute = true });
        };
        return b.createModule(.{ .root_source_file = made });
    }
};
pub const smoke_flag = "--smoke";

/// What `add` makes: `step`, `bench-build`, which builds the programs in ReleaseFast with the
/// comparison's own, and `linked`, each program as `ci-link` links it: the one the smoke run runs,
/// else one in Debug, as a link that fails fails in either mode and the optimizing compile takes
/// minutes more.
pub const Built = struct { step: *std.Build.Step, linked: []const *std.Build.Step.Compile };

/// The step that builds the benchmarks, or null when there are none. With shakedown the programs
/// measure through `shakedown.bench` and `bench-ab` compares two revisions; without it they are
/// built, smoke-run and run, and nothing is compared. The strict policy requires shakedown.
pub fn add(b: *std.Build, package: *std.Build, pkg: *std.Build, tests: *std.Build.Step, bench: ?Bench, smoke: bool, policy: policies.Policy) ?Built {
    const given = bench orelse {
        if (configure.exists(package, "bench")) tests.dependOn(&b.addFail("bench/: give addCi its .bench").step);
        return null;
    };
    // With shakedown, the programs measure through shakedown.bench and the comparison reads what they
    // write: both are the package's own shakedown, never a copy of preflight's.
    const shakedown = configure.declared(b, "shakedown", .{ .target = b.graph.host, .optimize = .fast }) catch return null;
    if (shakedown == null and policy == .strict) {
        tests.dependOn(&b.addFail("addCi .bench: under the strict policy benchmarks measure through shakedown.bench; declare shakedown: a dev dependency with bay, else a lazy one").step);
        return null;
    }
    const build = configure.claim(b, "bench-build", "Build the benchmarks in ReleaseFast, and shakedown's comparison when shakedown is declared; execute nothing");
    const step = configure.claim(b, "bench", "Build and run the timed benchmark programs, each with the arguments after --; with shakedown, measure their rows");
    step.dependOn(build);
    if (shakedown) |dep| build.dependOn(&b.addInstallArtifact(dep.artifact("shakedown-bench-compare"), .{ .dest_dir = .{ .override = .{ .custom = "bench" } } }).step);
    var previous: ?*std.Build.Step = null;
    const commit = provenance(package);
    const linked = b.allocator.alloc(*std.Build.Step.Compile, given.programs.len) catch @panic("OOM");
    for (given.programs, linked) |program, *link| {
        link.* = executable(b, package, given, program, if (smoke) given.optimize else .debug, commit, shakedown != null);
        const compile = executable(b, package, given, program, .fast, commit, shakedown != null);
        build.dependOn(&b.addInstallArtifact(compile, .{ .dest_dir = .{ .override = .{ .custom = "bench" } } }).step);
        if (program.timed) {
            const run = b.addRunArtifact(compile);
            // What the caller types after `--` is the program's: `--smoke`, or the one row to measure.
            run.addPassthruArgs();
            run.setCwd(b.tmpPath());
            run.has_side_effects = true;
            if (previous) |before| run.step.dependOn(before);
            previous = &run.step;
            step.dependOn(&run.step);
        }
        if (smoke) {
            const run = b.addRunArtifact(link.*);
            run.addArg(smoke_flag);
            run.setCwd(b.tmpPath());
            run.has_side_effects = true;
            run.expectExitCode(0);
            tests.dependOn(&run.step);
        }
    }
    // Two revisions compared is shakedown's measurement: without it there is no `bench-ab`.
    const built: Built = .{ .step = build, .linked = linked };
    const dep = shakedown orelse return built;
    const comparison = dep.artifact("shakedown-bench-compare");
    // The caller types the driver's arguments after `--`; ensign reads them, as preflight's own.
    // Configured as shakedown is, so the two share one aegis.
    const ensign = pkg.dependencyLazy("ensign", .{ .target = b.graph.host, .optimize = .fast }) catch return null;
    const driver = b.addExecutable(.{ .name = "preflight-bench-ab", .root_module = b.createModule(.{
        .root_source_file = pkg.path("src/bench_driver.zig"),
        .target = b.graph.host,
        .optimize = .safe,
        .imports = &.{ .{ .name = "shakedown", .module = dep.module("shakedown") }, .{ .name = "ensign", .module = ensign.module("ensign") } },
    }) });
    build.dependOn(&driver.step);
    const ab = b.addRunArtifact(driver);
    ab.addArgs(&.{ "--zig", b.graph.zig_exe });
    if (configure.bay(b, package)) |bay| ab.addArgs(&.{ "--bay", bay });
    ab.addArg("--candidate");
    ab.addDirectoryArg2(package.path("."), .{});
    ab.addArg("--comparison");
    ab.addArtifactArg2(comparison, .{});
    ab.addPassthruArgs();
    ab.setCwd(package.path("."));
    ab.has_side_effects = true;
    configure.claim(b, "bench-ab", "Build an immutable base, interleave chosen ReleaseFast workloads, compare through shakedown").dependOn(&ab.step);
    return built;
}

fn provenance(b: *std.Build) []const u8 {
    const cwd = b.root.toString(b.allocator) catch @panic("OOM");
    // A linked worktree keeps its HEAD in its own git directory and the branches in the
    // repository's common one.
    const git = input.run(b.allocator, b.graph.io, .{ .argv = &.{ "git", "rev-parse", "--path-format=absolute", "--absolute-git-dir", "--git-common-dir" }, .cwd = .{ .path = cwd } }, .line) catch return "source-archive";
    if (git.term != .exited or git.term.exited != 0) return "source-archive";
    var lines = std.mem.tokenizeAny(u8, git.stdout, "\r\n");
    const directory = lines.next() orelse return "source-archive";
    const common = lines.next() orelse return "source-archive";
    const head_path = b.fmt("{s}/HEAD", .{directory});
    b.dependOnFileContents(b.graph.cwdRelativePath(head_path));
    const head = input.file(b.graph.io, std.Io.Dir.cwd(), head_path, b.allocator, .head) catch return "source-archive";
    // A nested package still records its repository's real commit. Both loose
    // and packed refs are configuration inputs, rather than cached git guesses.
    if (std.mem.startsWith(u8, head, "ref: ")) {
        const ref = b.fmt("{s}/{s}", .{ common, std.mem.trim(u8, head[5..], "\r\n") });
        if (std.Io.Dir.cwd().access(b.graph.io, ref, .{})) |_| b.dependOnFileContents(b.graph.cwdRelativePath(ref)) else |err| switch (err) {
            // A ref git keeps packed has no file of its own: packed-refs, below, holds it.
            error.FileNotFound => {},
            // A ref the build cannot declare could change unseen, and the commit with it.
            else => return "source-archive",
        }
        // Where a loose ref of the branch would be made: the nearest directory on its way that
        // exists, since packing prunes the empty ones (`refs/heads/wip/` of `wip/x`), and a
        // missing path is no input Zig can watch.
        const made = nearestDirectory(b.graph.io, std.Io.Dir.path.dirname(ref).?, common) catch return "source-archive";
        b.dependOnDirectoryMetadata(b.graph.cwdRelativePath(made));
    }
    b.dependOnDirectoryMetadata(b.graph.cwdRelativePath(directory));
    const packed_path = b.fmt("{s}/packed-refs", .{common});
    if (std.Io.Dir.cwd().access(b.graph.io, packed_path, .{})) |_| b.dependOnFileContents(b.graph.cwdRelativePath(packed_path)) else |err| switch (err) {
        // A repository whose refs are all loose has none.
        error.FileNotFound => {},
        else => return "source-archive",
    }
    const result = input.run(b.allocator, b.graph.io, .{ .argv = &.{ "git", "rev-parse", "HEAD" }, .cwd = .{ .path = cwd } }, .line) catch return "source-archive";
    if (result.term != .exited or result.term.exited != 0) return "source-archive";
    return std.mem.trim(u8, result.stdout, "\r\n");
}

/// `path`, or the nearest directory above it that exists, no higher than `top`.
fn nearestDirectory(io: std.Io, path: []const u8, top: []const u8) ![]const u8 {
    var at = path;
    while (true) {
        if (std.Io.Dir.cwd().access(io, at, .{})) |_| return at else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        if (at.len <= top.len) return error.FileNotFound;
        at = std.Io.Dir.path.dirname(at) orelse return error.FileNotFound;
    }
}

fn executable(b: *std.Build, package: *std.Build, bench: Bench, program: Bench.Program, optimize: std.lang.Optimize, commit: []const u8, measured: bool) *std.Build.Step.Compile {
    const mod = b.createModule(.{ .root_source_file = package.path(program.source), .target = bench.target, .optimize = optimize, .link_libc = bench.link_libc, .imports = if (bench.imports) |hook| hook.make(hook, b, bench.target, optimize) else &.{} });
    // A benchmark measures through the shakedown the package declares, the one its tests
    // link; `imports` gives the package's own modules, and one way is the only way.
    if (mod.import_table.contains("shakedown")) std.debug.panic("bench.imports gives `shakedown`: preflight adds the one the package declares; leave it out of the list", .{});
    // `add` says `measured` only for a package that declares shakedown, and fetched it first.
    if (measured) mod.addImport("shakedown", b.dependency("shakedown", .{ .target = bench.target, .optimize = optimize }).module("shakedown"));
    const metadata = b.addOptions();
    metadata.addOption([]const u8, "commit", commit);
    const root = std.Io.Dir.cwd().realPathFileAlloc(b.graph.io, package.root.toString(b.allocator) catch @panic("OOM"), b.allocator) catch @panic("benchmark root unavailable");
    metadata.addOption([]const u8, "root", root);
    metadata.addOption([]const u8, "cpu", b.graph.host.result.cpu.model.name);
    metadata.addOption([]const u8, "os", @tagName(b.graph.host.result.os.tag));
    metadata.addOption([]const u8, "zig", b.graph.zig_exe);
    mod.addOptions("preflight_bench_options", metadata);
    return b.addExecutable(.{ .name = program.name, .root_module = mod, .max_rss = program.max_rss });
}
