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
//! by the name given it) refuses as it does, and is left unnamed too. Read lexically, from each module's
//! root file and the files it imports by path, and named as `@typeName` names a container (Zig
//! 0.17): the file's path from its module root's directory, dotted, without `.zig`
//! (`src/secret/value.zig` of a module rooted at `src/root.zig` is `secret.value`), then each
//! container declaration's name, then the declaration's.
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
    var s: Scan = .{ .a = a, .io = io, .dir = .of(dir), .imports = imports };
    // A module's root file is named by its own name, as `@typeName` names it.
    const names = try a.alloc([]const u8, roots.len);
    for (roots, names) |root, *name| name.* = try dotted(a, path.basename(root));
    s.roots = names;
    for (roots, 0..) |root, module| {
        const base = path.dirname(root) orelse ".";
        try s.file(base, try path.resolveAllocPosix(a, &.{path.basename(root)}), module);
    }
    // An alias of a refusing declaration refuses where it does, however many aliases lead there.
    var refusing: std.StringHashMapUnmanaged(void) = .empty;
    for (s.names.items) |name| try refusing.put(a, name, {});
    for (s.aliases.keys()) |name| if (!refusing.contains(name) and try s.leads(name, &refusing)) try s.names.append(a, name);
    return .{ .names = s.names.items, .files = s.files.items };
}

/// A container's names: its full name, its members and the container it is written in.
const Names = struct {
    prefix: []const u8,
    members: []const Ast.Node.Index,
    outer: ?*const Names = null,
    /// The directory of its file, from its module root's.
    here: []const u8,
    /// The index of the root whose module holds its file.
    module: usize,
};

const Scan = struct {
    a: std.mem.Allocator,
    io: std.Io,
    /// The caller's: the scan reads through it and never closes it.
    dir: aegis.own.Unowned(std.Io.Dir),
    imports: []const Import,
    /// Each module's root file, by its full name.
    roots: []const []const u8 = &.{},
    names: std.ArrayList([]const u8) = .empty,
    /// Each declaration whose value names another, or a file (`pub const pipe =
    /// close_on_exec.pipe`), and what it names, each by its full name.
    aliases: std.array_hash_map.String([]const u8) = .empty,
    files: std.ArrayList([]const u8) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    /// `relative`, a path from the module root's directory `base` with `/` separators.
    /// `module`, the index of the root whose module holds it.
    fn file(s: *Scan, base: []const u8, relative: []const u8, module: usize) !void {
        // Out of its module's directory, an import is a compile error of its own.
        if (std.mem.startsWith(u8, relative, "..") or !std.mem.endsWith(u8, relative, ".zig")) return;
        // `/` on every system, as `relative` has: one file has one name, and a depfile reads `\`
        // before a space or a `#` as their escape.
        const full = try s.a.print("{s}/{s}", .{ base, relative });
        const entry = try s.seen.getOrPut(s.a, full);
        if (entry.found_existing) return;
        const bytes = seam.packageFile(s.io, s.dir.get(), full, s.a) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.IsDir => return,
            else => return err,
        };
        try s.files.append(s.a, full);
        const tree = try Ast.parse(s.a, try s.a.dupeSentinel(u8, bytes, 0), .{});
        const here = path.dirnamePosix(relative) orelse ".";
        try s.container(&tree, &.{ .prefix = try dotted(s.a, relative), .members = tree.rootDecls(), .here = here, .module = module });
        for (0..tree.nodes.len) |index| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
            const imported = importPath(&tree, node) orelse continue;
            const literal = std.zig.string_literal.parseAlloc(s.a, imported) catch |err| switch (err) {
                // An import whose path is no valid string literal is the compiler's error.
                error.InvalidLiteral => continue,
                error.OutOfMemory => return error.OutOfMemory,
            };
            try s.file(base, try path.resolveAllocPosix(s.a, &.{ here, literal }), module);
        }
    }

    fn container(s: *Scan, tree: *const Ast, names: *const Names) !void {
        const prefix = names.prefix;
        for (names.members) |member| {
            if (tree.nodeTag(member) == .fn_decl) {
                var buffer: [1]Ast.Node.Index = undefined;
                const name = (tree.fullFnProto(&buffer, member) orelse continue).name_token orelse continue;
                _, const body = tree.nodeData(member).node_and_node;
                if (refuses(tree, body)) try s.names.append(s.a, try std.mem.concat(s.a, u8, &.{ prefix, ".", tree.tokenSlice(name) }));
                continue;
            }
            const declaration = tree.fullVarDecl(member) orelse continue;
            const value = declaration.ast.init_node.unwrap() orelse continue;
            const name = try std.mem.concat(s.a, u8, &.{ prefix, ".", tree.tokenSlice(declaration.ast.mut_token + 1) });
            if (compileError(tree, value) or refusesSome(tree, value)) {
                try s.names.append(s.a, name);
                continue;
            }
            if (try s.named(tree, value, names)) |target| try s.aliases.put(s.a, name, target);
            var buffer: [2]Ast.Node.Index = undefined;
            if (tree.fullContainerDecl(&buffer, value)) |inner| try s.container(tree, &.{ .prefix = name, .members = inner.ast.members, .outer = names, .here = names.here, .module = names.module });
        }
    }

    /// The full name of what `node` names, where it is a name, an import, `@This()` or a chain of
    /// fields of one (`close_on_exec.pipe`, `@import("x.zig").Kept.empty`).
    fn named(s: *Scan, tree: *const Ast, node: Ast.Node.Index, names: *const Names) !?[]const u8 {
        var fields: std.ArrayList([]const u8) = .empty;
        var at = node;
        while (tree.nodeTag(at) == .field_access) {
            const object, const field = tree.nodeData(at).node_and_token;
            try fields.append(s.a, tree.tokenSlice(field));
            at = object;
        }
        const base: ?[]const u8 = if (tree.nodeTag(at) == .identifier)
            try declared(s.a, tree, tree.tokenSlice(tree.nodeMainToken(at)), names)
        else if (importPath(tree, at)) |literal|
            try s.importedFile(literal, names)
        else if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(at)), "@This"))
            names.prefix
        else
            null;
        var full: std.ArrayList(u8) = .empty;
        try full.appendSlice(s.a, base orelse return null);
        var index = fields.items.len;
        while (index > 0) {
            index -= 1;
            try full.print(s.a, ".{s}", .{fields.items[index]});
        }
        return full.items;
    }

    /// The full name of the file an import of `literal`, a string literal, names: one by its path,
    /// or a module's root by the name the build's import table gives it. Null for any other, as
    /// `std`'s.
    fn importedFile(s: *Scan, literal: []const u8, names: *const Names) !?[]const u8 {
        const import = std.zig.string_literal.parseAlloc(s.a, literal) catch |err| switch (err) {
            // An import whose path is no valid string literal is the compiler's error.
            error.InvalidLiteral => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (!std.mem.endsWith(u8, import, ".zig")) {
            for (s.imports) |each| if (each.importer == names.module and std.mem.eql(u8, each.name, import)) return s.roots[each.imported];
            return null;
        }
        const target = try path.resolveAllocPosix(s.a, &.{ names.here, import });
        return if (std.mem.startsWith(u8, target, "..")) null else try dotted(s.a, target);
    }

    /// Whether `name` leads to one of `refusing` by the aliases, its own or that of a container
    /// or file it is named through. One that names itself or what is under its own name
    /// (`foo.zig`'s `pub const bar = @import("foo/bar.zig")` is `foo.bar`, the file's name) is
    /// not followed from a name its target holds already.
    fn leads(s: *Scan, name: []const u8, refusing: *const std.StringHashMapUnmanaged(void)) !bool {
        var at = name;
        // Each turn follows an alias: more of them than these go round.
        for (0..s.aliases.count() + name.len) |_| {
            if (refusing.contains(at)) return true;
            var end = at.len;
            at = while (true) {
                if (s.aliases.get(at[0..end])) |target| {
                    if (!isIn(target, at[0..end]) or !isIn(at, target)) break try std.mem.concat(s.a, u8, &.{ target, at[end..] });
                }
                end = std.mem.findScalarLast(u8, at[0..end], '.') orelse return false;
            };
        }
        return false;
    }
};

