//! A `build.zig.zon` as preflight reads one: the package's, a dependency's, a nested build's.
const std = @import("std");

/// A manifest's syntax tree, on an arena. The manifest is read from Zig's syntax tree, as Zig
/// reads it: a field read here is refused where it is given twice, names and strings are read by
/// `std.zig.string_literal`, text that is not UTF-8 or nests past 128 is refused before the
/// parse, and a field not read here is parsed and no more.
pub const Tree = struct {
    a: std.mem.Allocator,
    ast: Ast,
    /// Why the manifest is refused, once it is.
    said: *[]const u8,

    const Ast = std.zig.Ast;
    pub const Node = Ast.Node.Index;
    pub const Field = struct { name: []const u8, value: Node };
    pub const Error = error{ InvalidManifest, OutOfMemory };

    /// The deepest a manifest nests.
    const max_nesting = 128;

    /// Where the text is refused, `said` is why: its place, as `1:14: error: ...`, where it has one.
    pub fn init(a: std.mem.Allocator, text: []const u8, said: *[]const u8) Error!Tree {
        if (!std.unicode.utf8ValidateSlice(text)) {
            said.* = " not UTF-8";
            return error.InvalidManifest;
        }
        const source = try a.dupeSentinel(u8, text, 0);
        if (tooDeep(source)) |offset| return refuseAt(a, said, source, offset, "nested past 128");
        const ast = try Ast.parse(a, source, .{ .mode = .zon });
        if (ast.errors.len != 0) {
            const first = ast.errors[0]; // safe: there is one
            var message: std.Io.Writer.Allocating = .init(a);
            ast.renderError(first, &message.writer) catch return error.OutOfMemory;
            return refuseAt(a, said, source, ast.tokenStart(first.token) + ast.errorOffset(first), message.written());
        }
        return .{ .a = a, .ast = ast, .said = said };
    }

    /// The first token of `source` past `max_nesting`, or null. std's parser recurses once for each
    /// open brace and once for each token ZON does not have (a parenthesis, an operator, a keyword,
    /// a number's second minus). They are counted together, and only a brace is given back.
    fn tooDeep(source: [:0]const u8) ?usize {
        var tokens: std.zig.Tokenizer = .init(source);
        var depth: usize = 0;
        var negated = false;
        while (true) {
            const token = tokens.next();
            const nests = switch (token.tag) {
                .eof => return null,
                .period, .comma, .equal, .identifier, .number_literal, .char_literal, .string_literal, .multiline_string_literal_line => false,
                .minus => negated,
                .r_brace => closed: {
                    depth -|= 1;
                    break :closed false;
                },
                else => true,
            };
            negated = token.tag == .minus;
            if (!nests) continue;
            if (depth == max_nesting) return token.loc.start;
            depth += 1;
        }
    }

    pub fn root(tree: *const Tree) Node {
        return tree.ast.nodeData(.root).node;
    }

    /// The fields of the struct at `node`, in their order; null where it is no struct.
    pub fn fields(tree: *const Tree, node: Node) Error!?[]const Field {
        var buffer: [2]Node = undefined;
        const literal = tree.ast.fullStructInit(&buffer, node) orelse return null;
        const found = try tree.a.alloc(Field, literal.ast.fields.len);
        // `.name = value`: the name is two tokens before the value.
        for (literal.ast.fields, found) |value, *each| each.* = .{ .name = try tree.identifier(tree.ast.firstToken(value) - 2), .value = value };
        return found;
    }

    /// `fields` of a struct whose every field is read.
    pub fn entries(tree: *const Tree, node: Node) Error!?[]const Field {
        const all = try tree.fields(node) orelse return null;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (all) |each| if ((try seen.getOrPut(tree.a, each.name)).found_existing) return tree.refuse(each.value, "a field given twice");
        return all;
    }

    /// The value of the field `wanted`, or null.
    pub fn field(tree: *const Tree, all: []const Field, wanted: []const u8) Error!?Node {
        var found: ?Node = null;
        for (all) |each| if (std.mem.eql(u8, each.name, wanted)) {
            if (found != null) return tree.refuse(each.value, "a field given twice");
            found = each.value;
        };
        return found;
    }

    /// The items of the list at `node`, in their order; null where it is no list.
    pub fn items(tree: *const Tree, node: Node) Error!?[]const Node {
        var buffer: [2]Node = undefined;
        if (tree.ast.fullArrayInit(&buffer, node)) |literal| return try tree.a.dupe(Node, literal.ast.elements);
        // `.{}` is a list as well as a struct.
        const literal = tree.ast.fullStructInit(&buffer, node) orelse return null;
        return if (literal.ast.fields.len == 0) &.{} else null;
    }

    /// The text of the string at `node`; null where it is no string.
    pub fn string(tree: *const Tree, node: Node) Error!?[]const u8 {
        switch (tree.ast.nodeTag(node)) {
            .string_literal, .multiline_string_literal => {},
            else => return null,
        }
        var text: std.Io.Writer.Allocating = .init(tree.a);
        // It reads a literal's text with `std.zig.string_literal`, and lowers nothing.
        const result = std.zig.ZonGen.parseStrLit(&tree.ast, node, &text.writer) catch return error.OutOfMemory;
        if (result != .success) return tree.refuse(node, "an invalid string");
        return text.written();
    }

    /// The name in the enum literal at `node` (`.name`); null where it is none.
    pub fn enumLiteral(tree: *const Tree, node: Node) Error!?[]const u8 {
        if (tree.ast.nodeTag(node) != .enum_literal) return null;
        return try tree.identifier(tree.ast.nodeMainToken(node));
    }

    /// The boolean at `node`; null where it is none.
    pub fn boolean(tree: *const Tree, node: Node) ?bool {
        if (tree.ast.nodeTag(node) != .identifier) return null;
        const written = tree.ast.tokenSlice(tree.ast.nodeMainToken(node));
        if (std.mem.eql(u8, written, "true")) return true;
        return if (std.mem.eql(u8, written, "false")) false else null;
    }

    /// The whole number at `node`; null where it is none or does not fit.
    pub fn unsigned(tree: *const Tree, node: Node) ?u64 {
        if (tree.ast.nodeTag(node) != .number_literal) return null;
        return switch (std.zig.parseNumberLiteral(tree.ast.tokenSlice(tree.ast.nodeMainToken(node)))) {
            .int => |whole| whole,
            .big_int, .float, .failure => null,
        };
    }

    /// The name the identifier at `token` spells, `@"..."` as its text.
    fn identifier(tree: *const Tree, token: Ast.TokenIndex) Error![]const u8 {
        const written = tree.ast.tokenSlice(token);
        if (!std.mem.startsWith(u8, written, "@")) return written;
        const text = std.zig.string_literal.parseAlloc(tree.a, written[1..]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidLiteral => return refuseAt(tree.a, tree.said, tree.ast.source, tree.ast.tokenStart(token), "an invalid name"),
        };
        if (text.len == 0 or std.mem.findScalar(u8, text, 0) != null) return refuseAt(tree.a, tree.said, tree.ast.source, tree.ast.tokenStart(token), "an invalid name");
        return text;
    }

    /// Refuses what is written at `node`: `what` is why.
    pub fn refuse(tree: *const Tree, node: Node, what: []const u8) Error {
        return refuseAt(tree.a, tree.said, tree.ast.source, tree.ast.tokenStart(tree.ast.firstToken(node)), what);
    }

    fn refuseAt(a: std.mem.Allocator, said: *[]const u8, source: []const u8, offset: usize, what: []const u8) Error {
        const at = std.zig.findLineColumn(source, offset);
        said.* = try a.print("{d}:{d}: error: {s}", .{ at.line + 1, at.column + 1, what });
        return error.InvalidManifest;
    }
};

