//! A compile projection of the configured build graph. Native artifacts stay
//! intact; this graph emits objects and never proves a successful SDK link.
const std = @import("std");
const compiled_roots = @import("compiled.zig");
const Tool = @import("tool.zig").Tool;

/// `ci-check` compiles the tests, the installed artifacts, the package's
/// `check` graph, its public modules and, in Debug, its benchmarks.
/// A consumer may build the package with libc, where `builtin.link_libc`
/// selects other code (visor 0.5.7 broke on x86_64-windows-gnu so, a path no
/// compile without libc reached): `ci-check` compiles the tests and the public
/// modules a second time linking libc, for each target Zig ships a libc for,
/// unless they link it already. A program's libc is its own, so the installed
/// artifacts and the benchmarks are compiled as they are built.
/// The benchmarks as they are built to run, in ReleaseFast, are no object here:
/// their optimizing compile takes longer than all the rest of a target, and a
/// benchmark's Debug object holds what a target accepts of its source. The
/// release tier's Linux ReleaseFast suite compiles and runs each once.
/// `program` is the source of preflight's own program. The steps a package's graph holds run it
/// (`check`'s compiles of the other targets and of the options' values), and it is none of the
/// package's: no projection takes it from a run, or every target's check compiled preflight
/// beside the package. `check` is the development build's own, null where preflight's is the step.
/// `semantic` (`-Dci-semantic`) analyzes each object without emitting it (`-fno-emit-bin`): the
/// release tier's cross job checks every target so, in Debug and in ReleaseSmall, and builds
/// one per CPU no suite builds, which alone compiles inline assembly and C sources. An object
/// whose file a module reads (a helper program a test names by path) is still emitted. There
/// each public module's API root (`compiled_roots.apiModule`, as glint's compiled roots name it) is
/// analyzed too: a module's object analyzes only what its root reaches, so a public function no
/// test calls, behind a branch on the target (a `@compileError` for Windows), failed first in
/// a consumer's build. `tool`, preflight's program, lists the declarations the root leaves
/// unnamed (`preflight poisoned`).
/// `analysis_runner` is the test runner a target with no operating system compiles the tests
/// with (src/runner/analysis.zig): one that names each test and needs no system.
pub const Steps = struct { objects: *std.Build.Step, links: *std.Build.Step, bench: ?*std.Build.Step, program: std.Build.LazyPath, analysis_runner: std.Build.LazyPath, check: ?*std.Build.Step, semantic: bool = false, tool: ?Tool = null };

