//! What a fetched package holds: `build.zig.zon`'s `.paths` names exactly
//! what a consumer's build reads (the build files and the source roots)
//! and the three files a user reads (licence, README, changelog). Anything
//! else, benchmarks, CI or examples, stays in the repository.
const std = @import("std");
const gantry = @import("gantry");
const src = @import("source.zig");
const zon = @import("../zon.zig");
const configure = @import("../configure.zig");

/// The files every fetched package ships besides its source roots.
pub const shipped = [_][]const u8{ "build.zig", "build.zig.zon", "LICENSE", "README.md", "CHANGELOG.md" };

const Manifest = struct { paths: []const []const u8 };

/// The package's name, as its manifest declares it.
pub fn name(c: *src.Context) ![]const u8 {
    const manifest = try parsed(c);
    const value = field(manifest, "name") orelse return error.InvalidManifest;
    if (value != .enum_literal) return error.InvalidManifest;
    return try c.a.dupe(u8, value.enum_literal.get(manifest.zoir));
}

/// The name the package in the directory `root` declares; null where it holds no manifest, or
/// one that names none, as a package found by its path alone may.
pub fn nameAt(c: *src.Context, root: []const u8) !?[]const u8 {
    const path = try std.Io.Dir.path.join(c.a, &.{ root, "build.zig.zon" });
    if (!try c.exists(path)) return null;
    const manifest = try parsedAt(c, path);
    const value = field(manifest, "name") orelse return null;
    if (value != .enum_literal) return null;
    return try c.a.dupe(u8, value.enum_literal.get(manifest.zoir));
}

/// The package's version, as its manifest declares it.
pub fn version(c: *src.Context) ![]const u8 {
    const manifest = try parsed(c);
    const value = field(manifest, "version") orelse return error.InvalidManifest;
    if (value != .string_literal) return error.InvalidManifest;
    return try c.a.dupe(u8, value.string_literal);
}

/// The Zig the package builds with, by bay's rule (bay's `toolchain.forPackage`): its
/// `.zig_version`, bay's field, else its `.minimum_zig_version`, exactly; null where it names
/// neither. The hosted jobs build with it too, so a gate on the machine and the run on GitHub
/// build with one Zig.
pub fn buildZig(c: *src.Context, path: []const u8) !?[]const u8 {
    const manifest = try parsedAt(c, path);
    for ([_][]const u8{ "zig_version", "minimum_zig_version" }) |wanted| {
        const value = field(manifest, wanted) orelse continue;
        if (value != .string_literal) {
            c.fail("{s}: .{s} is a Zig version, as \"0.17.1\"", .{ path, wanted });
            return error.InvalidManifest;
        }
        return try c.a.dupe(u8, value.string_literal);
    }
    return null;
}

test "the package's Zig is bay's: .zig_version, else .minimum_zig_version, exactly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c: src.Context = .{ .a = arena.allocator(), .io = io, .dir = .of(tmp.dir) };
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .app, .minimum_zig_version = \"0.17.1\" }" });
    try std.testing.expectEqualStrings("0.17.1", (try buildZig(&c, "build.zig.zon")).?);
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .app, .minimum_zig_version = \"0.17.0\", .zig_version = \"0.17.1\" }" });
    try std.testing.expectEqualStrings("0.17.1", (try buildZig(&c, "build.zig.zon")).?);
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .app }" });
    try std.testing.expectEqual(null, try buildZig(&c, "build.zig.zon"));
}

/// The packages the manifest's `.coexist` names, bay's field (which Zig
/// ignores): packages of which an artifact may link two revisions.
pub fn coexist(c: *src.Context) ![]const []const u8 {
    const manifest = try parsed(c);
    const value = field(manifest, "coexist") orelse return &.{};
    const items = switch (value) {
        .empty_literal => return &.{},
        .array_literal => |items| items,
        else => {
            c.fail("build.zig.zon: .coexist names packages, as .{{ .name }}", .{});
            return error.InvalidManifest;
        },
    };
    const names = try c.a.alloc([]const u8, items.len);
    for (names, 0..) |*slot, i| {
        const item = items.at(@intCast(i)).get(manifest.zoir);
        if (item != .enum_literal) {
            c.fail("build.zig.zon: .coexist names packages, as .{{ .name }}", .{});
            return error.InvalidManifest;
        }
        slot.* = try c.a.dupe(u8, item.enum_literal.get(manifest.zoir));
    }
    return names;
}

