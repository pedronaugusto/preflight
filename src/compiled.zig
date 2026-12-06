//! The package's compiled roots, what glint's lint takes its types from (glint 0.9: a type is
//! the compiler's, read from the DWARF a compilation wrote, or unknown, and a function no
//! compiled root holds is not reached, its ban sites counted and never decided). The lint runs
//! the build's `preflight-compiled-roots` step configured for x86_64 Linux
//! (`-Dtarget=x86_64-linux`), the target glint reads, so the package picks its modules for that
//! target itself (warp's AVX2 kernels are a module its build adds for x86_64 only), the same on
//! every host. Each test the gate runs that the configuring built for x86_64 Linux is compiled
//! again as an object by Zig's self-hosted backend (`-fno-llvm -fno-lld`, the DWARF glint reads),
//! never linked and never run, so a system library or SDK a test links is no part of it. A root
//! of its own for each module the package exports, each test's root module and the root module
//! of each executable, library or object of the package's own built for x86_64 Linux (its
//! programs, examples and benchmarks; a host tool where the host is x86_64 Linux, as a hosted
//! runner is) references every public declaration of it and of each public container reached
//! through them, at any depth, so a library's API and a program's `main` are decided where no
//! test calls them. One object more is the build scripts, compiled as Zig's configurer compiles
//! them. Code for another system or architecture, and a generic function nothing instantiates,
//! no root compiles: glint counts its sites not reached, as a compiler that never analyzes them
//! would. Each is an ordinary compile of the build graph, cached as any other. Two roots that
//! would compile the same object are one: a module two tests share, or one a build makes again
//! alike for each step that builds it (`alike`), compiles once. No root waits on a program the
//! build makes: an options module naming a path (a test's, of the program it runs) is compiled
//! with a placeholder for it (`detached`), as no root runs and the path chooses no code.
const std = @import("std");
const configure = @import("configure.zig");
const Tool = @import("tool.zig").Tool;

/// The step the lint runs, configured for x86_64 Linux, to build the roots.
pub const step_name = "preflight-compiled-roots";

/// Where under the install prefix the roots are, each `<name>.o`.
pub const directory = "compiled-roots";

/// Declares `preflight-compiled-roots` on `b`: each compiled root of `tests`, of the modules
/// `package` exports, of `package`'s own artifacts and of the build scripts, installed as
/// `compiled-roots/<name>.o`. `tool`, preflight's program, lists the declarations each API root
/// leaves unnamed (`poisoned`).
pub fn add(b: *std.Build, package: *std.Build, tests: *std.Build.Step, tool: Tool) void {
    const step = configure.claim(b, step_name, "Compile the tests, the exported API, the package's programs and the build scripts as objects glint reads types from (the lint runs it with -Dtarget=x86_64-linux)");
    var roots: Roots = .{ .b = b, .step = step, .tool = tool };
    roots.collect(tests);
    for (b.top_level_steps.values()) |top| roots.artifacts(package, &top.step);
    roots.api(package);
    roots.scripts(package);
}

/// A test compiled as a root: its module, the filters it compiles with and its runner.
const TestRoot = struct {
    module: *std.Build.Module,
    filters: []const []const u8,
    runner: ?std.Build.Step.Compile.TestRunner,

    /// Whether `t` and `u` compile the same object.
    fn alike(t: TestRoot, u: TestRoot) bool {
        if (t.filters.len != u.filters.len) return false;
        for (t.filters, u.filters) |left, right| if (!std.mem.eql(u8, left, right)) return false;
        if ((t.runner == null) != (u.runner == null)) return false;
        if (t.runner) |runner| if (runner.mode != u.runner.?.mode or !pathAlike(t.module.owner.graph, runner.path, u.runner.?.path)) return false;
        return modulesAlike(t.module, u.module);
    }
};

