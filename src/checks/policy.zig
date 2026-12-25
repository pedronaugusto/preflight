const std = @import("std");
const src = @import("source.zig");
const Policy = @import("lint_policy.zig").Policy;
const assembly = @import("glint/assembly.zig");

/// The namespace layout of `sources`, the package's, whose directories and test code `lint` tells.
/// A file the build roots a module at (`modules`, the build's
/// configured modules) is no namespace's member: it is reached by its module's name, never
/// through an entry file, so a directory of such roots (spectra's kernels, one module each for
/// the CPU features its instructions need) needs no entry, and roots sharing a name's prefix
/// belong in no directory of that name. A root that has its directory's name is that directory's
/// entry: the files beside it are the module's (`src/markdown/markdown.zig`).
pub fn layout(c: *src.Context, sources: []const src.Source, config: src.Value, lint: *const Policy, modules: []const src.BuildModule) !void {
    var roots: std.StringHashMapUnmanaged(void) = .empty;
    for (modules) |module| {
        if (module.script) continue;
        try roots.put(c.a, try assembly.normalize(c.a, module.root orelse continue), {});
    }
    var grouped: std.ArrayList(src.Source) = .empty;
    for (sources) |s| {
        if (lint.kind(s.path) != .production or roots.contains(try assembly.normalize(c.a, s.path))) continue;
        try grouped.append(c.a, s);
    }
    var entered: std.StringHashMapUnmanaged(void) = .empty;
    var each = roots.keyIterator();
    while (each.next()) |root| {
        const directory = std.Io.Dir.path.dirname(root.*) orelse continue;
        const stem = std.Io.Dir.path.stem(root.*);
        if (std.ascii.eqlIgnoreCase(stem, std.Io.Dir.path.basename(directory))) try entered.put(c.a, directory, {});
    }
    var directories: std.StringHashMap(std.ArrayList([]const u8)) = .init(c.a);
    for (grouped.items) |s| {
        const directory = std.Io.Dir.path.dirname(s.path) orelse continue;
        const group = try directories.getOrPut(directory);
        if (!group.found_existing) group.value_ptr.* = .empty;
        try group.value_ptr.append(c.a, s.path);
    }
    var iterator = directories.iterator();
    while (iterator.next()) |entry| {
        const directory = entry.key_ptr.*;
        const members = entry.value_ptr.items;
        if (members.len < 2 or rootDirectory(directory, lint) or entered.contains(try assembly.normalize(c.a, directory))) continue;
        const exception = src.get(src.get(config, "layout_exceptions"), directory);
        if (try layoutException(members, exception)) continue;
        const parent = std.Io.Dir.path.dirname(directory) orelse ".";
        const name = std.Io.Dir.path.basename(directory);
        var count: usize = 0;
        for (sources) |s| {
            if (!std.mem.eql(u8, std.Io.Dir.path.dirname(s.path) orelse ".", parent)) continue;
            const base = std.Io.Dir.path.basename(s.path);
            if (std.ascii.eqlIgnoreCase(base[0 .. base.len - 4], name)) count += 1;
        }
        if (count != 1) c.fail("{s}: namespace has {d} files; give it one adjacent {s}.zig entry", .{ directory, members.len, name });
    }
    try flatNamespaces(c, grouped.items, config);
}

/// `grouped`: the sources that belong to a namespace, tests and module roots left out.
fn flatNamespaces(c: *src.Context, grouped: []const src.Source, config: src.Value) !void {
    var groups = std.StringHashMap(std.ArrayList([]const u8)).init(c.a);
    for (grouped) |s| {
        const parent = std.Io.Dir.path.dirname(s.path) orelse ".";
        const base = std.Io.Dir.path.basename(s.path);
        const stem = base[0 .. base.len - 4];
        const prefix = stem[0..(std.mem.findScalar(u8, stem, '_') orelse stem.len)];
        // Members already inside their namespace may retain descriptive prefixes.
        if (std.ascii.eqlIgnoreCase(std.Io.Dir.path.basename(parent), prefix)) continue;
        const lower = try std.ascii.allocLowerString(c.a, prefix);
        const namespace = try c.a.print("{s}/{s}", .{ parent, lower });
        const group = try groups.getOrPut(namespace);
        if (!group.found_existing) group.value_ptr.* = .empty;
        try group.value_ptr.append(c.a, s.path);
    }
    var iterator = groups.iterator();
    while (iterator.next()) |entry| {
        const members = entry.value_ptr.items;
        if (members.len < 2) continue;
        if (try layoutException(members, src.get(src.get(config, "layout_exceptions"), entry.key_ptr.*))) continue;
        c.fail("layout: {s}: {d} namespace files belong in {s}/ beside its entry", .{ try std.mem.join(c.a, ", ", members), members.len, entry.key_ptr.* });
    }
}

/// Whether `path` is one of the package's source directories, which is no namespace.
fn rootDirectory(path: []const u8, lint: *const Policy) bool {
    for (lint.sources()) |root| if (std.mem.eql(u8, path, root)) return true;
    return false;
}

fn layoutException(members: []const []const u8, exception: src.Value) src.TypeError!bool {
    if (std.mem.trim(u8, try src.string(src.get(exception, "reason"), ""), " \t\r\n").len == 0) return false;
    const allowed = try src.items(src.get(exception, "files"));
    if (members.len != allowed.len) return false;
    for (members) |member| {
        var count: usize = 0;
        for (allowed) |item| if (std.mem.eql(u8, member, try src.string(item, ""))) {
            count += 1;
        };
        if (count != 1) return false;
    }
    return true;
}

test "a source directory needs no entry beside it, and test code no namespace, as glint.json names them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_]src.Source{
        try .parse(a, "lib/one.zig", "pub const x = 1;\n"),
        try .parse(a, "lib/two.zig", "pub const x = 1;\n"),
        try .parse(a, "lib/fakes/clock.zig", "pub const x = 1;\n"),
        try .parse(a, "lib/fakes/disk.zig", "pub const x = 1;\n"),
    };
    for ([_]struct { []const u8, usize }{
        .{ "{\"sources\":[\"lib\"],\"test_support\":[\"lib/fakes/**\"]}", 0 },
        .{ "{\"sources\":[\"lib\"]}", 1 },
        .{ "{\"test_support\":[\"lib/fakes/**\"]}", 1 },
    }) |case| {
        const document, const failures = case;
        var held: std.Io.Writer.Allocating = .init(a);
        var c: src.Context = .{ .a = a, .io = std.testing.io, .held = &held };
        const lint = try Policy.read(a, document, null, .{});
        try layout(&c, &sources, .null_value, &lint, &.{});
        try std.testing.expectEqual(failures, c.errors);
    }
}
