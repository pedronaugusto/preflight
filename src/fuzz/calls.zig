//! The calls that make a test a fuzz test, read from a file's syntax alone: `std.testing.fuzz`,
//! and shakedown's `check`, each called by a name the file binds it under (`std.testing`, or a
//! name bound to it as `const t = std.testing;`; `@import("shakedown")`, or a name bound to it as
//! `const shake = @import("shakedown");`; std by any name too). A fuzzing build's first pass
//! runs only the tests whose own body makes such a call (`fuzz.zig`), and the lint refuses one
//! anywhere else (`checks/fuzz.zig`), so the two read the same calls: a property the first pass
//! would not find fails the lint by name, and none goes unfuzzed unseen. One made through a name
//! another file binds (`support.shake.check`, support.zig's `pub const shake =
//! @import("shakedown");`) no file's syntax shows alone: the lint, which has them all, refuses it.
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
        /// Reached through a name another file binds, which the first pass does not read there.
        elsewhere,

        pub fn text(reason: Reason) []const u8 {
            return switch (reason) {
                .value => "is taken as a value; call it in a test's own body, where a fuzzing build's first pass finds it",
                .outside => "is called outside a test's own body; call it in the body of the test that runs it, where a fuzzing build's first pass finds it",
                .unnamed => "is called in a test with no name; name the test, as a fuzzing build's first pass finds a fuzz test by its name",
                .elsewhere => "is reached through a name another file binds; import it in the file that calls it, where a fuzzing build's first pass finds it",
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

/// What a name is bound to that a fuzz call is made through.
pub const Bound = enum { std, testing, shakedown };

/// Names, each by all it is bound to, as two functions of a file, or two files, may bind one name
/// apart; the names are the source's own text.
pub const Names = std.StringHashMapUnmanaged(std.EnumSet(Bound));

/// No other file's names: what one file shows alone.
const none: Names = .empty;

/// Each use in `tree` of `std.testing.fuzz` or shakedown's `check`.
pub fn uses(gpa: std.mem.Allocator, tree: Ast) ![]Use {
    var names: Names = .empty;
    defer names.deinit(gpa);
    try bind(gpa, tree, &names, &none);
    return usesBy(gpa, tree, &names, &none);
}

/// Each use in `tree` made through `names`, the file's own, or a name of `exported` in another file.
fn usesBy(gpa: std.mem.Allocator, tree: Ast, names: *const Names, exported: *const Names) ![]Use {
    const tags = tree.tokens.items(.tag);
    var found: std.ArrayList(Use) = .empty;
    errdefer found.deinit(gpa);
    var t: Ast.TokenIndex = 2;
    while (t < tags.len) : (t += 1) {
        if (tags[t] != .identifier or tags[t - 1] != .period) continue;
        const word = tree.tokenSlice(t);
        const through: Bound = if (std.mem.eql(u8, word, "fuzz")) .testing else if (std.mem.eql(u8, word, "check")) .shakedown else continue;
        const start = chainStart(tree, t - 2) orelse continue;
        if (!boundTo(tree, start, t - 1, names, exported).contains(through)) continue;
        try found.append(gpa, .{ .token = t, .called = t + 1 < tags.len and tags[t + 1] == .l_paren });
    }
    return found.toOwnedSlice(gpa);
}

/// Adds the names `tree` binds (`const <name> = std.testing;`, `= @import("shakedown");`, or a
/// name so bound), at any depth and in any order, to `names`; through a name of `exported` too.
fn bind(gpa: std.mem.Allocator, tree: Ast, names: *Names, exported: *const Names) !void {
    const tags = tree.tokens.items(.tag);
    var grew = true;
    while (grew) {
        grew = false;
        var t: Ast.TokenIndex = 0;
        while (t + 3 < tags.len) : (t += 1) {
            const end = constantEnd(tags, t) orelse continue;
            if (try add(gpa, names, tree.tokenSlice(t + 1), boundTo(tree, t + 3, end, names, exported))) grew = true;
        }
    }
}

/// Adds what `name` is bound to, if anything, to `names`; whether any of it was new.
fn add(gpa: std.mem.Allocator, names: *Names, name: []const u8, to: std.EnumSet(Bound)) !bool {
    if (to.count() == 0) return false;
    const entry = try names.getOrPut(gpa, name);
    if (!entry.found_existing) entry.value_ptr.* = .empty;
    if (to.subsetOf(entry.value_ptr.*)) return false;
    entry.value_ptr.setUnion(to);
    return true;
}

/// Adds the names `tree` gives other files (`pub const shake = @import("shakedown");`) to
/// `exported`, those it takes through another file's among them; whether any was new.
pub fn exports(gpa: std.mem.Allocator, tree: Ast, exported: *Names) !bool {
    const tags = tree.tokens.items(.tag);
    var names: Names = .empty;
    defer names.deinit(gpa);
    try bind(gpa, tree, &names, exported);
    var grew = false;
    var t: Ast.TokenIndex = 1;
    while (t + 3 < tags.len) : (t += 1) {
        if (tags[t - 1] != .keyword_pub) continue;
        const end = constantEnd(tags, t) orelse continue;
        if (try add(gpa, exported, tree.tokenSlice(t + 1), boundTo(tree, t + 3, end, &names, exported))) grew = true;
    }
    return grew;
}

/// The `;` that ends the untyped constant whose `const` is at `t`, its value starting at `t + 3`;
/// null where none is declared there.
fn constantEnd(tags: []const std.zig.Token.Tag, t: Ast.TokenIndex) ?Ast.TokenIndex {
    if (tags[t] != .keyword_const or tags[t + 1] != .identifier or tags[t + 2] != .equal) return null;
    return statementEnd(tags, t + 3);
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

/// Each use of `tree` the lint refuses: one reached through a name another file binds
/// (`exported`), taken as a value, called outside a test's own body, or called in a test with no
/// name.
pub fn misplaced(gpa: std.mem.Allocator, tree: Ast, exported: *const Names) ![]Misplaced {
    var names: Names = .empty;
    defer names.deinit(gpa);
    try bind(gpa, tree, &names, &none);
    const own = try usesBy(gpa, tree, &names, &none);
    defer gpa.free(own);
    // The names the file binds through another's too; its own stay as they are.
    try bind(gpa, tree, &names, exported);
    const found = try usesBy(gpa, tree, &names, exported);
    defer gpa.free(found);
    var refused: std.ArrayList(Misplaced) = .empty;
    errdefer refused.deinit(gpa);
    for (found) |use| {
        const here = for (own) |each| {
            if (each.token == use.token) break true;
        } else false;
        const reason: Misplaced.Reason = if (!here) .elsewhere else if (!use.called) .value else if (ownTest(tree, use.token)) |node| blk: {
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
        // As Zig names it, the text of an `@"..."`.
        .identifier => .{ .kind = "decltest", .name = if (std.mem.startsWith(u8, tree.tokenSlice(name_token), "@\""))
            try std.zig.string_literal.parseAlloc(gpa, tree.tokenSlice(name_token)[1..])
        else
            try gpa.dupe(u8, tree.tokenSlice(name_token)) },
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

/// What the tokens from `start` to `end` are bound to: `@import("std")` or a name of `names`
/// bound to it (`std` itself, whatever binds it), its `testing`, `@import("shakedown")` or a name
/// bound to it; or a chain that ends in a name of `exported`, another file's. Empty for none.
fn boundTo(tree: Ast, start: Ast.TokenIndex, end: Ast.TokenIndex, names: *const Names, exported: *const Names) std.EnumSet(Bound) {
    const tags = tree.tokens.items(.tag);
    if (isImport(tree, start, end, "std")) return .initOne(.std);
    if (isImport(tree, start, end, "shakedown")) return .initOne(.shakedown);
    if (tags[end - 1] != .identifier) return .empty;
    const word = tree.tokenSlice(end - 1);
    if (end == start + 1) {
        if (names.get(word)) |bound| return bound;
        return if (std.mem.eql(u8, word, "std")) .initOne(.std) else .empty;
    }
    if (end < start + 3 or tags[end - 2] != .period) return .empty;
    if (std.mem.eql(u8, word, "testing") and boundTo(tree, start, end - 2, names, exported).contains(.std)) return .initOne(.testing);
    if (chainStart(tree, end - 1) != start) return .empty;
    return exported.get(word) orelse .empty;
}

/// Where the names joined by `.` that end at `last` start, the first a name or an `@import` of
/// one; null for any other expression.
fn chainStart(tree: Ast, last: Ast.TokenIndex) ?Ast.TokenIndex {
    const tags = tree.tokens.items(.tag);
    var t = last;
    while (true) {
        if (tags[t] == .r_paren) return if (t >= 3 and tags[t - 1] == .string_literal and tags[t - 2] == .l_paren and tags[t - 3] == .builtin) t - 3 else null;
        if (tags[t] != .identifier) return null;
        if (t < 2 or tags[t - 1] != .period) return t;
        t -= 2;
    }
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
        \\test @"a b" { try shake.check(gpa, {}, any, .{}); }
        \\test "std by another name" { try zig.testing.fuzz({}, one, .{}); }
        \\test "a name for its testing" { try z.fuzz({}, one, .{}); }
        \\const z = zig.testing;
        \\const zig = @import("std");
        \\test "plain" { try std.testing.expect(true); }
        \\test "other check" { try other.check(); }
        \\test "one name in two tests" { const both = std.testing; try both.fuzz({}, one, .{}); }
        \\test "for another" { const both = @import("shakedown"); try both.check(gpa, {}, any, .{}); }
    );
    defer tree.deinit(gpa);
    const found = try tests(gpa, tree);
    defer {
        for (found) |n| gpa.free(n.name);
        gpa.free(found);
    }
    const want = [_][]const u8{ "fuzz: bytes", "aliased", "property", "direct", "decl", "a b", "std by another name", "a name for its testing", "one name in two tests", "for another" };
    try std.testing.expectEqual(want.len, found.len);
    for (want, found) |name, n| try std.testing.expectEqualStrings(name, n.name);
    try std.testing.expectEqualStrings("decltest", found[4].kind);
    try std.testing.expectEqual(@as(usize, 0), (try misplaced(gpa, tree, &none)).len);
}

test "a fuzz call through a name another file binds is refused, by whatever name it reaches the call" {
    const gpa = std.testing.allocator;
    var support = try parsed(gpa,
        \\pub const shake = @import("shakedown");
        \\const std = @import("std");
        \\pub const t = std.testing;
        \\pub const zig = std;
        \\pub const check = @import("check.zig");
        \\const private = @import("shakedown");
    );
    defer support.deinit(gpa);
    // It gives another file's name on under one of its own, by a private name for it.
    var root = try parsed(gpa, "const shake = @import(\"support.zig\").shake; pub const property = shake;");
    defer root.deinit(gpa);
    var exported: Names = .empty;
    defer exported.deinit(gpa);
    try std.testing.expect(!try exports(gpa, root, &exported));
    try std.testing.expect(try exports(gpa, support, &exported));
    try std.testing.expect(try exports(gpa, root, &exported));
    try std.testing.expect(!try exports(gpa, support, &exported) and !try exports(gpa, root, &exported));
    var tree = try parsed(gpa,
        \\const support = @import("support.zig");
        \\const local = support.shake;
        \\const own = @import("shakedown");
        \\test "chain" { try support.shake.check(gpa, {}, any, .{}); }
        \\test "import" { try @import("support.zig").shake.check(gpa, {}, any, .{}); }
        \\test "local" { try local.check(gpa, {}, any, .{}); }
        \\test "renamed" { try root.property.check(gpa, {}, any, .{}); }
        \\test "std" { try support.zig.testing.fuzz({}, one, .{}); }
        \\test "testing" { try support.t.fuzz({}, one, .{}); }
        \\test "own" { try own.check(gpa, {}, any, .{}); }
        \\test "none of them" { try support.check.check(); try support.private.check(); try local.other(); }
    );
    defer tree.deinit(gpa);
    const refused = try misplaced(gpa, tree, &exported);
    defer gpa.free(refused);
    try std.testing.expectEqual(@as(usize, 6), refused.len);
    for (refused, 3..) |r, line| {
        try std.testing.expectEqual(Misplaced.Reason.elsewhere, r.reason);
        try std.testing.expectEqual(line, tree.tokenLocation(0, r.token).line);
    }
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
    const refused = try misplaced(gpa, tree, &none);
    defer gpa.free(refused);
    const want = [_]Misplaced.Reason{ .outside, .value, .unnamed, .outside };
    try std.testing.expectEqual(want.len, refused.len);
    for (want, refused) |reason, r| try std.testing.expectEqual(reason, r.reason);
}
