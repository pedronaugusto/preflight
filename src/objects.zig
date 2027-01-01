//! A compile projection of the configured build graph. Native artifacts stay
//! intact; this graph emits objects and never proves a successful SDK link.
const std = @import("std");
const bench = @import("bench.zig");
const compiled_roots = @import("compiled.zig");
const configure = @import("configure.zig");
const reach = @import("reach.zig");
const Tool = @import("tool.zig").Tool;

/// `ci-check` compiles the tests, the installed artifacts, the package's
/// `check` graph, its public modules and, in Debug, its benchmarks and every other program
/// its steps hold for this machine (`declared`).
/// A consumer may build the package with libc, where `builtin.link_libc`
/// selects other code (visor 0.5.7 broke on x86_64-windows-gnu so, a path no
/// compile without libc reached): `ci-check` compiles the tests and the public
/// modules a second time linking libc, for each target Zig ships a libc for,
/// unless they link it already. A program's libc is its own, so the installed
/// artifacts and the benchmarks are compiled as they are built.
/// The benchmarks as they are built to run, in ReleaseFast, are no object here:
/// their optimizing compile takes longer than all the rest of a target, and a
/// benchmark's Debug object holds what a target accepts of its source. The
/// release tier's Linux ReleaseFast suite compiles and runs each once. `ci-link` links each
/// once, for the target alone (`bench.Built`).
/// `program` is the source of preflight's own program. The steps a package's graph holds run it
/// (`check`'s compiles of the other targets and of the options' values), and it is none of the
/// package's: no projection takes it from a run, or every target's check compiled preflight
/// beside the package. `check` is the development build's own, null where preflight's is the step.
/// `semantic` (`-Dci-semantic`) analyzes each object without emitting it (`-fno-emit-bin`): the
/// release tier's cross job checks every target so, in Debug and in ReleaseSmall, and builds
/// one per CPU no suite builds, which alone compiles inline assembly. An object
/// whose file a module reads (a helper program a test names by path) is still emitted.
/// Clang compiles a C source whatever Zig emits, and did for each object that holds it, in each
/// mode: there each C and assembly source compiles once, in Debug, apart from the Zig that
/// calls it, whose analysis reads none (`Projection.first`), and not at all where `sources`
/// (`-Dci-sources`) is false, the ReleaseSmall check beside the Debug one. There
/// each public module's API root (`compiled_roots.apiModule`, as glint's compiled roots name it) is
/// analyzed too: a module's object analyzes only what its root reaches, so a public function no
/// test calls, behind a branch on the target (a `@compileError` for Windows), failed first in
/// a consumer's build. `tool`, preflight's program, lists the declarations the root leaves
/// unnamed (`preflight poisoned`).
/// No step reads what these objects hold, and Zig deletes nothing from its cache: once compiled,
/// each is removed from it (`Unread`), and Zig, which knows a compile by its inputs, takes the
/// unchanged one as done. relic's cache held 109 GB of them after six rounds.
/// `analysis_runner` is the test runner a target with no operating system compiles the tests
/// with (src/runner/analysis.zig): one that names each test and needs no system.
pub const Steps = struct { objects: *std.Build.Step, links: *std.Build.Step, bench: ?bench.Built, program: std.Build.LazyPath, analysis_runner: std.Build.LazyPath, check: ?*std.Build.Step, semantic: bool = false, sources: bool = true, tool: ?Tool = null };