pub fn add(b: *std.Build, package: *std.Build, tests: *std.Build.Step, sdk: ?[]const u8, steps: Steps) void {
    const objects = steps.objects;
    const links = steps.links;
    // As std keeps a module's root: its copy has Windows' separators there, and `ownProgram`
    // compares the two as text.
    const program = steps.program.dupe(b.graph);
    var projection: Projection = .{ .b = b, .objects = objects, .sdk = sdk, .program = program, .analysis_runner = steps.analysis_runner, .semantic = steps.semantic };
    projection.collect(tests, links);
    projection.collect(package.getInstallStep(), links);
    // `check` is the development build's own where it has one, else the package's.
    if (steps.check orelse if (package.top_level_steps.get("check")) |own| &own.step else null) |check| projection.collect(check, links);
    if (steps.bench) |bench| {
        var debug: Projection = .{ .b = b, .objects = objects, .sdk = null, .program = program, .analysis_runner = steps.analysis_runner, .debug = true, .semantic = steps.semantic };
        debug.collect(bench, links);
    }
    var libc: Projection = .{ .b = b, .objects = objects, .sdk = null, .program = program, .analysis_runner = steps.analysis_runner, .libc = true, .semantic = steps.semantic };
    libc.collect(tests, null);
    for (package.modules.values()) |module| {
        const object = b.addObject(.{ .name = "ci-root", .root_module = projection.module(module) });
        if (!steps.semantic) _ = object.getEmittedBin();
        objects.dependOn(&object.step);
        if (!Projection.libcApplies(module)) continue;
        const with_libc = b.addObject(.{ .name = "ci-root-libc", .root_module = libc.module(module) });
        if (!steps.semantic) _ = with_libc.getEmittedBin();
        objects.dependOn(&with_libc.step);
    }
    if (steps.semantic) if (steps.tool) |tool| for (package.modules.values()) |module| {
        const file = module.root_source_file orelse continue;
        if (file != .src_path or file.src_path.owner != package) continue;
        const target = module.resolved_target orelse continue;
        const projected = projection.module(module);
        const api = compiled_roots.apiModule(b, tool, &.{projected}, compiled_roots.reachedBy(b, projected), target, module.optimize orelse .debug, null);
        const object = b.addObject(.{ .name = "ci-api", .root_module = api });
        objects.dependOn(&object.step);
    };
}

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
    steps: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,
    modules: std.AutoHashMapUnmanaged(*std.Build.Module, *std.Build.Module) = .empty,
    sdks: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty,
    artifacts: std.AutoHashMapUnmanaged(*std.Build.Step.Compile, *std.Build.Step.Compile) = .empty,
    options: std.AutoHashMapUnmanaged(*std.Build.Step.Options, *std.Build.Step.Options) = .empty,

    /// `links`: where the compiles found go to be linked, null for a
    /// projection that only compiles.
    fn collect(p: *Projection, step: *std.Build.Step, links: ?*std.Build.Step) void {
        const entry = p.steps.getOrPut(p.b.allocator, step) catch @panic("OOM");
        if (entry.found_existing) return;
        if (step.cast(std.Build.Step.Compile)) |compiled| {
            if (p.libc and (!compiled.kind.isTest() or compiled.dependsOnSystemLibrary("c") or !libcApplies(compiled.root_module))) return;
            p.nativeSdk(compiled);
            if (links) |link| link.dependOn(step);
            p.objects.dependOn(&p.artifact(compiled).step);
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

    fn artifact(p: *Projection, original: *std.Build.Step.Compile) *std.Build.Step.Compile {
        if (p.artifacts.get(original)) |object| return object;
        const root_module = p.module(original.root_module);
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
        const projected = p.artifact(compiled).getEmittedBin().generated;
        return .{ .generated = .{ .index = projected.index, .up = generated.up, .sub_path = generated.sub_path } };
    }

    fn module(p: *Projection, original: *std.Build.Module) *std.Build.Module {
        if (p.modules.get(original)) |copy| return copy;
        // Copy compiler options, source inputs and include paths. Project
        // artifact edges to object validation; SDK link requests remain on
        // the original modules used by ci-link, ci and ci-build.
        const copy = p.b.allocator.create(std.Build.Module) catch @panic("OOM");
        copy.* = original.*;
        if (p.debug) copy.optimize = .debug;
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
        // them, and fails so: relic's x86_64-windows-gnu check of cloak (run 47720115330).
        const apart = coff(copy) and sources(original) + @intFromBool(original.root_source_file != null) > 1;
        var holds = original.root_source_file != null;
        for (original.link_objects.items) |link| {
            const projected: std.Build.Module.LinkObject = projected: switch (link) {
                .other_step => |other| {
                    p.objects.dependOn(&p.artifact(other).step);
                    continue;
                },
                .system_lib => continue,
                .c_source_file, .c_source_files, .assembly_file, .win32_resource_file => if (apart) {
                    if (holds) {
                        p.alone(copy, link);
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
                    p.alone(copy, .{ .c_source_files = rest });
                    break :projected .{ .c_source_files = first };
                } else link,
                else => link,
            };
            copy.link_objects.append(p.b.allocator, projected) catch @panic("OOM");
        }
        return copy;
    }

    fn coff(owner: *const std.Build.Module) bool {
        const target = owner.resolved_target orelse return false;
        return target.result.ofmt == .coff;
    }

    /// The C, assembly and resource sources a module compiles beside its Zig root.
    fn sources(owner: *const std.Build.Module) usize {
        var count: usize = 0;
        for (owner.link_objects.items) |link| count += switch (link) {
            .c_source_files => |set| set.files.len,
            .c_source_file, .assembly_file, .win32_resource_file => 1,
            else => 0,
        };
        return count;
    }

    /// `link`, a source of `owner`, compiled to an object of its own: a set of C sources one
    /// object per file.
    fn alone(p: *Projection, owner: *const std.Build.Module, link: std.Build.Module.LinkObject) void {
        if (link == .c_source_files and link.c_source_files.files.len > 1) {
            const set = link.c_source_files;
            for (0..set.files.len) |index| {
                const one = p.b.allocator.create(std.Build.Module.CSourceFiles) catch @panic("OOM");
                one.* = set.*;
                one.files = set.files[index..][0..1];
                p.alone(owner, .{ .c_source_files = one });
            }
            return;
        }
        const solo = p.b.allocator.create(std.Build.Module) catch @panic("OOM");
        solo.* = owner.*;
        solo.root_source_file = null;
        solo.import_table = .empty;
        solo.cached_graph = .{ .modules = &.{}, .names = &.{} };
        solo.link_objects = .empty;
        solo.link_objects.append(p.b.allocator, link) catch @panic("OOM");
        const object = p.b.addObject(.{ .name = "ci-source", .root_module = solo });
        _ = object.getEmittedBin();
        p.objects.dependOn(&object.step);
    }
};
