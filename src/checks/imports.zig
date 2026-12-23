//! Every file with tests is reached by a test block a configured root reaches: its tests are in
//! the test binary and run.
//!
//! Zig (tried on 0.17.1) puts a file's tests in the binary once it analyses an `@import` of the
//! file, and it analyses what a use needs. In a file whose tests are in the binary, it analyses:
//! - each test block's body, a `comptime` block at the file's top level, with tests beside it or
//!   none, and a function or constant the file exports (`export fn`);
//! - the value of a constant such code uses, and of each constant that value uses, so a member of
//!   an import (`corpus.seed()`, `const Key = @import("event.zig").Key` and `Key.a`) reaches the
//!   file as `_ = corpus;` does, and a member of another file (`lib.Key`) what that file's needs;
//! - a function such code calls, signature and body;
//! - the test blocks, `comptime` blocks and exported functions of a container such code names, and
//!   its fields once a use needs its layout: a value of it, not its name alone (`_ = Options;`);
//! - with `refAllDecls(T)`, each public declaration of `T` that is no function without a body of
//!   its own: a generic or an inline one, or one that returns a type.
//!
//! It does not analyse a function nothing calls, a container's member nothing uses, or a field, an
//! enum's value or a label that only shares an import's name. This check follows the same uses,
//! each to its declaration: a name is the file's own (Zig refuses a local that shadows it), a
//! member that of the container or the file the names before it lead to, `@This()` the innermost
//! container, `.init(...)` a member of the type its constant is given. What it cannot follow by
//! reading (a method called on a value, a function handed over as one) counts for nothing: such a
//! file is refused until a test block names it. Two things count that Zig may leave: a branch it
//! does not take on a target (`if (builtin.os.tag == .windows)`), as the file's tests run on the
//! targets that take it, and the fields of a container handed over or pointed to (`?*Options`)
//! where nothing reads through it.
const std = @import("std");
const src = @import("source.zig");
const Ast = std.zig.Ast;

/// A range of tokens of a file, both ends in it.
const Range = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,

    fn of(tree: *const Ast, node: Ast.Node.Index) Range {
        return .{ .first = tree.firstToken(node), .last = tree.lastToken(node) };
    }

    fn holds(r: Range, token: Ast.TokenIndex) bool {
        return token >= r.first and token <= r.last;
    }

    fn before(_: void, x: Range, y: Range) bool {
        return x.first < y.first;
    }
};

/// What a name of a container (the file's own top level included) is.
const Member = struct {
    kind: enum { constant, function },
    /// What Zig analyses of it: a constant's type and value, a whole function.
    range: Range,
    /// Where a constant's value starts; null for a function, and for a constant that has none.
    value: ?Ast.TokenIndex = null,
    /// What `refAllDecls` has Zig analyse: a public declaration, less a function that has no body
    /// until a call gives it one (generic, inline, or one that returns a type).
    referenced: bool,
};

const Container = struct {
    /// Null for the file itself.
    range: ?Range,
    members: std.StringHashMapUnmanaged(Member) = .empty,
    /// The fields Zig analyses only once it needs the container's layout, not where it is named.
    fields: []const Range = &.{},
};

/// A constant a test or a function binds in its own body to what may be a container.
const Local = struct { token: Ast.TokenIndex, value: Ast.TokenIndex };

