//! Every file with tests is named by a test block a configured root
//! reaches. Zig compiles a file's tests when analysis reaches the file, so a
//! file reached only through a member some test happens to use loses its
//! tests the day that use goes: naming it is what keeps them.
const std = @import("std");
const src = @import("source.zig");

const Import = struct {
    token: std.zig.Ast.TokenIndex,
    target: []const u8,
    alias: ?Alias,
    /// The import is the whole operand, not the start of a member access.
    whole: bool,
};
const Alias = struct { name: []const u8, public: bool };

fn sourceImports(a: std.mem.Allocator, s: src.Source) ![]Import {
    var out: std.ArrayList(Import) = .empty;
    const tags = s.tree.tokens.items(.tag);
    for (tags, 0..) |tag, i| {
        if (tag != .builtin or !std.mem.eql(u8, s.tree.tokenSlice(@intCast(i)), "@import")) continue;
        if (i + 3 >= tags.len or tags[i + 1] != .l_paren or tags[i + 2] != .string_literal or tags[i + 3] != .r_paren) continue;
        const target = try std.zig.string_literal.parseAlloc(a, s.tree.tokenSlice(@intCast(i + 2)));
        if (!std.mem.endsWith(u8, target, ".zig")) continue;
        const whole = i + 4 >= tags.len or tags[i + 4] != .period;
        const alias: ?Alias = if (whole and i >= 3 and tags[i - 3] == .keyword_const and tags[i - 2] == .identifier and tags[i - 1] == .equal)
            .{ .name = s.tree.tokenSlice(@intCast(i - 2)), .public = i >= 4 and tags[i - 4] == .keyword_pub }
        else
            null;
        try out.append(a, .{ .token = @intCast(i), .target = target, .alias = alias, .whole = whole });
    }
    return out.items;
}

/// A test block names the file behind `alias`: it uses the alias itself
/// (`_ = alias;`), not one of its members, or it references every public
/// declaration (`refAllDecls(@This())`) and the alias is one. A name after a `.` (a field, an
/// enum's value) or before a `:` (a field declared, a label) is another thing's.
fn aliasNamed(s: src.Source, tests: src.TestSpans, alias: Alias) bool {
    const tags = s.tree.tokens.items(.tag);
    for (tests.spans) |span| for (span.first..span.last + 1) |i| {
        if (tags[i] != .identifier) continue;
        const name = s.tree.tokenSlice(@intCast(i));
        const member = i + 1 < tags.len and (tags[i + 1] == .period or tags[i + 1] == .colon);
        const other = i != 0 and tags[i - 1] == .period;
        if (std.mem.eql(u8, name, alias.name) and !member and !other) return true;
        if (!alias.public or !(std.mem.eql(u8, name, "refAllDecls") or std.mem.eql(u8, name, "refAllDeclsRecursive"))) continue;
        if (i + 2 < tags.len and tags[i + 1] == .l_paren and tags[i + 2] == .builtin and std.mem.eql(u8, s.tree.tokenSlice(@intCast(i + 2)), "@This")) return true;
    };
    return false;
}

fn resolve(a: std.mem.Allocator, path: []const u8, target: []const u8) ![]const u8 {
    // Resolve dot components lexically without depending on host separators.
    const joined = try a.print("{s}/{s}", .{ std.Io.Dir.path.dirname(path) orelse ".", target });
    var parts: std.ArrayList([]const u8) = .empty;
    var iterator = std.mem.tokenizeAny(u8, joined, "/\\");
    while (iterator.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..") and parts.items.len != 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
            _ = parts.pop();
        } else try parts.append(a, part);
    }
    return std.mem.join(a, "/", parts.items);
}

/// `sources` are what ships, every one of whose tests must be reached; `code` is what the
/// repository keeps beside it (src.code_directories), which a test root may be in and reach.
pub fn check(c: *src.Context, sources: []const src.Source, code: []const src.Source, config: src.Value) !void {
    // A root only compiled is no root: Zig runs a binary's tests only when a run runs it.
    for (try src.items(src.get(config, "unrun_test_roots"))) |unrun| {
        c.fail("{s}: its tests are compiled ({s}) and never run: no run under {s} runs a test binary of it; run it with the tests, or drop it", .{ try src.string(src.get(unrun, "root"), ""), try src.string(src.get(unrun, "artifacts"), ""), try src.string(src.get(unrun, "steps"), "") });
    }
    const roots = try src.items(src.get(config, "test_roots"));
    if (roots.len == 0) {
        c.fail("test imports: configure test_roots in ci/preflight.json", .{});
        return;
    }
    var reached = std.StringHashMap(void).init(c.a);
    var pending: std.ArrayList([]const u8) = .empty;
    for (roots) |root| try pending.append(c.a, try src.string(root, ""));
    while (pending.pop()) |path| {
        const entry = try reached.getOrPut(path);
        if (entry.found_existing) continue;
        const s = find(sources, path) orelse find(code, path) orelse {
            c.fail("{s}: configured or imported test root is missing", .{path});
            continue;
        };
        const tests = try s.testSpans(c.a);
        for (try sourceImports(c.a, s)) |item| {
            const named = if (item.alias) |alias| aliasNamed(s, tests, alias) else item.whole and tests.holds(item.token);
            if (named)
                try pending.append(c.a, try resolve(c.a, path, item.target));
        }
    }
    for (sources) |s| {
        if (s.hasTests() and !reached.contains(s.path))
            c.fail("{s}: no test block a configured root reaches names this file, so its tests run only while some test's use of it lasts, if at all; add `_ = @import(...)` of it to one", .{s.path});
    }
}