/// Whether the manifest declares the package `wanted`, in any of its lists (gantry's
/// `manifests.zon_lists`): what the build finds among its packages (`configure.declared`), read
/// without configuring it. An override declares none: it says which copy of a package is built.
/// A directory with no manifest declares none.
pub fn declares(c: *src.Context, wanted: []const u8) !bool {
    if (!try c.exists("build.zig.zon")) return false;
    const manifest = try parsed(c);
    for (gantry.manifests.zon_lists) |group| {
        if (src.scopeOf(group) == .override) continue;
        const value = field(manifest, group) orelse continue;
        if (value != .struct_literal) continue;
        for (value.struct_literal.names) |each| if (std.mem.eql(u8, each.get(manifest.zoir), wanted)) return true;
    }
    return false;
}

test "a manifest declares a package among its dependencies, its dev dependencies or its tools, and by no override" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c: src.Context = .{ .a = a, .io = std.testing.io, .dir = .of(tmp.dir) };
    try std.testing.expect(!try declares(&c, "shakedown"));
    for (gantry.manifests.zon_lists) |group| {
        try tmp.dir.writeFile(c.io, .{ .sub_path = "build.zig.zon", .data = try a.print(".{{ .name = .p, .{s} = .{{ .shakedown = .{{ .path = \"../shakedown\" }} }} }}", .{group}) });
        try std.testing.expectEqual(!std.mem.eql(u8, group, "overrides"), try declares(&c, "shakedown"));
        try std.testing.expect(!try declares(&c, "shake"));
    }
    try tmp.dir.writeFile(c.io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .p, .dependencies = .{} }" });
    try std.testing.expect(!try declares(&c, "shakedown"));
}

const Parsed = struct { zoir: *const std.zig.Zoir, root: std.zig.Zoir.Node };

fn parsed(c: *src.Context) !Parsed {
    return parsedAt(c, "build.zig.zon");
}

fn parsedAt(c: *src.Context, path: []const u8) !Parsed {
    const text = try c.read(path);
    if (try zon.source(c.a, text) == null) {
        c.fail("{s}: not UTF-8", .{path});
        return error.InvalidManifest;
    }
    return (try parse(c.a, text)) orelse {
        c.fail("{s}: not valid ZON", .{path});
        return error.InvalidManifest;
    };
}

fn parse(a: std.mem.Allocator, text: []const u8) !?Parsed {
    const source = (try zon.source(a, text)) orelse return null;
    const ast = try std.zig.Ast.parse(a, source, .{ .mode = .zon });
    const zoir = try a.create(std.zig.Zoir);
    zoir.* = try std.zig.ZonGen.generate(a, ast, .{});
    if (ast.errors.len != 0 or zoir.hasCompileErrors()) return null;
    const root = std.zig.Zoir.Node.Index.root.get(zoir);
    if (root != .struct_literal) return null;
    return .{ .zoir = zoir, .root = root };
}
fn field(manifest: Parsed, wanted: []const u8) ?std.zig.Zoir.Node {
    for (manifest.root.struct_literal.names, 0..) |each, i| {
        if (std.mem.eql(u8, each.get(manifest.zoir), wanted)) return manifest.root.struct_literal.vals.at(@intCast(i)).get(manifest.zoir);
    }
    return null;
}

/// The manifest's `.paths` against what the package ships: `sources`, its source directories, among it.
pub fn paths(c: *src.Context, config: src.Value, sources: []const []const u8) !void {
    const text = (try zon.source(c.a, try c.read("build.zig.zon"))) orelse {
        c.fail("build.zig.zon: not UTF-8", .{});
        return;
    };
    var diagnostics: std.zon.parse.Diagnostics = .{ .errors = &.{} };
    const manifest = std.zon.parse.fromSlice(Manifest, .{
        .gpa = c.a,
        .arena = c.a,
        .source = text,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            c.fail("{f}", .{diagnostics.fmt("build.zig.zon")});
            return;
        },
    };
    try check(c, manifest.paths, sources, src.get(config, "shipped"));
}

