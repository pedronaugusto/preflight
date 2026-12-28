//! The package's compiled roots, what glint's lint takes its types from (glint 0.9: a type is
//! the compiler's, read from the DWARF a compilation wrote, or unknown, and a function no
//! compiled root holds is not reached, its ban sites counted and never decided). The lint runs
//! the build's `compiled-roots` step once for each system the package builds for or runs on,
//! configured for x86_64 there (`-Dtarget=x86_64-linux`, `-Dtarget=x86_64-windows-gnu`), so the
//! package picks its modules for the target itself (warp's AVX2 kernels are a module its build
//! adds for x86_64 only), the same on every host. Each test the gate runs is compiled again as an
//! object by Zig's self-hosted backend (`-fno-llvm -fno-lld`), an x86_64 ELF whatever the system:
//! the one format that backend writes the DWARF glint reads in (`elf`). It is
//! never linked and never run, so what a test links is no part of it: a root holds its modules' Zig
//! alone, no library, object, C or framework, and waits for none to be built (`Bare`). A root
//! of its own for each module the package exports, each test's root module and the root module
//! of each executable, library or object of the package's own built for the system (its
//! programs, examples and benchmarks; a tool the build runs, where the host is x86_64 Linux)
//! references every public declaration of it and of each public container reached through
//! them, at any depth, so a library's API and a program's `main` are decided where no test
//! calls them. A test's root module that is neither exported nor a program's is named in a test
//! build, the only one that compiles it (`Whole`). One object more is the build scripts, compiled
//! as Zig's configurer compiles them. Code for another architecture or for a system the package does not name, and a generic
//! function nothing instantiates, no root compiles: glint counts its sites not reached, as a
//! compiler that never analyzes them would.
//!
//! A test or artifact whose target leaves its architecture or OS to the host (`hostChosen`: a
//! tool the build runs, made for `b.graph.host`) is a root only where the host is x86_64 Linux,
//! as a hosted runner is: its module graph is what the build made for the host, and a build
//! may choose the graph's modules by the target (warp's kernels by `cpu.arch`), so that graph
//! is compiled for no other target than the one it was made for. On another host each is left
//! out and named (`left_out`), and the lint says so in one line, never silently: an arm64 Mac
//! decides fewer sites than a hosted runner, and none differently. A package that wants its
//! tools decided on every host builds them for `toolTarget(b)`, which is x86_64 Linux in the
//! roots' configuration (`-Dci-roots-target`), so the build makes their graph for it; such a
//! tool cannot run on another host, and a root whose source it generates is refused by name
//! there (`unrunnable`). Each is an ordinary compile of the build graph, cached as any other.
//! Two roots that
//! would compile the same object are one: a module two tests share, or one a build makes again
//! alike for each step that builds it (`alike`), compiles once, and the lint names each such
//! beside the one it stands for (`Roots.same`). No root waits on a program the
//! build makes: an options module naming a path (a test's, of the program it runs) is compiled
//! with a placeholder for it (`Bare`), as no root runs and the path chooses no code.
//!
//! Under the lint (`-Dci-roots-together`) the API roots share compiles: each compile analyzes
//! std, the package's dependencies and its own API again, so a root each (relic's 36, each
//! program with its own copy of relic) was the most of a cold lint. Modules alike are made one
//! (`Canon`), and an API root joins a compile that has the mode, the libc and the test build its
//! own has (`Whole`) and whose modules hold none of its modules' files,
//! as Zig refuses a file two modules of one compile reach (`Group`). A module's files are its
//! root and what it imports by path, at any depth, read as the build configures and declared
//! to it (`dependOnFileContents`), so an import added or dropped configures again.
const std = @import("std");
const configure = @import("configure.zig");
const package_listing = @import("package_listing.zig");
const reach = @import("reach.zig");
const Tool = @import("tool.zig").Tool;

/// The step the lint runs, configured for each system (`system`), to build the roots: glint's own name for
/// it (`glint.Compiled.step_name`), so the roots a build gives glint's `addCompiledRoots` and
/// these are one step's. Written here, as a build that takes preflight's program built
/// (`-Dci-checks`) fetches no glint.
pub const step_name = "compiled-roots";

/// Where under the install prefix the roots are, each `<n>-<name>.o` (`glint.Compiled.directory`).
pub const directory = "compiled-roots";

/// The option the lint configures the roots with: the API roots share compiles.
pub const together_option = "ci-roots-together";

/// Declares `compiled-roots` on `b`: each compiled root of `tests`, of the modules
/// `package` exports, of `package`'s own artifacts and of the build scripts, installed as
/// `compiled-roots/<n>-<name>.o`, beside those the step has already. `tool`, preflight's program, lists the declarations each API root
/// leaves unnamed (`poisoned`). Gives `read` each compile a root reads.
pub fn add(b: *std.Build, package: *std.Build, tests: *std.Build.Step, tool: Tool, options: Options, read: *std.ArrayList(*std.Build.Step)) void {
    const step = configure.share(b, step_name, "Compile the tests, the exported API, the package's programs and the build scripts as objects glint reads types from (run it with -Dtarget=x86_64-<system>, as the lint does for each system the package names; a build for any other CPU is refused, this host's own too)");
    var roots: Roots = .{ .b = b, .system = system(b), .bare = .{ .b = b, .elf = true }, .step = step, .tool = tool, .together = options.together, .read = read, .count = step.dependencies.items.len };
    if (!readable(b)) {
        const host = b.graph.host.result;
        const refusal = b.addFail(b.fmt("{s}: a root is x86_64 code of one system, the code glint reads, and this build is for another CPU or, with no -Dtarget, for this {t}-{t} host: give it -Dtarget=x86_64-<system>, as the lint does", .{ step_name, host.cpu.arch, host.os.tag }));
        roots.refusal = &refusal.step;
        step.dependOn(&refusal.step);
    }
    roots.collect(tests);
    // What preflight compiles of the package again, here and under `options.made`, is none of its own.
    roots.visited_artifacts.put(b.allocator, step, {}) catch @panic("OOM");
    for (options.made) |made| roots.visited_artifacts.put(b.allocator, made, {}) catch @panic("OOM");
    for (b.top_level_steps.values()) |top| roots.artifacts(package, &top.step);
    roots.api(package);
    roots.scripts(package);
    roots.note(left_out_name, roots.left_out.items);
    roots.note(other_target_name, roots.other_target.items);
    roots.note(differing_name, roots.differing.items);
    roots.note(same_name, roots.same.items);
}

/// How the roots are made: whether the API roots share compiles (`together_option`), and
/// the steps whose objects preflight made, `ci-check`'s and the API docs', none the package's own.
pub const Options = struct { together: bool, made: []const *std.Build.Step };

/// Where under the install prefix the roots' notes are: apart from the roots, which the lint
/// reads every file of.
pub const notes_directory = "compiled-roots-notes";

/// The note naming each test or artifact left out on this host (`Roots.left_out`), one a line.
pub const left_out_name = "left-out";
/// The note naming each built for another target than the configured one (`Roots.other_target`).
pub const other_target_name = "other-target";
/// The note naming each test no root reads though one reads its root file (`Roots.differing`).
pub const differing_name = "differing";
/// The note naming each root that is another's already (`Roots.same`).
pub const same_name = "same";

/// The option the lint configures the roots with that makes `toolTarget` x86_64 Linux, which
/// no other configuring of the build passes.
pub const target_option = "ci-roots-target";

/// The target a package builds a tool the build runs for, as against `b.graph.host`: the
/// package's choice of the target its tool is analyzed for. In every configuration but the
/// lint's compiled roots it is `b.graph.host`, the same value, so the build is the one it was;
/// configured for the roots (`-Dci-roots-target`, which only the lint passes) it is x86_64
/// Linux, so the build makes the tool's module graph for the target glint reads and its sites
/// are decided on every host, where a tool for the host is decided only where the host is
/// x86_64 Linux (`hostChosen`). `b` is the build the lint configures, the one that calls
/// `addCi` (with bay, `dev`'s, not the package's): a package's builder as another's
/// dependency is configured for no roots. In that configuration the tool runs on no host but
/// x86_64 Linux, so a root whose source it generates is refused there (`unrunnable`).
///
/// Zig 0.17's configurer takes its host from no parent process (lib/compiler/configurer.zig,
/// `graph.host`'s TODO): once it does, the lint configures the roots with an x86_64 Linux host
/// and every tool's graph is made for it, and this special case goes.
pub fn toolTarget(b: *std.Build) std.Build.ResolvedTarget {
    return if (rootsTarget(b)) b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux }) else b.graph.host;
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