/// The objects nothing reads, and the step that removes them from Zig's cache.
const Unread = struct {
    /// The folders one run removes: the command line of a Windows process holds 32,767 characters.
    const at_once = 64;

    /// The step whose runs remove those of `objects` that no module of `projections` reads.
    fn removed(b: *std.Build, tool: Tool, objects: *std.Build.Step, projections: []const *const Projection) *std.Build.Step {
        var unread: std.ArrayList(*std.Build.Step.Compile) = .empty;
        for (objects.dependencies.items) |step| {
            const object = step.cast(std.Build.Step.Compile) orelse continue;
            // A C source's object stays: it changes as seldom as its source.
            if (object.generated_bin == .none or object.root_module.root_source_file == null) continue;
            for (projections) |projection| {
                if (projection.named.contains(object)) break;
            } else {
                apart(b, object);
                unread.append(b.allocator, object) catch @panic("OOM");
            }
        }
        const all = configure.unnamed(b, "ci-unread-objects", "Remove the objects nothing reads from the cache");
        var groups = std.mem.window(*std.Build.Step.Compile, unread.items, at_once, at_once);
        while (groups.next()) |group| {
            if (group.len == 0) break;
            const run = tool.run(b);
            run.setName("remove the objects nothing reads");
            run.addArg("remove-objects");
            for (group) |object| run.addDirectoryArg2(object.getEmittedBinDirectory(), .{ .make_absolute = true });
            run.has_side_effects = true;
            all.dependOn(&run.step);
        }
        return all;
    }

    /// Names `object` as no compile whose file is read is named. Zig knows a compile by its inputs,
    /// its name among them, and would give a reader the folder of one that is gone: the package's
    /// own object of the same source, or this same one in a build whose options have a module read it.
    fn apart(b: *std.Build, object: *std.Build.Step.Compile) void {
        const name = b.fmt("{s}-checked", .{object.name});
        object.out_filename = b.fmt("{s}{s}", .{ name, object.out_filename[object.name.len..] });
        const triple = object.root_module.resolved_target.?.query.zigTriple(b.allocator) catch @panic("OOM");
        object.step.name = b.fmt("compile {t} {s} {t} {s}", .{ object.kind, name, object.root_module.optimize orelse .debug, triple });
        object.name = name;
    }
};

/// Gives `read` each step whose program or test an object here compiles. Returns the step that
/// removes the objects nothing reads, which `check` holds, null where the build is given no
/// preflight. A build given preflight's program has it in `ci-check` too; one that compiles it, in
/// `check` alone, which runs the program in any case (`ci-check` compiles the package and no
/// preflight).
pub fn add(b: *std.Build, package: *std.Build, tests: *std.Build.Step, sdk: ?[]const u8, steps: Steps, read: *std.ArrayList(*std.Build.Step)) ?*std.Build.Step {
    const objects = steps.objects;
    const links = steps.links;
    // As std keeps a module's root: its copy has Windows' separators there, and `ownProgram`
    // compares the two as text.
    const program = steps.program.dupe(b.graph);
    var projection: Projection = .{ .b = b, .objects = objects, .sdk = sdk, .program = program, .analysis_runner = steps.analysis_runner, .semantic = steps.semantic, .sources = steps.sources };
    projection.collect(tests, links);
    projection.collect(package.getInstallStep(), links);
    // `check` is the development build's own where it has one, else the package's.
    if (steps.check orelse if (package.top_level_steps.get("check")) |own| &own.step else null) |check| projection.collect(check, links);
    var debug: Projection = .{ .b = b, .objects = objects, .sdk = null, .program = program, .analysis_runner = steps.analysis_runner, .debug = true, .semantic = steps.semantic, .sources = steps.sources, .first = &projection };
    // `ci-link` links each program once (`bench.Built`), never the ones built to run, whose
    // optimizing compile every linked target paid; nor the comparison's two, which are this machine's.
    if (steps.bench) |built| {
        debug.collect(built.step, null);
        for (built.linked) |linked| {
            // The smoke run's is among the tests' programs.
            if (projection.steps.contains(&linked.step)) continue;
            projection.nativeSdk(linked);
            links.dependOn(&linked.step);
        }
    }
    var walked: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    // What the projections made is no step of the package's: compiled again, each of its objects
    // would be one more under the step the walk reads.
    walked.put(package.allocator, objects, {}) catch @panic("OOM");
    for ([_]*std.Build{ package, b }) |declaring| for (declaring.top_level_steps.values()) |top| declared(&projection, &debug, package, &walked, &top.step);
    for ([_]*const Projection{ &projection, &debug }) |each| {
        var compiles = each.artifacts.keyIterator();
        while (compiles.next()) |original| read.append(b.allocator, &original.*.step) catch @panic("OOM");
    }
    read.appendSlice(b.allocator, debug.twins.items) catch @panic("OOM");
    var libc: Projection = .{ .b = b, .objects = objects, .sdk = null, .program = program, .analysis_runner = steps.analysis_runner, .libc = true, .semantic = steps.semantic, .sources = steps.sources, .first = &projection };
    libc.collect(tests, null);
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    const given = testsTarget(b, tests, &seen) orelse b.graph.host;
    const exported = b.allocator.alloc(*std.Build.Module, package.modules.count()) catch @panic("OOM");
    for (exported, package.modules.values()) |*each, module| each.* = targeted(b, module, given);
    for (exported) |module| {
        // A module of C alone has no Zig to analyze: its sources compile once, here or as the
        // library's it is the root of.
        const c_alone = steps.semantic and module.root_source_file == null;
        if (c_alone and (!steps.sources or !projection.takeSources(module))) continue;
        const object = b.addObject(.{ .name = "ci-root", .root_module = projection.module(module) });
        projection.shareLibc(module);
        if (!steps.semantic) _ = object.getEmittedBin();
        objects.dependOn(&object.step);
        if (c_alone or projection.module(module).link_libc == true or !Projection.libcApplies(module)) continue;
        const with_libc = b.addObject(.{ .name = "ci-root-libc", .root_module = libc.module(module) });
        libc.shareLibc(module);
        if (!steps.semantic) _ = with_libc.getEmittedBin();
        objects.dependOn(&with_libc.step);
    }
    projection.grantLibc();
    if (steps.semantic) if (steps.tool) |tool| for (exported) |module| {
        const file = module.root_source_file orelse continue;
        if (!compiled_roots.ownedBy(package, file)) continue;
        const projected = projection.module(module);
        const api = compiled_roots.apiModule(b, tool, &.{projected}, compiled_roots.reachedBy(b, projected), module.resolved_target.?, module.optimize orelse .debug, null); // safe: `targeted` gave it one
        const object = b.addObject(.{ .name = "ci-api", .root_module = api });
        objects.dependOn(&object.step);
    };
    const tool = steps.tool orelse return null;
    const removed = Unread.removed(b, tool, objects, &.{ &projection, &debug, &libc });
    if (tool != .compiled) objects.dependOn(removed);
    return removed;
}

