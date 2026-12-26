//! API docs, the release tier's part of the package's site (`checks/pages.zig`): `ci-api-docs`
//! runs Zig's autodoc (`-femit-docs`) over each module the package exports, and preflight's
//! program gathers them into the package's `.zig-cache/preflight-pages/api-docs`, one directory
//! per module, with the tree's archive beside it, which the tag's GitHub Release carries. The
//! sources each is read from are the program's to write (`checks/pages/sources.zig`): autodoc's own
//! hold every file under each module's folder, so the step gives it the package's modules, their
//! root files and what each imports.
const std = @import("std");
const compiled = @import("compiled.zig");
const coverage = @import("coverage.zig");
const objects = @import("objects.zig");
const configure = @import("configure.zig");
const Tool = @import("tool.zig").Tool;

/// The step's name.
pub const step_name = "ci-api-docs";

/// The step. Each exported module is documented as its own root: the module
/// itself, with every flag and import it has, or where it names no target a copy of it for the
/// host. A module made again over its file would drop what the package set on it (conduit's
/// `link_libc`, which its root refuses to compile without; aegis's `sanitize_thread`), and be a
/// second module over one file wherever an import reaches the first back ("file exists in
/// modules"). A module that is another package's (`compiled.dependencyOf`) is left out and named:
/// that package documents it. A package that exports none of its own, a program's, has no docs to
/// publish: the step says so and passes, recording none in their place (`pages.no_docs`), and its
/// release attaches no archive (retrofit 0.1.0's release run 50476958558 failed here).
pub fn add(b: *std.Build, package: *std.Build, tool: Tool) void {
    const run = tool.run(b);
    // In the package's directory, where the site's parts go.
    run.setCwd(package.path("."));
    run.addArgs(&.{ "api-docs", "--out", ".zig-cache/preflight-pages" });
    var names: std.ArrayList([]const u8) = .empty;
    for (package.modules.keys()) |name| names.append(b.allocator, name) catch @panic("OOM");
    std.mem.sort([]const u8, names.items, {}, lessThan);
    // The package's own modules, those documented first, in the order of their `--module`, then
    // each they import, at any depth. One exported under two names is two pages, so stands twice:
    // an import of it is the first's.
    const Own = struct { module: *std.Build.Module, root: []const u8 };
    var own: std.ArrayList(Own) = .empty;
    var index: std.AutoHashMapUnmanaged(*std.Build.Module, usize) = .empty;
    // autodoc reads Zig alone, so what a module links is no part of its docs: for Windows, Zig
    // makes no object at all of a module that links two libraries.
    var bare: compiled.Bare = .{ .b = b };
    for (names.items) |name| {
        const module = package.modules.get(name).?;
        if (module.root_source_file == null) continue;
        const root = coverage.packageRoot(b, package, module) orelse {
            // Another package's module, handed on (visor's `morse`): its own release documents it,
            // from the commit its files are of.
            if (compiled.dependencyOf(package, module)) |dependency| {
                run.addArg(b.fmt("--left-out={s}={s}", .{ name, dependency }));
                continue;
            }
            run.step.dependOn(&b.addFail(b.fmt("ci-api-docs: module `{s}`: its root is no Zig file of the package, so its docs would publish what no commit holds", .{name})).step);
            continue;
        };
        const first = index.getOrPut(b.allocator, module) catch @panic("OOM");
        if (!first.found_existing) first.value_ptr.* = own.items.len;
        own.append(b.allocator, .{ .module = module, .root = root }) catch @panic("OOM");
        const object = b.addObject(.{ .name = objectName(b, name), .root_module = bare.of(objects.targeted(b, module, b.graph.host)) });
        run.addArg("--module");
        run.addDirectoryArg2(object.getEmittedDocs(), .{ .prefix = b.fmt("{s}=", .{name}) });
    }
    for (0..own.items.len) |at| for (compiled.reachedBy(b, own.items[at].module)) |module| {
        if (index.contains(module)) continue;
        const root = coverage.packageRoot(b, package, module) orelse continue;
        index.put(b.allocator, module, own.items.len) catch @panic("OOM");
        own.append(b.allocator, .{ .module = module, .root = root }) catch @panic("OOM");
    };
    for (own.items, 0..) |each, importer| {
        run.addArg(b.fmt("--root={s}", .{each.root}));
        for (each.module.import_table.keys(), each.module.import_table.values()) |name, imported| {
            if (index.get(imported)) |at| run.addArg(b.fmt("--import={d}:{d}:{s}", .{ importer, at, name }));
        }
    }
    run.has_side_effects = true;
    const step = configure.claim(b, step_name, "The package's API docs, Zig's autodoc of each module it exports, gathered with their archive for its site (.zig-cache/preflight-pages)");
    step.dependOn(&run.step);
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// A compile's name for module `name`: its letters, digits and underscores, the rest `_`.
fn objectName(b: *std.Build, name: []const u8) []const u8 {
    const out = b.allocator.alloc(u8, name.len + "docs_".len) catch @panic("OOM");
    @memcpy(out[0.."docs_".len], "docs_");
    for (name, out["docs_".len..]) |byte, *into| into.* = if (std.ascii.isAlphanumeric(byte) or byte == '_') byte else '_';
    return out;
}