/// One file as Zig analyses it: its containers, and what each of its tokens starts.
const File = struct {
    s: src.Source,
    /// The file first, then every container in it.
    containers: std.ArrayList(Container) = .empty,
    /// Each container but the file by its first token.
    starts: std.AutoHashMapUnmanaged(Ast.TokenIndex, usize) = .empty,
    /// The first token of what a range around it does not analyse by itself, with its last.
    apart: std.AutoHashMapUnmanaged(Ast.TokenIndex, Apart) = .empty,
    /// Each token that is a use of a name: no field, enum value, label or declared name is one.
    uses: std.AutoHashMapUnmanaged(Ast.TokenIndex, void) = .empty,
    locals: std.StringHashMapUnmanaged(std.ArrayList(Local)) = .empty,
    /// Each function and test block, in the order they start.
    bodies: std.ArrayList(Range) = .empty,

    const Apart = struct {
        last: Ast.TokenIndex,
        /// A test block and an exported declaration: analysed with the container that holds it.
        with_container: bool,
    };

    fn init(a: std.mem.Allocator, s: src.Source) !*File {
        const f = try a.create(File);
        f.* = .{ .s = s };
        const tree = &f.s.tree;
        // Each container a constant is bound to by itself: its fields wait for a use of its layout.
        var bound: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
        var values: std.AutoHashMapUnmanaged(Ast.TokenIndex, void) = .empty;
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (tag == .identifier) try f.uses.put(a, tree.nodeMainToken(node), {});
            if (tag == .fn_decl or tag == .test_decl) try f.bodies.append(a, .of(tree, node));
            if (tree.fullVarDecl(node)) |declared| if (declared.ast.init_node.unwrap()) |value| try bound.put(a, value, {});
        }
        std.mem.sort(Range, f.bodies.items, {}, Range.before);
        // And the one a function returns (`returned`), which its call names: any other keeps its fields.
        var returns: std.AutoHashMapUnmanaged(Ast.TokenIndex, void) = .empty;
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            if (tag != .@"return") continue;
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            const value = tree.nodeData(node).opt_node.unwrap() orelse continue;
            if (!isContainer(tree, value)) continue;
            const around = f.body(tree.firstToken(node)) orelse continue;
            if (!(try returns.getOrPut(a, around.first)).found_existing) try bound.put(a, value, {});
        }
        try f.container(a, null, tree.rootDecls(), true);
        for (0..tree.nodes.len) |i| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (node == .root) continue;
            var buffer: [2]Ast.Node.Index = undefined;
            const declared = tree.fullContainerDecl(&buffer, node) orelse continue;
            const kind = tree.tokenTag(declared.ast.main_token);
            try f.starts.put(a, tree.firstToken(node), f.containers.items.len);
            try f.container(a, .of(tree, node), declared.ast.members, bound.contains(node) and kind != .keyword_enum);
            // An enum's or a union's value of a bare name parses as a field of that type.
            if (kind == .keyword_struct) continue;
            for (declared.ast.members) |member| if (tree.fullContainerField(member)) |field| {
                if (field.ast.tuple_like) try values.put(a, field.ast.main_token, {});
            };
        }
        var each = values.keyIterator();
        while (each.next()) |token| _ = f.uses.remove(token.*);
        for (0..tree.nodes.len) |i| {
            const declared = tree.fullVarDecl(@fromBackingInt(@intCast(i))) orelse continue;
            const value = tree.firstToken(declared.ast.init_node.unwrap() orelse continue);
            if (tree.tokenTag(declared.ast.mut_token) != .keyword_const) continue;
            if (tree.tokenTag(value) != .identifier and tree.tokenTag(value) != .builtin and !f.starts.contains(value)) continue;
            // A container's own constant is its member (`lookup`).
            if (f.apart.contains(tree.firstToken(@fromBackingInt(@intCast(i))))) continue;
            const entry = try f.locals.getOrPutValue(a, tree.tokenSlice(declared.ast.mut_token + 1), .empty);
            try entry.value_ptr.append(a, .{ .token = declared.ast.mut_token, .value = value });
        }
        return f;
    }

    fn container(f: *File, a: std.mem.Allocator, range: ?Range, members: []const Ast.Node.Index, fields_apart: bool) !void {
        const tree = &f.s.tree;
        var found: Container = .{ .range = range };
        var fields: std.ArrayList(Range) = .empty;
        for (members) |node| {
            const whole: Range = .of(tree, node);
            var with_container = tree.nodeTag(node) == .test_decl;
            if (tree.fullVarDecl(node)) |declared| {
                try found.members.put(a, tree.tokenSlice(declared.ast.mut_token + 1), .{
                    .kind = .constant,
                    .range = .{ .first = declared.ast.mut_token + 2, .last = whole.last },
                    .value = if (declared.ast.init_node.unwrap()) |value| tree.firstToken(value) else null,
                    .referenced = declared.visib_token != null,
                });
                if (declared.extern_export_token) |token| with_container = tree.tokenTag(token) == .keyword_export;
            } else if (tree.nodeTag(node) == .fn_decl) {
                var buffer: [1]Ast.Node.Index = undefined;
                const declared = tree.fullFnProto(&buffer, node).?;
                var bodiless = false;
                var parameters = declared.iterate(tree);
                while (parameters.next()) |parameter| {
                    if (parameter.anytype_ellipsis3 != null) bodiless = true;
                    if (parameter.comptime_noalias) |token| bodiless = bodiless or tree.tokenTag(token) == .keyword_comptime;
                }
                if (declared.extern_export_inline_token) |token| {
                    bodiless = bodiless or tree.tokenTag(token) == .keyword_inline;
                    with_container = tree.tokenTag(token) == .keyword_export;
                }
                if (declared.ast.return_type.unwrap()) |result| bodiless = bodiless or std.mem.eql(u8, tree.getNodeSource(result), "type");
                if (declared.name_token) |token| try found.members.put(a, tree.tokenSlice(token), .{ .kind = .function, .range = whole, .referenced = declared.visib_token != null and !bodiless });
            } else if (tree.fullContainerField(node) != null) {
                if (!fields_apart) continue;
                try fields.append(a, whole);
            } else if (!with_container) continue;
            try f.apart.put(a, whole.first, .{ .last = whole.last, .with_container = with_container });
        }
        found.fields = fields.items;
        try f.containers.append(a, found);
    }

    /// The member `name` at `token` is: of the innermost container around it that has one.
    fn lookup(f: *const File, token: Ast.TokenIndex, name: []const u8) ?Member {
        var width: usize = std.math.maxInt(usize);
        var found = f.containers.items[0].members.get(name);
        for (f.containers.items[1..]) |each| {
            const range = each.range.?;
            if (!range.holds(token) or range.last - range.first >= width) continue;
            found = each.members.get(name) orelse continue;
            width = range.last - range.first;
        }
        return found;
    }

    /// Where the value of the constant `name` starts that a body around `token` binds above it.
    fn local(f: *const File, token: Ast.TokenIndex, name: []const u8) ?Ast.TokenIndex {
        const bindings = f.locals.get(name) orelse return null;
        var found: ?Ast.TokenIndex = null;
        for (bindings.items) |each| if (each.token < token) {
            if ((f.body(each.token) orelse continue).holds(token)) found = each.value;
        };
        return found;
    }

    /// The innermost container around `token`: what `@This()` is there.
    fn this(f: *const File, token: Ast.TokenIndex) usize {
        var width: usize = std.math.maxInt(usize);
        var found: usize = 0;
        for (f.containers.items[1..], 1..) |each, index| {
            const range = each.range.?;
            if (!range.holds(token) or range.last - range.first >= width) continue;
            found = index;
            width = range.last - range.first;
        }
        return found;
    }

    /// The innermost function or test block around `token`: the last to start of those that hold it.
    fn body(f: *const File, token: Ast.TokenIndex) ?Range {
        var low: usize = 0;
        var high = f.bodies.items.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (f.bodies.items[mid].first <= token) low = mid + 1 else high = mid;
        }
        while (low != 0) {
            low -= 1;
            if (f.bodies.items[low].holds(token)) return f.bodies.items[low];
        }
        return null;
    }

    /// The first container a function returns as it is written there (`return struct { ... };`).
    fn returned(f: *const File, function: Range) ?usize {
        var token = function.first;
        while (token < function.last) : (token += 1) {
            if (!f.is(token, .keyword_return)) continue;
            const index = f.starts.get(token + 1) orelse continue;
            // Not one of a function written inside it.
            if ((f.body(token) orelse continue).first == function.first) return index;
        }
        return null;
    }

    fn is(f: *const File, token: Ast.TokenIndex, tag: std.zig.Token.Tag) bool {
        return token < f.s.tree.tokens.len and f.s.tree.tokenTag(token) == tag;
    }

    /// The token after the `)` that closes the `(` at `open`.
    fn closed(f: *const File, open: Ast.TokenIndex) Ast.TokenIndex {
        var depth: usize = 0;
        var token = open;
        while (token < f.s.tree.tokens.len) : (token += 1) switch (f.s.tree.tokenTag(token)) {
            .l_paren => depth += 1,
            .r_paren => {
                depth -= 1;
                if (depth == 0) return token + 1;
            },
            else => {},
        };
        return token;
    }

    /// The `.zig` file an `@import` at `token` names.
    fn import(f: *const File, a: std.mem.Allocator, token: Ast.TokenIndex) !?[]const u8 {
        if (!f.is(token, .builtin) or !std.mem.eql(u8, f.s.tree.tokenSlice(token), "@import")) return null;
        if (!f.is(token + 1, .l_paren) or !f.is(token + 2, .string_literal)) return null;
        const target = try std.zig.string_literal.parseAlloc(a, f.s.tree.tokenSlice(token + 2));
        return if (std.mem.endsWith(u8, target, ".zig")) target else null;
    }
};

