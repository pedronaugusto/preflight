//! Source boundaries. Layer data belongs to this package; graph rules belong to gantry.
const std = @import("std");
const ensign = @import("ensign");
const gantry = @import("gantry");
const declared = @import("layers");
const source = @import("checks/source.zig");
const structure = @import("structure/check.zig");
const input = @import("structure/input.zig");

/// Zig files under the configured source roots, and the directories on the
/// way to them.
fn keep(roots: []const []const u8, path: []const u8, kind: std.Io.File.Kind) bool {
    for (roots) |root| {
        if (kind == .directory and (within(path, root) or within(root, path))) return true;
        if (kind != .directory and within(path, root) and !std.mem.eql(u8, path, root) and std.mem.endsWith(u8, path, ".zig")) return true;
    }
    return false;
}
/// `path` is `dir` or below it.
fn within(path: []const u8, dir: []const u8) bool {
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

/// `ci/layers.zig`'s `reexports`, each a `.{ .from, .to }`, when it declares them.
const reexports = if (@hasDecl(declared, "reexports")) blk: {
    var list: [declared.reexports.len]structure.Reexport = undefined;
    for (declared.reexports, 0..) |r, i| list[i] = .{ .from = r.from, .to = r.to };
    const final = list;
    break :blk final;
} else [0]structure.Reexport{};

/// The structure check's command line, as lint runs it.
const Arguments = struct {
    audit: bool = false,
    config: []const u8 = "ci/preflight.json",

    pub const spec: ensign.Spec(@This()) = .{
        .name = "preflight-structure",
        .about = "Check the package's sources against its declared layers",
        .options = .{
            .audit = .{ .help = "Print the import graph as JSON (paths, edges, references) in place of checking it" },
            .config = .{ .hint = .file, .help = "The source checks' configuration" },
        },
    };
};

pub fn main(init: std.process.Init) !void {
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const args = ensign.parseOrExit(Arguments, init);
    const config_path = args.config;
    const audit = args.audit;
    // Every option has a default: a package needs no file to start.
    const text = input.file(init.io, std.Io.Dir.cwd(), config_path, a, .configuration) catch |err| switch (err) {
        error.FileNotFound => "{}",
        else => return err,
    };
    const config = try std.json.parseFromSliceLeaky(source.Value, a, text, .{});
    const d: structure.Declared = .{
        .layers = declared.layers,
        .required = &declared.required,
        .entries = declared.entries,
        .modules = declared.modules,
        .references = declared.references,
        .owned = if (@hasDecl(declared, "owned")) declared.owned else &.{},
        .test_paths = try source.testPaths(a, config),
        .reexports = &reexports,
        .test_dependencies = try source.strings(a, source.get(config, "test_dependencies")),
    };
    var paths = try gantry.walk(a, init.io, .cwd(), try source.roots(a, config), keep);
    defer paths.deinit();
    const reader: gantry.DirReader = .{ .dir = .of(.cwd()) };
    var diagnostic = gantry.Diagnostics.init(a);
    defer diagnostic.deinit();
    var options = structure.options(d);
    options.diagnostics = &diagnostic;
    var graph = gantry.scan(a, init.io, paths.items(), reader, gantry.DirReader.read, options) catch |err| {
        if (diagnostic.failure) |failure| (source.Context{ .a = a, .io = init.io }).report("imports: {s}: {s}: {s}\n", .{ failure.path orelse "<scan>", @tagName(failure.phase), @errorName(failure.cause) });
        return err;
    };
    defer graph.deinit();
    var buffer: [4096]u8 = undefined;
    if (audit) {
        var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
        try std.json.Stringify.value(.{ .paths = graph.paths(), .edges = graph.edges(), .references = graph.references() }, .{}, &out.interface);
        try out.interface.writeByte('\n');
        try out.interface.flush();
        return;
    }
    var out = std.Io.File.stderr().writerStreaming(init.io, &buffer);
    const problems = try structure.report(a, &graph, d, &out.interface);
    try out.interface.flush();
    if (problems != 0) return error.ImportBoundary;
}