fn find(sources: []const src.Source, path: []const u8) ?src.Source {
    for (sources) |s| if (std.mem.eql(u8, s.path, path)) return s;
    return null;
}

test "reachability follows imports and aliases only from named or unnamed test blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try src.parseValue(a, "{\"test_roots\":[\"src/root.zig\"]}");
    const value = try src.Source.parse(a, "src/value.zig", "test \"covered\" {}\n");
    const root = try src.Source.parse(a, "src/root.zig", "const value = @import(\"value.zig\");\n\ntest \"root\" { _ = value; }\n");
    var c: src.Context = .{ .a = a, .io = std.testing.io };
    try check(&c, &.{ root, value }, &.{}, config);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    const unreached = try src.Source.parse(a, "src/root.zig", "pub const value = @import(\"value.zig\");\n");
    try check(&c, &.{ unreached, value }, &.{}, config);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
}

test "a field, an enum's value or a label of an alias's name does not name its file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try src.parseValue(a, "{\"test_roots\":[\"src/root.zig\"]}");
    const value = try src.Source.parse(a, "src/value.zig", "test \"covered\" {}\n");
    for ([_][]const u8{ "_ = result.value;", "take(.{ .value = 1 });", "take(.value);", "take(struct { value: u32 });" }) |use| {
        var c: src.Context = .{ .a = a, .io = std.testing.io };
        const root = try src.Source.parse(a, "src/root.zig", try a.print("const value = @import(\"value.zig\");\n\ntest \"root\" {{ {s} }}\n", .{use}));
        try check(&c, &.{ root, value }, &.{}, config);
        try std.testing.expectEqual(@as(usize, 1), c.errors);
    }
}

test "fixtures inside strings are not imports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try src.parseValue(a, "{\"test_roots\":[\"root.zig\"]}");
    var c: src.Context = .{ .a = a, .io = std.testing.io };
    const root = try src.Source.parse(a, "root.zig", "\n\ntest { const fixture = \"@import(\\\"fake.zig\\\")\"; }\n");
    try check(&c, &.{root}, &.{}, config);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
}

test "a file only a member of reaches from a test is not named, so its tests are not reached" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try src.parseValue(a, "{\"test_roots\":[\"src/root.zig\"]}");
    const corpus = try src.Source.parse(a, "src/corpus.zig", "pub fn seed() u8 { return 1; }\ntest \"seeded\" {}\n");
    const event = try src.Source.parse(a, "src/event.zig", "pub const Key = enum { a };\ntest \"keys\" {}\n");
    var c: src.Context = .{ .a = a, .io = std.testing.io };
    const used = try src.Source.parse(a, "src/root.zig",
        \\const corpus = @import("corpus.zig");
        \\pub const Key = @import("event.zig").Key;
        \\test "root" { _ = corpus.seed(); _ = Key.a; _ = @import("event.zig").Key; }
        \\
    );
    try check(&c, &.{ used, corpus, event }, &.{}, config);
    try std.testing.expectEqual(@as(usize, 2), c.errors);
    c.errors = 0;
    const named = try src.Source.parse(a, "src/root.zig",
        \\const corpus = @import("corpus.zig");
        \\test "root" { _ = corpus; _ = @import("event.zig"); }
        \\
    );
    try check(&c, &.{ named, corpus, event }, &.{}, config);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    const everything = try src.Source.parse(a, "src/root.zig",
        \\pub const corpus = @import("corpus.zig");
        \\const event = @import("event.zig");
        \\test { @import("std").testing.refAllDecls(@This()); }
        \\
    );
    try check(&c, &.{ everything, corpus, event }, &.{}, config);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
}

test "a root only compiled is named, and reaches no file's tests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try src.parseValue(a, "{\"test_roots\":[\"src/root.zig\"],\"unrun_test_roots\":[{\"root\":\"src/json.zig\",\"artifacts\":\"json-tests\",\"steps\":\"ci\"}]}");
    const root = try src.Source.parse(a, "src/root.zig", "test \"root\" {}\n");
    const json = try src.Source.parse(a, "src/json.zig", "test \"json\" {}\n");
    var c: src.Context = .{ .a = a, .io = std.testing.io };
    try check(&c, &.{ root, json }, &.{}, config);
    try std.testing.expectEqual(@as(usize, 2), c.errors);
}

test "a root kept beside the shipped sources is followed, and only shipped tests must be reached" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try src.parseValue(a, "{\"test_roots\":[\"ci/check.zig\"]}");
    const rule = try src.Source.parse(a, "ci/rule.zig", "test \"rule\" {}\n");
    const check_root = try src.Source.parse(a, "ci/check.zig", "const rule = @import(\"rule.zig\");\ntest \"check\" { _ = rule; }\n");
    var c: src.Context = .{ .a = a, .io = std.testing.io };
    try check(&c, &.{}, &.{ check_root, rule }, config);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    // A kept file nothing reaches is not shipped, so it is not this check's to fail.
    const stray = try src.Source.parse(a, "ci/stray.zig", "test \"stray\" {}\n");
    try check(&c, &.{}, &.{ check_root, rule, stray }, config);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
}