/// Follows what Zig analyses from the test roots on, file by file (this file's doc comment).
const Reader = struct {
    a: std.mem.Allocator,
    sources: []const src.Source,
    code: []const src.Source,
    files: std.StringHashMapUnmanaged(*File) = .empty,
    /// The files whose tests are in the binary.
    reached: std.StringHashMapUnmanaged(void) = .empty,
    /// The ranges found analysed, each once, by its file and its first token.
    seen: std.AutoHashMapUnmanaged(Place, void) = .empty,
    pending: std.ArrayList(Work) = .empty,

    const Place = struct { file: *File, token: Ast.TokenIndex };
    const Work = struct { file: *File, range: Range };

    /// What a chain of names is, as far as reading tells.
    const Value = union(enum) {
        unknown,
        container: struct { file: *File, index: usize },
        function: struct { file: *File, range: Range },
    };
    /// A chain's value and the token after it.
    const Chain = struct { value: Value, end: Ast.TokenIndex };

    /// How many constants a name is followed through to its container: past any the family has, and
    /// an end for two that name each other.
    const deepest = 16;

    /// The file at `path`, read once; null where no file here answers: a module's whose name ends in
    /// `.zig` (gantry's `gantry.zig`), or one Zig's own compile refuses.
    fn file(r: *Reader, path: []const u8) !?*File {
        if (r.files.get(path)) |known| return known;
        const s = find(r.sources, path) orelse find(r.code, path) orelse return null;
        const f: *File = try .init(r.a, s);
        try r.files.put(r.a, s.path, f);
        return f;
    }

    /// Puts the tests of the file at `path` in the binary: Zig analyses each test block of its top
    /// level, each `comptime` block there and each function it exports.
    fn reach(r: *Reader, path: []const u8) !void {
        if ((try r.reached.getOrPut(r.a, path)).found_existing) return;
        const f = try r.file(path) orelse return;
        for (f.s.tree.rootDecls()) |node| {
            const range: Range = .of(&f.s.tree, node);
            const with_container = if (f.apart.get(range.first)) |apart| apart.with_container else false;
            if (with_container or f.s.tree.nodeTag(node) == .@"comptime") try r.analyse(f, range);
        }
    }

    fn run(r: *Reader) !void {
        while (r.pending.pop()) |work| try r.follow(work.file, work.range);
    }

    fn analyse(r: *Reader, f: *File, range: Range) !void {
        if ((try r.seen.getOrPut(r.a, .{ .file = f, .token = range.first })).found_existing) return;
        try r.pending.append(r.a, .{ .file = f, .range = range });
    }

    /// What Zig analyses with `range`: the imports in it and what its uses lead to.
    fn follow(r: *Reader, f: *File, range: Range) !void {
        const tree = &f.s.tree;
        var token = range.first;
        while (token <= range.last) : (token += 1) {
            if (token != range.first) if (f.apart.get(token)) |apart| {
                if (apart.with_container) try r.analyse(f, .{ .first = token, .last = apart.last });
                token = apart.last;
                continue;
            };
            switch (tree.tokenTag(token)) {
                .builtin => {},
                .identifier => {
                    const name = tree.tokenSlice(token);
                    if ((std.mem.eql(u8, name, "refAllDecls") or std.mem.eql(u8, name, "refAllDeclsRecursive")) and f.is(token + 1, .l_paren)) {
                        const given = try r.chain(f, token + 2, false, 0);
                        if (given.value == .container) {
                            const of = given.value.container;
                            var members = of.file.containers.items[of.index].members.valueIterator();
                            while (members.next()) |member| if (member.referenced) try r.analyse(of.file, member.range);
                        }
                    }
                    if (!f.uses.contains(token)) continue;
                },
                else => continue,
            }
            const used = try r.chain(f, token, true, 0);
            if (used.value != .container) continue;
            const of = used.value.container;
            // Named and no more: `_ = Options;`, `const Alias = Options;`, `refAllDecls(Options)`.
            const named = f.is(token -| 1, .equal) and f.is(used.end, .semicolon);
            const referenced = token > 1 and f.is(token - 1, .l_paren) and std.mem.startsWith(u8, tree.tokenSlice(token - 2), "refAllDecls");
            if (named or referenced or f.is(used.end, .period)) continue;
            // Any other use may need its layout: a value of it, a parameter, an argument.
            for (of.file.containers.items[of.index].fields) |field| try r.analyse(of.file, field);
            // `const p: Pair = .init(1);`, a declaration of the type the constant is given.
            if (!f.is(used.end, .equal)) continue;
            const literal = if (f.is(used.end + 1, .keyword_try)) used.end + 2 else used.end + 1;
            if (!f.is(literal, .period) or !f.is(literal + 1, .identifier)) continue;
            const member = of.file.containers.items[of.index].members.get(tree.tokenSlice(literal + 1)) orelse continue;
            if (member.kind == .constant or f.is(literal + 2, .l_paren)) try r.analyse(of.file, member.range);
        }
    }

    /// What the names joined from `token` on are (`lib.Pair.init(1)`, `@import("a.zig").b`,
    /// `@This()`), each a declaration of the one before it; with `analysed`, Zig analyses each: a
    /// constant named, a function called, a file imported.
    fn chain(r: *Reader, f: *File, token: Ast.TokenIndex, analysed: bool, depth: usize) (std.mem.Allocator.Error || error{InvalidLiteral})!Chain {
        const tree = &f.s.tree;
        var value: Value = .unknown;
        var end = token + 1;
        if (try f.import(r.a, token)) |target| {
            const path = try resolve(r.a, f.s.path, target);
            if (analysed) try r.reach(path);
            if (try r.file(path)) |imported| value = .{ .container = .{ .file = imported, .index = 0 } };
            end = token + 4;
        } else if (f.is(token, .builtin) and std.mem.eql(u8, tree.tokenSlice(token), "@This")) {
            value = .{ .container = .{ .file = f, .index = f.this(token) } };
            end = token + 3;
        } else if (f.starts.get(token)) |index| {
            value = .{ .container = .{ .file = f, .index = index } };
            end = f.containers.items[index].range.?.last + 1;
        } else if (f.is(token, .identifier)) {
            const name = tree.tokenSlice(token);
            if (f.lookup(token, name)) |member| {
                value = try r.declared(f, member, analysed, depth);
            } else if (f.local(token, name)) |start| value = try r.bound(f, start, depth);
        }
        while (true) {
            if (f.is(end, .l_paren) and value == .function) {
                const called = value.function;
                if (analysed) try r.analyse(called.file, called.range);
                value = if (called.file.returned(called.range)) |index| .{ .container = .{ .file = called.file, .index = index } } else .unknown;
                end = f.closed(end);
            } else if (f.is(end, .period) and f.is(end + 1, .identifier) and value == .container) {
                const of = value.container;
                const member = of.file.containers.items[of.index].members.get(tree.tokenSlice(end + 1)) orelse break;
                value = try r.declared(of.file, member, analysed, depth);
                end += 2;
            } else break;
        }
        return .{ .value = value, .end = end };
    }

    fn declared(r: *Reader, f: *File, member: Member, analysed: bool, depth: usize) !Value {
        if (member.kind == .function) return .{ .function = .{ .file = f, .range = member.range } };
        if (analysed) try r.analyse(f, member.range);
        return r.bound(f, member.value orelse return .unknown, depth);
    }

    /// What a constant is whose value starts at `start`, where a chain of names is all of it.
    fn bound(r: *Reader, f: *File, start: Ast.TokenIndex, depth: usize) !Value {
        if (depth == deepest) return .unknown;
        const whole = try r.chain(f, start, false, depth + 1);
        return if (f.is(whole.end, .semicolon)) whole.value else .unknown;
    }
};