/// `module` as a compile's root: where it names no target (`b.addModule` with a root file alone,
/// which takes its importer's), a copy of it for `target`. The package's own stays as it is, as
/// importers for other targets hold it.
pub fn targeted(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) *std.Build.Module {
    if (module.resolved_target != null) return module;
    const copy = b.allocator.create(std.Build.Module) catch @panic("OOM");
    copy.init(module.owner, .{ .existing = module });
    copy.resolved_target = target;
    copy.cached_graph = .{ .modules = &.{}, .names = &.{} };
    return copy;
}

/// The target of the first test `step` holds: the one this build is asked for.
fn testsTarget(b: *std.Build, step: *std.Build.Step, seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void)) ?std.Build.ResolvedTarget {
    if ((seen.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) return null;
    if (step.cast(std.Build.Step.Compile)) |compiled| if (compiled.kind.isTest()) return compiled.root_module.resolved_target;
    return for (step.dependencies.items) |needed| {
        if (testsTarget(b, needed, seen)) |target| break target;
    } else null;
}

/// Has `debug` compile each program of `package` that `step` holds for this machine and neither
/// projection has: one a step of its own alone runs (a generator, a tool), which nothing compiled
/// until someone ran that step (relic's tools/encodings.zig called a package by an order of
/// arguments it no longer had, and every gate passed). One for another target is left to that
/// target's own steps: which it builds for, the build alone knows.
fn declared(projection: *Projection, debug: *Projection, package: *std.Build, walked: *std.AutoHashMapUnmanaged(*std.Build.Step, void), step: *std.Build.Step) void {
    if ((walked.getOrPut(package.allocator, step) catch @panic("OOM")).found_existing) return;
    if (step.cast(std.Build.Step.Compile)) |compiled| {
        const root = compiled.root_module;
        const own = if (root.root_source_file) |file| compiled_roots.ownedBy(package, file) else false;
        if (own and here(package, root)) {
            // A module a test compiles, or another imports, is read as far as that one reaches:
            // the program of the same module has its `main` read by an object of its own.
            const rooted: Rooted = .{ .module = root, .is_test = compiled.kind.isTest() };
            if (projection.rooted.contains(rooted) or debug.rooted.contains(rooted)) debug.twins.append(debug.b.allocator, step) catch @panic("OOM") else debug.compile(compiled);
        }
    }
    for (reach.from(projection.b, step)) |needed| declared(projection, debug, package, walked, needed);
}

/// Whether `module` and each module it reaches are compiled for this machine's system, one that names
/// no target as its importer is. A tool for this machine that imports a module the build makes for
/// its `-Dtarget` is whole only where the two are one: in another target's build its object would
/// hold two systems' code.
fn here(b: *std.Build, module: *std.Build.Module) bool {
    if (module.resolved_target == null) return false;
    const host = b.graph.host.result;
    for (compiled_roots.reachedBy(b, module)) |each| {
        const target = (each.resolved_target orelse continue).result;
        if (target.cpu.arch != host.cpu.arch or target.os.tag != host.os.tag or target.abi != host.abi) return false;
    }
    return true;
}

/// A module as a compile's root: a test's object holds its tests, a program's its `main`.
const Rooted = struct { module: *std.Build.Module, is_test: bool };

const Projection = struct {
    b: *std.Build,
    objects: *std.Build.Step,
    sdk: ?[]const u8,
    /// The source of preflight's own program, which a run of it brings into no projection.
    program: std.Build.LazyPath,
    /// The runner a freestanding target's tests compile with (`Steps.analysis_runner`).
    analysis_runner: std.Build.LazyPath,
    /// Compile every module in Debug, whatever the graph asks.
    debug: bool = false,
    /// Link libc in every module: the tests alone, each where Zig ships the
    /// target's libc and the test does not link it already.
    libc: bool = false,
    /// Analyze each object without emitting it (`Steps.semantic`): Zig passes `-fno-emit-bin`
    /// to a compile whose output no step asks for.
    semantic: bool = false,
    /// Compile the C and assembly sources under `semantic` (`Steps.sources`).
    sources: bool = true,
    /// Under `semantic`, the projection that compiles the C and assembly sources, once for all:
    /// null in that one, the first.
    first: ?*Projection = null,
    /// The modules whose sources are taken to compile (`takeSources`), and those compiled apart
    /// from each (`sourcesObject`).
    compiled: std.AutoHashMapUnmanaged(*std.Build.Module, std.ArrayList(*std.Build.Module)) = .empty,
    /// The modules some compile holds without libc, and those one holds without libc++
    /// (`shareLibc`), of every projection: the first's alone are kept.
    without_libc: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty,
    without_libcpp: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty,
    steps: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,
    modules: std.AutoHashMapUnmanaged(*std.Build.Module, *std.Build.Module) = .empty,
    sdks: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty,
    artifacts: std.AutoHashMapUnmanaged(*std.Build.Step.Compile, *std.Build.Step.Compile) = .empty,
    options: std.AutoHashMapUnmanaged(*std.Build.Step.Options, *std.Build.Step.Options) = .empty,
    /// The root modules of `artifacts`, each with what its compile was.
    rooted: std.AutoHashMapUnmanaged(Rooted, void) = .empty,
    /// The objects whose file a module reads (`projectedPath`), which stay in the cache.
    named: std.AutoHashMapUnmanaged(*std.Build.Step.Compile, void) = .empty,
    /// The compiles `declared` leaves to an object of the same root (`rooted`).
    twins: std.ArrayList(*std.Build.Step) = .empty,

    /// `links`: where the compiles found go to be linked, null for a
    /// projection that only compiles.
    fn collect(p: *Projection, step: *std.Build.Step, links: ?*std.Build.Step) void {
        const entry = p.steps.getOrPut(p.b.allocator, step) catch @panic("OOM");
        if (entry.found_existing) return;
        if (step.cast(std.Build.Step.Compile)) |compiled| {
            if (p.libc and (!compiled.kind.isTest() or compiled.dependsOnSystemLibrary("c") or !libcApplies(compiled.root_module))) return;
            p.nativeSdk(compiled);
            if (links) |link| link.dependOn(step);
            p.compile(compiled);
            return;
        }
        const runs = step.cast(std.Build.Step.Run) != null;
        for (step.dependencies.items) |dependency| {
            if (runs and p.ownProgram(dependency)) continue;
            p.collect(dependency, links);
        }
    }

    /// Whether `step` compiles preflight's own program.
    fn ownProgram(p: *const Projection, step: *std.Build.Step) bool {
        const compiled = step.cast(std.Build.Step.Compile) orelse return false;
        const root = compiled.root_module.root_source_file orelse return false;
        if (root != .src_path) return false;
        return root.src_path.owner == p.program.src_path.owner and std.mem.eql(u8, root.src_path.sub_path, p.program.src_path.sub_path);
    }

    /// Whether Zig ships a libc for the module's target, which a module
    /// without a target takes from its importer and so never knows.
    fn libcApplies(original: *std.Build.Module) bool {
        const target = original.resolved_target orelse return false;
        if (original.link_libc == true) return false;
        return std.zig.target.canBuildLibC(&target.result);
    }

    fn nativeSdk(p: *Projection, compiled: *std.Build.Step.Compile) void {
        const sdk = p.sdk orelse return;
        if (p.b.graph.host.result.os.tag != .macos or compiled.rootModuleTarget().os.tag != .macos) return;
        for (compiled.getCompileDependencies(true)) |dependency| for (dependency.root_module.getGraph().modules) |mod| {
            const applied = p.sdks.getOrPut(p.b.allocator, mod) catch @panic("OOM");
            if (applied.found_existing) continue;
            mod.addSystemFrameworkPath(p.b.graph.cwdRelativePath(p.b.pathJoin(&.{ sdk, "System/Library/Frameworks" })));
            mod.addSystemIncludePath(p.b.graph.cwdRelativePath(p.b.pathJoin(&.{ sdk, "usr/include" })));
            mod.addLibraryPath(p.b.graph.cwdRelativePath(p.b.pathJoin(&.{ sdk, "usr/lib" })));
        };
    }

    /// Has the check compile `original`'s object: all but a C library's where the sources are
    /// another build's (`sources`).
    fn compile(p: *Projection, original: *std.Build.Step.Compile) void {
        const object = p.artifact(original);
        if (p.semantic and !p.sources and original.root_module.root_source_file == null) return;
        p.objects.dependOn(&object.step);
    }

    fn artifact(p: *Projection, original: *std.Build.Step.Compile) *std.Build.Step.Compile {
        // A C library is one object for every projection, its headers with it.
        if (p.semantic and original.root_module.root_source_file == null) if (p.first) |first| return first.artifact(original);
        if (p.artifacts.get(original)) |object| return object;
        const root_module = p.module(original.root_module);
        if (p.semantic and original.root_module.root_source_file == null) _ = p.takeSources(original.root_module);
        p.shareLibc(original.root_module);
        // A target with no system has no runner that runs tests: its tests are named by one that
        // needs none (`Steps.analysis_runner`), and analyzed.
        const freestanding = if (root_module.resolved_target) |target| target.result.os.tag == .freestanding else false;
        const object = std.Build.Step.Compile.create(original.step.owner, .{
            .name = if (p.libc) p.b.fmt("{s}-libc", .{original.name}) else original.name,
            .root_module = root_module,
            .kind = if (original.kind.isTest()) .test_obj else .obj,
            .filters = original.filters,
            .test_runner = if (original.kind.isTest() and freestanding) .{ .path = p.analysis_runner, .mode = .simple } else original.test_runner,
            .use_llvm = original.use_llvm,
            .use_lld = original.use_lld,
            .zig_lib_dir = original.zig_lib_dir,
            .max_rss = original.step.max_rss,
        });
        object.installed_headers = original.installed_headers;
        // Zig owns exact diagnostic matching and rejects unexpected success.
        // Deliberate semantic failures cannot produce a generated binary.
        object.expect_errors = original.expect_errors;
        object.error_limit = original.error_limit;
        // A C library's object has no Zig to analyze: its compile is clang's, and is emitted.
        if (object.expect_errors == null and (!p.semantic or original.root_module.root_source_file == null)) _ = object.getEmittedBin();
        p.artifacts.put(p.b.allocator, original, object) catch @panic("OOM");
        p.rooted.put(p.b.allocator, .{ .module = original.root_module, .is_test = original.kind.isTest() }, {}) catch @panic("OOM");
        return object;
    }

    /// The options a module's source is generated from, with every program
    /// they name by path replaced by its object. A test names its helper
    /// programs this way, and the original step would link each of them for
    /// the target, which is what this projection never does.
    fn source(p: *Projection, original: ?std.Build.LazyPath) ?std.Build.LazyPath {
        const lazy = original orelse return null;
        const generated = switch (lazy) {
            .generated => |g| g,
            else => return lazy,
        };
        const options = p.b.graph.generated_files.items[@backingInt(generated.index)].cast(std.Build.Step.Options) orelse return lazy;
        return .{ .generated = .{ .index = p.projectedOptions(options).generated_file, .up = generated.up, .sub_path = generated.sub_path } };
    }

    fn projectedOptions(p: *Projection, original: *std.Build.Step.Options) *std.Build.Step.Options {
        if (p.options.get(original)) |copy| return copy;
        var changed = false;
        for ([_][]const std.Build.Step.Options.NamedPath{ original.files.items, original.directories.items, original.untracked_paths.items }) |named| {
            for (named) |entry| {
                const mapped = p.projectedPath(entry.path);
                if (!std.meta.eql(mapped, entry.path)) changed = true;
            }
        }
        if (!changed) {
            p.options.put(p.b.allocator, original, original) catch @panic("OOM");
            return original;
        }
        const owner = original.step.owner;
        const copy = std.Build.Step.Options.create(owner);
        copy.contents = original.contents.clone(owner.allocator) catch @panic("OOM");
        const arena = owner.graph.arena;
        inline for (.{ "files", "directories", "untracked_paths" }) |field| {
            for (@field(original, field).items) |entry| {
                const mapped = p.projectedPath(entry.path);
                @field(copy, field).append(arena, .{ .name = entry.name, .path = mapped }) catch @panic("OOM");
                mapped.addStepDependencies(&copy.step);
            }
        }
        p.options.put(p.b.allocator, original, copy) catch @panic("OOM");
        return copy;
    }

    /// `lazy`, or where it is a program's output, that program's object.
    fn projectedPath(p: *Projection, lazy: std.Build.LazyPath) std.Build.LazyPath {
        const generated = switch (lazy) {
            .generated => |g| g,
            else => return lazy,
        };
        const compiled = p.b.graph.generated_files.items[@backingInt(generated.index)].cast(std.Build.Step.Compile) orelse return lazy;
        const emitted = compiled.getEmittedBin().generated;
        if (emitted.index != generated.index) return lazy;
        const object = p.artifact(compiled);
        p.named.put(p.b.allocator, object, {}) catch @panic("OOM");
        const projected = object.getEmittedBin().generated;
        return .{ .generated = .{ .index = projected.index, .up = generated.up, .sub_path = generated.sub_path } };
    }

    fn module(p: *Projection, original: *std.Build.Module) *std.Build.Module {
        if (p.modules.get(original)) |copy| return copy;
        // Copy compiler options, source inputs and include paths. Project
        // artifact edges to object validation; SDK link requests remain on
        // the original modules used by ci-link, ci and ci-build.
        const copy = p.b.allocator.create(std.Build.Module) catch @panic("OOM");
        copy.* = original.*;
        if (p.debug or (p.semantic and original.root_source_file == null)) copy.optimize = .debug;
        if (p.libc) copy.link_libc = true;
        copy.root_source_file = p.source(original.root_source_file);
        copy.cached_graph = .{ .modules = &.{}, .names = &.{} };
        copy.import_table = .empty;
        copy.link_objects = .empty;
        // Zig resolves framework and system-library names even in build-obj.
        // They belong to the untouched native link graph, not this projection.
        copy.frameworks = .empty;
        copy.include_dirs = .empty;
        p.modules.put(p.b.allocator, original, copy) catch @panic("OOM");
        for (original.import_table.keys(), original.import_table.values()) |name, imported| copy.addImport(name, p.module(imported));
        for (original.include_dirs.items) |include| {
            copy.include_dirs.append(p.b.allocator, switch (include) {
                .other_step => |other| .{ .path = p.artifact(other).getEmittedIncludeTree() },
                else => include,
            }) catch @panic("OOM");
        }
        // A COFF compile emits one object, into which Zig cannot merge the objects of a module's
        // C and assembly sources ("coff does not support linking multiple objects into one"):
        // there each source compiles to an object of its own, with the module's flags, include
        // paths and macros (cloak's `.S` files on x86_64-windows-gnu). A module with no Zig root
        // keeps its first source as its own object's, which otherwise has nothing to compile
        // (a C library's: ztreesitter's grammars with a scanner).
        // Analyzed alone (`-fno-emit-bin`, the release tier's cross job) the compile still merges
        // them, and fails so: relic's x86_64-windows-gnu check of cloak.
        const apart = coff(copy) and sourceCount(original) + @intFromBool(original.root_source_file != null) > 1;
        // Zig's analysis alone reads no C: a Zig module's sources compile once, apart from it. A
        // module with no target of its own takes its importer's, and keeps them.
        const once = p.semantic and original.root_source_file != null and copy.resolved_target != null;
        const owed = once and p.sources and (p.first orelse p).takeSources(original);
        var apart_sources: std.ArrayList(std.Build.Module.LinkObject) = .empty;
        var holds = original.root_source_file != null;
        for (original.link_objects.items) |link| {
            const projected: std.Build.Module.LinkObject = projected: switch (link) {
                .other_step => |other| {
                    p.compile(other);
                    continue;
                },
                .system_lib => continue,
                // A library given as a file is refused beside a second one for the same reason, and
                // holds nothing to compile. What makes it is still made.
                .static_path => |path| if (coff(copy)) {
                    path.addStepDependencies(p.objects);
                    continue;
                } else link,
                .c_source_file, .c_source_files, .assembly_file, .win32_resource_file => if (once) {
                    if (owed) apart_sources.append(p.b.allocator, link) catch @panic("OOM");
                    continue;
                } else if (apart) {
                    if (holds) {
                        p.alone(copy, original, link);
                        continue;
                    }
                    holds = true;
                    if (link != .c_source_files or link.c_source_files.files.len == 1) break :projected link;
                    const set = link.c_source_files;
                    const first = p.b.allocator.create(std.Build.Module.CSourceFiles) catch @panic("OOM");
                    first.* = set.*;
                    first.files = set.files[0..1];
                    const rest = p.b.allocator.create(std.Build.Module.CSourceFiles) catch @panic("OOM");
                    rest.* = set.*;
                    rest.files = set.files[1..];
                    p.alone(copy, original, .{ .c_source_files = rest });
                    break :projected .{ .c_source_files = first };
                } else link,
            };
            copy.link_objects.append(p.b.allocator, projected) catch @panic("OOM");
        }
        // One compile holds them all, as the module's own did; for COFF, one each.
        if (coff(copy)) {
            for (apart_sources.items) |link| p.alone(copy, original, link);
        } else if (apart_sources.items.len != 0) {
            p.objects.dependOn(&p.sourcesObject(copy, original, apart_sources.items).step);
        }
        return copy;
    }

    /// Takes `original`'s sources to compile: true for the first to ask, who compiles them.
    fn takeSources(p: *Projection, original: *std.Build.Module) bool {
        const entry = p.compiled.getOrPut(p.b.allocator, original) catch @panic("OOM");
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        return !entry.found_existing;
    }

    /// Gives `root`'s compile the libc and libc++ the build's own has: Zig links each for a whole
    /// compile where any module of it, or of a library it links, does, and this graph leaves the
    /// libraries out. Every other compile that holds `root` has them too, by the same rule, so its
    /// one copy may say so. A module held by a compile that lacks one is noted for `grantLibc`.
    fn shareLibc(p: *Projection, root: *std.Build.Module) void {
        const held = compiled_roots.reachedBy(p.b, root);
        var libc: compiled_roots.Libc = .{ .c = p.libc };
        for (held) |each| libc.add(.broughtBy(p.b, each));
        const copy = p.module(root);
        if (libc.c) copy.link_libc = true;
        if (libc.cpp) copy.link_libcpp = true;
        const holder = p.first orelse p;
        for (held) |each| {
            if (!libc.c) holder.without_libc.put(p.b.allocator, each, {}) catch @panic("OOM");
            if (!libc.cpp) holder.without_libcpp.put(p.b.allocator, each, {}) catch @panic("OOM");
        }
    }

    /// Links libc, and libc++, in the sources compiled apart from a module where every compile that
    /// holds the module does (`shareLibc`): they compile once, as the barest of those does. A
    /// public module is a compile of its own, so C that includes `<stdlib.h>` there fails unless
    /// the module links libc itself, as it would in a consumer that does not. Called once every
    /// compile is made.
    fn grantLibc(p: *Projection) void {
        var modules = p.compiled.iterator();
        while (modules.next()) |entry| for (entry.value_ptr.items) |alone_module| {
            if (!p.without_libc.contains(entry.key_ptr.*)) alone_module.link_libc = true;
            if (!p.without_libcpp.contains(entry.key_ptr.*)) alone_module.link_libcpp = true;
        };
    }

    fn coff(owner: *const std.Build.Module) bool {
        const target = owner.resolved_target orelse return false;
        return target.result.ofmt == .coff;
    }

    /// The C, assembly and resource sources a module compiles beside its Zig root.
    fn sourceCount(owner: *const std.Build.Module) usize {
        var count: usize = 0;
        for (owner.link_objects.items) |link| count += switch (link) {
            .c_source_files => |set| set.files.len,
            .c_source_file, .assembly_file, .win32_resource_file => 1,
            else => 0,
        };
        return count;
    }

    /// `link`, a source of `owner`, compiled to an object of its own: a set of C sources one
    /// object per file. None where the sources are another build's (`sources`).
    fn alone(p: *Projection, owner: *const std.Build.Module, original: *std.Build.Module, link: std.Build.Module.LinkObject) void {
        if (p.semantic and !p.sources) return;
        if (link == .c_source_files and link.c_source_files.files.len > 1) {
            const set = link.c_source_files;
            for (0..set.files.len) |index| {
                const one = p.b.allocator.create(std.Build.Module.CSourceFiles) catch @panic("OOM");
                one.* = set.*;
                one.files = set.files[index..][0..1];
                p.alone(owner, original, .{ .c_source_files = one });
            }
            return;
        }
        const object = p.sourcesObject(owner, original, &.{link});
        _ = object.getEmittedBin();
        p.objects.dependOn(&object.step);
    }

    /// An object of `links`, sources of `owner`, alone: with its flags, include paths and
    /// macros, and no Zig. `owner` is the projection's copy of `original`, whose compiles decide
    /// its libc (`grantLibc`).
    fn sourcesObject(p: *Projection, owner: *const std.Build.Module, original: *std.Build.Module, links: []const std.Build.Module.LinkObject) *std.Build.Step.Compile {
        const solo = p.b.allocator.create(std.Build.Module) catch @panic("OOM");
        solo.* = owner.*;
        solo.root_source_file = null;
        if (p.semantic) solo.optimize = .debug;
        solo.import_table = .empty;
        solo.cached_graph = .{ .modules = &.{}, .names = &.{} };
        solo.link_objects = .empty;
        solo.link_objects.appendSlice(p.b.allocator, links) catch @panic("OOM");
        const holder = p.first orelse p;
        _ = holder.takeSources(original);
        holder.compiled.getPtr(original).?.append(p.b.allocator, solo) catch @panic("OOM"); // safe: taken on the line above
        return p.b.addObject(.{ .name = "ci-source", .root_module = solo });
    }
};
