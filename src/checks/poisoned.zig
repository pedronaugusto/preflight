//! The declarations the generated API root (src/compiled.zig) leaves unnamed: one whose value
//! is a bare `@compileError`, a constant initialized by one or a function whose body is one
//! (`_ = x;` discards aside), and a constant a target conditional initializes with one in a
//! branch (`pub const waitTree = if (supported) waitTreeImpl else @compileError("...")`, its
//! mirror, or a `switch` with such a prong). Such a declaration exists to refuse its use (aegis's
//! `Choice.format`, a function some targets do not have), and naming it fails the root's compile
//! where it refuses. A lexical read cannot tell which targets take the branch, so a conditional
//! one is left unnamed on every target: the targets it serves compile it through their tests. A
//! declaration that names a refusing one (`pub const pipe = close_on_exec.pipe`, or an alias of
//! that alias, through a file imported by path or a module by its name, where the import stands or
//! by the name given it, or through a conditional between files of which one refuses) refuses as
//! it does, and is left unnamed too. Read lexically, from each module's
//! root file and the files it imports by path, and named as `@typeName` names a container (Zig
//! 0.17): the file's path from its module root's directory, dotted, without `.zig`
//! (`src/secret/value.zig` of a module rooted at `src/root.zig` is `secret.value`), then each
//! container declaration's name, then the declaration's. A name says no more than that: the file
//! `archive/archive.zig` and `archive.zig`'s own `archive` are both `archive.archive`. So a value is
//! followed from declaration to declaration, each once, never by its name.
const std = @import("std");
const aegis = @import("aegis");
const seam = @import("input.zig");
const Ast = std.zig.Ast;
const path = std.Io.Dir.path;

pub const Found = struct {
    /// Each refusing declaration's full name, in the order read.
    names: []const []const u8,
    /// Each file read, as `dir` opened it: the generated root depends on each.
    files: []const []const u8,
};

/// A module's import of another by name: the root at `importer` imports the one at `imported`
/// (indices into the roots) as `name`, as the build's import table says.
pub const Import = struct { importer: usize, imported: usize, name: []const u8 };

/// `I:J:NAME` (`--import`), each index one of `roots`'; null where `text` is not one.
pub fn parseImport(text: []const u8, roots: usize) ?Import {
    var parts = std.mem.splitScalar(u8, text, ':');
    const importer = std.fmt.parseUnsigned(usize, parts.first(), 10) catch return null;
    const imported = std.fmt.parseUnsigned(usize, parts.next() orelse return null, 10) catch return null;
    const name = parts.rest();
    if (importer >= roots or imported >= roots or name.len == 0) return null;
    return .{ .importer = importer, .imported = imported, .name = name };
}

/// The refusing declarations of the modules rooted at `roots` (paths `dir` opens), each module
/// its root file and every file reached from it by `@import("<path>.zig")`, a module's imports of
/// others by name as `imports` gives them. A file that does not open is the compiler's to report,
/// and left out.
pub fn scan(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, roots: []const []const u8, imports: []const Import) !Found {
    const paths = try a.alloc([]const u8, roots.len);
    for (roots, paths) |root, *each| each.* = try inModule(a, path.dirname(root) orelse ".", path.basename(root));
    var s: Scan = .{ .a = a, .io = io, .dir = .of(dir), .imports = imports, .roots = paths };
    for (roots, 0..) |root, module| {
        try s.file(path.dirname(root) orelse ".", try path.resolveAllocPosix(a, &.{path.basename(root)}), module);
    }
    // An alias of a refusing declaration refuses where it does, however many aliases lead there.
    for (s.aliases.items) |alias| if (try s.reached(alias) == .refuses) try s.names.put(a, alias.name, {});
    return .{ .names = s.names.keys(), .files = s.files.items };
}

/// The path `dir` opens `relative` by, a path from the module root's directory `base`: `/` on every
/// system, so one file has one path, and a depfile reads `\` before a space or a `#` as their escape.
fn inModule(a: std.mem.Allocator, base: []const u8, relative: []const u8) std.mem.Allocator.Error![]const u8 {
    return a.print("{s}/{s}", .{ base, try path.resolveAllocPosix(a, &.{relative}) });
}

/// A file read: where its imports lead from.
const File = struct {
    tree: Ast,
    /// Its module root's directory, and its own from there.
    base: []const u8,
    here: []const u8,
    /// The index of the root whose module holds it.
    module: usize,
};