/// A test compiled as a root: its module, the filters it compiles with and its runner.
pub const TestRoot = struct {
    /// Its compile's, which decides nothing.
    name: []const u8 = "",
    module: *std.Build.Module,
    filters: []const []const u8,
    runner: ?std.Build.Step.Compile.TestRunner,

    /// Whether `t` and `u` compile the same object, as `by` compares their options.
    pub fn alike(t: TestRoot, u: TestRoot, by: OptionsBy) bool {
        if (t.filters.len != u.filters.len) return false;
        for (t.filters, u.filters) |left, right| if (!std.mem.eql(u8, left, right)) return false;
        if ((t.runner == null) != (u.runner == null)) return false;
        if (t.runner) |runner| if (runner.mode != u.runner.?.mode or !pathAlike(t.module.owner.graph, runner.path, u.runner.?.path, by)) return false;
        return modulesAlike(t.module, u.module, by);
    }
};

const Roots = struct {
    b: *std.Build,
    /// The system the build is configured for, whose x86_64 code the roots are.
    system: std.Target.Os.Tag,
    step: *std.Build.Step,
    tool: Tool,
    /// Whether the API roots share compiles (`together_option`).
    together: bool,
    /// The target of the first root, which the API root is built for: the configured one.
    target: ?std.Build.ResolvedTarget = null,
    /// The next root's number, past the dependencies the step had: no root takes another's file.
    count: usize = 0,
    visited: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,
    /// Each test root compiled: another test alike to one compiles nothing more.
    tests: std.ArrayList(TestRoot) = .empty,
    /// The root module of each test collected, an API root's as well.
    test_modules: std.ArrayList(Named) = .empty,
    visited_artifacts: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,
    /// The root module of each artifact of the package's own, an API root's.
    artifact_modules: std.ArrayList(Named) = .empty,
    /// The modules the roots compile, in the package's own places.
    bare: Bare,
    /// Each test or artifact whose target the host chose as other than x86_64 Linux (`hostChosen`),
    /// by its compile's name, each once: a root on an x86_64 Linux host and none here.
    left_out: std.ArrayList([]const u8) = .empty,
    /// Each test or program of the package's own that the build names another target for than the
    /// one it is configured for, with its file and that target: read where the lint configures the
    /// roots for that target too, and nowhere else.
    other_target: std.ArrayList([]const u8) = .empty,
    /// Each test outside the tests' step whose root file a root reads from another test, with
    /// other modules, options or filters: what is compiled only so is not read.
    differing: std.ArrayList([]const u8) = .empty,
    /// Each test, program or module that is no root of its own, as another compiles to the same
    /// object, with that one's name: said, so that one taken for the same by mistake is seen.
    same: std.ArrayList([]const u8) = .empty,
    /// Each compile a root reads, for `ci-seen`.
    read: *std.ArrayList(*std.Build.Step),
    /// Why this build makes no root at all, where it is for code no root can be (`readable`): every
    /// root waits on it, so none compiles.
    refusal: ?*std.Build.Step = null,
    /// Each generated source already found `unrunnable` and refused, each once.
    refused: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,

    /// Whether a root compiles what is built for `target`: x86_64 code of the configured system,
    /// whatever its object format (a root is an ELF, `elf`).
    fn reads(r: *const Roots, target: std.Target) bool {
        return target.cpu.arch == .x86_64 and target.os.tag == r.system;
    }

    /// Names `name`, the root module `module` of a test or artifact or one the package exports, which
    /// a root would compile, as left out on this host where the host chose its target as other than
    /// x86_64 Linux (`hostChosen`); one the build names another target for is no root of this
    /// configuring, and named with it (`other_target`).
    fn leaveOut(r: *Roots, name: []const u8, module: *const std.Build.Module) void {
        const target = module.resolved_target orelse return;
        if (hostChosen(target.query)) return r.addName(&r.left_out, name);
        r.addName(&r.other_target, r.b.fmt("{s} ({s}, {t}-{t})", .{ name, fileName(r.b, module), target.result.cpu.arch, target.result.os.tag }));
    }

    /// Adds `text` to `names`, once.
    fn addName(r: *Roots, names: *std.ArrayList([]const u8), text: []const u8) void {
        for (names.items) |known| if (std.mem.eql(u8, known, text)) return;
        names.append(r.b.allocator, text) catch @panic("OOM");
    }

    /// Names `name`, whose root module is `module`, as `known`'s object already (`same`).
    fn nameSame(r: *Roots, name: []const u8, module: *const std.Build.Module, known: []const u8) void {
        r.addName(&r.same, r.b.fmt("{s} ({s}) as {s}", .{ name, fileName(r.b, module), if (std.mem.eql(u8, name, known)) "another of that name" else known }));
    }

    /// Adds `module`, `name`'s, to `modules`, unless one compiles alike to it (`modulesAlike`):
    /// then `name` is said to be that one's.
    fn once(r: *Roots, modules: *std.ArrayList(Named), module: *std.Build.Module, name: []const u8) void {
        for (modules.items) |known| if (modulesAlike(known.module, module, .code)) {
            if (known.module != module) r.nameSame(name, module, known.name);
            return;
        };
        modules.append(r.b.allocator, .{ .module = module, .name = name }) catch @panic("OOM");
    }

    /// The note `file` of `names`, one per line, installed beside the roots under
    /// `notes_directory` for the lint to print; none where there is nothing to name.
    fn note(r: *Roots, file: []const u8, names: [][]const u8) void {
        if (names.len == 0) return;
        std.mem.sort([]const u8, names, {}, lessThan);
        const text = std.mem.join(r.b.allocator, "\n", names) catch @panic("OOM");
        const written = r.b.addWriteFiles().add(file, r.b.fmt("{s}\n", .{text}));
        r.step.dependOn(&r.b.addInstallFileWithDir(written, .{ .custom = notes_directory }, file).step);
    }

    /// Every test compile `step` reaches, each once, compiled again as a root.
    fn collect(r: *Roots, step: *std.Build.Step) void {
        const entry = r.visited.getOrPut(r.b.allocator, step) catch @panic("OOM");
        if (entry.found_existing) return;
        if (step.cast(std.Build.Step.Compile)) |compile| {
            // A test that expects its compile to fail makes no object to read; one built for
            // another target than the configured one is no root (`leaveOut`).
            if (!compile.kind.isTest() or compile.expect_errors != null) return;
            return r.testObject(compile);
        }
        for (step.dependencies.items) |dependency| r.collect(dependency);
    }

    /// Compiles `compile`, a test, as a root, where no root alike to it is there already.
    fn testObject(r: *Roots, compile: *std.Build.Step.Compile) void {
        if (!r.reads(compile.rootModuleTarget())) return r.leaveOut(compile.name, compile.root_module);
        r.read.append(r.b.allocator, &compile.step) catch @panic("OOM");
        if (r.target == null) r.target = compile.root_module.resolved_target;
        if (compile.root_module.root_source_file != null) {
            for (r.test_modules.items) |known| {
                if (modulesAlike(known.module, compile.root_module, .code)) break;
            } else r.test_modules.append(r.b.allocator, .{ .module = compile.root_module, .name = compile.name }) catch @panic("OOM");
        }
        const test_root: TestRoot = .{ .name = compile.name, .module = compile.root_module, .filters = compile.filters, .runner = compile.test_runner };
        for (r.tests.items) |known| if (known.alike(test_root, .code)) {
            if (known.module != compile.root_module) r.nameSame(compile.name, compile.root_module, known.name);
            return;
        };
        r.tests.append(r.b.allocator, test_root) catch @panic("OOM");
        r.root(compile.name, compile.step.owner, compile.root_module, .test_obj, compile.filters, compile.test_runner);
    }

    /// A test of the package's own that a step other than the tests' holds (`properties`,
    /// `check`): a root where none reads its file yet. Where one does, the second costs a compile
    /// and mostly repeats the first (the suite again in another mode), so it is none: alike, its
    /// types are read there; with other modules, options or filters, it is named (`differing`).
    fn stray(r: *Roots, compile: *std.Build.Step.Compile) void {
        if (r.visited.contains(&compile.step)) return;
        const graph = compile.step.owner.graph;
        const module = compile.root_module;
        var same_file = false;
        if (r.reads(compile.rootModuleTarget())) for (r.tests.items) |known| {
            const file = known.module.root_source_file orelse continue;
            if (!pathAlike(graph, file, module.root_source_file.?, .code)) continue;
            same_file = true;
            const whole: TestRoot = .{ .module = module, .filters = known.filters, .runner = compile.test_runner };
            if (known.filters.len != 0 or !known.alike(whole, .code)) continue;
            if (known.module != module) r.nameSame(compile.name, module, known.name);
            return r.read.append(r.b.allocator, &compile.step) catch @panic("OOM");
        };
        if (!same_file) return r.testObject(compile);
        r.addName(&r.differing, r.b.fmt("{s} ({s})", .{ compile.name, fileName(r.b, compile.root_module) }));
    }

    /// Every executable, library or object `step` reaches that the package itself declares
    /// (its root file is the package's, whichever instance of it the build took the file from:
    /// a dependency's artifact is that package's to lint) and
    /// that is built for the configured system (a tool for another host is left out, and named:
    /// `leaveOut`): its root module is an API root's, so its `main`, its exports and what they
    /// call are compiled. A test outside the tests' step is `stray`'s.
    fn artifacts(r: *Roots, package: *std.Build, step: *std.Build.Step) void {
        const entry = r.visited_artifacts.getOrPut(r.b.allocator, step) catch @panic("OOM");
        if (entry.found_existing) return;
        if (step.cast(std.Build.Step.Compile)) |compile| {
            const file = compile.root_module.root_source_file;
            const own = file != null and ownedBy(package, file.?);
            // A compile that expects its errors (a negative fixture) makes no object to read.
            if (own and compile.expect_errors == null) {
                if (compile.kind.isTest()) {
                    r.stray(compile);
                } else if (r.reads(compile.rootModuleTarget())) {
                    r.read.append(r.b.allocator, step) catch @panic("OOM");
                    if (r.target == null) r.target = compile.root_module.resolved_target;
                    r.once(&r.artifact_modules, compile.root_module, compile.name);
                } else r.leaveOut(compile.name, compile.root_module);
            }
        }
        for (reach.from(r.b, step)) |needed| r.artifacts(package, needed);
    }

    /// A test's root is compiled as its test object (`kind` test_obj), an API root as a plain
    /// object (obj), its declarations named at compile time (`api_source`).
    fn root(r: *Roots, name: []const u8, owner: *std.Build, root_module: *std.Build.Module, kind: std.Build.Step.Compile.Kind, filters: []const []const u8, test_runner: ?std.Build.Step.Compile.TestRunner) void {
        const object = std.Build.Step.Compile.create(owner, .{
            .name = r.b.fmt("{s}-compiled", .{name}),
            .root_module = r.detached(root_module),
            .kind = kind,
            .filters = filters,
            .test_runner = test_runner,
            .use_llvm = false,
            .use_lld = false,
        });
        if (r.refusal) |refusal| object.step.dependOn(refusal);
        // Numbered, as two tests of a build may share a name.
        const installed = r.b.addInstallFileWithDir(object.getEmittedBin(), .{ .custom = directory }, r.b.fmt("{d}-{s}.o", .{ r.count, name }));
        r.count += 1;
        r.step.dependOn(&installed.step);
    }

    /// `module` as a root compiles it (`Bare`), refused where this host cannot make it.
    fn detached(r: *Roots, module: *std.Build.Module) *std.Build.Module {
        var reached: std.ArrayList(*std.Build.Module) = .empty;
        imports(r.b, &reached, module);
        for (reached.items) |each| r.refuseUnrunnable(each);
        return r.bare.of(module);
    }

    /// Refuses the roots by name where `module`'s root is generated by running a tool built for
    /// x86_64 Linux on a host that is not (`unrunnable`): a tool built for `toolTarget` in the
    /// roots' configuration, which the build makes for the target glint reads and no other host
    /// runs. The run waits on the refusal, so it never starts. Outside that configuration a tool
    /// is the build's as it was, and nothing is refused.
    fn refuseUnrunnable(r: *Roots, module: *std.Build.Module) void {
        if (!rootsTarget(r.b)) return;
        const run = unrunnable(module) orelse return;
        const entry = r.refused.getOrPut(r.b.allocator, &run.step) catch @panic("OOM");
        if (entry.found_existing) return;
        const host = r.b.graph.host.result;
        const refusal = r.b.addFail(r.b.fmt("{s}: a root's source is generated by running {s}, built for x86_64-linux for the types roots (toolTarget); it can't run on this {t}-{t} host: lint the package on an x86_64-linux host, or build {s} for b.graph.host", .{ step_name, run.producer.?.name, host.cpu.arch, host.os.tag, run.producer.?.name }));
        run.step.dependOn(&refusal.step);
        r.step.dependOn(&refusal.step);
    }

    /// An API root for each module `package` exports (each `b.addModule` whose root is its own
    /// file) that is built for the configured system or takes its importer's target (one built for
    /// another is left out, and named: `leaveOut`; a compile that holds both never ended), each test's root module and each of its artifacts' root modules: it references the module's public declarations and
    /// those of each public container reached through them, at any depth, so a function a
    /// library ships is compiled where nothing calls it. A generic function stays uncompiled, as
    /// no instance of it is asked for, and so do a type function's instance's members (a map, an
    /// atomic of the package's type), whose methods may refuse its arguments and compile where called, and a declaration whose value is a bare `@compileError`
    /// unnamed (`preflight poisoned` lists them, read from the sources): it exists to refuse its
    /// use, and naming it fails the compile.
    fn api(r: *Roots, package: *std.Build) void {
        const target = r.configured();
        var modules: std.ArrayList(Named) = .empty;
        for (package.modules.keys(), package.modules.values()) |name, exported| {
            const file = exported.root_source_file orelse continue;
            if (!ownedBy(package, file)) continue;
            if (exported.resolved_target) |built| if (!r.reads(built.result)) {
                r.leaveOut(name, exported);
                continue;
            };
            r.once(&modules, exported, name);
        }
        for (r.artifact_modules.items) |each| r.once(&modules, each.module, each.name);
        // What follows is a test's alone: a module that is exported or a program's too is named as
        // that, and typed in a test build by the test's own object.
        const plain = modules.items.len;
        for (r.test_modules.items) |each| {
            // Its tests have a root of their own, whatever stands for its declarations.
            for (modules.items) |known| {
                if (modulesAlike(known.module, each.module, .code)) break;
            } else modules.append(r.b.allocator, each) catch @panic("OOM");
        }
        var canon: Canon = .{ .b = r.b };
        var groups: std.ArrayList(Group) = .empty;
        for (modules.items, 0..) |each, at| {
            // Detached first: the listing reads each reached module's root, an options
            // module's among them, and must wait on no program that options module names.
            const detached_module = r.detached(each.module);
            const module = if (r.together) canon.of(detached_module, .code) else detached_module;
            var reached: std.ArrayList(*std.Build.Module) = .empty;
            imports(r.b, &reached, module);
            const whole: Whole = .of(module, reached.items, target.result, at >= plain);
            const group = for (groups.items) |*known| {
                if (r.together and std.meta.eql(known.whole, whole) and known.admits(&canon, reached.items)) break known;
            } else fresh: {
                groups.append(r.b.allocator, .{ .whole = whole }) catch @panic("OOM");
                break :fresh &groups.items[groups.items.len - 1];
            };
            group.add(r.b.allocator, &canon, module, reached.items, r.together);
        }
        for (groups.items, 0..) |group, index| r.apiRoot(target, group, index);
    }

    /// The target of the roots the package's build makes no module of: the first root's, else the
    /// configured system's, an ELF.
    fn configured(r: *Roots) std.Build.ResolvedTarget {
        return elf(r.b, r.target orelse r.b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = r.system }));
    }

    /// The API root of `group`'s modules, one compile; never stripped, as a release mode would
    /// by default: the DWARF is what glint reads. A group of tests' modules is a test's object, whose
    /// runner runs nothing.
    fn apiRoot(r: *Roots, target: std.Build.ResolvedTarget, group: Group, index: usize) void {
        const api_module = apiModule(r.b, r.tool, group.roots.items, group.reached.items, target, group.whole.optimize, false);
        const name = r.b.fmt("api{d}", .{index});
        if (!group.whole.is_test) return r.root(name, r.b, api_module, .obj, &.{}, null);
        r.root(name, r.b, api_module, .test_obj, &.{}, .{ .path = r.b.addWriteFiles().add("compiled-runner.zig", runner_source), .mode = .simple });
    }

    /// The build scripts as Zig's configurer compiles them, compiled again as one object for the
    /// configured target: the configurer's module graph, rebuilt from `std.Build.package_map`.
    /// `@build` is the root's script (bay's, where bay runs the build), each package's script a
    /// module named by its hash that imports its dependencies' by name, and `@dependencies`
    /// lists them in the configurer's form. The object's root runs `build`, so each script it
    /// calls into is compiled as the configurer runs it, and references each non-generic public
    /// function of `package`'s own script, which only a dependent's build may call.
    fn scripts(r: *Roots, package: *std.Build) void {
        const b = r.b;
        const target = r.configured();
        var modules: std.array_hash_map.String(*std.Build.Module) = .empty;
        for (std.Build.package_map.keys(), std.Build.package_map.values()) |hash, entry| {
            if (!entry.available or entry.run_build == null) continue;
            const script = b.createModule(.{ .root_source_file = b.graph.cwdRelativePath(b.pathJoin(&.{ entry.build_root, "build.zig" })), .target = target, .optimize = .debug });
            modules.put(b.allocator, hash, script) catch @panic("OOM");
        }
        var listing: std.Io.Writer.Allocating = .init(b.allocator);
        package_listing.write(&listing.writer, std.Build.package_map.keys(), std.Build.package_map.values(), b.available_deps) catch @panic("OOM");
        for (std.Build.package_map.keys(), std.Build.package_map.values()) |hash, entry| {
            const script = modules.get(hash) orelse continue;
            for (entry.deps) |dependency| if (modules.get(dependency[1])) |imported| script.addImport(dependency[0], imported);
        }
        const root_script = b.createModule(.{ .root_source_file = b.graph.cwdRelativePath(b.pathJoin(&.{ b.root.toString(b.allocator) catch @panic("OOM"), "build.zig" })), .target = target, .optimize = .debug });
        for (b.available_deps) |dependency| if (modules.get(dependency[1])) |imported| root_script.addImport(dependency[0], imported);
        const dependencies = b.createModule(.{ .root_source_file = b.addWriteFiles().add("dependencies.zig", listing.written()), .target = target, .optimize = .debug });
        for (modules.keys(), modules.values()) |hash, script| dependencies.addImport(hash, script);
        root_script.addImport("@dependencies", dependencies);
        // The package's own script: the root's, or a dependency's where bay runs the build.
        var own: *std.Build.Module = root_script;
        if (b != package) {
            const wanted = std.Io.Dir.path.resolveAlloc(b.allocator, &.{package.root.toString(b.allocator) catch @panic("OOM")}) catch @panic("OOM");
            for (std.Build.package_map.keys(), std.Build.package_map.values()) |hash, entry| {
                if (!entry.available) continue;
                const at = std.Io.Dir.path.resolveAlloc(b.allocator, &.{entry.build_root}) catch @panic("OOM");
                if (std.mem.eql(u8, at, wanted)) own = modules.get(hash) orelse root_script;
            }
        }
        const root_module = b.createModule(.{ .root_source_file = b.addWriteFiles().add("compiled-build.zig", scripts_source), .target = target, .optimize = .debug });
        root_module.addImport("@build", root_script);
        root_module.addImport("@dependencies", dependencies);
        root_module.addImport("own", own);
        const object = std.Build.Step.Compile.create(b, .{ .name = "build-compiled", .root_module = root_module, .kind = .obj, .use_llvm = false, .use_lld = false });
        if (r.refusal) |refusal| object.step.dependOn(refusal);
        const installed = b.addInstallFileWithDir(object.getEmittedBin(), .{ .custom = directory }, b.fmt("{d}-build.o", .{r.count}));
        r.count += 1;
        r.step.dependOn(&installed.step);
    }
};