/// Whether the full name `name` is `container`'s or that of a declaration in it.
fn isIn(name: []const u8, container: []const u8) bool {
    return std.mem.startsWith(u8, name, container) and (name.len == container.len or name[container.len] == '.');
}

/// `relative`, a file's path from its module root's directory, as `@typeName` names the file:
/// dotted, without `.zig`.
fn dotted(a: std.mem.Allocator, relative: []const u8) ![]const u8 {
    const prefix = try a.dupe(u8, relative[0 .. relative.len - ".zig".len]);
    std.mem.replaceScalar(u8, prefix, '/', '.');
    return prefix;
}

/// The full name of the declaration `name` is where `names` is in scope: the innermost
/// container's that has one. Null where none does.
fn declared(a: std.mem.Allocator, tree: *const Ast, name: []const u8, names: *const Names) !?[]const u8 {
    var scope: ?*const Names = names;
    while (scope) |at| : (scope = at.outer) {
        for (at.members) |member| {
            var buffer: [1]Ast.Node.Index = undefined;
            const token = if (tree.fullVarDecl(member)) |declaration|
                declaration.ast.mut_token + 1
            else if (tree.fullFnProto(&buffer, member)) |function|
                function.name_token orelse continue
            else
                continue;
            if (std.mem.eql(u8, tree.tokenSlice(token), name)) return try a.print("{s}.{s}", .{ at.prefix, name });
        }
    }
    return null;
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

test "an alias of its own name, or of a file under it, is not followed from a name in that file" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: Scan = .{ .a = a, .io = std.testing.io, .dir = .of(std.Io.Dir.cwd()), .imports = &.{} };
    // foo.zig's `bar` is foo/bar.zig, whose name is the alias's own; its `baz` is foo/baz/baz.zig.
    try s.aliases.put(a, "foo.bar", "foo.bar");
    try s.aliases.put(a, "foo.baz", "foo.baz.baz");
    // Its `Self` is foo.zig itself, which holds the name `Self` is reached by.
    try s.aliases.put(a, "foo.Self", "foo");
    var refusing: std.StringHashMapUnmanaged(void) = .empty;
    try refusing.put(a, "foo.no", {});
    try refusing.put(a, "foo.baz.baz.no", {});
    try std.testing.expect(try s.leads("foo.Self.no", &refusing));
    try std.testing.expect(try s.leads("foo.baz.no", &refusing));
    // Each turn that follows an alias makes a name: these follow none.
    s.a = std.testing.failing_allocator;
    try std.testing.expect(!try s.leads("foo.bar", &refusing));
    try std.testing.expect(!try s.leads("foo.bar.kept", &refusing));
    try std.testing.expect(!try s.leads("foo.baz.baz.kept", &refusing));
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
