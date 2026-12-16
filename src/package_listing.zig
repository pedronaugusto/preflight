//! `@dependencies`, the packages a build's scripts are made of, in the form Zig's configurer
//! compiles it: each package by its hash, or by its path where a manifest names it by one. Such a
//! path is the system's: on Windows `..\\..\\..`, each `\\` written as Zig's syntax has it.
const std = @import("std");

/// Writes the listing of `packages`, each known by the name beside it, and `root`'s own
/// dependencies, each a name and the package it is. A package is std's `Build.package_map` entry.
pub fn write(w: *std.Io.Writer, names: []const []const u8, packages: anytype, root: anytype) std.Io.Writer.Error!void {
    try w.writeAll("pub const packages = struct {\n");
    for (names, packages) |name, package| {
        try w.print("    pub const @\"{f}\" = struct {{\n        pub const available = {};\n", .{ std.zig.fmtString(name), package.available });
        if (package.available) {
            try w.print("        pub const build_root = \"{f}\";\n", .{std.zig.fmtString(package.build_root)});
            if (package.run_build != null) try w.print("        pub const build_zig = @import(\"{f}\");\n", .{std.zig.fmtString(name)});
            try w.writeAll("        pub const deps: []const struct { []const u8, []const u8 } = ");
            try pairs(w, package.deps);
        }
        try w.writeAll("    };\n");
    }
    try w.writeAll("};\npub const root_deps: []const struct { []const u8, []const u8 } = ");
    try pairs(w, root);
}

fn pairs(w: *std.Io.Writer, dependencies: anytype) std.Io.Writer.Error!void {
    try w.writeAll("&.{");
    for (dependencies) |dependency| try w.print(" .{{ \"{f}\", \"{f}\" }},", .{ std.zig.fmtString(dependency[0]), std.zig.fmtString(dependency[1]) });
    try w.writeAll(" };\n");
}

test "a package named by a Windows path is listed as Zig reads it, as a name, an import and a dependency" {
    const a = std.testing.allocator;
    const Package = struct { available: bool, build_root: []const u8, run_build: ?u8, deps: []const struct { []const u8, []const u8 } };
    const path = "..\\..\\..";
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try write(&out.writer, &.{ path, "gone-1.0.0-abc" }, &[_]Package{
        .{ .available = true, .build_root = "D:\\a\\preflight", .run_build = 0, .deps = &.{.{ "itself", path }} },
        .{ .available = false, .build_root = "", .run_build = null, .deps = &.{} },
    }, &[_]struct { []const u8, []const u8 }{.{ "preflight", path }});
    const source = try a.dupeSentinel(u8, out.written(), 0);
    defer a.free(source);
    var tree = try std.zig.Ast.parse(a, source, .{});
    defer tree.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
    // Zig's parser takes any string token; its value is read where it is lowered, as here.
    var named: usize = 0;
    for (0..tree.tokens.len) |index| {
        const token: std.zig.Ast.TokenIndex = @intCast(index);
        const text = switch (tree.tokenTag(token)) {
            .string_literal => tree.tokenSlice(token),
            .identifier => if (tree.tokenSlice(token)[0] == '@') tree.tokenSlice(token)[1..] else continue,
            else => continue,
        };
        const value = try std.zig.string_literal.parseAlloc(a, text);
        defer a.free(value);
        if (std.mem.eql(u8, value, path)) named += 1;
    }
    // Its name, its script's import, its own dependency and the root's.
    try std.testing.expectEqual(@as(usize, 4), named);
}