/// The build scripts' root: what the configurer's root declares (`dependencies`, which
/// std.Build reads from `@import("root")`), `build` called as the configurer calls it, and the
/// package's own script's public functions named.
const scripts_source =
    \\const std = @import("std");
    \\pub const dependencies = @import("@dependencies");
    \\export fn preflight_build(b: *std.Build) void {
    \\    @import("@build").build(b);
    \\}
    \\export fn preflight_build_own() void {
    \\    const T = @import("own");
    \\    inline for (comptime std.meta.declarations(T)) |name| {
    \\        switch (@typeInfo(@TypeOf(@field(T, name)))) {
    \\            .@"fn" => |f| if (!f.is_generic) {
    \\                _ = &@field(T, name);
    \\            },
    \\            else => {},
    \\        }
    \\    }
    \\}
    \\
;

/// What Zig settles for a whole compile and code is chosen by: an API root is compiled with what
/// its module has in the build, so only modules that agree on all of it share a compile.
const Whole = struct {
    /// The module's own mode: std compiles other layouts in Debug than under -Ofast, and a program
    /// may assert them at compile time (aegis's ci/a67_parity.zig).
    optimize: std.lang.Optimize,
    /// Whether the module is a test's alone, compiled in no build but a test's: its code may be a
    /// test build's only (`std.testing.io` is a compile error in any other).
    is_test: bool,
    libc: Libc,

    fn of(module: *const std.Build.Module, reached: []const *std.Build.Module, target: std.Target, is_test: bool) Whole {
        var libc: Libc = .{ .c = target.requiresLibC() };
        for (reached) |each| libc.add(.own(each));
        return .{ .optimize = module.optimize orelse .debug, .is_test = is_test, .libc = libc };
    }
};

