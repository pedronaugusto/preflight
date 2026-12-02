//! The package's compiled roots, what glint's lint takes its types from (glint 0.9: a type is
//! the compiler's, read from the DWARF a compilation wrote, or unknown, and a function no
//! compiled root holds is not reached, its ban sites counted and never decided). The lint runs
//! the build's `preflight-compiled-roots` step configured for x86_64 Linux
//! (`-Dtarget=x86_64-linux`), the target glint reads, so the package picks its modules for that
//! target itself (warp's AVX2 kernels are a module its build adds for x86_64 only), the same on
//! every host. Each test the gate runs that the configuring built for x86_64 Linux is compiled
//! again as an object by Zig's self-hosted backend (`-fno-llvm -fno-lld`, the DWARF glint reads),
//! never linked and never run, so a system library or SDK a test links is no part of it. A root
//! of its own references every public declaration of the modules the package exports, and of
//! each public container they declare, so a library's API is decided where no test of its own
//! calls it. Each is an ordinary compile of the build graph, cached as any other.
const std = @import("std");
const configure = @import("configure.zig");

/// The step the lint runs, configured for x86_64 Linux, to build the roots.
pub const step_name = "preflight-compiled-roots";

/// Where under the install prefix the roots are, each `<name>.o`.
pub const directory = "compiled-roots";

/// Declares `preflight-compiled-roots` on `b`: each compiled root of `tests` and of the
/// modules `package` exports, installed as `compiled-roots/<name>.o`.
pub fn add(b: *std.Build, package: *std.Build, tests: *std.Build.Step) void {
    const step = configure.claim(b, step_name, "Compile the tests and the exported API as objects glint reads types from (the lint runs it with -Dtarget=x86_64-linux)");
    var roots: Roots = .{ .b = b, .step = step };
    roots.collect(tests);
    roots.api(package);
}

const Roots = struct {
    b: *std.Build,
    step: *std.Build.Step,
    /// The target of the first root, which the API root is built for: the configured one.
    target: ?std.Build.ResolvedTarget = null,
    count: usize = 0,
    visited: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,

    /// Every test compile `step` reaches, each once, compiled again as a root.
    fn collect(r: *Roots, step: *std.Build.Step) void {
        const entry = r.visited.getOrPut(r.b.allocator, step) catch @panic("OOM");
        if (entry.found_existing) return;
        if (step.cast(std.Build.Step.Compile)) |compile| {
            // A test that expects its compile to fail makes no object to read; one built for
            // another target than x86_64 Linux (a helper for the host) is none glint reads.
            if (!compile.kind.isTest() or compile.expect_errors != null or !readable(compile.rootModuleTarget())) return;
            if (r.target == null) r.target = compile.root_module.resolved_target;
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

    /// The root that references the public declarations of each module `package` exports
    /// (each `b.addModule` whose root is its own file), and of each public container among
    /// them, one level down: a function a library ships is compiled where nothing calls it.
    /// A generic function stays uncompiled, as no instance of it is asked for.
    fn api(r: *Roots, package: *std.Build) void {
        const target = r.target orelse r.b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux });
        var source: std.Io.Writer.Allocating = .init(r.b.allocator);
        const w = &source.writer;
        var names: std.ArrayList([]const u8) = .empty;
        for (package.modules.keys(), package.modules.values()) |name, exported| {
            const file = exported.root_source_file orelse continue;
            if (file != .src_path or file.src_path.owner != package) continue;
            names.append(r.b.allocator, name) catch @panic("OOM");
        }
        if (names.items.len == 0) return;
        w.writeAll(api_prelude) catch @panic("OOM");
        w.writeAll("test {\n") catch @panic("OOM");
        for (names.items) |name| w.print("    reference(@import(\"{s}\"), 1);\n", .{name}) catch @panic("OOM");
        w.writeAll("}\n") catch @panic("OOM");
        const written = r.b.addWriteFiles().add("compiled-api.zig", source.written());
        const api_module = r.b.createModule(.{ .root_source_file = written, .target = target, .optimize = .Debug });
        for (names.items) |name| api_module.addImport(name, package.modules.get(name).?); // safe: named from the same table
        r.root("api", r.b, api_module, &.{}, null);
    }
};

/// Whether glint reads a compile for `target`: an x86_64 Linux ELF, which Zig's self-hosted
/// backend writes the DWARF of.
fn readable(target: std.Target) bool {
    return target.cpu.arch == .x86_64 and target.os.tag == .linux;
}

/// The generated API root's reference: each public declaration of `T` named, so Zig compiles
/// it, and each public container among them the same, `depth` levels down.
const api_prelude =
    \\const std = @import("std");
    \\
    \\fn reference(comptime T: type, comptime depth: u8) void {
    \\    inline for (comptime std.meta.declarations(T)) |name| {
    \\        const value = @field(T, name);
    \\        if (@TypeOf(value) == type and depth > 0) switch (@typeInfo(value)) {
    \\            .@"struct", .@"enum", .@"union", .@"opaque" => reference(value, depth - 1),
    \\            else => {},
    \\        };
    \\        _ = &@field(T, name);
    \\    }
    \\}
    \\
    \\
;
