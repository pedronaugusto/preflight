//! Every file with tests is reached by a test block a configured root reaches: its tests are in
//! the test binary and run.
//!
//! Zig (tried on 0.17.1) puts a file's tests in the binary once it analyses an `@import` of the
//! file, and it analyses what a use needs. In a file whose tests are in the binary, it analyses:
//! - each test block's body, and a `comptime` block at the file's top level;
//! - the value of a constant such code uses, and of each constant that value uses, so a member of
//!   an import (`corpus.seed()`, `const Key = @import("event.zig").Key` and `Key.a`) reaches the
//!   file as `_ = corpus;` does;
//! - a function such code calls, signature and body;
//! - with `refAllDecls(@This())`, each public declaration of the file that is no generic function.
//!
//! It does not analyse a function nothing calls, a container's member nothing uses, or a field, an
//! enum's value or a label that only shares an import's name. This check follows the same uses,
//! each to its declaration: a name is the file's own (Zig refuses a local that shadows it), a
//! member that of a container the file binds to a name (`Pair.init(...)`). What it cannot follow by
//! reading (a method called on a value, a function handed over as one, a call another file makes)
//! counts for nothing: such a file is refused until a test block names it. A branch that Zig does
//! not take on a target (`if (builtin.os.tag == .windows)`) is followed all the same: the file's
//! tests run on the targets that take it.
const std = @import("std");
const src = @import("source.zig");
const Ast = std.zig.Ast;

/// The files a source's tests reach, and those it imports at all.
const Reached = struct {
    /// Each `.zig` target of an `@import` Zig analyses for the file's tests.
    targets: []const []const u8,
    /// Each `.zig` target the file imports anywhere.
    imported: []const []const u8,
};

/// A range of tokens, both ends in it.
const Range = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,

    fn of(tree: *const Ast, node: Ast.Node.Index) Range {
        return .{ .first = tree.firstToken(node), .last = tree.lastToken(node) };
    }

    fn holds(r: Range, token: Ast.TokenIndex) bool {
        return token >= r.first and token <= r.last;
    }
};

/// What a name of a container (the file's own top level included) is.
const Member = struct {
    kind: enum { constant, function },
    /// What Zig analyses of it: a constant's type and value, a whole function.
    range: Range,
    /// What `refAllDecls(@This())` has Zig analyse: a public declaration, less a generic function,
    /// which has no body until a call gives it one.
    referenced: bool,
};

const Container = struct {
    /// Null for the file itself.
    range: ?Range,
    /// The name of the constant whose value the container is; null where it has none.
    name: ?[]const u8 = null,
    members: std.StringHashMapUnmanaged(Member) = .empty,
};