/// Whether a compile links libc and libc++, as Zig decides both: for the whole compile, where any
/// module of it, or of a library or an object it links at any depth, asks for it.
pub const Libc = struct {
    c: bool = false,
    cpp: bool = false,

    fn own(module: *const std.Build.Module) Libc {
        return .{ .c = module.link_libc == true, .cpp = module.link_libcpp == true };
    }

    pub fn add(libc: *Libc, other: Libc) void {
        libc.c = libc.c or other.c;
        libc.cpp = libc.cpp or other.cpp;
    }

    /// What `module` brings a compile that holds it: what it asks for itself, and what each
    /// artifact it links does. Its imports are the compile's other modules, each asked in turn.
    /// Walked here, since std keeps the graph it reads (`getGraph`), which an import the package
    /// adds later would be missing from.
    pub fn broughtBy(b: *std.Build, module: *const std.Build.Module) Libc {
        var libc: Libc = .own(module);
        var linked: std.array_hash_map.Auto(*std.Build.Module, void) = .empty;
        reachLinked(b, &linked, module);
        var at: usize = 0;
        while (at < linked.count()) : (at += 1) {
            const each = linked.keys()[at];
            libc.add(.own(each));
            reachLinked(b, &linked, each);
        }
        return libc;
    }

    /// Adds the modules of each artifact `module` links to `linked`.
    fn reachLinked(b: *std.Build, linked: *std.array_hash_map.Auto(*std.Build.Module, void), module: *const std.Build.Module) void {
        for (module.link_objects.items) |link| if (link == .other_step) {
            for (reachedBy(b, link.other_step.root_module)) |other| linked.put(b.allocator, other, {}) catch @panic("OOM");
        };
    }
};

/// The API roots one compile holds (`Roots.api`): its modules' files each one module's, as Zig
/// refuses a file two modules of a compile reach.
const Group = struct {
    whole: Whole,
    /// The modules whose API the compile names.
    roots: std.ArrayList(*std.Build.Module) = .empty,
    /// Every module the roots reach, each once.
    reached: std.ArrayList(*std.Build.Module) = .empty,
    /// Each file of a module reached, by that module.
    owners: std.StringHashMapUnmanaged(*std.Build.Module) = .empty,

    /// Whether a root reaching `reached` joins: no file of its modules another module's here.
    fn admits(g: *const Group, canon: *Canon, reached: []const *std.Build.Module) bool {
        for (reached) |module| for (canon.filesOf(module)) |file| {
            if (g.owners.get(file)) |owner| if (owner != module) return false;
        };
        return true;
    }

    fn add(g: *Group, arena: std.mem.Allocator, canon: *Canon, root_module: *std.Build.Module, reached: []const *std.Build.Module, together: bool) void {
        g.roots.append(arena, root_module) catch @panic("OOM");
        for (reached) |module| {
            if (std.mem.findScalar(*std.Build.Module, g.reached.items, module) != null) continue;
            g.reached.append(arena, module) catch @panic("OOM");
            if (together) for (canon.filesOf(module)) |file| g.owners.put(arena, file, module) catch @panic("OOM");
        }
    }
};