const Roots = struct {
    b: *std.Build,
    step: *std.Build.Step,
    tool: Tool,
    /// The target of the first root, which the API root is built for: the configured one.
    target: ?std.Build.ResolvedTarget = null,
    count: usize = 0,
    visited: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,
    /// Each test root compiled: another test alike to one compiles nothing more.
    tests: std.ArrayList(TestRoot) = .empty,
    /// The root module of each test collected, an API root's as well.
    test_modules: std.ArrayList(*std.Build.Module) = .empty,
    visited_artifacts: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,
    /// The root module of each artifact of the package's own, an API root's.
    artifact_modules: std.ArrayList(*std.Build.Module) = .empty,
    /// Each module a root compiles in another's place (`detached`), by the module it stands for.
    copies: std.AutoHashMapUnmanaged(*std.Build.Module, *std.Build.Module) = .empty,

    /// Every test compile `step` reaches, each once, compiled again as a root.
    fn collect(r: *Roots, step: *std.Build.Step) void {
        const entry = r.visited.getOrPut(r.b.allocator, step) catch @panic("OOM");
        if (entry.found_existing) return;
        if (step.cast(std.Build.Step.Compile)) |compile| {
            // A test that expects its compile to fail makes no object to read; one built for
            // another target than x86_64 Linux (a helper for the host) is none glint reads.
            if (!compile.kind.isTest() or compile.expect_errors != null or !readable(compile.rootModuleTarget())) return;
            if (r.target == null) r.target = compile.root_module.resolved_target;
            if (compile.root_module.root_source_file != null) once(r.b, &r.test_modules, compile.root_module);
            const test_root: TestRoot = .{ .module = compile.root_module, .filters = compile.filters, .runner = compile.test_runner };
            for (r.tests.items) |known| if (known.alike(test_root)) return;
            r.tests.append(r.b.allocator, test_root) catch @panic("OOM");
            r.root(compile.name, compile.step.owner, compile.root_module, compile.filters, compile.test_runner);
            return;
        }
        for (step.dependencies.items) |dependency| r.collect(dependency);
    }

    /// Every executable, library or object `step` reaches that the package itself declares
    /// (its root file is the package's: a dependency's artifact is that package's to lint) and
    /// that is built for x86_64 Linux: its root module is an API root's, so its `main`, its
    /// exports and what they call are compiled.
    fn artifacts(r: *Roots, package: *std.Build, step: *std.Build.Step) void {
        const entry = r.visited_artifacts.getOrPut(r.b.allocator, step) catch @panic("OOM");
        if (entry.found_existing) return;
        if (step.cast(std.Build.Step.Compile)) |compile| {
            const file = compile.root_module.root_source_file;
            const own = file != null and file.? == .src_path and file.?.src_path.owner == package;
            // A compile that expects its errors (a negative fixture) makes no object to read.
            if (own and !compile.kind.isTest() and compile.expect_errors == null and readable(compile.rootModuleTarget())) {
                if (r.target == null) r.target = compile.root_module.resolved_target;
                once(r.b, &r.artifact_modules, compile.root_module);
            }
        }
        for (step.dependencies.items) |dependency| r.artifacts(package, dependency);
    }

    fn root(r: *Roots, name: []const u8, owner: *std.Build, root_module: *std.Build.Module, filters: []const []const u8, test_runner: ?std.Build.Step.Compile.TestRunner) void {
        const object = std.Build.Step.Compile.create(owner, .{
            .name = r.b.fmt("{s}-compiled", .{name}),
            .root_module = r.detached(root_module),
            .kind = .test_obj,
            .filters = filters,
            .test_runner = test_runner,
            .use_llvm = false,
            .use_lld = false,
        });
        // Numbered, as two tests of a build may share a name.
        const installed = r.b.addInstallFileWithDir(object.getEmittedBin(), .{ .custom = directory }, r.b.fmt("{d}-{s}.o", .{ r.count, name }));
        r.count += 1;
        r.step.dependOn(&installed.step);
    }

    /// `module`, or where it reaches an options module that names a path (`pathOptions`), a
    /// copy of it, and of each module it imports at any depth that reaches one, in which that
    /// options module names a placeholder instead. A path option makes the build of what it
    /// names (preflight's test options name the programs the tests run) a dependency of every
    /// compile importing it; a root is compiled for its types and never run, and a path is text
    /// that chooses no code, so the roots wait on no artifact. Copies are kept, so a module two
    /// roots reach is copied once.
    fn detached(r: *Roots, module: *std.Build.Module) *std.Build.Module {
        const arena = r.b.allocator;
        var reached: std.ArrayList(*std.Build.Module) = .empty;
        imports(r.b, &reached, module);
        // The modules that reach a path option, to a fixed point: imports may form a cycle.
        var reaching: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
        for (reached.items) |each| if (r.copies.contains(each) or pathOptions(each) != null) reaching.put(arena, each, {}) catch @panic("OOM");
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
            if (!reaching.contains(each) or r.copies.contains(each)) continue;
            const copy = arena.create(std.Build.Module) catch @panic("OOM");
            copy.init(each.owner, .{ .existing = each });
            copy.cached_graph = .{ .modules = &.{}, .names = &.{} };
            if (pathOptions(each)) |options| copy.root_source_file = placeheld(options).getOutput();
            r.copies.put(arena, each, copy) catch @panic("OOM");
            fresh.append(arena, copy) catch @panic("OOM");
        }
        // Each new copy imports the copies of the modules it imports, where they have one.
        for (fresh.items) |copy| {
            var table: std.array_hash_map.String(*std.Build.Module) = .empty;
            for (copy.import_table.keys(), copy.import_table.values()) |name, imported| table.put(arena, name, r.copies.get(imported) orelse imported) catch @panic("OOM");
            copy.import_table = table;
        }
        return r.copies.get(module).?;
    }

    /// An API root for each module `package` exports (each `b.addModule` whose root is its own
    /// file), each test's root module and each of its artifacts' root modules: it references the module's public declarations and
    /// those of each public container reached through them, at any depth, so a function a
    /// library ships is compiled where nothing calls it. A generic function stays uncompiled, as
    /// no instance of it is asked for, and so do a type function's instance's members (a map, an
    /// atomic of the package's type), whose methods may refuse its arguments and compile where called, and a declaration whose value is a bare `@compileError`
    /// unnamed (`preflight poisoned` lists them, read from the sources): it exists to refuse its
    /// use, and naming it fails the compile.
    fn api(r: *Roots, package: *std.Build) void {
        const target = r.target orelse r.b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux });
        var modules: std.ArrayList(*std.Build.Module) = .empty;
        for (package.modules.values()) |exported| {
            const file = exported.root_source_file orelse continue;
            if (file != .src_path or file.src_path.owner != package) continue;
            once(r.b, &modules, exported);
        }
        for (r.test_modules.items) |module| once(r.b, &modules, module);
        for (r.artifact_modules.items) |module| once(r.b, &modules, module);
        for (modules.items, 0..) |exported, index| {
            // Detached first: the listing reads each reached module's root, an options
            // module's among them, and must wait on no program that options module names.
            const module = r.detached(exported);
            const listing = r.tool.run(r.b);
            listing.addArg("poisoned");
            const listed = listing.addOutputFileArg2("poisoned.zig", .{ .prefix = "--out=" });
            _ = listing.addDepFileOutputArg2("poisoned.d", .{ .prefix = "--depfile=" });
            // The module's own files, and those of each it imports: a container it re-exports
            // is reached through it.
            var reached: std.ArrayList(*std.Build.Module) = .empty;
            imports(r.b, &reached, module);
            for (reached.items) |each| if (each.root_source_file) |file| listing.addFileArg(file);
            const written = r.b.addWriteFiles().add("compiled-api.zig", api_source);
            // In the module's own mode: std compiles other layouts in Debug than under -Ofast,
            // and a program may assert them at compile time (aegis's ci/a67_parity.zig). Never
            // stripped, as a release mode would by default: the DWARF is what glint reads.
            const api_module = r.b.createModule(.{ .root_source_file = written, .target = target, .optimize = module.optimize orelse .debug, .strip = false });
            api_module.addImport("reached", module);
            api_module.addImport("poisoned", r.b.createModule(.{ .root_source_file = listed }));
            r.root(r.b.fmt("api{d}", .{index}), r.b, api_module, &.{}, null);
        }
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
        const target = r.target orelse b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux });
        var listing: std.Io.Writer.Allocating = .init(b.allocator);
        const w = &listing.writer;
        var modules: std.array_hash_map.String(*std.Build.Module) = .empty;
        w.writeAll("pub const packages = struct {\n") catch @panic("OOM");
        for (std.Build.package_map.keys(), std.Build.package_map.values()) |hash, entry| {
            w.print("    pub const @\"{s}\" = struct {{\n        pub const available = {};\n", .{ hash, entry.available }) catch @panic("OOM");
            if (entry.available) {
                w.print("        pub const build_root = \"{f}\";\n", .{std.zig.fmtString(entry.build_root)}) catch @panic("OOM");
                if (entry.run_build != null) {
                    w.print("        pub const build_zig = @import(\"{s}\");\n", .{hash}) catch @panic("OOM");
                    const script = b.createModule(.{ .root_source_file = b.graph.cwdRelativePath(b.pathJoin(&.{ entry.build_root, "build.zig" })), .target = target, .optimize = .debug });
                    modules.put(b.allocator, hash, script) catch @panic("OOM");
                }
                w.writeAll("        pub const deps: []const struct { []const u8, []const u8 } = &.{") catch @panic("OOM");
                for (entry.deps) |dependency| w.print(" .{{ \"{s}\", \"{s}\" }},", .{ dependency[0], dependency[1] }) catch @panic("OOM");
                w.writeAll(" };\n") catch @panic("OOM");
            }
            w.writeAll("    };\n") catch @panic("OOM");
        }
        w.writeAll("};\npub const root_deps: []const struct { []const u8, []const u8 } = &.{") catch @panic("OOM");
        for (b.available_deps) |dependency| w.print(" .{{ \"{s}\", \"{s}\" }},", .{ dependency[0], dependency[1] }) catch @panic("OOM");
        w.writeAll(" };\n") catch @panic("OOM");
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