/// A container read: a file, or one a declaration's value writes.
const Container = struct {
    /// Its full name, as `@typeName` names it.
    name: []const u8,
    file: *const File,
    /// The container it is written in.
    outer: ?*const Container = null,
    declarations: std.array_hash_map.String(*Declaration) = .empty,
};

const Declaration = struct {
    /// Its full name.
    name: []const u8,
    value: Value,

    const Value = union(enum) {
        /// Its value as written in `in`, which no one asked for yet.
        written: struct { node: Ast.Node.Index, in: *const Container },
        /// Its value is being followed now.
        following,
        reached: Reached,
    };
};

/// What a value is once every name in it is followed: containers, one but where a conditional
/// chooses between several, each once.
const Reached = union(enum) { refuses, containers: []const *const Container, other };

const Scan = struct {
    a: std.mem.Allocator,
    io: std.Io,
    /// The caller's: the scan reads through it and never closes it.
    dir: aegis.own.Unowned(std.Io.Dir),
    imports: []const Import,
    /// Each module's root file, by its path (`inModule`).
    roots: []const []const u8,
    names: std.array_hash_map.String(void) = .empty,
    /// Each declaration that may name another, in the order read.
    aliases: std.ArrayList(*Declaration) = .empty,
    files: std.ArrayList([]const u8) = .empty,
    /// Each file's container, by its path; null for one that does not open.
    containers: std.StringHashMapUnmanaged(?*const Container) = .empty,

    /// `relative`, a resolved path from the module root's directory `base` with `/` separators.
    /// `module`, the index of the root whose module holds it.
    fn file(s: *Scan, base: []const u8, relative: []const u8, module: usize) !void {
        // Out of its module's directory, an import is a compile error of its own.
        if (std.mem.startsWith(u8, relative, "..") or !std.mem.endsWith(u8, relative, ".zig")) return;
        const full = try inModule(s.a, base, relative);
        const entry = try s.containers.getOrPut(s.a, full);
        if (entry.found_existing) return;
        entry.value_ptr.* = null;
        const bytes = seam.packageFile(s.io, s.dir.get(), full, s.a) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.IsDir => return,
            else => return err,
        };
        try s.files.append(s.a, full);
        const read = try s.a.create(File);
        read.* = .{ .tree = try Ast.parse(s.a, try s.a.dupeSentinel(u8, bytes, 0), .{}), .base = base, .here = path.dirnamePosix(relative) orelse ".", .module = module };
        const tree = &read.tree;
        try s.containers.put(s.a, full, try s.container(read, null, try dotted(s.a, relative), tree.rootDecls()));
        for (0..tree.nodes.len) |index| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
            const literal = importPath(tree, node) orelse continue;
            try s.file(base, try path.resolveAllocPosix(s.a, &.{ read.here, try s.text(literal) orelse continue }), module);
        }
    }

    /// The container named `name` whose members are `members`, each declaration of it read.
    fn container(s: *Scan, in: *const File, outer: ?*const Container, name: []const u8, members: []const Ast.Node.Index) std.mem.Allocator.Error!*const Container {
        const tree = &in.tree;
        const made = try s.a.create(Container);
        made.* = .{ .name = name, .file = in, .outer = outer };
        for (members) |member| {
            var prototype: [1]Ast.Node.Index = undefined;
            const token = if (tree.fullVarDecl(member)) |variable|
                variable.ast.mut_token + 1
            else if (tree.fullFnProto(&prototype, member)) |function|
                function.name_token orelse continue
            else
                continue;
            const declaration = try s.a.create(Declaration);
            const own = try s.identifier(tree, token);
            declaration.* = .{ .name = try std.mem.concat(s.a, u8, &.{ name, ".", own }), .value = .{ .reached = .other } };
            try made.declarations.put(s.a, own, declaration);
            var buffer: [2]Ast.Node.Index = undefined;
            const refusing = if (tree.fullVarDecl(member)) |variable| refusing: {
                const value = variable.ast.init_node.unwrap() orelse continue;
                if (compileError(tree, value) or refusesSome(tree, value)) break :refusing true;
                if (tree.fullContainerDecl(&buffer, value)) |inner| {
                    declaration.value = .{ .reached = try s.one(try s.container(in, made, declaration.name, inner.ast.members)) };
                    continue;
                }
                declaration.value = .{ .written = .{ .node = value, .in = made } };
                try s.aliases.append(s.a, declaration);
                break :refusing false;
            } else tree.nodeTag(member) == .fn_decl and refuses(tree, tree.nodeData(member).node_and_node[1]);
            if (!refusing) continue;
            declaration.value = .{ .reached = .refuses };
            try s.names.put(s.a, declaration.name, {});
        }
        return made;
    }

    /// What `declaration`'s value is. Followed once: one whose value leads back to it is the
    /// compiler's error, and is nothing here.
    fn reached(s: *Scan, declaration: *Declaration) std.mem.Allocator.Error!Reached {
        const written = switch (declaration.value) {
            .reached => |known| return known,
            .following => return .other,
            .written => |written| written,
        };
        declaration.value = .following;
        const found = try s.named(written.in, written.node);
        declaration.value = .{ .reached = found };
        return found;
    }

    fn one(s: *Scan, only: *const Container) std.mem.Allocator.Error!Reached {
        return .{ .containers = try s.a.dupe(*const Container, &.{only}) };
    }

    /// What is `first` on one target and `second` on another: it refuses where either does.
    fn either(s: *Scan, first: Reached, second: Reached) std.mem.Allocator.Error!Reached {
        if (first == .refuses or second == .refuses) return .refuses;
        if (first == .other) return second;
        if (second == .other) return first;
        var all: std.ArrayList(*const Container) = .empty;
        try all.appendSlice(s.a, first.containers);
        for (second.containers) |each| if (std.mem.findScalar(*const Container, all.items, each) == null) try all.append(s.a, each);
        return .{ .containers = all.items };
    }

    /// What `node`, written in `in`, names, where it is a name, an import, `@This()`, a chain of
    /// fields of one (`close_on_exec.pipe`, `@import("x.zig").Kept.empty`), or a conditional
    /// between such: what each branch names, since a lexical read cannot tell which is taken.
    fn named(s: *Scan, in: *const Container, node: Ast.Node.Index) std.mem.Allocator.Error!Reached {
        const tree = &in.file.tree;
        if (tree.nodeTag(node) == .field_access) {
            const object, const field = tree.nodeData(node).node_and_token;
            const of = try s.named(in, object);
            // What is named through a refusing declaration refuses with it.
            if (of != .containers) return of;
            var found: Reached = .other;
            for (of.containers) |each| {
                found = try s.either(found, try s.reached(each.declarations.get(try s.identifier(tree, field)) orelse continue));
            }
            return found;
        }
        if (tree.nodeTag(node) == .grouped_expression) return s.named(in, tree.nodeData(node).node_and_token[0]);
        if (tree.fullIf(node)) |branch| {
            const then = try s.named(in, branch.ast.then_expr);
            return s.either(then, if (branch.ast.else_expr.unwrap()) |other| try s.named(in, other) else .other);
        }
        if (tree.fullSwitch(node)) |choice| {
            var found: Reached = .other;
            for (choice.ast.cases) |case| {
                const prong = tree.fullSwitchCase(case) orelse continue;
                found = try s.either(found, try s.named(in, prong.ast.target_expr));
            }
            return found;
        }
        const token = tree.tokenSlice(tree.nodeMainToken(node));
        if (tree.nodeTag(node) == .identifier) {
            // The innermost container's that has one.
            const name = try s.identifier(tree, tree.nodeMainToken(node));
            var scope: ?*const Container = in;
            while (scope) |at| : (scope = at.outer) if (at.declarations.get(name)) |declaration| return s.reached(declaration);
            return .other;
        }
        if (importPath(tree, node)) |literal| return if (try s.imported(in.file, literal)) |found| try s.one(found) else .other;
        return if (std.mem.eql(u8, token, "@This")) try s.one(in) else .other;
    }

    /// The file an import of `literal` in `from` names: one by its path, or a module's root by the
    /// name the build's import table gives it. Null for any other, as `std`'s.
    fn imported(s: *Scan, from: *const File, literal: []const u8) std.mem.Allocator.Error!?*const Container {
        const import = try s.text(literal) orelse return null;
        if (std.mem.endsWith(u8, import, ".zig")) {
            const relative = try path.resolveAllocPosix(s.a, &.{ from.here, import });
            return s.containers.get(try inModule(s.a, from.base, relative)) orelse null;
        }
        for (s.imports) |each| if (each.importer == from.module and std.mem.eql(u8, each.name, import)) return s.containers.get(s.roots[each.imported]) orelse null;
        return null;
    }

    /// The name the identifier at `token` spells, as `@typeName` and the generated root have it:
    /// the text of an `@"..."`.
    fn identifier(s: *Scan, tree: *const Ast, token: Ast.TokenIndex) std.mem.Allocator.Error![]const u8 {
        const written = tree.tokenSlice(token);
        return if (std.mem.startsWith(u8, written, "@\"")) try s.text(written[1..]) orelse written else written;
    }

    /// The text of `literal`, a string literal, null where it is no valid one: the compiler's error.
    fn text(s: *Scan, literal: []const u8) std.mem.Allocator.Error!?[]const u8 {
        return std.zig.string_literal.parseAlloc(s.a, literal) catch |err| switch (err) {
            error.InvalidLiteral => null,
            error.OutOfMemory => error.OutOfMemory,
        };
    }
};