/// The modules the API roots reach, made one where alike (`modulesAlike`): each module a copy
/// of its class's, which imports the copies in turn, so two programs that each make their own
/// copy of a library compile one library. And each copy's files (`filesOf`).
const Canon = struct {
    b: *std.Build,
    /// One module of each class of alike modules met.
    classes: std.ArrayList(*std.Build.Module) = .empty,
    /// Each module met, to its class's copy.
    copies: std.AutoHashMapUnmanaged(*std.Build.Module, *std.Build.Module) = .empty,
    /// Each copy's files, by path.
    files: std.AutoHashMapUnmanaged(*std.Build.Module, []const []const u8) = .empty,

    fn of(c: *Canon, module: *std.Build.Module, by: OptionsBy) *std.Build.Module {
        if (c.copies.get(module)) |copy| return copy;
        const arena = c.b.allocator;
        for (c.classes.items) |class| if (modulesAlike(class, module, by)) {
            const copy = c.of(class, by);
            c.copies.put(arena, module, copy) catch @panic("OOM");
            return copy;
        };
        c.classes.append(arena, module) catch @panic("OOM");
        const copy = arena.create(std.Build.Module) catch @panic("OOM");
        copy.init(module.owner, .{ .existing = module });
        copy.cached_graph = .{ .modules = &.{}, .names = &.{} };
        // Before its imports: a cycle of imports comes back to it.
        c.copies.put(arena, module, copy) catch @panic("OOM");
        var table: std.array_hash_map.String(*std.Build.Module) = .empty;
        for (module.import_table.keys(), module.import_table.values()) |name, imported| table.put(arena, name, c.of(imported, by.within(name))) catch @panic("OOM");
        copy.import_table = table;
        return copy;
    }

    /// `module`'s files: its root and each file imported by path (`@import("x.zig")`, a name
    /// its imports hold excepted) from one of them, at any depth, whether or not a condition
    /// leaves the import out, as Zig would count it where the condition holds. Each is declared
    /// to the build's configuring. A generated root is its one file.
    fn filesOf(c: *Canon, module: *std.Build.Module) []const []const u8 {
        if (c.files.get(module)) |known| return known;
        const arena = c.b.allocator;
        var found: std.ArrayList([]const u8) = .empty;
        if (module.root_source_file) |root| {
            if (c.pathOf(root)) |root_path| {
                var pending: std.ArrayList([]const u8) = .empty;
                var seen: std.StringHashMapUnmanaged(void) = .empty;
                pending.append(arena, root_path) catch @panic("OOM");
                while (pending.pop()) |path| {
                    if ((seen.getOrPut(arena, path) catch @panic("OOM")).found_existing) continue;
                    found.append(arena, path) catch @panic("OOM");
                    // Declared by the path read: Zig's configure cache opens it as read here,
                    // where a package's path, resolved by its own root, may name another place.
                    c.b.dependOnFileContents(c.b.graph.cwdRelativePath(path));
                    const near = std.Io.Dir.path.dirname(path) orelse ".";
                    for (pathImports(c.b, path, module)) |imported| pending.append(arena, std.Io.Dir.path.resolveAlloc(arena, &.{ near, imported }) catch @panic("OOM")) catch @panic("OOM");
                }
            } else found.append(arena, switch (root) {
                // A file the make phase writes: no source imports from it by path.
                .generated => |generated| generatedFile(c.b, generated),
                .relative => |relative| c.b.fmt("({t} {s})", .{ relative.base, relative.sub_path }),
                else => unreachable,
            }) catch @panic("OOM");
        }
        c.files.put(arena, module, found.items) catch @panic("OOM");
        return found.items;
    }

    /// The file `file` names, its path resolved, which two modules' paths to it share; null for
    /// one the configuring cannot read (generated, or under a directory known only later).
    fn pathOf(c: *Canon, file: std.Build.LazyPath) ?[]const u8 {
        const arena = c.b.allocator;
        const joined = switch (file) {
            .src_path => |source| source.owner.root.joinString(arena, source.sub_path) catch @panic("OOM"),
            .dependency => |dependency| dependency.dependency.builder.root.joinString(arena, dependency.sub_path) catch @panic("OOM"),
            .cwd_relative => |path| path,
            .relative => |relative| if (relative.base == .cwd) relative.sub_path else return null,
            .generated => return null,
        };
        return std.Io.Dir.path.resolveAlloc(arena, &.{joined}) catch @panic("OOM");
    }
};

/// The file the make phase writes for `generated`, named by what decides its path: Zig's cache
/// puts a step's output where its inputs hash, so two steps alike write one file, which two
/// modules of a compile must not both hold (ztreesitter's grammars, written alike for its tests
/// and its benchmark: "file exists in modules 'grammars' and 'grammars0'"). A file written from
/// bytes (`WriteFile.add`) is named by every file its step writes, an options module's source by
/// its options; a file another step makes, whose inputs the configuring cannot read, by its
/// name alone, so two of one name never share a compile.
fn generatedFile(b: *std.Build, generated: @FieldType(std.Build.LazyPath, "generated")) []const u8 {
    const step = b.graph.generated_files.items[@backingInt(generated.index)];
    const wip = &b.graph.wip_configuration;
    var hash: std.crypto.hash.Blake3 = .init(.{});
    if (step.cast(std.Build.Step.WriteFile)) |written| {
        if (written.copies.items.len == 0 and written.directories.items.len == 0 and written.mode == .whole_cached) {
            for (written.embeds.items) |embed| {
                hash.update(wip.stringSlice(embed.sub_path));
                hash.update(&.{0});
                hash.update(wip.string_bytes.items[embed.contents.index..][0..embed.contents.len]);
                hash.update(&.{0});
            }
            var digest: [16]u8 = undefined;
            hash.final(&digest);
            return b.fmt("(written {x} {d} {s})", .{ &digest, generated.up, generated.sub_path });
        }
    } else if (step.cast(std.Build.Step.Options)) |options| {
        if (options.files.items.len + options.directories.items.len + options.untracked_paths.items.len == 0) {
            hash.update(options.contents.items);
            var digest: [16]u8 = undefined;
            hash.final(&digest);
            return b.fmt("(options {x} {d} {s})", .{ &digest, generated.up, generated.sub_path });
        }
    }
    return b.fmt("(generated {s})", .{std.Io.Dir.path.basename(generated.sub_path)});
}

/// The files `path` imports by path: each `@import` of a string that ends in `.zig` or `.zon`
/// and that `module`'s imports hold no module by.
fn pathImports(b: *std.Build, path: []const u8, module: *const std.Build.Module) []const []const u8 {
    const arena = b.allocator;
    // glint-ignore: A009 -- std alone by design: the build module is compiled into every package's build, aegis's own among them, so it cannot import aegis
    const text = std.Io.Dir.cwd().readFileAllocOptions(b.graph.io, path, arena, .limited(64 * 1024 * 1024), .of(u8), 0) catch |err|
        std.debug.panic("the compiled roots read {s}, a module's file, to know which modules share a compile: {t}", .{ path, err });
    var found: std.ArrayList([]const u8) = .empty;
    var tokenizer: std.zig.Tokenizer = .init(text);
    // The two tokens before this one: `@import` and `(`.
    var before: [2]std.zig.Token = .{ .{ .tag = .invalid, .loc = .{ .start = 0, .end = 0 } }, .{ .tag = .invalid, .loc = .{ .start = 0, .end = 0 } } };
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) break;
        const imported = before[0].tag == .builtin and before[1].tag == .l_paren and std.mem.eql(u8, text[before[0].loc.start..before[0].loc.end], "@import");
        if (token.tag == .string_literal and imported) {
            const target = std.zig.string_literal.parseAlloc(arena, text[token.loc.start..token.loc.end]) catch @panic("OOM");
            const by_path = std.mem.endsWith(u8, target, ".zig") or std.mem.endsWith(u8, target, ".zon");
            if (by_path and module.import_table.get(target) == null) found.append(arena, target) catch @panic("OOM");
        }
        before = .{ before[1], token };
    }
    return found.items;
}

/// Two modules already taken as alike while their imports are compared: a cycle of imports.
const Pairs = std.AutoHashMapUnmanaged(struct { *std.Build.Module, *std.Build.Module }, void);

/// What makes two options steps' sources alike: `whole`, every value, since a program that runs
/// acts by each; `code`, all but their paths, which a root that nothing runs compiles as
/// placeholders (`Bare`), and a text counts, as a package may choose code by one (a suite in parts,
/// each a binary that imports its own tests); or `runner`, for the options preflight gives its own
/// runner, whose texts name a record and choose none.
pub const OptionsBy = enum {
    code,
    whole,
    runner,

    /// How what a module imports as `name` is compared, where the module is compared `by`.
    fn within(by: OptionsBy, name: []const u8) OptionsBy {
        if (by == .whole) return .whole;
        return for (runner_imports) |own| {
            if (std.mem.eql(u8, own, name)) break .runner;
        } else .code;
    }
};

const runner_imports = @import("record.zig").runner_imports;

/// A root's module, and what it is called: the compile's name, or the exported module's.
const Named = struct { module: *std.Build.Module, name: []const u8 };

/// Whether `x` and `y` compile alike: one module, or two a build made alike (a program's module
/// made again for each step that builds it), whose root file, target, mode and flags agree and
/// whose imports, by name, are alike in turn; an options module's import is alike where both
/// generate the same source, as `by` compares it. A module that links objects, macros or paths
/// of its own is alike only to itself.
fn modulesAlike(x: *std.Build.Module, y: *std.Build.Module, by: OptionsBy) bool {
    var assumed: Pairs = .empty;
    defer assumed.deinit(x.owner.allocator);
    return alikeAssuming(&assumed, x, y, by);
}

