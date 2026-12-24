//! The plain files of a tar written under a directory, and nothing else of it: std alone, for
//! the programs `zig run` runs before any of preflight's dependencies is fetched (`carry.zig`,
//! `held_fetch.zig`), which cannot take hold's extraction. Std's `tar.extract` makes any link a
//! tar names, `../` ones too, and writes a later entry through it, outside the target; these
//! tars hold files alone, so any other entry refuses one.
const std = @import("std");
const input = @import("tar_files/input.zig");
const toolchain_name = @import("toolchain_name.zig");

/// How `files` reads a tar: whether it is a gzip, the one directory every entry sits under
/// (taken away), and the runner whose programs alone it may hold, each then executable
/// whatever mode it was given.
pub const Read = struct {
    gzip: bool = false,
    top: ?[]const u8 = null,
    programs_of: ?toolchain_name.Runner = null,
};

/// What `files` made of a tar: how many files it wrote, or the entry it refused, by its name
/// less the top directory it was read under, with nothing written.
pub const Files = union(enum) { written: usize, refused: []const u8 };

/// The plain files the tar `archive` holds, written under `target` exclusively, each executable
/// where its mode is (or, under `programs_of`, each). The archive is read twice, as bay reads a
/// prebuilt pin's: once to check every entry, writing nothing, then to write. An entry that is
/// not a plain file (a link, a directory), whose name has a part empty, `.`, `..`, or holding
/// `\` or NUL, which lies outside `top`, or which is none of `programs_of`'s programs, refuses
/// the archive whole.
pub fn files(io: std.Io, a: std.mem.Allocator, dir: std.Io.Dir, archive: []const u8, target: std.Io.Dir, read: Read) !Files {
    const checked = try walk(io, a, dir, archive, null, read);
    if (checked == .refused) return checked;
    return walk(io, a, dir, archive, target, read);
}

fn walk(io: std.Io, a: std.mem.Allocator, dir: std.Io.Dir, archive: []const u8, target: ?std.Io.Dir, read: Read) !Files {
    const file = try dir.openFile(io, archive, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = input.archive(io, file, &buffer);
    const window: []u8 = if (read.gzip) try a.alloc(u8, std.compress.flate.max_window_len) else &.{};
    defer a.free(window);
    var gzip: std.compress.flate.Decompress = if (read.gzip) .init(&reader.interface, .gzip, window) else undefined;
    var file_name: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var link_name: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var entries: std.tar.Iterator = .init(if (read.gzip) &gzip.reader else &reader.interface, .{ .file_name_buffer = &file_name, .link_name_buffer = &link_name });
    var contents: [64 * 1024]u8 = undefined;
    var written: usize = 0;
    var total: u64 = 0;
    while (try entries.next()) |entry| {
        total +|= entry.size;
        if (total > input.limit) return error.ArchiveTooLarge;
        const name = under(entry.name, read.top) orelse return .{ .refused = try a.dupe(u8, entry.name) };
        if (entry.kind != .file or !plainPath(name)) return .{ .refused = try a.dupe(u8, name) };
        if (read.programs_of) |runner| if (!runner.holds(name)) return .{ .refused = try a.dupe(u8, name) };
        const out = target orelse continue;
        const executable = read.programs_of != null or entry.mode & 0o100 != 0;
        if (std.Io.Dir.path.dirname(name)) |parent| try out.createDirPath(io, parent);
        const made = try out.createFile(io, name, .{ .exclusive = true, .permissions = if (executable) .executable_file else .default_file });
        defer made.close(io);
        var writer = made.writer(io, &contents);
        entries.streamRemaining(entry, &writer.interface) catch |err| switch (err) {
            error.WriteFailed => return writer.err orelse err,
            else => |e| return e,
        };
        try writer.interface.flush();
        written += 1;
    }
    return .{ .written = written };
}

/// `name` less `top/`, or `name` itself with no top; none where it lies outside `top`.
fn under(name: []const u8, top: ?[]const u8) ?[]const u8 {
    const prefix = top orelse return name;
    if (name.len <= prefix.len or !std.mem.startsWith(u8, name, prefix) or name[prefix.len] != '/') return null;
    return name[prefix.len + 1 ..];
}

/// Whether each `/`-separated part of `name` names a file or directory within the one it is in, on
/// every system: Windows reads `C:name` as drive C's, and `a:b` as a stream of the file `a`.
fn plainPath(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        if (std.mem.findAny(u8, part, "\\:\x00") != null) return false;
    }
    return true;
}