/// `relative`, a file's path from its module root's directory, as `@typeName` names the file:
/// dotted, without `.zig`.
fn dotted(a: std.mem.Allocator, relative: []const u8) std.mem.Allocator.Error![]const u8 {
    const prefix = try a.dupe(u8, relative[0 .. relative.len - ".zig".len]);
    std.mem.replaceScalar(u8, prefix, '/', '.');
    return prefix;
}

/// Whether the block `body` is a bare `@compileError`, its parameters discarded or not.
fn refuses(tree: *const Ast, body: Ast.Node.Index) bool {
    var buffer: [2]Ast.Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, body) orelse return false;
    var errors: usize = 0;
    for (statements) |statement| {
        if (compileError(tree, statement)) {
            errors += 1;
        } else if (!discard(tree, statement)) return false;
    }
    return errors == 1;
}

/// Whether `node` is a conditional one of whose branches is a bare `@compileError`: `if (c) x
/// else @compileError(..)`, its mirror, an `else if` chain holding one, or a `switch` with such
/// a prong.
fn refusesSome(tree: *const Ast, node: Ast.Node.Index) bool {
    if (tree.fullIf(node)) |branch| {
        if (compileError(tree, branch.ast.then_expr)) return true;
        const other = branch.ast.else_expr.unwrap() orelse return false;
        return compileError(tree, other) or refusesSome(tree, other);
    }
    if (tree.fullSwitch(node)) |choice| for (choice.ast.cases) |case| {
        const prong = tree.fullSwitchCase(case) orelse continue;
        if (compileError(tree, prong.ast.target_expr)) return true;
    };
    return false;
}