fn isContainer(tree: *const Ast, node: Ast.Node.Index) bool {
    var buffer: [2]Ast.Node.Index = undefined;
    return tree.fullContainerDecl(&buffer, node) != null;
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
    var reader: Reader = .{ .a = c.a, .sources = sources, .code = code };
    for (roots) |root| {
        const path = try src.string(root, "");
        if (find(sources, path) == null and find(code, path) == null) c.fail("{s}: configured test root is missing", .{path});
        try reader.reach(path);
    }
    try reader.run();
    // Each file a reached one imports where no test is seen to use it, with that importer.
    var unseen: std.StringHashMapUnmanaged([]const u8) = .empty;
    var each = reader.reached.keyIterator();
    while (each.next()) |path| {
        const f = try reader.file(path.*) orelse continue;
        for (0..f.s.tree.tokens.len) |token| if (try f.import(c.a, @intCast(token))) |target| {
            const entry = try unseen.getOrPutValue(c.a, try resolve(c.a, path.*, target), path.*);
            // The first by name, whatever the order the files are held in.
            if (std.mem.lessThan(u8, path.*, entry.value_ptr.*)) entry.value_ptr.* = path.*;
        };
    }
    for (sources) |s| {
        if (!s.hasTests() or reader.reached.contains(s.path)) continue;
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
    // Two files with no test of their own, which name value.zig: a list of files, and a library's.
    const others = [_][2][]const u8{
        .{ "agg", "comptime { _ = @import(\"value.zig\"); }\n" },
        .{ "lib", "const value = @import(\"value.zig\");\npub const Foo = @import(\"value.zig\");\npub const Options = struct { k: value.Key = .a };\npub const n = 1;\npub fn f() u8 { return value.seed(); }\n" },
    };
    var named = false;
    for (others) |other| {
        if (std.mem.find(u8, root, try a.print("\"{s}.zig\"", .{other[0]})) == null) continue;
        try sources.append(a, try src.Source.parse(a, try a.print("src/{s}.zig", .{other[0]}), other[1]));
        named = true;
    }
    for ([_][]const u8{ "value", "corpus", "event" }) |name| {
        if (!(named and std.mem.eql(u8, name, "value")) and std.mem.find(u8, root, try a.print("\"{s}.zig\"", .{name})) == null) continue;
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
    const root = try src.Source.parse(a, "src/root.zig", "const frontend = @import(\"frontend.zig\");\ntest { _ = frontend.scan; }\n");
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

/// What Zig 0.17.1 does with each, tried: whether value.zig's own test runs with this root.
const Trial = struct { root: []const u8, runs: bool };

fn expectTrials(trials: []const Trial) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (trials) |trial| {
        const runs = switch (try refused(arena.allocator(), trial.root)) {
            0 => true,
            1 => false,
            else => return error.RefusedTwice,
        };
        // Compared as text, so that a failure shows the root it is about.
        try std.testing.expectEqualStrings(if (trial.runs) trial.root else "", if (runs) trial.root else "");
    }
}

const with_value = "const value = @import(\"value.zig\");\n";

test "a container named alone does not need the files its fields name; a value of it does" {
    const options = with_value ++ "const Options = struct { k: value.Key = .a, const n = 1; };\n";
    const box = with_value ++ "fn Box(comptime T: type) type { return struct { k: value.Key = .a, item: T }; }\n";
    const public = with_value ++ "pub const Options = struct { k: value.Key = .a };\n";
    try expectTrials(&.{
        .{ .root = options ++ "test { _ = Options; }", .runs = false },
        .{ .root = options ++ "test { _ = Options.n; }", .runs = false },
        .{ .root = options ++ "const Alias = Options;\ntest { _ = Alias; }", .runs = false },
        .{ .root = public ++ "test { @import(\"std\").testing.refAllDecls(@This()); }", .runs = false },
        .{ .root = options ++ "test { const o: Options = .{}; _ = o; }", .runs = true },
        .{ .root = options ++ "const Alias = Options;\ntest { const o: Alias = .{}; _ = o; }", .runs = true },
        .{ .root = options ++ "test { _ = Options{}; }", .runs = true },
        .{ .root = options ++ "fn f(o: Options) void { _ = o; }\ntest { f(.{}); }", .runs = true },
        .{ .root = public ++ "pub fn f(o: Options) void { _ = o; }\ntest { @import(\"std\").testing.refAllDecls(@This()); }", .runs = true },
        .{ .root = with_value ++ "k: value.Key = .a,\ntest {}", .runs = false },
        // One a function returns is named by its call.
        .{ .root = box ++ "test { _ = Box(u8); }", .runs = false },
        .{ .root = box ++ "pub const Bytes = Box(u8);\ntest { @import(\"std\").testing.refAllDecls(@This()); }", .runs = false },
        .{ .root = box ++ "test { const b: Box(u8) = .{ .item = 1 }; _ = b; }", .runs = true },
        .{ .root = with_value ++ "fn Two(comptime T: type) type { if (@sizeOf(T) == 8) return struct { a: u8 }; return struct { k: value.Key = .a }; }\ntest { const b: Two(u8) = .{}; _ = b; }", .runs = true },
        .{ .root = with_value ++ "const Self = @This();\nk: value.Key = .a,\ntest { const s: Self = .{}; _ = s; }", .runs = true },
    });
}

test "refAllDecls reaches what a public function with a body of its own uses, of the container it is given" {
    const all = "test { @import(\"std\").testing.refAllDecls(@This()); }";
    try expectTrials(&.{
        .{ .root = with_value ++ "pub inline fn f() u8 { return value.seed(); }\n" ++ all, .runs = false },
        .{ .root = with_value ++ "pub fn T() type { return value.Key; }\n" ++ all, .runs = false },
        .{ .root = "pub const value = @import(\"value.zig\");\nconst S = struct { pub fn check() void { @import(\"std\").testing.refAllDecls(@This()); } };\ntest { S.check(); }", .runs = false },
        .{ .root = with_value ++ "const S = struct { pub fn f() u8 { return value.seed(); } fn check() void { @import(\"std\").testing.refAllDecls(@This()); } };\ntest { S.check(); }", .runs = true },
        .{ .root = "test { @import(\"std\").testing.refAllDecls(@import(\"lib.zig\")); }", .runs = true },
    });
}

test "a container's own test, comptime block and exported function count once the container is named" {
    try expectTrials(&.{
        .{ .root = with_value ++ "const S = struct { test { _ = value; } };\ntest {}", .runs = false },
        .{ .root = with_value ++ "const S = struct { test { _ = value; } };\ntest { _ = S; }", .runs = true },
        .{ .root = with_value ++ "pub const S = struct { test { _ = value; } };\ntest { @import(\"std\").testing.refAllDecls(@This()); }", .runs = true },
        .{ .root = with_value ++ "const S = struct { comptime { _ = value; } const n = 1; };\ntest { _ = S.n; }", .runs = true },
        .{ .root = with_value ++ "export fn f() u8 { return value.seed(); }\ntest {}", .runs = true },
        .{ .root = with_value ++ "export const table: u8 = value.number;\ntest {}", .runs = true },
        // A file with no test of its own, the root or one it reaches.
        .{ .root = "comptime { _ = @import(\"value.zig\"); }", .runs = true },
        .{ .root = "test { _ = @import(\"agg.zig\"); }", .runs = true },
    });
}

test "a function is followed to its container: the file's own type, a declaration literal, one a function returns, one inside another, and another file's" {
    try expectTrials(&.{
        .{ .root = with_value ++ "const Self = @This();\nx: u8 = 0,\nfn init() Self { _ = value.seed(); return .{}; }\ntest { _ = Self.init(); }", .runs = true },
        .{ .root = with_value ++ "const P = struct { x: u8, fn init(x: u8) P { _ = value.seed(); return .{ .x = x }; } };\ntest { const p: P = .init(1); _ = p; }", .runs = true },
        .{ .root = with_value ++ "fn H(comptime T: type) type { return struct { fn run() void { _ = value.seed(); _ = T; } }; }\ntest { H(u8).run(); }", .runs = true },
        .{ .root = with_value ++ "fn H(comptime T: type) type { return struct { fn run() void { _ = value.seed(); _ = T; } }; }\ntest { _ = H(u8); }", .runs = false },
        .{ .root = with_value ++ "fn H(comptime T: type) type { const Node = struct { fn init() u8 { return value.seed(); } }; return struct { fn run() void { _ = Node.init(); _ = T; } }; }\ntest { H(u8).run(); }", .runs = true },
        .{ .root = with_value ++ "const ns = struct { const Inner = struct { fn init() u8 { return value.seed(); } }; };\ntest { _ = ns.Inner.init(); }", .runs = true },
        .{ .root = "const lib = @import(\"lib.zig\");\ntest { _ = lib.Foo; }", .runs = true },
        .{ .root = "const lib = @import(\"lib.zig\");\ntest { _ = lib.f(); }", .runs = true },
        .{ .root = "test { const lib = @import(\"lib.zig\"); _ = lib.f(); }", .runs = true },
        .{ .root = "const lib = @import(\"lib.zig\");\ntest { _ = lib.n; }", .runs = false },
        .{ .root = "const lib = @import(\"lib.zig\");\ntest { _ = lib.Options; }", .runs = false },
        .{ .root = "const lib = @import(\"lib.zig\");\ntest { const o: lib.Options = .{}; _ = o; }", .runs = true },
    });
}

test "a file only a method called on a value uses is refused, though its tests run, and told what to write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var said: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = std.testing.io, .held = &said };
    const root = with_value ++ "const P = struct { fn go(_: P) u8 { return value.seed(); } };\ntest { const p: P = .{}; _ = p.go(); }";
    try check(&c, &.{ try src.Source.parse(a, "src/root.zig", root), try src.Source.parse(a, "src/value.zig", "pub fn seed() u8 { return 1; }\ntest {}\n") }, &.{}, try src.parseValue(a, "{\"test_roots\":[\"src/root.zig\"]}"));
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, said.written(), "src/value.zig: its tests may never run: src/root.zig imports it") != null);
    try std.testing.expect(std.mem.find(u8, said.written(), "name it in a test block of a file the test roots reach, `_ = @import(...)`") != null);
}

test "constants that name each other end the reading" {
    try expectTrials(&.{.{ .root = with_value ++ "const a = b;\nconst b = a;\ntest { _ = a.x(); }", .runs = false }});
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