/// `listed` is the manifest's `.paths`; `extra` maps each further path the
/// package ships to why a consumer's build needs it.
fn check(c: *src.Context, listed: []const []const u8, roots: []const []const u8, extra: src.Value) !void {
    var wanted: std.ArrayList([]const u8) = .empty;
    try wanted.appendSlice(c.a, &shipped);
    try wanted.appendSlice(c.a, roots);
    if (extra != .null_value and extra != .object) {
        c.fail("ci/preflight.json: shipped maps each path to its reason", .{});
        return;
    }
    if (extra == .object) for (extra.object) |member| {
        const path = member.key;
        const reason = member.value;
        if ((try src.string(reason, "")).len == 0) c.fail("ci/preflight.json: shipped: {s}: say why a consumer's build needs it", .{path});
        try wanted.append(c.a, path);
    };
    // A package without a README or a changelog is not made to write one; one it has, it ships.
    for (wanted.items) |path| if (!contains(listed, path) and try c.exists(path))
        c.fail("build.zig.zon: .paths leaves out {s}, which a fetched package needs", .{path});
    for (listed) |path| if (!try c.exists(path))
        c.fail("build.zig.zon: .paths names {s}, which does not exist", .{path});
    for (listed) |path| if (!contains(wanted.items, path))
        c.fail("build.zig.zon: .paths ships {s}, which no consumer's build reads; drop it, or name it in ci/preflight.json shipped with its reason", .{path});
}

fn contains(list: []const []const u8, path: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, path)) return true;
    return false;
}

test "a package ships its build, its sources and what a user reads, and nothing else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (shipped) |file| try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "" });
    for ([_][]const u8{ "src", "bench", ".github", "data", "fixtures" }) |dir| try tmp.dir.createDirPath(io, dir);
    var c: src.Context = .{ .a = a, .io = io, .dir = .of(tmp.dir) };
    const exact = shipped ++ [_][]const u8{"src"};
    try check(&c, &exact, &.{"src"}, .null_value);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    // Benchmarks, CI and a missing changelog.
    try check(&c, &.{ "build.zig", "build.zig.zon", "LICENSE", "README.md", "src", "bench", ".github" }, &.{"src"}, .null_value);
    try std.testing.expectEqual(@as(usize, 3), c.errors);
    c.errors = 0;
    const data = try src.parseValue(a, "{\"data\":\"the tables the module embeds\",\"fixtures\":\"\"}");
    try check(&c, &(exact ++ [_][]const u8{ "data", "fixtures" }), &.{"src"}, data);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
}

test "a path .paths names must exist" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (shipped) |file| if (!std.mem.eql(u8, file, "LICENSE")) try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "" });
    try tmp.dir.createDirPath(io, "src");
    var c: src.Context = .{ .a = arena.allocator(), .io = io, .dir = .of(tmp.dir) };
    try check(&c, &(shipped ++ [_][]const u8{"src"}), &.{"src"}, .null_value);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    // Nor is a file the package does not have required of it.
    c.errors = 0;
    try check(&c, &.{ "build.zig", "build.zig.zon", "README.md", "CHANGELOG.md", "src" }, &.{"src"}, .null_value);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
}

test "the manifest's .coexist names the packages that may meet in two revisions, and nothing else names none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c: src.Context = .{ .a = arena.allocator(), .io = io, .dir = .of(tmp.dir) };
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .app, .version = \"0.1.0\", .coexist = .{ .strand, .warp } }" });
    const named = try coexist(&c);
    try std.testing.expectEqual(@as(usize, 2), named.len);
    try std.testing.expectEqualStrings("warp", named[1]);
    try std.testing.expectEqualStrings("app", try name(&c));
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .app, .version = \"0.1.0\" }" });
    try std.testing.expectEqual(@as(usize, 0), (try coexist(&c)).len);
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .app, .coexist = .{ \"strand\" } }" });
    try std.testing.expectError(error.InvalidManifest, coexist(&c));
    try std.testing.expectEqual(@as(usize, 1), c.errors);
}