fn compileError(tree: *const Ast, node: Ast.Node.Index) bool {
    var buffer: [2]Ast.Node.Index = undefined;
    _ = tree.builtinCallParams(&buffer, node) orelse return false;
    return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@compileError");
}

/// `_ = x;`
fn discard(tree: *const Ast, node: Ast.Node.Index) bool {
    if (tree.nodeTag(node) != .assign) return false;
    const target, _ = tree.nodeData(node).node_and_node;
    return tree.nodeTag(target) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(target)), "_");
}

/// The string literal token of `@import("<x>")`, quotes and all.
fn importPath(tree: *const Ast, node: Ast.Node.Index) ?[]const u8 {
    var buffer: [2]Ast.Node.Index = undefined;
    const parameters = tree.builtinCallParams(&buffer, node) orelse return null;
    if (parameters.len != 1 or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) return null;
    if (tree.nodeTag(parameters[0]) != .string_literal) return null;
    return tree.tokenSlice(tree.nodeMainToken(parameters[0]));
}

/// The generated root's list: `pub const names`, each a full declaration name.
pub fn render(a: std.mem.Allocator, names: []const []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll("//! The declarations whose value is a bare @compileError, which the API root leaves unnamed (preflight poisoned).\npub const names = [_][]const u8{\n");
    for (names) |name| try w.print("    \"{f}\",\n", .{std.zig.fmtString(name)});
    try w.writeAll("};\n");
    return out.written();
}

/// A Makefile dependency rule: `target`'s prerequisites `files`, each space escaped.
pub fn depfile(a: std.mem.Allocator, target: []const u8, files: []const []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try escaped(w, target);
    try w.writeByte(':');
    for (files) |each| {
        try w.writeAll(" \\\n  ");
        try escaped(w, each);
    }
    try w.writeByte('\n');
    return out.written();
}