/// A tar at `path` under `dir` of `entries`: each a file of its bytes and mode, or a link to its
/// target.
fn tarOf(io: std.Io, dir: std.Io.Dir, path: []const u8, entries: []const struct { []const u8, union(enum) { file: struct { []const u8, u32 }, link: []const u8 } }) !void {
    const file = try dir.createFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
    for (entries) |entry| switch (entry[1]) {
        .file => |held| try tar.writeFileBytes(entry[0], held[0], .{ .mode = held[1] }),
        .link => |target| try tar.writeLink(entry[0], target, .{}),
    };
    try tar.finishPedantically();
    try writer.interface.flush();
}

test "a link a tar names is refused before anything is written, so no later entry is written through it outside the target" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.createDirPath(io, "work/into");
    var into = try tmp.dir.openDir(io, "work/into", .{});
    defer into.close(io);
    // A link out of the target, then a file under the link's name: std's `tar.extract` writes
    // `outside/escaped`.
    try tarOf(io, tmp.dir, "work/escape.tar", &.{
        .{ "first", .{ .file = .{ "kept out too", 0o644 } } },
        .{ "out", .{ .link = "../../outside" } },
        .{ "out/escaped", .{ .file = .{ "outside the target", 0o644 } } },
    });
    try std.testing.expectEqualStrings("out", (try files(io, a, tmp.dir, "work/escape.tar", into, .{})).refused);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "outside/escaped", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "work/into/first", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "work/into/out", .{}));
    // A name that climbs out, starts at the root or holds a part that is no name, likewise.
    for ([_][]const u8{ "../climbed", "/rooted", "a//b", "a/./b", "a\\b", "C:evil", "in/a:b" }) |name| {
        try tarOf(io, tmp.dir, "work/named.tar", &.{.{ name, .{ .file = .{ "x", 0o644 } } }});
        try std.testing.expectEqualStrings(name, (try files(io, a, tmp.dir, "work/named.tar", into, .{})).refused);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "work/climbed", .{}));
    // A tar of files alone, as `carry pack` writes one: each where it was, each program executable as it was packed.
    try tarOf(io, tmp.dir, "work/packed.tar", &.{
        .{ "linux/preflight", .{ .file = .{ "the checks", 0o755 } } },
        .{ "linux/notes.txt", .{ .file = .{ "notes", 0o644 } } },
    });
    try std.testing.expectEqual(@as(usize, 2), (try files(io, a, tmp.dir, "work/packed.tar", into, .{})).written);
    try std.testing.expectEqualStrings("the checks", try tmp.dir.readFileAlloc(io, "work/into/linux/preflight", a, .limited(64)));
    if (comptime std.Io.File.Permissions.has_executable_bit) {
        try std.testing.expect((try tmp.dir.statFile(io, "work/into/linux/preflight", .{})).permissions.toMode() & 0o100 != 0);
        try std.testing.expect((try tmp.dir.statFile(io, "work/into/linux/notes.txt", .{})).permissions.toMode() & 0o111 == 0);
    }
}

test "a runner's programs under the top directory are written, each executable; an entry outside it or none of them refuses the tar whole" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "into");
    var into = try tmp.dir.openDir(io, "into", .{});
    defer into.close(io);
    const read: Read = .{ .top = "hash", .programs_of = .linux };
    try tarOf(io, tmp.dir, "stray.tar", &.{
        .{ "hash/preflight", .{ .file = .{ "the checks", 0 } } },
        .{ "hash/notes.txt", .{ .file = .{ "notes", 0 } } },
    });
    try std.testing.expectEqualStrings("notes.txt", (try files(io, a, tmp.dir, "stray.tar", into, read)).refused);
    try std.testing.expectError(error.FileNotFound, into.access(io, "preflight", .{}));
    try tarOf(io, tmp.dir, "outside.tar", &.{.{ "other/preflight", .{ .file = .{ "the checks", 0 } } }});
    try std.testing.expectEqualStrings("other/preflight", (try files(io, a, tmp.dir, "outside.tar", into, read)).refused);
    try tarOf(io, tmp.dir, "nested.tar", &.{.{ "hash/linux/preflight", .{ .file = .{ "the checks", 0 } } }});
    try std.testing.expectEqualStrings("linux/preflight", (try files(io, a, tmp.dir, "nested.tar", into, read)).refused);
    try tarOf(io, tmp.dir, "programs.tar", &.{
        .{ "hash/preflight", .{ .file = .{ "the checks", 0 } } },
        .{ "hash/bay", .{ .file = .{ "bay", 0 } } },
    });
    try std.testing.expectEqual(@as(usize, 2), (try files(io, a, tmp.dir, "programs.tar", into, read)).written);
    try std.testing.expectEqualStrings("bay", try into.readFileAlloc(io, "bay", a, .limited(64)));
    if (comptime std.Io.File.Permissions.has_executable_bit)
        for ([_][]const u8{ "preflight", "bay" }) |name| try std.testing.expect((try into.statFile(io, name, .{})).permissions.toMode() & 0o100 != 0);
}