/// Reads which imports of one file its tests reach (this file's doc comment).
const Reader = struct {
    a: std.mem.Allocator,
    s: src.Source,
    tests: src.TestSpans,
    /// The file first, then every container in it.
    containers: std.ArrayList(Container) = .empty,
    /// The first token of each member of a container and of each test block, with its last: what a
    /// range around it does not analyse by itself.
    apart: std.AutoHashMapUnmanaged(Ast.TokenIndex, Ast.TokenIndex) = .empty,
    /// Each token that is a use of a name: no field, enum value, label or declared name is one.
    uses: std.AutoHashMapUnmanaged(Ast.TokenIndex, void) = .empty,
    /// The ranges found analysed, each once, by its first token.
    seen: std.AutoHashMapUnmanaged(Ast.TokenIndex, void) = .empty,
    pending: std.ArrayList(Range) = .empty,
    targets: std.ArrayList([]const u8) = .empty,

    fn read(a: std.mem.Allocator, s: src.Source) !Reached {
        var r: Reader = .{ .a = a, .s = s, .tests = try s.testSpans(a) };
        try r.declarations();
        for (r.tests.spans) |span| try r.analyse(.{ .first = span.first, .last = span.last });
        for (s.tree.rootDecls()) |node| {
            if (s.tree.nodeTag(node) == .@"comptime" and r.tests.spans.len != 0) try r.analyse(.of(&s.tree, node));
        }
        while (r.pending.pop()) |range| try r.follow(range);
        var imported: std.ArrayList([]const u8) = .empty;
        for (0..s.tree.tokens.len) |token| if (try r.import(@intCast(token))) |target| try imported.append(a, target);
        return .{ .targets = r.targets.items, .imported = imported.items };
    }

    fn declarations(r: *Reader) !void {
        const tree = &r.s.tree;
        var names: std.AutoHashMapUnmanaged(Ast.Node.Index, []const u8) = .empty;
        var values: std.AutoHashMapUnmanaged(Ast.TokenIndex, void) = .empty;
        try r.container(null, null, tree.rootDecls());
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (tag == .identifier) try r.uses.put(r.a, tree.nodeMainToken(node), {});
            if (tree.fullVarDecl(node)) |declared| if (declared.ast.init_node.unwrap()) |value| {
                try names.put(r.a, value, tree.tokenSlice(declared.ast.mut_token + 1));
            };
        }
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (node == .root) continue;
            var buffer: [2]Ast.Node.Index = undefined;
            const declared = tree.fullContainerDecl(&buffer, node) orelse continue;
            try r.container(.of(tree, node), names.get(node), declared.ast.members);
            // An enum's or a union's value of a bare name parses as a field of that type.
            if (tree.tokenTag(declared.ast.main_token) == .keyword_struct) continue;
            for (declared.ast.members) |member| if (tree.fullContainerField(member)) |field| {
                if (field.ast.tuple_like) try values.put(r.a, field.ast.main_token, {});
            };
        }
        var each = values.keyIterator();
        while (each.next()) |token| _ = r.uses.remove(token.*);
    }

    fn container(r: *Reader, range: ?Range, name: ?[]const u8, members: []const Ast.Node.Index) !void {
        const tree = &r.s.tree;
        var found: Container = .{ .range = range, .name = name };
        for (members) |node| {
            const whole: Range = .of(tree, node);
            if (tree.fullVarDecl(node)) |declared| {
                try found.members.put(r.a, tree.tokenSlice(declared.ast.mut_token + 1), .{
                    .kind = .constant,
                    .range = .{ .first = declared.ast.mut_token + 2, .last = whole.last },
                    .referenced = declared.visib_token != null,
                });
            } else if (tree.nodeTag(node) == .fn_decl) {
                var buffer: [1]Ast.Node.Index = undefined;
                const declared = tree.fullFnProto(&buffer, node).?;
                var generic = false;
                var parameters = declared.iterate(tree);
                while (parameters.next()) |parameter| {
                    if (parameter.anytype_ellipsis3 != null) generic = true;
                    if (parameter.comptime_noalias) |token| generic = generic or tree.tokenTag(token) == .keyword_comptime;
                }
                if (declared.name_token) |token| try found.members.put(r.a, tree.tokenSlice(token), .{ .kind = .function, .range = whole, .referenced = declared.visib_token != null and !generic });
            } else if (tree.nodeTag(node) != .test_decl) continue;
            try r.apart.put(r.a, whole.first, whole.last);
        }
        try r.containers.append(r.a, found);
    }

    fn analyse(r: *Reader, range: Range) !void {
        if ((try r.seen.getOrPut(r.a, range.first)).found_existing) return;
        try r.pending.append(r.a, range);
    }

    /// What Zig analyses with `range`: the imports in it and what its uses lead to.
    fn follow(r: *Reader, range: Range) !void {
        const tree = &r.s.tree;
        var token = range.first;
        while (token <= range.last) : (token += 1) {
            if (token != range.first) if (r.apart.get(token)) |last| {
                token = last;
                continue;
            };
            if (try r.import(token)) |target| try r.targets.append(r.a, target);
            if (tree.tokenTag(token) != .identifier) continue;
            const name = tree.tokenSlice(token);
            // Every public declaration of the file, wherever the function that names them comes from.
            if ((std.mem.eql(u8, name, "refAllDecls") or std.mem.eql(u8, name, "refAllDeclsRecursive")) and r.is(token + 1, .l_paren) and r.is(token + 2, .builtin) and std.mem.eql(u8, tree.tokenSlice(token + 2), "@This")) {
                var members = r.containers.items[0].members.valueIterator();
                while (members.next()) |member| if (member.referenced) try r.analyse(member.range);
            }
            if (!r.uses.contains(token)) continue;
            if (r.lookup(token, name)) |member| {
                if (member.kind == .constant or r.is(token + 1, .l_paren)) try r.analyse(member.range);
            }
            // `Pair.init(...)`, a member of a container bound to the name.
            if (!r.is(token + 1, .period) or !r.is(token + 2, .identifier)) continue;
            const bound = r.named(token, name) orelse continue;
            const member = bound.members.get(tree.tokenSlice(token + 2)) orelse continue;
            if (member.kind == .constant or r.is(token + 3, .l_paren)) try r.analyse(member.range);
        }
    }

    /// The member `name` at `token` is: of the innermost container around it that has one.
    fn lookup(r: *const Reader, token: Ast.TokenIndex, name: []const u8) ?Member {
        var width: usize = std.math.maxInt(usize);
        var found = r.containers.items[0].members.get(name);
        for (r.containers.items[1..]) |each| {
            const range = each.range.?;
            if (!range.holds(token) or range.last - range.first >= width) continue;
            const member = each.members.get(name) orelse continue;
            found = member;
            width = range.last - range.first;
        }
        return found;
    }

    /// The container the constant `name` at `token` is bound to: a member's of a container around
    /// it, or one a test or a function binds in its own body around `token`.
    fn named(r: *const Reader, token: Ast.TokenIndex, name: []const u8) ?*const Container {
        const constant = r.lookup(token, name);
        for (r.containers.items[1..]) |*each| {
            if (!std.mem.eql(u8, each.name orelse continue, name)) continue;
            if (constant) |member| {
                if (member.range.holds(each.range.?.first)) return each;
            } else if (r.body(token)) |around| {
                if (around.holds(each.range.?.first)) return each;
            }
        }
        return null;
    }

    /// The innermost function or test block around `token`.
    fn body(r: *const Reader, token: Ast.TokenIndex) ?Range {
        var found: ?Range = null;
        for (r.tests.spans) |span| if (token >= span.first and token <= span.last) {
            found = .{ .first = span.first, .last = span.last };
        };
        for (r.containers.items) |each| {
            var members = each.members.valueIterator();
            while (members.next()) |member| {
                if (member.kind != .function or !member.range.holds(token)) continue;
                if (found) |known| if (known.last - known.first <= member.range.last - member.range.first) continue;
                found = member.range;
            }
        }
        return found;
    }

    fn is(r: *const Reader, token: Ast.TokenIndex, tag: std.zig.Token.Tag) bool {
        return token < r.s.tree.tokens.len and r.s.tree.tokenTag(token) == tag;
    }

    /// The `.zig` file an `@import` at `token` names.
    fn import(r: *const Reader, token: Ast.TokenIndex) !?[]const u8 {
        if (!r.is(token, .builtin) or !std.mem.eql(u8, r.s.tree.tokenSlice(token), "@import")) return null;
        if (!r.is(token + 1, .l_paren) or !r.is(token + 2, .string_literal)) return null;
        const target = try std.zig.string_literal.parseAlloc(r.a, r.s.tree.tokenSlice(token + 2));
        return if (std.mem.endsWith(u8, target, ".zig")) target else null;
    }
};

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
    // Each file a reached one imports where no test is seen to use it, with that importer.
    var unseen = std.StringHashMap([]const u8).init(c.a);
    var pending: std.ArrayList([]const u8) = .empty;
    for (roots) |root| {
        const path = try src.string(root, "");
        if (find(sources, path) == null and find(code, path) == null) c.fail("{s}: configured test root is missing", .{path});
        try pending.append(c.a, path);
    }
    while (pending.pop()) |path| {
        const entry = try reached.getOrPut(path);
        if (entry.found_existing) continue;
        // An import no file here answers is a module's whose name ends in `.zig` (gantry's
        // `gantry.zig`), or one Zig's own compile refuses.
        const s = find(sources, path) orelse find(code, path) orelse continue;
        const read = try Reader.read(c.a, s);
        for (read.targets) |target| try pending.append(c.a, try resolve(c.a, path, target));
        for (read.imported) |target| try unseen.put(try resolve(c.a, path, target), path);
    }
    for (sources) |s| {
        if (!s.hasTests() or reached.contains(s.path)) continue;
        if (unseen.get(s.path)) |importer| {
            c.fail("{s}: its tests may never run: {s} imports it, and no test there is seen to use it (a use inside a function counts where a test calls that function by its name); name it in a test block of a file the test roots reach, `_ = @import(...)`", .{ s.path, importer });
        } else c.fail("{s}: its tests are not seen to run: no file the test roots reach imports it; name it in a test block of one, `_ = @import(...)`", .{s.path});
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

/// How many files `check` refuses of `root`, a test root, and what it imports: `value.zig`,
/// `corpus.zig` and `event.zig`, each with a test.
fn refused(a: std.mem.Allocator, root: []const u8) !usize {
    var c: src.Context = .{ .a = a, .io = std.testing.io };
    var sources: std.ArrayList(src.Source) = .empty;
    try sources.append(a, try src.Source.parse(a, "src/root.zig", root));
    for ([_][]const u8{ "value", "corpus", "event" }) |name| {
        if (std.mem.find(u8, root, try a.print("\"{s}.zig\"", .{name})) == null) continue;
        try sources.append(a, try src.Source.parse(a, try a.print("src/{s}.zig", .{name}), "pub const Key = enum { a };\npub fn seed() u8 { return 1; }\ntest \"its own\" {}\n"));
    }
    try check(&c, sources.items, &.{}, try src.parseValue(a, "{\"test_roots\":[\"src/root.zig\"]}"));
    return c.errors;
}

test "a file a test uses is reached, through a member, a constant or a function the test calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = "const value = @import(\"value.zig\");\n";
    for ([_][]const u8{
        value ++ "test { _ = value; }",
        value ++ "test { _ = value.seed(); }",
        value ++ "test { const k: value.Key = .a; _ = k; }",
        value ++ "const seed = value.seed;\ntest { _ = seed(); }",
        value ++ "fn f() u8 { return value.seed(); }\ntest { _ = f(); }",
        value ++ "fn g() u8 { return value.seed(); }\nfn f() u8 { return g(); }\ntest { _ = f(); }",
        value ++ "fn f(k: value.Key) void { _ = k; }\ntest { f(.a); }",
        value ++ "const Pair = struct {\n    fn init() u8 { return seed(); }\n    fn seed() u8 { return value.seed(); }\n};\ntest { _ = Pair.init(); }",
        value ++ "test { const S = struct { fn f() u8 { return value.seed(); } }; _ = S.f(); }",
        value ++ "comptime { _ = value; }\ntest {}",
        "const Key = @import(\"value.zig\").Key;\ntest { _ = Key.a; }",
        "test { _ = @import(\"value.zig\").Key; }",
        "pub const value = @import(\"value.zig\");\ntest { @import(\"std\").testing.refAllDecls(@This()); }",
        value ++ "pub fn f() u8 { return value.seed(); }\ntest { @import(\"std\").testing.refAllDecls(@This()); }",
    }) |root| {
        errdefer std.debug.print("{s}\n", .{root});
        try std.testing.expectEqual(@as(usize, 0), try refused(a, root));
    }
    // Two files, one through a member of each kind.
    try std.testing.expectEqual(@as(usize, 0), try refused(a, "const corpus = @import(\"corpus.zig\");\npub const Key = @import(\"event.zig\").Key;\ntest { _ = corpus.seed(); _ = Key.a; }\n"));
}

test "an import of a module whose name ends in .zig is no missing file, and a configured root that is not there is named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try src.Source.parse(a, "src/root.zig", "const frontend = @import(\"gantry.zig\");\ntest { _ = frontend.scan; }\n");
    var c: src.Context = .{ .a = a, .io = std.testing.io };
    try check(&c, &.{root}, &.{}, try src.parseValue(a, "{\"test_roots\":[\"src/root.zig\"]}"));
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try check(&c, &.{root}, &.{}, try src.parseValue(a, "{\"test_roots\":[\"src/root.zig\",\"src/gone.zig\"]}"));
    try std.testing.expectEqual(@as(usize, 1), c.errors);
}

