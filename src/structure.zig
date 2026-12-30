//! Source boundaries. Layer data belongs to this package; graph rules belong to gantry.
const std = @import("std");
const ensign = @import("ensign");
const strand = @import("strand");
const gantry = @import("gantry");
const declared = @import("layers");
const configure = @import("configure.zig");
const source = @import("checks/source.zig");
const structure = @import("structure/check.zig");
const input = @import("structure/input.zig");

/// Zig files under the package's source directories, and the directories on the
/// way to them.
fn keep(roots: []const []const u8, path: []const u8, kind: std.Io.File.Kind) bool {
    if (kind == .directory and configure.generated(std.Io.Dir.path.basenamePosix(path))) return false;
    for (roots) |root| {
        if (kind == .directory and (within(path, root) or within(root, path))) return true;
        if (kind != .directory and within(path, root) and !std.mem.eql(u8, path, root) and std.mem.endsWith(u8, path, ".zig")) return true;
    }
    return false;
}
/// `path` is `dir`, `""` the package's own, or below it.
fn within(path: []const u8, dir: []const u8) bool {
    return dir.len == 0 or (std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/'));
}

/// `ci/layers.zig`'s `reexports`, each a `.{ .from, .to }`, when it declares them.
const reexports = if (@hasDecl(declared, "reexports")) blk: {
    var list: [declared.reexports.len]structure.Reexport = undefined;
    for (declared.reexports, 0..) |r, i| list[i] = .{ .from = r.from, .to = r.to };
    const final = list;
    break :blk final;
} else [0]structure.Reexport{};

/// `ci/layers.zig`'s `known_cycles`, each a `.{ .from, .to, .because }`, when it declares them.
const known_cycles = if (@hasDecl(declared, "known_cycles")) blk: {
    var list: [declared.known_cycles.len]structure.KnownCycle = undefined;
    for (declared.known_cycles, 0..) |known, i| list[i] = .{ .from = known.from, .to = known.to, .because = known.because };
    const final = list;
    break :blk final;
} else [0]structure.KnownCycle{};

/// The structure check's command line, as lint runs it.
const Arguments = struct {
    audit: bool = false,
    config: []const u8 = "ci/preflight.json",
    sources: []const u8,

    pub const spec: ensign.Spec(@This()) = .{
        .name = "preflight-structure",
        .about = "Check the package's sources against its declared layers",
        .options = .{
            .audit = .{ .help = "Print the import graph as JSON (paths, edges, references) in place of checking it" },
            .config = .{ .hint = .file, .help = "The source checks' configuration" },
            .sources = .{ .value_name = "FILE", .hint = .file, .help = "The package's source directories and the patterns of its test code, as preflight sources writes them" },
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
    const config = try source.parseValue(a, text);
    // glint's to read, which the program that wrote this holds and this one does not.
    const package = try source.parseValue(a, try input.file(init.io, std.Io.Dir.cwd(), args.sources, a, .configuration));
    const d: structure.Declared = .{
        .layers = declared.layers,
        .required = &declared.required,
        .entries = declared.entries,
        .modules = declared.modules,
        .references = declared.references,
        .owned = if (@hasDecl(declared, "owned")) declared.owned else &.{},
        .test_paths = try source.strings(a, source.get(package, "test_paths")),
        .reexports = &reexports,
        .known_cycles = &known_cycles,
        .test_dependencies = try source.strings(a, source.get(config, "test_dependencies")),
    };
    var paths = try gantry.walk(a, init.io, .cwd(), try source.strings(a, source.get(package, "sources")), keep);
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
        try strand.json.write(&out.interface, .{ .paths = graph.paths(), .edges = graph.edges(), .references = graph.references() }, .{});
        try out.interface.writeByte('\n');
        try out.interface.flush();
        return;
    }
    var out = std.Io.File.stderr().writerStreaming(init.io, &buffer);
    const problems = try structure.report(a, &graph, d, &out.interface);
    try out.interface.flush();
    if (problems != 0) return error.ImportBoundary;
}
