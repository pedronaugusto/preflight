//! `pack <dir> <out>`, `release <bin> <runner> <into>` and `unpack <tar> <into> [--path]`:
//! preflight's programs carried between a hosted run's jobs. An artifact's own archive keeps no file's mode, so a program
//! it held could not be run until a shell's chmod; the toolchain travels instead as one tar
//! that keeps each file's mode and time, and `--path` puts this runner's programs
//! (`<into>/<runner>`) on the job's path (GITHUB_PATH). `pack` writes a gzip when `out` ends in
//! `.gz`, and `release` packs the toolchain `runner` (`<runner>-zig-<version>`) names, its
//! programs in its directory under `bin` and nothing else there, as the asset a release carries
//! it in, which `zig fetch` takes by its package hash (`toolchain_name.zig` names all three).
//! Std alone: run with `zig run` before any of preflight's programs can be, and before
//! any of its dependencies is fetched.
const std = @import("std");
const builtin = @import("builtin");
const tar_files = @import("tar_files.zig");
const toolchain_name = @import("toolchain_name.zig");

const usage = "carry: usage: pack <dir> <out> | release <bin> <runner> <into> | unpack <tar> <into> [--path]";

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 4) fail("{s}\n", .{usage});
    const cwd = std.Io.Dir.cwd();
    if (std.mem.eql(u8, args[1], "pack") and args.len == 4) {
        const count = pack(io, a, cwd, args[2], args[3]) catch |err| fail("carry: {s} could not be packed into {s}: {t}\n", .{ args[2], args[3], err });
        try say(io, "carry: {s}: {d} files of {s}\n", .{ args[3], count, args[2] });
    } else if (std.mem.eql(u8, args[1], "release") and args.len == 5) {
        const label = toolchain_name.parse(args[3]) catch |err| fail("carry: `{s}` names no runner's toolchain ({t})\n", .{ args[3], err });
        const from = try std.Io.Dir.path.join(a, &.{ args[2], label.runner.directory() });
        const out = try std.Io.Dir.path.join(a, &.{ args[4], try toolchain_name.asset(a, args[3]) });
        const count = packNamed(io, a, cwd, from, out, label.runner.programs()) catch |err| fail("carry: {s}'s programs ({s}) could not be packed into {s}: {t}\n", .{ from, try std.mem.join(a, ", ", label.runner.programs()), out, err });
        try say(io, "carry: {s}: {d} programs of {s}\n", .{ out, count, from });
    } else if (std.mem.eql(u8, args[1], "unpack") and (args.len == 4 or (args.len == 5 and std.mem.eql(u8, args[4], "--path")))) {
        switch (unpack(io, a, cwd, args[2], args[3]) catch |err| fail("carry: {s} could not be unpacked into {s}: {t}\n", .{ args[2], args[3], err })) {
            .written => {},
            .refused => |name| fail("carry: {s} holds `{s}`, which is no plain file under {s}: refused, nothing unpacked\n", .{ args[2], name, args[3] }),
        }
        if (args.len == 5) {
            const host = toolchain_name.Runner.host orelse fail("carry: no hosted runner runs {t}, so no toolchain holds programs for it\n", .{builtin.target.os.tag});
            const programs = try cwd.realPathFileAlloc(io, try std.Io.Dir.path.join(a, &.{ args[3], host.directory() }), a);
            const path = init.environ_map.get("GITHUB_PATH") orelse fail("carry: --path writes GITHUB_PATH, and the job has none\n", .{});
            try append(io, path, try a.print("{s}\n", .{programs}));
            try say(io, "carry: {s} on the path\n", .{programs});
        }
    } else fail("{s}\n", .{usage});
}

/// `from`'s files as the tar `out` (a gzip when it ends in `.gz`), each with its mode and time,
/// in the order of their names; how many it holds.
pub fn pack(io: std.Io, a: std.mem.Allocator, dir: std.Io.Dir, from: []const u8, out: []const u8) !usize {
    var source = try dir.openDir(io, from, .{ .iterate = true });
    defer source.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var walker = try source.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        // A tar names its members with `/`, whatever the system.
        if (entry.kind == .file) try names.append(a, try std.mem.replaceOwned(u8, a, entry.path, std.Io.Dir.path.sep_str, "/"));
    }
    return packFiles(io, a, dir, source, names.items, out);
}