test "a file no test is seen to use is refused: its use gone, only in a function no test calls, or only a name of its spelling" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = "const value = @import(\"value.zig\");\n";
    for ([_][]const u8{
        value ++ "test {}",
        value ++ "fn f() u8 { return value.seed(); }\ntest {}",
        value ++ "fn g() u8 { return value.seed(); }\nfn f() u8 { return g(); }\ntest {}",
        value ++ "const Pair = struct {\n    fn init() u8 { return value.seed(); }\n    const other = 1;\n};\ntest { _ = Pair.other; }",
        value ++ "const ns = struct {\n    const inner = value.Key;\n    const other = 1;\n};\ntest { _ = ns.other; }",
        value ++ "test { const S = struct { x: u8 = 0, fn f() u8 { return value.seed(); } }; _ = S{}; }",
        value ++ "test { const E = enum { value, b }; _ = E.b; }",
        value ++ "test { const s: struct { value: u8 } = .{ .value = 1 }; _ = s.value; }",
        value ++ "test { value: while (true) break :value; }",
        "const value = @import(\"value.zig\");\ntest { @import(\"std\").testing.refAllDecls(@This()); }",
        value ++ "pub fn f(x: anytype) u8 { _ = x; return value.seed(); }\ntest { @import(\"std\").testing.refAllDecls(@This()); }",
        value ++ "fn f() u8 { return value.seed(); }\ntest { _ = f; }",
    }) |root| {
        errdefer std.debug.print("{s}\n", .{root});
        try std.testing.expectEqual(@as(usize, 1), try refused(a, root));
    }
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
