//! The `sources.tar` an exported module's API docs are read from (`pages.zig`), written here from
//! the files the module's root reaches: by `@import` of a path, and into the package's other
//! modules by the names the build imports them by. Zig's own holds, for the module and each module
//! it imports, at any depth, every `.zig` file under the directory of that module's root, under each
//! name it is imported by: relic 0.31.1's module rooted at README.md took the whole repository in,
//! `.zig-cache` and all (114 MB), each page of parley's held Zig's std, its dependencies and
//! preflight's test runner (55 MB), and a public archive held what no commit does.
//!
//! What the viewer (Zig's `lib/docs/wasm`) reads of it decides the layout:
//! - A module is a first directory's name, and its root is a file in it named `root.zig` or after
//!   it, else the first in the archive. So a root is written before any other file of its module, and
//!   no file straight in the module's directory. Zig writes the files as it finds them, in a
//!   directory named for its compile: visor 0.6.1's docs opened on `layer.zig`.
//! - `@import` finds a module by its directory's name, whichever file asks, and a file by its path
//!   from the one that asks. One it finds neither of is a constant and no link: Zig's std and the
//!   dependencies are left out, with whatever else is not the package's, a generated file among it.
//! - A file is shown where it is, once: a module imported by two names is found by the first alone.
const std = @import("std");
const hold = @import("hold");
const src = @import("../source.zig");
const seam = @import("../input.zig");
const poisoned = @import("../poisoned.zig");
const importNames = @import("../glint/assembly.zig").importNames;
const path = std.Io.Dir.path;

/// The archive's name, as the viewer's page fetches it.
pub const name = "sources.tar";

/// A module's import of another by name (`--import`), each an index into the roots.
pub const Import = poisoned.Import;
pub const parseImport = poisoned.parseImport;

/// A file as the archive holds it.
pub const Member = struct { name: []const u8, bytes: []const u8 };

/// The files git tracks under the package's directory, by path from it, `/` on every system.
pub const Tracked = std.StringHashMapUnmanaged(void);

/// What git tracks of the package. Null, with why reported, where git does not say.
pub fn tracked(c: *src.Context) !?Tracked {
    const listed = seam.run(c.a, c.io, .{ .argv = &.{ "git", "ls-files", "-z" }, .cwd = c.childCwd(), .environ_map = c.environ_map }, .listing) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => {
            c.fail("api-docs: git does not say which files it tracks ({t}), and docs publish no other", .{err});
            return null;
        },
    };
    if (listed.term != .exited or listed.term.exited != 0) {
        c.fail("api-docs: git does not say which files it tracks, and docs publish no other: {s}", .{std.mem.trim(u8, listed.stderr, " \t\r\n")});
        return null;
    }
    var files: Tracked = .empty;
    var each = std.mem.splitScalar(u8, listed.stdout, 0);
    while (each.next()) |file| if (file.len != 0) try files.put(c.a, file, {});
    return files;
}

/// The files of the docs of the module at `roots[documented]`, exported as `module`, in the
/// archive's order. `roots` are the package's own modules' root files and `imports` their imports of
/// each other. A file reached that git does not track is refused, by the module and its name.
pub fn members(c: *src.Context, files: Tracked, module: []const u8, documented: usize, roots: []const []const u8, imports: []const Import) ![]const Member {
    var walk: Walk = .{ .c = c, .module = module, .files = files, .roots = roots, .imports = imports, .names = try c.a.alloc(?[]const u8, roots.len) };
    @memset(walk.names, null);
    try walk.enter(documented, module);
    // Each module is read whole before the next, so its root is the first of its files.
    var next: usize = 0;
    while (next < walk.modules.items.len) : (next += 1) try walk.file(walk.modules.items[next], roots[walk.modules.items[next]]);
    return walk.members.items;
}

const Walk = struct {
    c: *src.Context,
    /// The module the docs are of, which a refusal names.
    module: []const u8,
    files: Tracked,
    roots: []const []const u8,
    imports: []const Import,
    /// The name each module is found by, its directory; null for one not reached.
    names: []?[]const u8,
    /// The modules reached, in order.
    modules: std.ArrayList(usize) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    members: std.ArrayList(Member) = .empty,

    /// Reaches the module at `index` by `by`. A name another module has already is the viewer's for
    /// that one, and one with a `/` is none of its names: neither adds a module.
    fn enter(w: *Walk, index: usize, by: []const u8) !void {
        if (w.names[index] != null or std.mem.findScalar(u8, by, '/') != null) return;
        for (w.names) |taken| if (taken) |other| if (std.mem.eql(u8, other, by)) return;
        w.names[index] = by;
        try w.modules.append(w.c.a, index);
    }

    /// The file `relative`, a path from the package's directory, of the module at `index`, and
    /// each it imports by path.
    fn file(w: *Walk, index: usize, relative: []const u8) !void {
        const c = w.c;
        const directory = w.names[index].?; // unreachable: `enter` named every module it added
        const under = if (path.dirnamePosix(w.roots[index]) == null) "package/" else "";
        const member = try c.a.print("{s}/{s}{s}", .{ directory, under, relative });
        if ((try w.seen.getOrPut(c.a, member)).found_existing) return;
        if (!w.files.contains(relative)) {
            c.fail("api-docs: module `{s}`: its docs would publish {s}, which git does not track", .{ w.module, relative });
            return;
        }
        const read = c.read(relative) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => {
                c.fail("api-docs: module `{s}`: {s} is not read ({t})", .{ w.module, relative, err });
                return;
            },
        };
        // The viewer shows a file with no newline at its end as empty.
        const whole = std.mem.endsWith(u8, read, "\n") or read.len == 0;
        try w.members.append(c.a, .{ .name = member, .bytes = if (whole) read else try std.mem.concat(c.a, u8, &.{ read, "\n" }) });
        for (try importNames(c.a, c.a, read)) |imported| {
            // A module's name first, as Zig resolves it.
            const named = for (w.imports) |import| {
                if (import.importer == index and std.mem.eql(u8, import.name, imported)) break import.imported;
            } else null;
            if (named) |other| {
                try w.enter(other, imported);
            } else if (std.mem.endsWith(u8, imported, ".zig")) {
                const resolved = try path.resolveAllocPosix(c.a, &.{ path.dirnamePosix(relative) orelse ".", imported });
                // Out of the package is out of the module: a compile error of its own.
                if (!std.mem.startsWith(u8, resolved, "..")) try w.file(index, resolved);
            }
        }
    }
};