/// `Tree.init` and its root's fields, for a reader that says only whether the text is a manifest.
pub const Manifest = struct {
    tree: Tree,
    fields: []const Tree.Field,

    pub fn init(a: std.mem.Allocator, text: []const u8, said: *[]const u8) Tree.Error!Manifest {
        const tree: Tree = try .init(a, text, said);
        return .{ .tree = tree, .fields = try tree.fields(tree.root()) orelse return tree.refuse(tree.root(), "expected a struct") };
    }

    /// The value of the field `wanted`, or null.
    pub fn field(manifest: *const Manifest, wanted: []const u8) Tree.Error!?Tree.Node {
        return manifest.tree.field(manifest.fields, wanted);
    }

    /// The string of the field `wanted`, or null where the manifest has no such field.
    pub fn string(manifest: *const Manifest, wanted: []const u8) Tree.Error!?[]const u8 {
        const value = try manifest.field(wanted) orelse return null;
        return try manifest.tree.string(value) orelse manifest.tree.refuse(value, "expected a string");
    }

    /// The packages of the list `wanted`, each a name and its entry; none where the manifest has
    /// no such list.
    pub fn packages(manifest: *const Manifest, wanted: []const u8) Tree.Error![]const Tree.Field {
        const value = try manifest.field(wanted) orelse return &.{};
        return try manifest.tree.entries(value) orelse manifest.tree.refuse(value, "expected a struct of packages");
    }

    /// The strings of `.paths`, which Zig requires.
    pub fn paths(manifest: *const Manifest) Tree.Error![]const []const u8 {
        const tree = &manifest.tree;
        const value = try manifest.field("paths") orelse return tree.refuse(tree.root(), "missing required field paths");
        const items = try tree.items(value) orelse return tree.refuse(value, "expected a list of strings");
        const texts = try tree.a.alloc([]const u8, items.len);
        for (items, texts) |item, *text| text.* = try tree.string(item) orelse return tree.refuse(item, "expected a string");
        return texts;
    }
};