fn alikeAssuming(assumed: *Pairs, x: *std.Build.Module, y: *std.Build.Module, by: OptionsBy) bool {
    if (x == y) return true;
    // Already being compared further up: what else differs decides.
    const entry = assumed.getOrPut(x.owner.allocator, .{ x, y }) catch @panic("OOM");
    if (entry.found_existing) return true;
    if (!flagsAlike(x, y) or !targetsAlike(x.resolved_target, y.resolved_target)) return false;
    if ((x.root_source_file == null) != (y.root_source_file == null)) return false;
    if (x.root_source_file) |file| if (!pathAlike(x.owner.graph, file, y.root_source_file.?, by)) return false;
    if (x.import_table.count() != y.import_table.count()) return false;
    for (x.import_table.keys(), x.import_table.values()) |name, imported| {
        const other = y.import_table.get(name) orelse return false;
        if (!alikeAssuming(assumed, imported, other, by.within(name))) return false;
    }
    return true;
}

/// Every setting of the two modules but their files, imports and target: equal, and no list of
/// macros, paths or objects in either.
fn flagsAlike(x: *const std.Build.Module, y: *const std.Build.Module) bool {
    const info = @typeInfo(std.Build.Module).@"struct";
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        const compared = comptime for ([_][]const u8{ "owner", "root_source_file", "import_table", "resolved_target", "cached_graph" }) |name| {
            if (std.mem.eql(u8, name, field_name)) break false;
        } else true;
        if (compared) {
            const left = @field(x, field_name);
            const right = @field(y, field_name);
            switch (@typeInfo(field_type)) {
                .pointer => if (left.len != 0 or right.len != 0) return false,
                // A list (`items`) or a map (`count`).
                .@"struct" => if (comptime @hasField(field_type, "items")) {
                    if (left.items.len != 0 or right.items.len != 0) return false;
                } else if (left.count() != 0 or right.count() != 0) return false,
                else => if (!std.meta.eql(left, right)) return false,
            }
        }
    }
    return true;
}

fn targetsAlike(x: ?std.Build.ResolvedTarget, y: ?std.Build.ResolvedTarget) bool {
    if (x == null or y == null) return x == null and y == null;
    const left = x.?.result;
    const right = y.?.result;
    return left.cpu.arch == right.cpu.arch and left.cpu.model == right.cpu.model and left.cpu.features.eql(right.cpu.features) and
        left.os.tag == right.os.tag and left.abi == right.abi and left.ofmt == right.ofmt;
}

/// Whether two paths name one file: the same source file of the same package, whichever way and
/// instance the build names it by, or what two options steps generate alike.
fn pathAlike(graph: *std.Build.Graph, x: std.Build.LazyPath, y: std.Build.LazyPath, by: OptionsBy) bool {
    if (packageFile(x)) |left| {
        const right = packageFile(y) orelse return false;
        return instance(left.owner, right.owner) and std.mem.eql(u8, left.sub_path, right.sub_path);
    }
    return switch (x) {
        .src_path, .dependency => unreachable, // each a `packageFile`
        .generated => |left| y == .generated and left.up == y.generated.up and std.mem.eql(u8, left.sub_path, y.generated.sub_path) and
            generatedAlike(graph, left.index, y.generated.index, by),
        .cwd_relative => |left| switch (y) {
            .cwd_relative => |right| std.mem.eql(u8, left, right),
            else => false,
        },
        .relative => |left| y == .relative and left.eql(y.relative),
    };
}

/// One generated file, or two options steps' sources alike: the same options, of the same types,
/// with the same values, by `code` but for their paths and by `runner` but for their texts too
/// (preflight's runner options name each test's count record).
fn generatedAlike(graph: *std.Build.Graph, x: std.Build.Configuration.GeneratedFileIndex, y: std.Build.Configuration.GeneratedFileIndex, by: OptionsBy) bool {
    if (x == y) return true;
    const left = graph.generated_files.items[@backingInt(x)].cast(std.Build.Step.Options) orelse return false;
    const right = graph.generated_files.items[@backingInt(y)].cast(std.Build.Step.Options) orelse return false;
    if (!switch (by) {
        .runner => sameButText(left.contents.items, right.contents.items),
        .code, .whole => std.mem.eql(u8, left.contents.items, right.contents.items),
    }) return false;
    inline for (.{ "files", "directories", "untracked_paths" }) |list| {
        const ours = @field(left, list).items;
        const theirs = @field(right, list).items;
        if (ours.len != theirs.len) return false;
        for (ours, theirs) |one, other| {
            if (one.name != other.name) return false;
            if (by == .whole and !pathAlike(graph, one.path, other.path, by)) return false;
        }
    }
    return true;
}

/// The options step that generates `module`'s root, where that step names a path (a file, a
/// directory or an untracked path), else null.
fn pathOptions(module: *std.Build.Module) ?*std.Build.Step.Options {
    const file = module.root_source_file orelse return null;
    if (file != .generated) return null;
    const options = module.owner.graph.generated_files.items[@backingInt(file.generated.index)].cast(std.Build.Step.Options) orelse return null;
    if (options.files.items.len + options.directories.items.len + options.untracked_paths.items.len == 0) return null;
    return options;
}

/// Modules for a compile that reads their Zig and links nothing: glint's compiled roots, and an
/// autodoc's (`apidocs.zig`). What a module links chooses no Zig code but by the libc it brings,
/// which the copy keeps (`Libc.broughtBy`), and an object needs none of
/// it: a library or an object makes the compile wait for its build, C and assembly compile again
/// beside it (as COFF for Windows, whatever object format is asked for), and Zig looks for a
/// framework, which a host with no Apple SDK has not, even for an object. Each is
/// position-independent, and a module of its imports that does not say takes that from it: Zig
/// refuses an `extern` that names a library nobody links in any other code.
pub const Bare = struct {
    b: *std.Build,
    /// Whether each module is compiled as an ELF, whatever its target's own format (`elf`): a
    /// compiled root's is, where an autodoc's stays its target's.
    elf: bool = false,
    /// Each module made again, by the one it stands for.
    copies: std.AutoHashMapUnmanaged(*std.Build.Module, *std.Build.Module) = .empty,

    /// `module`, or where it links anything (`links`) or reaches a module that does, or an options
    /// module that names a path (`pathOptions`), or one to make an ELF (`foreign`), a copy of it, and
    /// of each module it imports at any depth that reaches one, linking nothing, with a placeholder
    /// in place of each path. A path
    /// option makes the build of what it names (preflight's test options name the programs the
    /// tests run) a dependency of every compile importing it, as a linked library is of every
    /// compile its module is in. Copies are kept, so a module two compiles reach is copied once.
    pub fn of(bare: *Bare, module: *std.Build.Module) *std.Build.Module {
        const arena = bare.b.allocator;
        var reached: std.ArrayList(*std.Build.Module) = .empty;
        imports(bare.b, &reached, module);
        // The modules that reach one to change, to a fixed point: imports may form a cycle.
        var reaching: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
        for (reached.items) |each| if (bare.copies.contains(each) or pathOptions(each) != null or links(each) or bare.foreign(each)) reaching.put(arena, each, {}) catch @panic("OOM");
        var grew = true;
        while (grew) {
            grew = false;
            for (reached.items) |each| {
                if (reaching.contains(each)) continue;
                for (each.import_table.values()) |imported| if (reaching.contains(imported)) {
                    reaching.put(arena, each, {}) catch @panic("OOM");
                    grew = true;
                    break;
                };
            }
        }
        if (!reaching.contains(module)) return module;
        var fresh: std.ArrayList(*std.Build.Module) = .empty;
        for (reached.items) |each| {
            if (!reaching.contains(each) or bare.copies.contains(each)) continue;
            const copy = arena.create(std.Build.Module) catch @panic("OOM");
            copy.init(each.owner, .{ .existing = each });
            copy.cached_graph = .{ .modules = &.{}, .names = &.{} };
            if (pathOptions(each)) |options| copy.root_source_file = placeheld(options).getOutput();
            // Said by the copy itself, as what it links, which may be all that brings it, is dropped.
            const libc: Libc = .broughtBy(bare.b, each);
            if (libc.c) copy.link_libc = true;
            if (libc.cpp) copy.link_libcpp = true;
            copy.link_objects = .empty;
            copy.frameworks = .empty;
            copy.include_dirs = .empty;
            copy.lib_paths = .empty;
            copy.rpaths = .empty;
            copy.pic = true;
            if (bare.foreign(each)) copy.resolved_target = elf(bare.b, each.resolved_target.?); // safe: foreign says it has one
            bare.copies.put(arena, each, copy) catch @panic("OOM");
            fresh.append(arena, copy) catch @panic("OOM");
        }
        // Each new copy imports the copies of the modules it imports, where they have one.
        for (fresh.items) |copy| {
            var table: std.array_hash_map.String(*std.Build.Module) = .empty;
            for (copy.import_table.keys(), copy.import_table.values()) |name, imported| table.put(arena, name, bare.copies.get(imported) orelse imported) catch @panic("OOM");
            copy.import_table = table;
        }
        return bare.copies.get(module).?;
    }

    /// Whether `module`'s own target has another object format than the ELF it is to be.
    fn foreign(bare: *const Bare, module: *const std.Build.Module) bool {
        const target = module.resolved_target orelse return false;
        return bare.elf and target.result.ofmt != .elf;
    }

    /// Whether `module` holds what only a link reads, or the C it compiles beside its Zig. libc
    /// itself is no such thing: `builtin.link_libc` chooses code.
    fn links(module: *const std.Build.Module) bool {
        return module.link_objects.items.len != 0 or module.frameworks.count() != 0 or module.include_dirs.items.len != 0 or module.lib_paths.items.len != 0 or module.rpaths.items.len != 0;
    }
};