/// Every other manifest in the repository (a fixture's, a conformance build's)
/// pins each package the package's own manifest pins exactly as it does: a
/// fixture that pins its own copy goes stale at the next re-pin, and tests a
/// revision nothing ships. A package it does not share is its own business, and so is an
/// override, which says which copy is built where that manifest is the root.
pub fn nested(c: *src.Context) !void {
    const own = try gantry.manifests.parse(c.a, "build.zig.zon", try c.read("build.zig.zon"));
    var dir = try c.directory().openDir(c.io, ".", .{ .iterate = true });
    defer dir.close(c.io);
    var walker = try dir.walkSelectively(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| {
        if (entry.kind == .directory) {
            if (!configure.generated(entry.basename)) try walker.enter(c.io, entry);
            continue;
        }
        if (entry.kind != .file or !std.mem.eql(u8, entry.basename, "build.zig.zon") or std.mem.eql(u8, entry.path, "build.zig.zon")) continue;
        const path = try c.a.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        const pins = gantry.manifests.parse(c.a, "build.zig.zon", try c.read(path)) catch {
            c.fail("{s}: not a manifest preflight can read", .{path});
            continue;
        };
        for (try drift(c.a, own, pins)) |found| c.fail("{s}: pins {s} at {s}, while build.zig.zon pins it at {s}; give it the same .url and .hash, or take the package by .path", .{ path, found.name, found.theirs, found.ours });
    }
}

/// The directories, relative to the package, of the other manifests that take the package
/// itself by `.path` (a sample, a fixture built on it), an override among what takes it: the
/// package is in their graph, so what they pin must follow what it pins, and bay refuses one
/// whose pins are behind.
pub fn builtOn(c: *src.Context) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    var dir = try c.directory().openDir(c.io, ".", .{ .iterate = true });
    defer dir.close(c.io);
    var walker = try dir.walkSelectively(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| {
        if (entry.kind == .directory) {
            if (!configure.generated(entry.basename)) try walker.enter(c.io, entry);
            continue;
        }
        if (entry.kind != .file or !std.mem.eql(u8, entry.basename, "build.zig.zon") or std.mem.eql(u8, entry.path, "build.zig.zon")) continue;
        const path = try c.a.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        const directory = std.Io.Dir.path.dirnamePosix(path) orelse continue;
        const pins = gantry.manifests.parse(c.a, "build.zig.zon", try c.read(path)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // `nested` reports a manifest that does not parse; what it pins is not read here.
            error.InvalidManifest, error.InvalidEscape, error.UnsupportedManifest => continue,
        };
        for (pins) |pin| {
            if (pin.origin != .local) continue;
            const target = try std.Io.Dir.path.resolveAllocPosix(c.a, &.{ directory, pin.source });
            if (std.mem.eql(u8, target, ".") or target.len == 0) {
                try found.append(c.a, directory);
                break;
            }
        }
    }
    return found.items;
}

pub const Drift = struct { name: []const u8, ours: []const u8, theirs: []const u8 };

/// The remote pins in `pins` that name a package `own` also pins remotely, at another revision;
/// an override of either pins nothing.
pub fn drift(a: std.mem.Allocator, own: []const gantry.Dependency, pins: []const gantry.Dependency) ![]const Drift {
    var found: std.ArrayList(Drift) = .empty;
    for (pins) |pin| {
        if (pin.origin != .remote or pin.scope() == .override) continue;
        for (own) |ours| {
            if (ours.origin != .remote or ours.scope() == .override or !std.mem.eql(u8, ours.name, pin.name)) continue;
            if (std.mem.eql(u8, ours.source, pin.source) and std.mem.eql(u8, ours.requirement, pin.requirement)) continue;
            try found.append(a, .{ .name = pin.name, .ours = ours.source, .theirs = pin.source });
        }
    }
    return found.items;
}

test "a nested manifest pins a shared package as the package does, and anything else as it likes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const own = try gantry.manifests.parse(a, "build.zig.zon",
        \\.{ .name = .pkg, .version = "0.0.0", .dependencies = .{
        \\    .core = .{ .url = "git+https://example.com/core#1111111111111111111111111111111111111111", .hash = "core-0.1.0-AAAA" },
        \\    .tools = .{ .url = "git+https://example.com/tools#2222222222222222222222222222222222222222", .hash = "tools-0.1.0-BBBB", .lazy = true },
        \\} }
    );
    const same = try gantry.manifests.parse(a, "build.zig.zon",
        \\.{ .name = .fixture, .version = "0.0.0", .dependencies = .{
        \\    .pkg = .{ .path = "../.." },
        \\    .core = .{ .url = "git+https://example.com/core#1111111111111111111111111111111111111111", .hash = "core-0.1.0-AAAA" },
        \\    .emulator = .{ .url = "git+https://example.com/emulator#3333333333333333333333333333333333333333", .hash = "emulator-1-CCCC" },
        \\} }
    );
    try std.testing.expectEqual(@as(usize, 0), (try drift(a, own, same)).len);
    const stale = try gantry.manifests.parse(a, "build.zig.zon",
        \\.{ .name = .fixture, .version = "0.0.0", .dependencies = .{
        \\    .core = .{ .url = "git+https://example.com/core#0000000000000000000000000000000000000000", .hash = "core-0.1.0-ZZZZ" },
        \\    .tools = .{ .url = "git+https://example.com/tools#2222222222222222222222222222222222222222", .hash = "tools-0.1.0-YYYY" },
        \\} }
    );
    const found = try drift(a, own, stale);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqualStrings("core", found[0].name);
    try std.testing.expectEqualStrings("tools", found[1].name);
}

