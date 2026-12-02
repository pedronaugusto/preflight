//! The package's compiled roots, what glint's lint takes its types from (glint 0.9: a type is
//! the compiler's, read from the DWARF a compilation wrote, or unknown, and a function no
//! compiled root holds is not reached, its ban sites counted and never decided). The lint runs
//! the build's `preflight-compiled-roots` step configured for x86_64 Linux
//! (`-Dtarget=x86_64-linux`), the target glint reads, so the package picks its modules for that
//! target itself (warp's AVX2 kernels are a module its build adds for x86_64 only), the same on
//! every host. Each test the gate runs that the configuring built for x86_64 Linux is compiled
//! again as an object by Zig's self-hosted backend (`-fno-llvm -fno-lld`, the DWARF glint reads),
//! never linked and never run, so a system library or SDK a test links is no part of it. A root
//! of its own for each module the package exports, and for each test's root module, references
//! every public declaration of it and of each public container reached through them, at any
//! depth, so a library's API is decided where no test of its own calls it. Each is an ordinary
//! compile of the build graph, cached as any other.
const std = @import("std");
const configure = @import("configure.zig");
const Tool = @import("tool.zig").Tool;

/// The step the lint runs, configured for x86_64 Linux, to build the roots.
pub const step_name = "preflight-compiled-roots";

/// Where under the install prefix the roots are, each `<name>.o`.
pub const directory = "compiled-roots";

/// Declares `preflight-compiled-roots` on `b`: each compiled root of `tests` and of the
/// modules `package` exports, installed as `compiled-roots/<name>.o`. `tool`, preflight's
/// program, lists the declarations each API root leaves unnamed (`poisoned`).
pub fn add(b: *std.Build, package: *std.Build, tests: *std.Build.Step, tool: Tool) void {
    const step = configure.claim(b, step_name, "Compile the tests and the exported API as objects glint reads types from (the lint runs it with -Dtarget=x86_64-linux)");
    var roots: Roots = .{ .b = b, .step = step, .tool = tool };
    roots.collect(tests);
    roots.api(package);
}

const Roots = struct {
    b: *std.Build,
    step: *std.Build.Step,
    tool: Tool,
    /// The target of the first root, which the API root is built for: the configured one.
    target: ?std.Build.ResolvedTarget = null,
    count: usize = 0,
    visited: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,
    /// The root module of each test collected, an API root's as well.
    test_modules: std.ArrayList(*std.Build.Module) = .empty,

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
            r.root(compile.name, compile.step.owner, compile.root_module, compile.filters, compile.test_runner);
            return;
        }
        for (step.dependencies.items) |dependency| r.collect(dependency);
    }

    fn root(r: *Roots, name: []const u8, owner: *std.Build, root_module: *std.Build.Module, filters: []const []const u8, test_runner: ?std.Build.Step.Compile.TestRunner) void {
        const object = std.Build.Step.Compile.create(owner, .{
            .name = r.b.fmt("{s}-compiled", .{name}),
            .root_module = root_module,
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

    /// An API root for each module `package` exports (each `b.addModule` whose root is its own
    /// file) and each test's root module: it references the module's public declarations and
    /// those of each public container reached through them, at any depth, so a function a
    /// library ships is compiled where nothing calls it. A generic function stays uncompiled, as
    /// no instance of it is asked for, and a declaration whose value is a bare `@compileError`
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
        for (modules.items, 0..) |module, index| {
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
            const api_module = r.b.createModule(.{ .root_source_file = written, .target = target, .optimize = .Debug });
            api_module.addImport("reached", module);
            api_module.addImport("poisoned", r.b.createModule(.{ .root_source_file = listed }));
            r.root(r.b.fmt("api{d}", .{index}), r.b, api_module, &.{}, null);
        }
    }
};

fn once(b: *std.Build, modules: *std.ArrayList(*std.Build.Module), module: *std.Build.Module) void {
    for (modules.items) |known| if (known == module) return;
    modules.append(b.allocator, module) catch @panic("OOM");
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
    return target.cpu.arch == .x86_64 and target.os.tag == .linux;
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
    \\fn container(comptime T: type) bool {
    \\    return switch (@typeInfo(T)) {
    \\        .@"struct", .@"enum", .@"union", .@"opaque" => true,
    \\        else => false,
    \\    };
    \\}
    \\
    \\/// `root` and each public container reached through its public declarations, each once.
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