/// What a compiled root's options name in place of a path: no file, as no root runs.
const placeholder = "(a path the compiled roots do not read)";

/// A new options step with `options`' values, each path among them `placeholder`, a string as
/// the path was: it depends on nothing the paths name.
fn placeheld(options: *std.Build.Step.Options) *std.Build.Step.Options {
    const owner = options.step.owner;
    const arena = owner.graph.arena;
    const placed = std.Build.Step.Options.create(owner);
    placed.contents = options.contents.clone(arena) catch @panic("OOM");
    placed.encountered_types = options.encountered_types.clone(arena) catch @panic("OOM");
    const wip = &owner.graph.wip_configuration;
    for ([_][]const std.Build.Step.Options.NamedPath{ options.files.items, options.directories.items, options.untracked_paths.items }) |paths| {
        for (paths) |named| placed.addOption([]const u8, wip.stringSlice(named.name), placeholder);
    }
    return placed;
}

/// Whether two generated sources are the same once every string literal in them is empty.
fn sameButText(x: []const u8, y: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (i < x.len and j < y.len) {
        if (x[i] != y[j]) return false;
        if (x[i] == '"') {
            i = literalEnd(x, i);
            j = literalEnd(y, j);
        } else {
            i += 1;
            j += 1;
        }
    }
    return i == x.len and j == y.len;
}

/// The index past the string literal opening at `start`, or the end of `text` if it never closes.
fn literalEnd(text: []const u8, start: usize) usize {
    var at = start + 1;
    while (at < text.len) : (at += 1) switch (text[at]) {
        '\\' => at += 1,
        '"' => return at + 1,
        else => {},
    };
    return text.len;
}

/// `module` and every module it imports, at any depth, each once.
fn imports(b: *std.Build, modules: *std.ArrayList(*std.Build.Module), module: *std.Build.Module) void {
    for (modules.items) |known| if (known == module) return;
    modules.append(b.allocator, module) catch @panic("OOM");
    for (module.import_table.values()) |imported| imports(b, modules, imported);
}

/// The run that generates `module`'s root by running a program built for x86_64 Linux, where
/// the host is not x86_64 Linux and so cannot run it, else null.
fn unrunnable(module: *std.Build.Module) ?*std.Build.Step.Run {
    const file = module.root_source_file orelse return null;
    if (file != .generated) return null;
    const graph = module.owner.graph;
    if (forLinux(graph.host.result)) return null;
    const run = graph.generated_files.items[@backingInt(file.generated.index)].cast(std.Build.Step.Run) orelse return null;
    const producer = run.producer orelse return null;
    return if (forLinux(producer.rootModuleTarget())) run else null;
}

/// Whether `b` is configured for the lint's compiled roots with tools for x86_64 Linux
/// (`target_option`), the configuring `toolTarget` answers x86_64 Linux in.
fn rootsTarget(b: *std.Build) bool {
    if (b.pkg_hash.len != 0) return false;
    const given = b.user_input_options.get(target_option) orelse return false;
    return switch (given) {
        .flag => true,
        .scalar => |text| std.mem.eql(u8, text, "true"),
        else => false,
    };
}

/// The root file of `module` as the package's `build.zig` spells it, for a note.
fn fileName(b: *std.Build, module: *const std.Build.Module) []const u8 {
    const named = packageFile(module.root_source_file orelse return "no Zig source") orelse return "a generated file";
    const file = b.allocator.dupe(u8, named.sub_path) catch @panic("OOM");
    std.mem.replaceScalar(u8, file, '\\', '/');
    return file;
}

/// The package whose file `file` is and where in it, as `b.path` or `dependency.path` names it.
fn packageFile(file: std.Build.LazyPath) ?struct { owner: *const std.Build, sub_path: []const u8 } {
    return switch (file) {
        .src_path => |path| .{ .owner = path.owner, .sub_path = path.sub_path },
        .dependency => |path| .{ .owner = path.dependency.builder, .sub_path = path.sub_path },
        else => null,
    };
}

/// Whether `file` is one of `package`'s own files, as its build names it (`b.path`) or as a build
/// that depends on it does (`dependency.path`): asked by the roots here and by `ci-check`'s walk.
pub fn ownedBy(package: *const std.Build, file: std.Build.LazyPath) bool {
    return instance(package, (packageFile(file) orelse return false).owner);
}

/// The name of the dependency `module` is of, where it is another package's and not `package`'s: its
/// root is that package's file, or made by that package's build. Null for the package's own, one
/// whose root its build makes included.
pub fn dependencyOf(package: *const std.Build, module: *const std.Build.Module) ?[]const u8 {
    const file = module.root_source_file orelse return null;
    const owner = if (packageFile(file)) |named| named.owner else if (file == .generated) @as(*const std.Build, module.owner) else return null;
    if (owner.pkg_hash.len == 0 or instance(package, owner)) return null;
    // A dependency's prefix is the names that lead to it, each ending in a dot.
    const names = std.mem.trimEnd(u8, owner.dep_prefix, ".");
    const start = if (std.mem.findScalarLast(u8, names, '.')) |dot| dot + 1 else 0;
    return names[start..];
}

/// Whether `owner` is `package`, as itself or as another instance of it: a development build makes
/// one per set of arguments it asks the package with (`b.dependency(name, args)`), each with the
/// package's root. A package of the same name at another root is none. The roots are compared by
/// their paths: each instance opens the directory again, and `Path.eql` compares the handles.
fn instance(package: *const std.Build, owner: *const std.Build) bool {
    if (owner == package) return true;
    const root = package.root.root_dir.path orelse return false;
    const other = owner.root.root_dir.path orelse return false;
    return std.mem.eql(u8, root, other) and std.mem.eql(u8, package.root.sub_path, owner.root.sub_path);
}

/// Whether `query` is x86_64 Linux on some host: it leaves the CPU's architecture or the OS to
/// the host (Zig's native: `b.graph.host`, `.{ .cpu_model = .baseline }`), and names neither
/// another architecture nor another OS nor an object format, so a hosted x86_64 Linux runner
/// resolves it to x86_64 Linux, an ELF. One such a root compiles only on that host: its graph is
/// the host's (`Roots.leaveOut`).
fn hostChosen(query: std.Target.Query) bool {
    if (query.cpu_arch != null and query.os_tag != null) return false;
    if (query.cpu_arch) |arch| if (arch != .x86_64) return false;
    if (query.os_tag) |os| if (os != .linux) return false;
    return query.ofmt == null;
}

/// Whether `target` is x86_64 Linux, which `toolTarget` is in the lint's roots.
fn forLinux(target: std.Target) bool {
    return target.cpu.arch == .x86_64 and target.os.tag == .linux;
}

/// The system `b` is configured for: `-Dtarget`'s, the host's where that names none, and Linux with
/// no `-Dtarget`. Read as it was given: a target the build resolves for a dependency is a triple,
/// and no test may be built for it.
fn system(b: *std.Build) std.Target.Os.Tag {
    const given = b.user_input_options.get("target") orelse return .linux;
    const text = switch (given) {
        .scalar => |text| text,
        else => return .linux,
    };
    // One Zig does not know is refused by the build that declares the option.
    const query = std.Target.Query.parse(.{ .arch_os_abi = text }) catch return .linux;
    return query.os_tag orelse b.graph.host.result.os.tag;
}

/// Whether `b` is configured for code a root can be: x86_64 code of the system `system` gives. With
/// no `-Dtarget` that is so on an x86_64 Linux host alone: the modules are this host's.
fn readable(b: *std.Build) bool {
    const given = b.user_input_options.get("target") orelse return forLinux(b.graph.host.result);
    const text = switch (given) {
        .scalar => |text| text,
        else => return true,
    };
    // One Zig does not know is refused by the build that declares the option.
    const query = std.Target.Query.parse(.{ .arch_os_abi = text }) catch return true;
    return (query.cpu_arch orelse b.graph.host.result.cpu.arch) == .x86_64;
}

