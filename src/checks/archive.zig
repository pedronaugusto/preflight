//! A directory as one tar and back, for what a hosted job hands another through an artifact:
//! what a compile apart made (`preflight compiled`). An
//! artifact's own archive keeps no file's mode, and a program it held could not be run ("failed
//! to execve with AccessDenied", warp's 49393059125), so each file travels with its mode and its
//! time. Files stream through, never held whole: a compile's caches hold test binaries of
//! hundreds of MB. The archive names its members with `/` and is opened by its path, never
//! through a shell, so Windows' "D:" is a drive (GNU tar read it as a remote host).
const std = @import("std");
const aegis = @import("aegis");
const hold = @import("hold");
const src = @import("source.zig");
const seam = @import("input.zig");

/// The archive's list of the Zig caches it carries (`pack`'s `caches`), one per line.
pub const caches_member = ".preflight-caches";

/// `from`'s files, but each of `caches`' scratch directory (`<cache>/tmp`; relative,
/// `/`-separated), as the tar `out`, each with its mode and time, in the order of their names,
/// with `caches` listed (`caches_member`) for `unpack` to make their scratch directories again;
/// how many files and links it holds. A link travels as a link: Zig puts a versioned shared
/// library's names beside it as links, and a program loads it by one. One that leads out of
/// `from` (a consumer build's to the machine's own caches) names nothing where the archive is
/// unpacked: it is left out, and the pack says so.
pub fn pack(c: src.Context, from: []const u8, out: []const u8, caches: []const []const u8) !usize {
    var leave: std.ArrayList([]const u8) = .empty;
    for (caches) |cache| try leave.append(c.a, try c.a.print("{s}/tmp", .{cache}));
    const cwd = std.Io.Dir.cwd();
    var dir = try cwd.openDir(c.io, from, .{ .iterate = true });
    defer dir.close(c.io);
    var paths: std.ArrayList([]const u8) = .empty;
    var links: std.ArrayList(Link) = .empty;
    var outside: usize = 0;
    var target_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var walker = try dir.walkSelectively(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| {
        // A tar names its members with `/`, whatever the system.
        const name = try std.mem.replaceOwned(u8, c.a, entry.path, std.Io.Dir.path.sep_str, "/");
        switch (entry.kind) {
            .directory => if (!left(name, leave.items)) try walker.enter(c.io, entry),
            .file => try paths.append(c.a, name),
            .sym_link => if (!left(name, leave.items)) {
                const target = try std.mem.replaceOwned(u8, c.a, try seam.link(c.io, dir, entry.path, &target_buffer), std.Io.Dir.path.sep_str, "/");
                if (hold.name.checkLink(name, target)) |_| try links.append(c.a, .{ .name = name, .target = target }) else |_| {
                    // The unpacking refuses it (`hold.extract`): what it names is not in the archive.
                    if (outside == 0) c.report("{s}: left out of the archive, a link to {s}, which leads out of {s}\n", .{ name, target, from });
                    outside += 1;
                }
            },
            else => {},
        }
    }
    std.mem.sort([]const u8, paths.items, {}, lessThan);
    std.mem.sort(Link, links.items, {}, Link.before);
    if (outside > 1) c.report("{s}: {d} links in all lead out of it and are left out\n", .{ from, outside });
    if (std.Io.Dir.path.dirname(out)) |parent| try cwd.createDirPath(c.io, parent);
    const file = try cwd.createFile(c.io, out, .{});
    defer file.close(c.io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writerStreaming(c.io, &buffer);
    var staged: [64 * 1024]u8 = undefined;
    var tar: hold.tar.Writer = .init(&writer.interface, &staged, .{});
    var listed: std.Io.Writer.Allocating = .init(c.a);
    for (caches) |cache| try listed.writer.print("{s}\n", .{cache});
    try tar.begin(.{ .entry = .{ .name = caches_member, .size = listed.written().len, .mode = 0o644, .uid = 0, .gid = 0, .mtime = .zero } });
    try tar.contents().writeAll(listed.written());
    try tar.end();
    var contents: [64 * 1024]u8 = undefined;
    for (paths.items) |name| {
        const path = try std.mem.replaceOwned(u8, c.a, name, "/", std.Io.Dir.path.sep_str);
        var opened: aegis.own.File = .init(try dir.openFile(c.io, path, .{}));
        defer opened.deinit(c.io);
        const stat = try opened.borrow().stat(c.io);
        var reader = seam.streamed(c.io, opened.borrow().*, &contents);
        try tar.begin(.{ .entry = .{ .name = name, .size = stat.size, .mode = mode(stat.permissions), .uid = 0, .gid = 0, .mtime = stat.mtime } });
        reader.interface.streamExact64(tar.contents(), stat.size) catch |err| return tar.failure orelse err;
        try tar.end();
    }
    for (links.items) |link| {
        try tar.begin(.{ .entry = .{ .kind = .symlink, .name = link.name, .link = link.target, .mode = 0o777, .uid = 0, .gid = 0, .mtime = .zero } });
        try tar.end();
    }
    try tar.finish();
    try writer.interface.flush();
    return paths.items.len + links.items.len;
}

/// A link `pack` carries, both `/`-separated.
const Link = struct {
    name: []const u8,
    target: []const u8,

    fn before(_: void, l: Link, r: Link) bool {
        return std.mem.lessThan(u8, l.name, r.name);
    }
};

/// Whether `path`, `/`-separated, names a directory under the root it is relative to: no part of
/// it empty, `.` or `..`, and nothing a system reads as a root or a drive.
fn within(path: []const u8) bool {
    if (path.len == 0 or std.mem.findAny(u8, path, "\\:") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// Whether `name` is one of `leave` or under one.
fn left(name: []const u8, leave: []const []const u8) bool {
    for (leave) |one| {
        if (std.mem.eql(u8, name, one)) return true;
        if (std.mem.startsWith(u8, name, one) and name.len > one.len and name[one.len] == '/') return true;
    }
    return false;
}

/// A file's mode as a tar keeps it: its own where the system has one, else a plain file's.
fn mode(permissions: std.Io.File.Permissions) u32 {
    if (comptime std.Io.File.Permissions.has_executable_bit) return @intCast(permissions.toMode() & 0o777);
    return 0o644;
}

fn lessThan(_: void, l: []const u8, r: []const u8) bool {
    return std.mem.lessThan(u8, l, r);
}

/// The tar at `archive` unpacked into `into`, each file with its mode and time and each link
/// that stays inside; a file or a link already there is replaced, as Zig's caches address each
/// by its content.
pub fn unpack(c: src.Context, archive: []const u8, into: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var buffer: [64 * 1024]u8 = undefined;
    var opened: aegis.own.File = .init(try cwd.openFile(c.io, archive, .{}));
    defer opened.deinit(c.io);
    var reader = seam.streamed(c.io, opened.borrow().*, &buffer);
    var contents: [64 * 1024]u8 = undefined;
    var tar: hold.tar.Reader = .init(c.a, &reader.interface, &contents, .{});
    defer tar.deinit();
    try cwd.createDirPath(c.io, into);
    var to = try cwd.openDir(c.io, into, .{});
    defer to.close(c.io);
    _ = try hold.extract(c.io, c.a, to, .{ .tar = &tar }, .{});
    // Each cache's scratch directory, which no archive carries: Zig 0.17, configuring again in a
    // cache whose configure script it finds compiled, makes nothing there first and fails
    // "configuration failed: FileNotFound" without it. strand's fuzz sessions build on the
    // compile apart's store cache with other options than its compile (nightly 50226820289),
    // and the setup makes only the local and global caches' own.
    const listed = seam.packageFile(c.io, to, caches_member, c.a) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    var lines = std.mem.tokenizeScalar(u8, listed, '\n');
    while (lines.next()) |cache| if (!within(cache)) return error.InvalidCacheList;
    lines.reset();
    while (lines.next()) |cache| try to.createDirPath(c.io, try std.Io.Dir.path.join(c.a, &.{ try std.mem.replaceOwned(u8, c.a, cache, "/", std.Io.Dir.path.sep_str), "tmp" }));
    try to.deleteFile(c.io, caches_member);
}

test "a directory travels as a tar with each file's mode and time, less what it leaves out" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const c: src.Context = .{ .a = a, .io = io };
    // A compile apart's caches: a test binary, an object, and the scratch directories it leaves.
    try tmp.dir.createDirPath(io, "made/local/o/1f");
    try tmp.dir.writeFile(io, .{ .sub_path = "made/local/o/1f/test", .data = "program" });
    try tmp.dir.setFilePermissions(io, "made/local/o/1f/test", .fromMode(0o755), .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "made/local/o/1f/test.o", .data = "object" });
    const then: std.Io.Timestamp = .fromNanoseconds(1_700_000_000 * std.time.ns_per_s);
    {
        const object = try tmp.dir.openFile(io, "made/local/o/1f/test.o", .{ .mode = .read_write });
        defer object.close(io);
        try object.setTimestamps(io, .{ .modify_timestamp = .{ .new = then } });
    }
    for ([_][]const u8{ "made/local/tmp", "made/global/tmp", "made/global/tmpfile" }) |scratch| try tmp.dir.createDirPath(io, scratch);
    try tmp.dir.writeFile(io, .{ .sub_path = "made/local/tmp/config", .data = "scratch" });
    try tmp.dir.writeFile(io, .{ .sub_path = "made/global/tmp/config", .data = "scratch" });
    try tmp.dir.writeFile(io, .{ .sub_path = "made/global/tmpfile/kept", .data = "kept" });
    const out = try std.Io.Dir.path.join(a, &.{ root, "artifact", "compiled-linux.tar" });
    try std.testing.expectEqual(@as(usize, 3), try pack(c, try std.Io.Dir.path.join(a, &.{ root, "made" }), out, &.{ "local", "global" }));
    // Unpacked where an earlier archive's file is already: it is replaced, not refused.
    try tmp.dir.createDirPath(io, "root/local/o/1f");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/local/o/1f/test.o", .data = "object" });
    try unpack(c, out, try std.Io.Dir.path.join(a, &.{ root, "root" }));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), (try tmp.dir.statFile(io, "root/local/o/1f/test", .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o644), (try tmp.dir.statFile(io, "root/local/o/1f/test.o", .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqual(then.toSeconds(), (try tmp.dir.statFile(io, "root/local/o/1f/test.o", .{})).mtime.toSeconds());
    try tmp.dir.access(io, "root/global/tmpfile/kept", .{});
    // Each cache's scratch directory is made again, empty, and the list is not left behind.
    for ([_][]const u8{ "local", "global" }) |cache| {
        try tmp.dir.access(io, try std.Io.Dir.path.join(a, &.{ "root", cache, "tmp" }), .{});
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, try std.Io.Dir.path.join(a, &.{ "root", cache, "tmp", "config" }), .{}));
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "root/" ++ caches_member, .{}));
    // A list naming a place outside the root it unpacks into makes nothing there.
    for ([_][]const u8{ "../escaped", "/escaped", "local/../../escaped", "C:escaped", "" }) |hostile| {
        const forged = try std.Io.Dir.path.join(a, &.{ root, "forged.tar" });
        {
            const file = try tmp.dir.createFile(io, "forged.tar", .{});
            defer file.close(io);
            var buffer: [4096]u8 = undefined;
            var writer = file.writerStreaming(io, &buffer);
            var staged: [4096]u8 = undefined;
            var tar: hold.tar.Writer = .init(&writer.interface, &staged, .{});
            const listed = try a.print("{s}\n", .{hostile});
            try tar.begin(.{ .entry = .{ .name = caches_member, .size = listed.len, .mode = 0o644, .uid = 0, .gid = 0, .mtime = .zero } });
            try tar.contents().writeAll(listed);
            try tar.end();
            try tar.finish();
            try writer.interface.flush();
        }
        if (hostile.len == 0) {
            try unpack(c, forged, try std.Io.Dir.path.join(a, &.{ root, "into" }));
        } else try std.testing.expectError(error.InvalidCacheList, unpack(c, forged, try std.Io.Dir.path.join(a, &.{ root, "into" })));
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "escaped", .{}));
    }
}

