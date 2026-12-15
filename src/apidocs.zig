//! API docs, the release tier's part of the package's site (`checks/pages.zig`): `ci-api-docs`
//! runs Zig's autodoc (`-femit-docs`) over each module the package exports, and preflight's
//! program gathers them into the package's `.zig-cache/preflight-pages/api-docs`, one directory
//! per module, with the tree's archive beside it, which the tag's GitHub Release carries.
const std = @import("std");
const configure = @import("configure.zig");
const Tool = @import("tool.zig").Tool;

/// The step, `ci-api-docs`. Each exported module is documented as its own root: the module
/// itself, with every flag and import it has, or where it names no target a copy of it for the
/// host. A module made again over its file would drop what the package set on it (conduit's
/// `link_libc`, which its root refuses to compile without; aegis's `sanitize_thread`), and be a
/// second module over one file wherever an import reaches the first back ("file exists in
/// modules"). A package that exports none has no docs to publish, and the step says so.
pub fn add(b: *std.Build, package: *std.Build, tool: Tool) void {
    const run = tool.run(b);
    // In the package's directory, where the site's parts go.
    run.setCwd(package.path("."));
    run.addArgs(&.{ "api-docs", "--out", ".zig-cache/preflight-pages" });
    var names: std.ArrayList([]const u8) = .empty;
    for (package.modules.keys()) |name| names.append(b.allocator, name) catch @panic("OOM");
    std.mem.sort([]const u8, names.items, {}, lessThan);
    var documented: usize = 0;
    for (names.items) |name| {
        const module = package.modules.get(name).?;
        if (module.root_source_file == null) continue;
        const docs_root = if (module.resolved_target != null) module else hosted: {
            const copy = b.allocator.create(std.Build.Module) catch @panic("OOM");
            copy.init(module.owner, .{ .existing = module });
            copy.resolved_target = b.graph.host;
            copy.cached_graph = .{ .modules = &.{}, .names = &.{} };
            break :hosted copy;
        };
        const object = b.addObject(.{ .name = objectName(b, name), .root_module = docs_root });
        run.addArg("--module");
        run.addDirectoryArg2(object.getEmittedDocs(), .{ .prefix = b.fmt("{s}=", .{name}) });
        documented += 1;
    }
    run.has_side_effects = true;
    const step = configure.claim(b, "ci-api-docs", "The package's API docs, Zig's autodoc of each module it exports, gathered with their archive for its site (.zig-cache/preflight-pages)");
    if (documented == 0) {
        step.dependOn(&b.addFail("ci-api-docs: the package exports no module (b.addModule) whose docs to publish").step);
    } else step.dependOn(&run.step);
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