/// `target` with ELF as its object format, itself where that is its own: Zig's self-hosted x86_64
/// backend writes the DWARF glint reads into an ELF, for any system. Given here and not by `-Dofmt`,
/// which a build may not declare and which a dependency's target, a triple, does not carry.
fn elf(b: *std.Build, target: std.Build.ResolvedTarget) std.Build.ResolvedTarget {
    if (target.result.ofmt == .elf) return target;
    var query = target.query;
    query.ofmt = .elf;
    return b.resolveTargetQuery(query);
}

/// The API root of `roots` for `target` in `optimize`, a test module (`api_source`): each public
/// declaration of each named, so Zig compiles it, and of each public container reached through
/// them, at any depth; those `preflight poisoned` lists of `reached`'s files (each module the
/// roots import, at any depth: a container one re-exports is reached through it) unnamed.
/// glint's compiled roots compile it (`Roots.apiRoot`), and so does the release tier's cross
/// check, for each target (`objects.zig`).
pub fn apiModule(b: *std.Build, tool: Tool, roots: []const *std.Build.Module, reached: []const *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, strip: ?bool) *std.Build.Module {
    const listed = unnamed(b, tool, reached);
    var source: std.Io.Writer.Allocating = .init(b.allocator);
    source.writer.writeAll("const roots = [_]type{") catch @panic("OOM");
    for (0..roots.len) |at| source.writer.print(" @import(\"reached{d}\"),", .{at}) catch @panic("OOM");
    source.writer.writeAll(" };\n" ++ api_source) catch @panic("OOM");
    const written = b.addWriteFiles().add("compiled-api.zig", source.written());
    const api_module = b.createModule(.{ .root_source_file = written, .target = target, .optimize = optimize, .strip = strip });
    for (roots, 0..) |module, at| api_module.addImport(b.fmt("reached{d}", .{at}), module);
    api_module.addImport("poisoned", b.createModule(.{ .root_source_file = listed }));
    return api_module;
}

/// What `preflight poisoned` is given for one listing, and what it writes.
const Listing = struct { b: *std.Build, files: []const std.Build.LazyPath, imports: []const []const u8, listed: std.Build.LazyPath };
/// The listings the build makes, for `unnamed`: the configuring thread's own, as the build graph
/// it configures is.
threadlocal var listings: std.ArrayList(Listing) = .empty;

/// The listing of what an API root leaves unnamed of `reached`'s files, one run for every root
/// that reaches the same: two of one command would be one entry of Zig's cache, asked for twice.
fn unnamed(b: *std.Build, tool: Tool, reached: []const *std.Build.Module) std.Build.LazyPath {
    // Each reached module with a root file is a ROOT, counted in order; each import of one by
    // another, by the name the importer's table gives it, an `--import`, so an alias through a
    // module's import (conduit's `const tty = @import("conduit.tty")`) reaches what it names.
    var index: std.AutoHashMapUnmanaged(*std.Build.Module, usize) = .empty;
    var files: std.ArrayList(std.Build.LazyPath) = .empty;
    for (reached) |each| if (each.root_source_file) |file| {
        index.put(b.allocator, each, index.count()) catch @panic("OOM");
        files.append(b.allocator, file) catch @panic("OOM");
    };
    var named: std.ArrayList([]const u8) = .empty;
    for (reached) |each| {
        const importer = index.get(each) orelse continue;
        for (each.import_table.keys(), each.import_table.values()) |name, imported| {
            const at = index.get(imported) orelse continue;
            named.append(b.allocator, b.fmt("--import={d}:{d}:{s}", .{ importer, at, name })) catch @panic("OOM");
        }
    }
    for (listings.items) |known| if (known.b == b and lists(b, known, files.items, named.items)) return known.listed;
    const listing = tool.generate(b);
    listing.addArg("poisoned");
    const listed = listing.addOutputFileArg2("poisoned.zig", .{ .prefix = "--out=" });
    _ = listing.addDepFileOutputArg2("poisoned.d", .{ .prefix = "--depfile=" });
    listing.addArgs(named.items);
    for (files.items) |file| listing.addFileArg(file);
    listings.append(b.allocator, .{ .b = b, .files = files.items, .imports = named.items, .listed = listed }) catch @panic("OOM");
    return listed;
}

/// Whether `known` lists `files`, imported as `named` says.
fn lists(b: *std.Build, known: Listing, files: []const std.Build.LazyPath, named: []const []const u8) bool {
    if (known.files.len != files.len or known.imports.len != named.len) return false;
    for (known.imports, named) |one, other| if (!std.mem.eql(u8, one, other)) return false;
    for (known.files, files) |one, other| if (!pathAlike(b.graph, one, other, .whole)) return false;
    return true;
}

/// `module` and every module it imports, at any depth, each once.
pub fn reachedBy(b: *std.Build, module: *std.Build.Module) []const *std.Build.Module {
    var modules: std.ArrayList(*std.Build.Module) = .empty;
    imports(b, &modules, module);
    return modules.items;
}

/// What std.Build reads from a compile's root file.
const dependencies_source =
    \\/// What std.Build reads from the root of the build's own program, here of no package: a
    \\/// function that takes a `*std.Build` compiles in a module that holds one beside its `main`.
    \\pub const dependencies = struct {
    \\    pub const packages = struct {};
    \\    pub const root_deps: []const struct { []const u8, []const u8 } = &.{};
    \\};
    \\
;

/// The runner of an API root of tests' modules, the root file of that compile: it runs nothing, as
/// no root runs, where Zig's own would be compiled beside them.
const runner_source = dependencies_source ++
    \\
    \\pub fn main() void {}
    \\
;

/// The generated API root, after the line declaring `roots`, the modules imported as
/// `reached0`, `reached1` and on: each public declaration of each named, so Zig compiles it,
/// and of each public container reached through them, at any depth; one `poisoned` lists left
/// unnamed. They are named in a container's `comptime` block, so the root compiles as a plain
/// object, as every module but a test's own does: a test's object would hold Zig's test runner, its
/// start code and what it calls, which a freestanding target refuses whatever the package declares.
const api_source =
    \\const std = @import("std");
    \\const poisoned = @import("poisoned").names;
    \\
    \\
++ dependencies_source ++
    \\
    \\/// Whether `T.name`'s value is a bare @compileError: even its type is refused.
    \\fn refused(comptime T: type, comptime name: []const u8) bool {
    \\    const full = @typeName(T) ++ "." ++ name;
    \\    for (poisoned) |each| if (std.mem.eql(u8, each, full)) return true;
    \\    return false;
    \\}
    \\
    \\/// Whether `T` is a type function's instance, or a container declared in one: Zig names it
    \\/// with the function's arguments. Its methods are compiled where a program calls them, as
    \\/// Zig compiles them: some refuse its arguments (a map's `init` with a context that holds
    \\/// state, an atomic's `fetchAdd` of an enum), so the root names none of them.
    \\fn instance(comptime T: type) bool {
    \\    return std.mem.indexOfScalar(u8, @typeName(T), '(') != null;
    \\}
    \\
    \\fn container(comptime T: type) bool {
    \\    return switch (@typeInfo(T)) {
    \\        .@"struct", .@"enum", .@"union", .@"opaque" => true,
    \\        else => false,
    \\    };
    \\}
    \\
    \\/// `root` and each public container reached through its public declarations, each once; a
    \\/// type function's instance is reached as a type, its members unnamed (`instance`).
    \\fn closure(comptime from: []const type) []const type {
    \\    comptime {
    \\        @setEvalBranchQuota(100_000_000);
    \\        var found: []const type = from;
    \\        var next: usize = 0;
    \\        while (next < found.len) : (next += 1) {
    \\            const T = found[next];
    \\            for (std.meta.declarations(T)) |name| {
    \\                if (refused(T, name)) continue;
    \\                if (@TypeOf(@field(T, name)) != type) continue;
    \\                const value = @field(T, name);
    \\                if (!container(value)) continue;
    \\                if (instance(value)) continue;
    \\                if (std.mem.indexOfScalar(type, found, value) == null) found = found ++ [_]type{value};
    \\            }
    \\        }
    \\        const final = found[0..found.len].*;
    \\        return &final;
    \\    }
    \\}
    \\
    \\comptime {
    \\    @setEvalBranchQuota(100_000_000);
    \\    for (closure(&roots)) |T| {
    \\        for (std.meta.declarations(T)) |name| {
    \\            if (refused(T, name)) continue;
    \\            switch (@typeInfo(@TypeOf(@field(T, name)))) {
    \\                // Nothing to compile: a type is reached as a container above.
    \\                .type, .comptime_int, .comptime_float, .enum_literal, .null, .undefined, .noreturn => {},
    \\                .@"fn" => |f| if (!f.is_generic) {
    \\                    _ = &@field(T, name);
    \\                },
    \\                else => _ = &@field(T, name),
    \\            }
    \\        }
    \\    }
    \\}
    \\
;
