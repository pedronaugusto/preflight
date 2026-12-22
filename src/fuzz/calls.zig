//! The calls that make a test a fuzz test, read from a file's syntax alone: `std.testing.fuzz`,
//! and shakedown's `check`, each called by a name the file binds it under (`std.testing`, or a
//! name bound to it as `const t = std.testing;`; `@import("shakedown")`, or a name bound to it as
//! `const shake = @import("shakedown");`). A fuzzing build's first pass runs only the tests
//! whose own body makes such a call (`fuzz.zig`), and the lint refuses one anywhere else
//! (`checks/fuzz.zig`), so the two read the same calls: a property the first pass would not
//! find fails the lint by name, and none goes unfuzzed unseen.
//!
//! A call is in a test's own body when the test holds it and no function declared inside the
//! test does: a helper's call is the helper's, which the first pass cannot see run. The lint
//! refuses a misplaced call in the package's test code and in any test block; one in a library's
//! or a program's function (shakedown's own `check`, a benchmark's main) is no test's. A test that
//! makes one is named (`test "name"`, or a declaration's test, `test name`): the first pass
//! finds the tests by their names. Std alone: the build runner reads it as it configures.
const std = @import("std");
const Ast = std.zig.Ast;

/// One use of `std.testing.fuzz` or shakedown's `check`: the token of its function's name.
pub const Use = struct {
    token: Ast.TokenIndex,
    /// Called there (`name(`), not taken as a value.
    called: bool,
};

/// Why the lint refuses a use (`misplaced`).
pub const Misplaced = struct {
    token: Ast.TokenIndex,
    reason: Reason,
    /// A test declaration holds it: in a function the test declares, or the test has no name.
    in_test: bool,

    pub const Reason = enum {
        /// Taken as a value (`const check = shakedown.check;`), so its calls are no calls of it.
        value,
        /// Called in no test, or in a function a test declares.
        outside,
        /// Called in a test with no name, which the first pass cannot name.
        unnamed,

        pub fn text(reason: Reason) []const u8 {
            return switch (reason) {
                .value => "is taken as a value; call it in a test's own body, where a fuzzing build's first pass finds it",
                .outside => "is called outside a test's own body; call it in the body of the test that runs it, where a fuzzing build's first pass finds it",
                .unnamed => "is called in a test with no name; name the test, as a fuzzing build's first pass finds a fuzz test by its name",
            };
        }
    };
};

/// A test that makes a fuzz call in its own body, by the name the compiled test carries after its
/// declaration path: `test.<name>` for `test "<name>"`, `decltest.<name>` for `test <name>`.
pub const Named = struct {
    /// "test" or "decltest".
    kind: []const u8,
    name: []const u8,
};

/// Each use in `tree` of `std.testing.fuzz` or shakedown's `check`.
pub fn uses(gpa: std.mem.Allocator, tree: Ast) ![]Use {
    const tags = tree.tokens.items(.tag);
    var testing_names: std.StringHashMapUnmanaged(void) = .empty;
    defer testing_names.deinit(gpa);
    var shakedown_names: std.StringHashMapUnmanaged(void) = .empty;
    defer shakedown_names.deinit(gpa);
    // The names the file binds: `const <name> = std.testing;` (or `@import("std").testing`) and
    // `const <name> = @import("shakedown");`, at any depth.
    var t: Ast.TokenIndex = 0;
    while (t + 3 < tags.len) : (t += 1) {
        if (tags[t] != .keyword_const or tags[t + 1] != .identifier or tags[t + 2] != .equal) continue;
        const value = t + 3;
        const end = statementEnd(tags, value) orelse continue;
        if (isStdTesting(tree, value, end)) try testing_names.put(gpa, tree.tokenSlice(t + 1), {});
        if (isImport(tree, value, end, "shakedown")) try shakedown_names.put(gpa, tree.tokenSlice(t + 1), {});
    }
    var found: std.ArrayList(Use) = .empty;
    t = 2;
    while (t < tags.len) : (t += 1) {
        if (tags[t] != .identifier or tags[t - 1] != .period) continue;
        const word = tree.tokenSlice(t);
        const base = t - 2;
        const named = if (std.mem.eql(u8, word, "fuzz"))
            testingBase(tree, base, &testing_names)
        else if (std.mem.eql(u8, word, "check"))
            shakedownBase(tree, base, &shakedown_names)
        else
            false;
        if (!named) continue;
        try found.append(gpa, .{ .token = t, .called = t + 1 < tags.len and tags[t + 1] == .l_paren });
    }
    return found.toOwnedSlice(gpa);
}

/// The tests of `tree` whose own body makes a fuzz call, by name; an unnamed one is left to the
/// lint (`misplaced`).
pub fn tests(gpa: std.mem.Allocator, tree: Ast) ![]Named {
    const found = try targets(gpa, tree);
    defer gpa.free(found);
    var named: std.ArrayList(Named) = .empty;
    errdefer named.deinit(gpa);
    for (found) |test_node| if (try testName(gpa, tree, test_node)) |name| try named.append(gpa, name);
    return named.toOwnedSlice(gpa);
}