/// The manifest `head` with a field `.x` of `times` of `open`, each closed by `close`.
fn nested(a: std.mem.Allocator, head: []const u8, open: []const u8, times: usize, close: []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.print(a, "{s}.x = ", .{head});
    for (0..times) |_| try text.appendSlice(a, open);
    if (close.len == 0) try text.append(a, '1');
    for (0..times) |_| try text.appendSlice(a, close);
    try text.appendSlice(a, " }");
    return text.items;
}

test "a manifest is read as Zig reads it: a field preflight does not read is parsed and no more" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = ".{ .name = .p, .dependencies = .{ .@\"b-c\" = .{ .path = \"src\" } }, .paths = .{\"src\"}, ";
    for ([_]struct { []const u8, bool }{
        // A number is not read where its field is not: std's float reader takes neither of these.
        .{ head ++ ".x = 0x.P0 }", true },
        .{ head ++ ".x = 0.0_05e94 }", true },
        .{ head ++ ".x = '\xc3' }", false },
        .{ try nested(a, head, ".{", 127, "}"), true },
        .{ try nested(a, head, ".{", 128, "}"), false },
        .{ try nested(a, head, "~", 128, ""), false },
        .{ head ++ ".dependencies = .{} }", false },
        .{ head ++ ".x = 1, .x = 2 }", true },
        .{ ".{ .@\"n\\x61me\" = .p, .dependencies = .{ .@\"b\\x2dc\" = .{ .path = \"s\\x72c\" } }, .paths = .{\"s\\x72c\"} }", true },
        .{ ".{ .@\"n\\q\" = .p, .dependencies = .{}, .paths = .{\"src\"} }", false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var said: []const u8 = "";
        const read = reading(a, case[0], &said);
        if (case[1]) try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "p", "b-c", "src", "src" }), try read) else {
            try std.testing.expectError(error.InvalidManifest, read);
            try std.testing.expect(said.len != 0);
        }
    }
}

/// The name, the one dependency, its path and the one of `.paths` that `text` gives.
fn reading(a: std.mem.Allocator, text: []const u8, said: *[]const u8) ![]const []const u8 {
    const manifest: Manifest = try .init(a, text, said);
    const packages = try manifest.packages("dependencies");
    const paths = try manifest.paths();
    if (packages.len != 1 or paths.len != 1) return error.TestUnexpectedResult;
    const entry = (try manifest.tree.fields(packages[0].value)).?; // safe: one, as checked
    return a.dupe([]const u8, &.{
        (try manifest.tree.enumLiteral((try manifest.field("name")).?)).?,
        packages[0].name, // safe: one, as checked
        (try manifest.tree.string((try manifest.tree.field(entry, "path")).?)).?,
        paths[0], // safe: one, as checked
    });
}

test "what is wrong with a manifest is said where it is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ ".{ .paths = 1 }", "1:13: error: expected a list of strings" },
        .{ ".{ .paths = .{ \"src\", 1 } }", "1:23: error: expected a string" },
        .{ ".{ .name = .a }", "1:1: error: missing required field paths" },
        .{ ".{\n .paths = .{\"\"},\n .paths = .{\"\"} }", "3:11: error: a field given twice" },
        .{ "1", "1:1: error: expected a struct" },
        .{ "\xc3", " not UTF-8" },
    }) |case| {
        var said: []const u8 = "";
        const found = if (Manifest.init(arena.allocator(), case[0], &said)) |manifest| manifest.paths() else |err| err;
        try std.testing.expectError(error.InvalidManifest, found);
        try std.testing.expectEqualStrings(case[1], said);
    }
}