fn escaped(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |byte| {
        if (byte == ' ' or byte == '#') try w.writeByte('\\');
        if (byte == '$') try w.writeByte('$');
        try w.writeByte(byte);
    }
}

test "a refusing declaration written @\"...\" is listed by the name it spells, and followed by it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "root.zig", .data =
        \\pub const @"async" = @compileError("removed: use spawn");
        \\pub const old = @This().@"async";
        \\pub const @"Old Names" = struct { pub const Kept = @compileError("no"); };
        \\
    });
    const found = try scan(a, std.testing.io, tmp.dir, &.{"root.zig"}, &.{});
    try std.testing.expectEqual(3, found.names.len);
    for ([_][]const u8{ "root.async", "root.Old Names.Kept", "root.old" }) |name| {
        for (found.names) |each| {
            if (std.mem.eql(u8, each, name)) break;
        } else {
            std.debug.print("{s} is not listed\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
}

test "a declaration whose value is a bare @compileError, named as @typeName names its container" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "src/secret");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/root.zig", .data =
        \\pub const value = @import("secret/value.zig");
        \\pub const again = @import("./secret/value.zig");
        \\pub const missing = @import("gone.zig");
        \\pub const outside = @import("../out.zig");
        \\pub const std = @import("std");
        \\pub const Refused = @compileError("no");
        \\pub const off_windows = if (@import("builtin").os.tag == .windows) @compileError("no") else Kept.empty;
        \\pub const on_linux = if (@import("builtin").os.tag == .linux) Kept.empty else @compileError("no");
        \\pub const chained = if (@import("builtin").os.tag == .linux) Kept.empty else if (@import("builtin").os.tag == .macos) Kept.empty else @compileError("no");
        \\pub const by_arch = switch (@import("builtin").cpu.arch) {
        \\    .x86_64, .aarch64 => Kept.empty,
        \\    else => @compileError("no"),
        \\};
        \\pub const either = if (@import("builtin").os.tag == .windows) Kept.two else Kept.empty;
        \\pub const Kept = struct {
        \\    pub const Deeper = union { pub const refused = @compileError("deeper"); a: u8 };
        \\    pub fn checked(x: u8) void { if (x == 0) @compileError("conditional"); }
        \\    pub fn two() void { @compileError("one"); @compileError("two"); }
        \\    pub fn empty() void {}
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/secret/value.zig", .data =
        \\pub const Choice = struct {
        \\    bit: u1,
        \\    pub fn format(_: Choice, w: *anyopaque) !void {
        \\        _ = w;
        \\        @compileError("ChoiceNotFormattable");
        \\    }
        \\    pub fn real(self: Choice) u1 { return self.bit; }
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "out.zig", .data = "pub const x = @compileError(\"outside\");\n" });
    const found = try scan(a, io, tmp.dir, &.{"src/root.zig"}, &.{});
    try std.testing.expectEqual(7, found.names.len);
    try std.testing.expectEqualStrings("root.Refused", found.names[0]);
    // A conditional with a refusing branch, however it is written; one whose branches both
    // give a value is named.
    try std.testing.expectEqualStrings("root.off_windows", found.names[1]);
    try std.testing.expectEqualStrings("root.on_linux", found.names[2]);
    try std.testing.expectEqualStrings("root.chained", found.names[3]);
    try std.testing.expectEqualStrings("root.by_arch", found.names[4]);
    try std.testing.expectEqualStrings("root.Kept.Deeper.refused", found.names[5]);
    try std.testing.expectEqualStrings("secret.value.Choice.format", found.names[6]);
    // Each file once, the missing one and the one out of the module's directory unread.
    try std.testing.expectEqual(2, found.files.len);
    try std.testing.expectEqualStrings("src/root.zig", found.files[0]);
    try std.testing.expectEqualStrings("src/secret/value.zig", found.files[1]);
    try std.testing.expectEqualStrings(
        \\//! The declarations whose value is a bare @compileError, which the API root leaves unnamed (preflight poisoned).
        \\pub const names = [_][]const u8{
        \\    "root.Refused",
        \\    "root.off_windows",
        \\    "root.on_linux",
        \\    "root.chained",
        \\    "root.by_arch",
        \\    "root.Kept.Deeper.refused",
        \\    "secret.value.Choice.format",
        \\};
        \\
    , try render(a, found.names));
    try std.testing.expectEqualStrings("out\\ dir/p.zig: \\\n  /a\\ b/root.zig \\\n  /c/$$x.zig\n", try depfile(a, "out dir/p.zig", &.{ "/a b/root.zig", "/c/$x.zig" }));
}