/// `programs` of `from`, each a file there, as the tar `out` and nothing else of `from`: a
/// release's asset, which holds a runner's programs alone, so that each may be made executable
/// where it is taken. The toolchain job may have joined a Maker to `from` before (zig.yml),
/// which stays out. A program `from` lacks is refused, `error.FileNotFound`.
pub fn packNamed(io: std.Io, a: std.mem.Allocator, dir: std.Io.Dir, from: []const u8, out: []const u8, programs: []const []const u8) !usize {
    var source = try dir.openDir(io, from, .{});
    defer source.close(io);
    return packFiles(io, a, dir, source, programs, out);
}

fn packFiles(io: std.Io, a: std.mem.Allocator, dir: std.Io.Dir, source: std.Io.Dir, given: []const []const u8, out: []const u8) !usize {
    const names = try a.dupe([]const u8, given);
    std.mem.sort([]const u8, names, {}, lessThan);
    if (std.Io.Dir.path.dirname(out)) |parent| try dir.createDirPath(io, parent);
    const file = try dir.createFile(io, out, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writerStreaming(io, &buffer);
    const gzip = std.mem.endsWith(u8, out, ".gz");
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var compress: std.compress.flate.Compress = if (gzip) try .init(&writer.interface, window, .gzip, .default) else undefined;
    var tar: std.tar.Writer = .{ .underlying_writer = if (gzip) &compress.writer else &writer.interface };
    var contents: [64 * 1024]u8 = undefined;
    for (names) |name| {
        const path = try std.mem.replaceOwned(u8, a, name, "/", std.Io.Dir.path.sep_str);
        const member = try source.openFile(io, path, .{});
        defer member.close(io);
        const stat = try member.stat(io);
        var reader = member.reader(io, &contents);
        try tar.writeFileStream(name, stat.size, &reader.interface, .{ .mode = mode(stat.permissions), .mtime = @intCast(@max(0, stat.mtime.toSeconds())) });
    }
    try tar.finishPedantically();
    if (gzip) try compress.finish();
    try writer.interface.flush();
    return names.len;
}

/// A file's mode as a tar keeps it: its own where the system has one, else a plain file's.
fn mode(permissions: std.Io.File.Permissions) u32 {
    if (comptime std.Io.File.Permissions.has_executable_bit) return @intCast(permissions.toMode() & 0o777);
    return 0o644;
}

fn lessThan(_: void, l: []const u8, r: []const u8) bool {
    return std.mem.lessThan(u8, l, r);
}

/// The tar `archive` (`pack`'s) unpacked into `into`, each program executable as it was
/// packed; `tar_files.files` says what of it is refused.
pub fn unpack(io: std.Io, a: std.mem.Allocator, dir: std.Io.Dir, archive: []const u8, into: []const u8) !tar_files.Files {
    try dir.createDirPath(io, into);
    var target = try dir.openDir(io, into, .{});
    defer target.close(io);
    return tar_files.files(io, a, dir, archive, target, .{});
}

fn append(io: std.Io, path: []const u8, text: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true });
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    writer.pos = (try file.stat(io)).size;
    try writer.interface.writeAll(text);
    try writer.interface.flush();
}

fn say(io: std.Io, comptime format: []const u8, args: anytype) !void {
    var buffer: [1024]u8 = undefined;
    // Streaming: a pipe takes no positional write (Windows' Git Bash refused one).
    var writer = std.Io.File.stdout().writerStreaming(io, &buffer);
    try writer.interface.print(format, args);
    try writer.interface.flush();
}

/// Written to stderr. A program whose stderr takes no line ends there, its status saying it failed.
pub fn note(comptime format: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    stderr.file_writer.interface.print(format, args) catch std.process.exit(1);
    stderr.file_writer.interface.flush() catch std.process.exit(1);
}

pub fn fail(comptime format: []const u8, args: anytype) noreturn {
    note(format, args);
    std.process.exit(1);
}