/// The test declarations of `tree` whose own body makes a fuzz call, named or not, in the order
/// of their first.
pub fn targets(gpa: std.mem.Allocator, tree: Ast) ![]Ast.Node.Index {
    const found = try uses(gpa, tree);
    defer gpa.free(found);
    var seen: std.array_hash_map.Auto(Ast.Node.Index, void) = .empty;
    defer seen.deinit(gpa);
    for (found) |use| {
        if (!use.called) continue;
        try seen.put(gpa, ownTest(tree, use.token) orelse continue, {});
    }
    return gpa.dupe(Ast.Node.Index, seen.keys());
}

/// Each use of `tree` the lint refuses: one taken as a value, called outside a test's own body,
/// or called in a test with no name.
pub fn misplaced(gpa: std.mem.Allocator, tree: Ast) ![]Misplaced {
    const found = try uses(gpa, tree);
    defer gpa.free(found);
    var refused: std.ArrayList(Misplaced) = .empty;
    errdefer refused.deinit(gpa);
    for (found) |use| {
        const reason: Misplaced.Reason = if (!use.called) .value else if (ownTest(tree, use.token)) |node| blk: {
            const name = try testName(gpa, tree, node);
            if (name) |n| {
                gpa.free(n.name);
                continue;
            }
            break :blk .unnamed;
        } else .outside;
        try refused.append(gpa, .{ .token = use.token, .reason = reason, .in_test = innermostTest(tree, use.token) != null });
    }
    return refused.toOwnedSlice(gpa);
}

/// `<kind>.<name>`, as a compiled test's name ends.
pub fn qualified(gpa: std.mem.Allocator, n: Named) ![]const u8 {
    return gpa.print("{s}.{s}", .{ n.kind, n.name });
}