test "an override in the package's manifest or a nested one is no pin the two must share" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain =
        \\.{ .name = .pkg, .version = "0.0.0", .dependencies = .{
        \\    .core = .{ .url = "git+https://example.com/core#1111111111111111111111111111111111111111", .hash = "core-0.1.0-AAAA" },
        \\} }
    ;
    const overriding =
        \\.{ .name = .pkg, .version = "0.0.0", .dependencies = .{
        \\    .core = .{ .url = "git+https://example.com/core#1111111111111111111111111111111111111111", .hash = "core-0.1.0-AAAA" },
        \\}, .overrides = .{
        \\    .core = .{ .url = "git+https://example.com/core#2222222222222222222222222222222222222222", .hash = "core-0.2.0-BBBB" },
        \\} }
    ;
    const pins = try gantry.manifests.parse(a, "build.zig.zon", plain);
    const overridden = try gantry.manifests.parse(a, "build.zig.zon", overriding);
    try std.testing.expectEqual(0, (try drift(a, pins, overridden)).len);
    try std.testing.expectEqual(0, (try drift(a, overridden, pins)).len);
}

test "a nested manifest that takes the package by path is built on it, an override's path among them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var c: src.Context = .{ .a = arena.allocator(), .io = io, .dir = .of(tmp.dir) };
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .pkg, .version = \"0.0.0\" }" });
    for ([_][2][]const u8{
        .{ "sample", ".{ .name = .sample, .dependencies = .{ .pkg = .{ .path = \"..\" } } }" },
        .{ "overriding", ".{ .name = .overriding, .dependencies = .{ .user = .{ .path = \"user\" } }, .overrides = .{ .pkg = .{ .path = \"..\" } } }" },
        .{ "apart", ".{ .name = .apart, .dependencies = .{ .user = .{ .path = \"user\" } } }" },
    }) |each| {
        try tmp.dir.createDirPath(io, each[0]);
        try tmp.dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(c.a, &.{ each[0], "build.zig.zon" }), .data = each[1] });
    }
    const found = try builtOn(&c);
    try std.testing.expectEqual(2, found.len);
    for (found) |directory| try std.testing.expect(!std.mem.eql(u8, directory, "apart"));
}

test "a nested build shares a pin from every list of gantry's but the overrides, in gantry's order" {
    const pinning = @import("../nested.zig").pinning_lists;
    var at: usize = 0;
    for (gantry.manifests.zon_lists) |list| {
        if (src.scopeOf(list) == .override) continue;
        try std.testing.expectEqualStrings(list, pinning[at]);
        at += 1;
    }
    try std.testing.expectEqual(pinning.len, at);
}
