//! What a step of a build waits on, as Zig has it once the build function has returned. A compile
//! waits on what its modules name: the step that generates a module's source or an options
//! module's path, a library it links, a generated header. Zig adds those to the compile only as it
//! writes the configuration, so a walk that reads `dependencies` alone while the build runs passes
//! over a tool that only a module's source needs.
const std = @import("std");
const Step = std.Build.Step;

/// Each step `step` waits on: its dependencies, and for a compile those of its modules, at any
/// depth. A step may be named more than once.
pub fn from(b: *std.Build, step: *Step) []const *Step {
    const arena = b.allocator;
    var found: std.ArrayList(*Step) = .empty;
    found.appendSlice(arena, step.dependencies.items) catch @panic("OOM");
    const compile = step.cast(Step.Compile) orelse return found.items;
    // Not `Module.getGraph`, which keeps its first answer: a module may be given an import later.
    var modules: std.array_hash_map.Auto(*std.Build.Module, void) = .empty;
    modules.put(arena, compile.root_module, {}) catch @panic("OOM");
    var next: usize = 0;
    while (next < modules.count()) : (next += 1) {
        const module = modules.keys()[next];
        for (module.import_table.values()) |imported| modules.put(arena, imported, {}) catch @panic("OOM");
        if (module.root_source_file) |file| path(b, &found, file);
        for (module.include_dirs.items) |directory| switch (directory) {
            .path, .path_system, .path_after, .framework_path, .framework_path_system, .embed_path => |file| path(b, &found, file),
            .other_step => |other| found.append(arena, &other.step) catch @panic("OOM"),
            .config_header_step => |other| found.append(arena, &other.step) catch @panic("OOM"),
        };
        for (module.lib_paths.items) |file| path(b, &found, file);
        for (module.link_objects.items) |object| switch (object) {
            .static_path, .assembly_file => |file| path(b, &found, file),
            .other_step => |other| found.append(arena, &other.step) catch @panic("OOM"),
            .system_lib => {},
            .c_source_file => |source| path(b, &found, source.file),
            .c_source_files => |sources| path(b, &found, sources.root),
            .win32_resource_file => |resource| path(b, &found, resource.file),
        };
    }
    return found.items;
}

/// Adds the step that generates `file`, where one does.
fn path(b: *std.Build, found: *std.ArrayList(*Step), file: std.Build.LazyPath) void {
    if (file != .generated) return;
    found.append(b.allocator, b.graph.generated_files.items[@backingInt(file.generated.index)]) catch @panic("OOM");
}