test "a versioned library's links travel with it, and one that leads out of the directory is left out, named" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var said: std.Io.Writer.Allocating = .init(a);
    const c: src.Context = .{ .a = a, .io = io, .held = &said };
    try tmp.dir.createDirPath(io, "made/local/o/1f");
    try tmp.dir.writeFile(io, .{ .sub_path = "made/local/o/1f/libfoo.so.1.0.0", .data = "library" });
    try tmp.dir.symLink(io, "libfoo.so.1.0.0", "made/local/o/1f/libfoo.so.1", .{});
    try tmp.dir.symLink(io, "libfoo.so.1", "made/local/o/1f/libfoo.so", .{});
    const made = try std.Io.Dir.path.join(a, &.{ root, "made" });
    const out = try std.Io.Dir.path.join(a, &.{ root, "compiled.tar" });
    try std.testing.expectEqual(@as(usize, 3), try pack(c, made, out, &.{"local"}));
    // Twice: a link already there is replaced, as a file is.
    for (0..2) |_| {
        try unpack(c, out, try std.Io.Dir.path.join(a, &.{ root, "root" }));
        for ([_][]const u8{ "libfoo.so.1", "libfoo.so" }) |name| {
            const path = try std.Io.Dir.path.join(a, &.{ "root/local/o/1f", name });
            try std.testing.expectEqualStrings("library", try tmp.dir.readFileAlloc(io, path, a, .limited(64)));
            try std.testing.expectEqual(std.Io.File.Kind.sym_link, (try tmp.dir.statFile(io, path, .{ .follow_symlinks = false })).kind);
        }
    }
    try tmp.dir.symLink(io, "../../../../beside", "made/local/o/1f/out", .{});
    try std.testing.expectEqual(@as(usize, 3), try pack(c, made, out, &.{"local"}));
    try std.testing.expect(std.mem.find(u8, said.written(), "local/o/1f/out: left out of the archive, a link to ../../../../beside, which leads out of ") != null);
    try unpack(c, out, try std.Io.Dir.path.join(a, &.{ root, "root" }));
}