test "a declaration that names a refusing one refuses as it does, through any number of aliases, files and modules" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "src/sys");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/root.zig", .data =
        \\const tty = @import("lib.tty");
        \\pub const setWinSize = tty.setWinSize;
        \\pub const pipe = tty.pipe;
        \\pub const size = tty.Size.of;
        \\pub const portable = tty.portable;
        \\pub const kept = held;
        \\const held = @compileError("no");
        \\pub const through = tty.sys.pipe;
        \\const Sized = tty.Size;
        \\pub const sized = Sized.also;
        \\pub const again = @import("lib.tty").portable;
        \\pub const round = round_again;
        \\pub const round_again = round;
        \\pub const std_alias = std.mem.Allocator;
        \\const std = @import("std");
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/tty.zig", .data =
        \\const close_on_exec = @import("sys/close_on_exec.zig");
        \\pub const pipe = close_on_exec.pipe;
        \\pub const inline_pipe = @import("sys/close_on_exec.zig").pipe;
        \\pub const sys = @import("sys/close_on_exec.zig");
        \\pub const setWinSize = if (@import("builtin").os.tag == .windows) @compileError("no") else impl;
        \\fn impl() void {}
        \\pub fn portable() void {}
        \\pub const Size = struct {
        \\    pub const of = @compileError("no");
        \\    pub const also = of;
        \\    pub const here = @This().of;
        \\    pub const other = portable;
        \\};
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/sys/close_on_exec.zig", .data = "pub const pipe = if (@import(\"builtin\").os.tag == .windows) @compileError(\"no\") else impl;\nfn impl() void {}\n" });
    // The root imports tty as a module of its own, by name, and tty imports close_on_exec by path.
    const found = try scan(a, io, tmp.dir, &.{ "src/root.zig", "src/tty.zig" }, &.{.{ .importer = 0, .imported = 1, .name = "lib.tty" }});
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    for (found.names) |name| try listed.put(a, name, {});
    // The refusing declarations, and each alias of one, however far from it: the root's
    // `pipe` names tty's, which names close_on_exec's. One is named through the import itself,
    // beside its alias in a container of its own, or through a file or container another names.
    const refusing = [_][]const u8{ "root.held", "tty.setWinSize", "tty.Size.of", "sys.close_on_exec.pipe", "root.setWinSize", "root.size", "root.kept", "tty.pipe", "root.pipe", "tty.inline_pipe", "tty.Size.also", "tty.Size.here", "root.through", "root.sized" };
    for (refusing) |name| {
        if (!listed.contains(name)) {
            std.debug.print("not listed: {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
    // An alias of what does not refuse is named.
    try std.testing.expectEqual(refusing.len, found.names.len);
}

test "a name a file and a declaration share is each one's own, and aliases that lead round end" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "src/archive/zip");
    // `archive` here and archive/archive.zig are both `archive.archive`; `zip` is the file
    // archive/zip.zig, whose name is the alias's own; `rar` is a file under its own name.
    var text: std.Io.Writer.Allocating = .init(a);
    try text.writer.writeAll(
        \\const archive_mod = @import("archive/archive.zig");
        \\pub const archive = archive_mod.archive;
        \\pub const zip = @import("archive/zip.zig");
        \\pub const rar = @import("archive/zip/rar.zig").rar;
        \\pub const Self = @This();
        \\pub const kept = archive.open;
        \\pub const refused = archive.shut;
        \\pub const file_refused = archive_mod.open;
        \\pub const file_kept = archive_mod.shut;
        \\pub const through_self = Self.Self.refused;
        \\pub const through_zip = zip.no;
        \\pub const through_rar = rar.no;
        \\pub const within = Off.limit;
        \\pub const Off = if (@import("builtin").os.tag == .windows) @compileError("no") else struct {};
        \\pub const itself = itself;
        \\pub const one = two.x;
        \\pub const two = one.y;
        \\pub const far = zip.back.x;
        \\
    );
    // Many aliases of what is named so: each is followed once, whatever the number.
    for (0..4000) |index| try text.writer.print("pub const e{d} = archive_mod.Error;\n", .{index});
    try tmp.dir.writeFile(io, .{ .sub_path = "src/archive.zig", .data = text.written() });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/archive/archive.zig", .data =
        \\pub const Error = error{Damaged};
        \\pub const open = @compileError("no");
        \\pub fn shut() void {}
        \\pub const archive = struct {
        \\    pub fn open() void {}
        \\    pub const shut = @compileError("no");
        \\};
        \\
    });
    // Its `back` is the file that names it, whose `far` leads here again.
    try tmp.dir.writeFile(io, .{ .sub_path = "src/archive/zip.zig", .data = "pub const no = @compileError(\"no\");\npub const back = @import(\"../archive.zig\").far;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/archive/zip/rar.zig", .data = "pub const rar = struct {\n    pub const no = @compileError(\"no\");\n};\n" });
    const found = try scan(a, io, tmp.dir, &.{"src/archive.zig"}, &.{});
    const refusing = [_][]const u8{
        "archive.Off",     "archive.archive.open", "archive.archive.archive.shut", "archive.zip.no",      "archive.zip.rar.rar.no",
        "archive.refused", "archive.file_refused", "archive.through_self",         "archive.through_zip", "archive.through_rar",
        "archive.within",
    };
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    for (found.names) |name| try listed.put(a, name, {});
    for (refusing) |name| {
        if (!listed.contains(name)) {
            std.debug.print("not listed: {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectEqual(refusing.len, found.names.len);
}

test "a declaration named through a conditional refuses where a branch's does" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/root.zig", .data =
        \\const windows = @import("builtin").os.tag == .windows;
        \\const impl = if (windows) @import("win.zig") else @import("posix.zig");
        \\pub const pipe = impl.pipe;
        \\pub const open = impl.open;
        \\pub const direct = if (windows) @import("win.zig").pipe else @import("posix.zig").pipe;
        \\pub const grouped = (if (windows) @import("win.zig") else @import("posix.zig")).pipe;
        \\const by_tag = switch (@import("builtin").os.tag) {
        \\    .windows => @import("win.zig"),
        \\    .linux => if (windows) unreachable else @import("posix.zig"),
        \\    else => @import("posix.zig"),
        \\};
        \\pub const switched = by_tag.pipe;
        \\pub const switched_open = by_tag.open;
        \\pub const posix_alone = by_tag.fork;
        \\pub const round = if (windows) round_again else impl.open;
        \\pub const round_again = round;
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/win.zig", .data = "pub const pipe = @compileError(\"no\");\npub fn open() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/posix.zig", .data = "pub fn pipe() void {}\npub fn open() void {}\npub fn fork() void {}\n" });
    const found = try scan(a, io, tmp.dir, &.{"src/root.zig"}, &.{});
    const refusing = [_][]const u8{ "root.pipe", "root.direct", "root.grouped", "root.switched", "win.pipe" };
    for (refusing) |name| {
        for (found.names) |listed| {
            if (std.mem.eql(u8, listed, name)) break;
        } else {
            std.debug.print("not listed: {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expectEqual(refusing.len, found.names.len);
}

test "an import is two roots' indices and the name, which may hold a colon" {
    try std.testing.expectEqualDeep(Import{ .importer = 0, .imported = 1, .name = "lib.tty" }, parseImport("0:1:lib.tty", 2).?);
    try std.testing.expectEqualStrings("a:b", parseImport("1:0:a:b", 2).?.name);
    try std.testing.expectEqual(null, parseImport("0:2:x", 2));
    try std.testing.expectEqual(null, parseImport("0:1:", 2));
    try std.testing.expectEqual(null, parseImport("0:x", 2));
    try std.testing.expectEqual(null, parseImport("lib", 2));
}

test "a module rooted at the package's top names its files from there" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "main.zig", .data = "pub const lib = @import(\"lib/a.zig\");\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/a.zig", .data = "pub const b = @import(\"b.zig\");\npub fn no() void {\n    @compileError(\"no\");\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/b.zig", .data = "pub const A = enum { x, pub const no = @compileError(\"no\"); };\n" });
    const found = try scan(a, io, tmp.dir, &.{"main.zig"}, &.{});
    try std.testing.expectEqual(2, found.names.len);
    try std.testing.expectEqualStrings("lib.a.no", found.names[0]);
    try std.testing.expectEqualStrings("lib.b.A.no", found.names[1]);
}