/// `module` added to `modules` unless one alike to it is there.
fn once(b: *std.Build, modules: *std.ArrayList(*std.Build.Module), module: *std.Build.Module) void {
    for (modules.items) |known| if (modulesAlike(known, module)) return;
    modules.append(b.allocator, module) catch @panic("OOM");
}

/// Two modules already taken as alike while their imports are compared: a cycle of imports.
const Pairs = std.AutoHashMapUnmanaged(struct { *std.Build.Module, *std.Build.Module }, void);

/// Whether `x` and `y` compile alike: one module, or two a build made alike (a program's module
/// made again for each step that builds it), whose root file, target, mode and flags agree and
/// whose imports, by name, are alike in turn; an options module's import is alike where both
/// generate the same source. A module that links objects, macros or paths of its own is alike
/// only to itself.
fn modulesAlike(x: *std.Build.Module, y: *std.Build.Module) bool {
    var assumed: Pairs = .empty;
    defer assumed.deinit(x.owner.allocator);
    return alikeAssuming(&assumed, x, y);
}

fn alikeAssuming(assumed: *Pairs, x: *std.Build.Module, y: *std.Build.Module) bool {
    if (x == y) return true;
    // Already being compared further up: what else differs decides.
    const entry = assumed.getOrPut(x.owner.allocator, .{ x, y }) catch @panic("OOM");
    if (entry.found_existing) return true;
    if (!flagsAlike(x, y) or !targetsAlike(x.resolved_target, y.resolved_target)) return false;
    if ((x.root_source_file == null) != (y.root_source_file == null)) return false;
    if (x.root_source_file) |file| if (!pathAlike(x.owner.graph, file, y.root_source_file.?)) return false;
    if (x.import_table.count() != y.import_table.count()) return false;
    for (x.import_table.keys(), x.import_table.values()) |name, imported| {
        const other = y.import_table.get(name) orelse return false;
        if (!alikeAssuming(assumed, imported, other)) return false;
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

/// Whether two paths name one file: the same source file of the same package, or what two
/// options steps generate alike.
fn pathAlike(graph: *std.Build.Graph, x: std.Build.LazyPath, y: std.Build.LazyPath) bool {
    return switch (x) {
        .src_path => |left| y == .src_path and std.mem.eql(u8, left.sub_path, y.src_path.sub_path) and
            left.owner.root.eql(y.src_path.owner.root),
        .generated => |left| y == .generated and left.up == y.generated.up and std.mem.eql(u8, left.sub_path, y.generated.sub_path) and
            generatedAlike(graph, left.index, y.generated.index),
        .cwd_relative => |left| switch (y) {
            .cwd_relative => |right| std.mem.eql(u8, left, right),
            else => false,
        },
        .dependency => |left| y == .dependency and left.dependency == y.dependency.dependency and std.mem.eql(u8, left.sub_path, y.dependency.sub_path),
        .relative => |left| y == .relative and left.eql(y.relative),
    };
}

/// One generated file, or two options steps' sources alike: the same options, of the same types,
/// with the same values but for their text and their paths. A text or a path names a file or a
/// record and chooses no code (preflight's runner options name each test's count record), where
/// a flag or a number may.
fn generatedAlike(graph: *std.Build.Graph, x: std.Build.Configuration.GeneratedFileIndex, y: std.Build.Configuration.GeneratedFileIndex) bool {
    if (x == y) return true;
    const left = graph.generated_files.items[@backingInt(x)].cast(std.Build.Step.Options) orelse return false;
    const right = graph.generated_files.items[@backingInt(y)].cast(std.Build.Step.Options) orelse return false;
    if (!sameButText(left.contents.items, right.contents.items)) return false;
    inline for (.{ "files", "directories", "untracked_paths" }) |list| {
        const ours = @field(left, list).items;
        const theirs = @field(right, list).items;
        if (ours.len != theirs.len) return false;
        for (ours, theirs) |one, other| if (one.name != other.name) return false;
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

/// Whether glint reads a compile for `target`: an x86_64 Linux ELF, which Zig's self-hosted
/// backend writes the DWARF of.
fn readable(target: std.Target) bool {
    return target.cpu.arch == .x86_64 and target.os.tag == .linux and target.ofmt == .elf;
}

/// The generated API root: each public declaration of the module imported as `reached` named,
/// so Zig compiles it, and of each public container reached through them, at any depth; one
/// `poisoned` lists left unnamed.
const api_source =
    \\const std = @import("std");
    \\const poisoned = @import("poisoned").names;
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
    \\fn closure(comptime root: type) []const type {
    \\    comptime {
    \\        @setEvalBranchQuota(100_000_000);
    \\        var found: []const type = &.{root};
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
    \\test {
    \\    @setEvalBranchQuota(100_000_000);
    \\    inline for (comptime closure(@import("reached"))) |T| {
    \\        inline for (comptime std.meta.declarations(T)) |name| {
    \\            if (comptime refused(T, name)) continue;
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