test "an archive's bytes, a compile's archive changed or any other, unpack or fail by name, and write nothing outside the directory they unpack into" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const shake = @import("shakedown");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // An archive as a compile apart packs one, which the property changes.
    try tmp.dir.createDirPath(io, "made/local/o/1f");
    try tmp.dir.writeFile(io, .{ .sub_path = "made/local/o/1f/test", .data = "program" });
    try tmp.dir.setFilePermissions(io, "made/local/o/1f/test", .fromMode(0o755), .{});
    try tmp.dir.createDirPath(io, "made/global/h");
    try tmp.dir.writeFile(io, .{ .sub_path = "made/global/h/manifest", .data = "manifest" });
    const example = try std.Io.Dir.path.join(a, &.{ root, "example.tar" });
    _ = try pack(.{ .a = a, .io = io }, try std.Io.Dir.path.join(a, &.{ root, "made" }), example, &.{});
    const Env = struct { root: []const u8, dir: std.Io.Dir, example: []const u8 };
    const env: Env = .{ .root = root, .dir = tmp.dir, .example = try tmp.dir.readFileAlloc(io, "example.tar", a, .limited(1 << 20)) };
    try shake.check(std.testing.allocator, env, struct {
        fn run(e: Env, case: *shake.Case) !void {
            var case_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer case_arena.deinit();
            const ca = case_arena.allocator();
            var out: [8 * 1024]u8 = undefined;
            const bytes = shake.gen.mutated(case.source, &out, &.{e.example});
            try e.dir.deleteTree(std.testing.io, "case");
            try e.dir.createDirPath(std.testing.io, "case");
            try e.dir.writeFile(std.testing.io, .{ .sub_path = "case/in.tar", .data = bytes });
            const c: src.Context = .{ .a = ca, .io = std.testing.io };
            // Unpacked or refused: either way nothing lands beside the archive or above it.
            unpack(c, try std.Io.Dir.path.join(ca, &.{ e.root, "case", "in.tar" }), try std.Io.Dir.path.join(ca, &.{ e.root, "case", "root" })) catch {};
            for ([_]struct { dir: []const u8, allowed: []const []const u8 }{
                .{ .dir = ".", .allowed = &.{ "made", "example.tar", "case" } },
                .{ .dir = "case", .allowed = &.{ "in.tar", "root" } },
            }) |level| {
                var dir = try e.dir.openDir(std.testing.io, level.dir, .{ .iterate = true });
                defer dir.close(std.testing.io);
                var entries = dir.iterate();
                while (try entries.next(std.testing.io)) |entry| {
                    for (level.allowed) |name| {
                        if (std.mem.eql(u8, entry.name, name)) break;
                    } else {
                        std.debug.print("unpack wrote {s}/{s}, outside the directory it unpacks into\n", .{ level.dir, entry.name });
                        return error.WroteOutside;
                    }
                }
            }
        }
    }.run, .{ .cases = 256 });
}