/// The test whose own body holds `token`: the innermost test declaration around it, unless a
/// function declared inside that test holds it.
fn ownTest(tree: Ast, token: Ast.TokenIndex) ?Ast.Node.Index {
    const tags = tree.nodes.items(.tag);
    const test_node = innermostTest(tree, token) orelse return null;
    const first = tree.firstToken(test_node);
    const last = tree.lastToken(test_node);
    for (tags, 0..) |tag, i| {
        if (tag != .fn_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const fn_first = tree.firstToken(node);
        const fn_last = tree.lastToken(node);
        if (fn_first > first and fn_last <= last and token >= fn_first and token <= fn_last) return null;
    }
    return test_node;
}

/// The innermost test declaration that holds `token`, if any.
fn innermostTest(tree: Ast, token: Ast.TokenIndex) ?Ast.Node.Index {
    const tags = tree.nodes.items(.tag);
    var best: ?Ast.Node.Index = null;
    var best_first: Ast.TokenIndex = 0;
    for (tags, 0..) |tag, i| {
        if (tag != .test_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const first = tree.firstToken(node);
        if (token < first or token > tree.lastToken(node)) continue;
        if (best == null or first > best_first) {
            best = node;
            best_first = first;
        }
    }
    return best;
}

/// The name a test declaration carries, owned by `gpa`; null for one with none.
fn testName(gpa: std.mem.Allocator, tree: Ast, node: Ast.Node.Index) !?Named {
    const name_token = tree.nodeData(node).opt_token_and_node[0].unwrap() orelse return null;
    return switch (tree.tokenTag(name_token)) {
        .string_literal => .{ .kind = "test", .name = try std.zig.string_literal.parseAlloc(gpa, tree.tokenSlice(name_token)) },
        .identifier => .{ .kind = "decltest", .name = try gpa.dupe(u8, tree.tokenSlice(name_token)) },
        else => null,
    };
}

/// The `;` that ends the declaration whose value starts at `start`, at its own depth.
fn statementEnd(tags: []const std.zig.Token.Tag, start: Ast.TokenIndex) ?Ast.TokenIndex {
    var depth: usize = 0;
    var t = start;
    while (t < tags.len) : (t += 1) switch (tags[t]) {
        .l_paren, .l_brace, .l_bracket => depth += 1,
        .r_paren, .r_brace, .r_bracket => {
            if (depth == 0) return null;
            depth -= 1;
        },
        .semicolon => if (depth == 0) return t,
        else => {},
    };
    return null;
}

/// Whether the tokens from `start` to `end` are `std.testing` or `@import("std").testing`.
fn isStdTesting(tree: Ast, start: Ast.TokenIndex, end: Ast.TokenIndex) bool {
    const tags = tree.tokens.items(.tag);
    if (end == start + 3 and tags[start] == .identifier and std.mem.eql(u8, tree.tokenSlice(start), "std") and tags[start + 1] == .period and tags[start + 2] == .identifier and std.mem.eql(u8, tree.tokenSlice(start + 2), "testing")) return true;
    return end == start + 6 and isImport(tree, start, start + 4, "std") and tags[start + 4] == .period and tags[start + 5] == .identifier and std.mem.eql(u8, tree.tokenSlice(start + 5), "testing");
}

/// Whether the tokens from `start` to `end` are `@import("<name>")`.
fn isImport(tree: Ast, start: Ast.TokenIndex, end: Ast.TokenIndex, name: []const u8) bool {
    const tags = tree.tokens.items(.tag);
    if (end != start + 4) return false;
    if (tags[start] != .builtin or !std.mem.eql(u8, tree.tokenSlice(start), "@import")) return false;
    if (tags[start + 1] != .l_paren or tags[start + 2] != .string_literal or tags[start + 3] != .r_paren) return false;
    const literal = tree.tokenSlice(start + 2);
    return literal.len == name.len + 2 and std.mem.eql(u8, literal[1 .. literal.len - 1], name);
}

/// Whether the expression ending at `base` (the token before `.fuzz`) is `std.testing`, a name
/// bound to it, or `@import("std").testing`.
fn testingBase(tree: Ast, base: Ast.TokenIndex, bound: *const std.StringHashMapUnmanaged(void)) bool {
    const tags = tree.tokens.items(.tag);
    if (tags[base] != .identifier) return false;
    const word = tree.tokenSlice(base);
    if (std.mem.eql(u8, word, "testing") and base >= 2 and tags[base - 1] == .period) {
        if (tags[base - 2] == .identifier and std.mem.eql(u8, tree.tokenSlice(base - 2), "std")) return base < 3 or tags[base - 3] != .period;
        return base >= 5 and tags[base - 2] == .r_paren and isImport(tree, base - 5, base - 1, "std");
    }
    if (base >= 1 and tags[base - 1] == .period) return false;
    return bound.contains(word);
}

/// Whether the expression ending at `base` (the token before `.check`) is a name bound to
/// `@import("shakedown")`, or that import itself.
fn shakedownBase(tree: Ast, base: Ast.TokenIndex, bound: *const std.StringHashMapUnmanaged(void)) bool {
    const tags = tree.tokens.items(.tag);
    if (tags[base] == .r_paren) return base >= 3 and isImport(tree, base - 3, base + 1, "shakedown");
    if (tags[base] != .identifier) return false;
    if (base >= 1 and tags[base - 1] == .period) return false;
    return bound.contains(tree.tokenSlice(base));
}

fn parsed(gpa: std.mem.Allocator, text: [:0]const u8) !Ast {
    return Ast.parse(gpa, text, .{ .mode = .zig });
}

test "a test that calls the fuzzer or a shakedown property in its own body is found by name, under any name the file binds them" {
    const gpa = std.testing.allocator;
    var tree = try parsed(gpa,
        \\const std = @import("std");
        \\const t = std.testing;
        \\const shake = @import("shakedown");
        \\test "fuzz: bytes" { try std.testing.fuzz({}, one, .{}); }
        \\test "aliased" { try t.fuzz({}, one, .{}); }
        \\test "property" { try shake.check(gpa, {}, any, .{}); }
        \\test "direct" { try @import("shakedown").check(gpa, {}, any, .{}); }
        \\test decl { try @import("std").testing.fuzz({}, one, .{}); }
        \\test "plain" { try std.testing.expect(true); }
        \\test "other check" { try other.check(); }
    );
    defer tree.deinit(gpa);
    const found = try tests(gpa, tree);
    defer {
        for (found) |n| gpa.free(n.name);
        gpa.free(found);
    }
    const want = [_][]const u8{ "fuzz: bytes", "aliased", "property", "direct", "decl" };
    try std.testing.expectEqual(want.len, found.len);
    for (want, found) |name, n| try std.testing.expectEqualStrings(name, n.name);
    try std.testing.expectEqualStrings("decltest", found[4].kind);
    try std.testing.expectEqual(@as(usize, 0), (try misplaced(gpa, tree)).len);
}

test "a fuzz call in a helper, one taken as a value and one in an unnamed test are refused by place, and found in no test" {
    const gpa = std.testing.allocator;
    // warp's and visor's helpers (brotli_encode_test.zig `fuzzPart`, roundtrip_test.zig
    // `checked`): a test that calls the helper is no test the first pass could find by syntax.
    var tree = try parsed(gpa,
        \\const shakedown = @import("shakedown");
        \\fn fuzzPart(kept: anytype) !void { try shakedown.check(gpa, kept, run, .{}); }
        \\test "calls the helper" { try fuzzPart(1); }
        \\const property = shakedown.check;
        \\test { try shakedown.check(gpa, {}, any, .{}); }
        \\test "declares one" { const S = struct { fn go() !void { try shakedown.check(gpa, {}, any, .{}); } }; try S.go(); }
    );
    defer tree.deinit(gpa);
    const found = try tests(gpa, tree);
    defer gpa.free(found);
    try std.testing.expectEqual(@as(usize, 0), found.len);
    const refused = try misplaced(gpa, tree);
    defer gpa.free(refused);
    const want = [_]Misplaced.Reason{ .outside, .value, .unnamed, .outside };
    try std.testing.expectEqual(want.len, refused.len);
    for (want, refused) |reason, r| try std.testing.expectEqual(reason, r.reason);
}