/// `files` as a tar, each with no owner or time.
pub fn archive(a: std.mem.Allocator, files: []const Member) ![]const u8 {
    var tarred: std.Io.Writer.Allocating = .init(a);
    var tar: hold.tar.Writer = .init(&tarred.writer, &.{}, .{});
    for (files) |each| try tar.add(.{ .entry = .{ .name = each.name, .mode = 0o644, .uid = 0, .gid = 0 } }, each.bytes);
    try tar.finish();
    return tarred.written();
}

/// `members` of the module at `roots[0]`, their names one to a line, and what was refused.
fn reached(a: std.mem.Allocator, dir: std.Io.Dir, files: []const []const u8, module: []const u8, roots: []const []const u8, imports: []const Import) !struct { names: []const u8, said: []const u8 } {
    var listed: Tracked = .empty;
    for (files) |file| try listed.put(a, file, {});
    var held: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = std.testing.io, .dir = .of(dir), .held = &held };
    var names: std.Io.Writer.Allocating = .init(a);
    for (try members(&c, listed, module, 0, roots, imports)) |member| try names.writer.print("{s}\n", .{member.name});
    try std.testing.expectEqual(held.written().len != 0, c.errors != 0);
    return .{ .names = names.written(), .said = held.written() };
}

test "a module's docs hold its root first and the files it reaches in the package's modules, each once, and nothing else its folders hold" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    for ([_][]const u8{ "src/net", "tools", ".zig-cache/o" }) |directory| try tmp.dir.createDirPath(io, directory);
    const files = [_]struct { []const u8, []const u8 }{
        .{ "src/lib.zig", "const std = @import(\"std\");\npub const b = @import(\"net/b.zig\");\npub const core = @import(\"core\");\nconst readme = @import(\"README.md\");\npub const dependency = @import(\"warp\");\npub const again = @import(\"core_too\");\n" },
        .{ "src/net/b.zig", "pub const a = @import(\"../a.zig\");\npub const lib = @import(\"../lib.zig\");\n" },
        // No newline at its end: the viewer would show it empty.
        .{ "src/a.zig", "pub const core = @import(\"core\");" },
        .{ "src/core.zig", "pub const lib = @import(\"lib\");\npub const own = @import(\"c.zig\");\n" },
        .{ "src/c.zig", "pub const x = 1;\n" },
        .{ "src/unreached.zig", "" },
        .{ ".zig-cache/o/b.zig", "" },
        .{ "tools/main.zig", "const root = @import(\"root.zig\");\n" },
        .{ "tools/root.zig", "" },
        .{ "main.zig", "const root = @import(\"root.zig\");\n" },
        .{ "root.zig", "" },
    };
    var all: std.ArrayList([]const u8) = .empty;
    for (files) |file| {
        try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
        try all.append(a, file[0]);
    }
    // relic's shape: a module over the public ones, reached by two names, one folder for both.
    const roots = [_][]const u8{ "src/lib.zig", "src/core.zig" };
    const imports = [_]Import{ .{ .importer = 0, .imported = 1, .name = "core" }, .{ .importer = 0, .imported = 1, .name = "core_too" }, .{ .importer = 1, .imported = 0, .name = "lib" } };
    const found = try reached(a, tmp.dir, all.items, "lib", &roots, &imports);
    try std.testing.expectEqualStrings("lib/src/lib.zig\nlib/src/net/b.zig\nlib/src/a.zig\ncore/src/core.zig\ncore/src/c.zig\n", found.names);
    try std.testing.expectEqualStrings("", found.said);
    // A root beside a `root.zig`, which the viewer would open on: never straight in the
    // module's directory, the package's own top among them.
    try std.testing.expectEqualStrings("tool/tools/main.zig\ntool/tools/root.zig\n", (try reached(a, tmp.dir, all.items, "tool", &.{"tools/main.zig"}, &.{})).names);
    try std.testing.expectEqualStrings("tool/package/main.zig\ntool/package/root.zig\n", (try reached(a, tmp.dir, all.items, "tool", &.{"main.zig"}, &.{})).names);
}

test "a file a module's docs would publish that git does not track is refused by the module and its name, a root or one it reaches" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/lib.zig", .data = "pub const made = @import(\"made.zig\");\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/made.zig", .data = "" });
    try std.testing.expect(std.mem.find(u8, (try reached(a, tmp.dir, &.{"src/lib.zig"}, "lib", &.{"src/lib.zig"}, &.{})).said, "api-docs: module `lib`: its docs would publish src/made.zig, which git does not track") != null);
    try std.testing.expect(std.mem.find(u8, (try reached(a, tmp.dir, &.{}, "lib", &.{"src/lib.zig"}, &.{})).said, "api-docs: module `lib`: its docs would publish src/lib.zig, which git does not track") != null);
}
