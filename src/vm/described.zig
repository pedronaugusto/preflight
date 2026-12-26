//! A run as the host describes it to a test machine: the files preflight-vm writes on the
//! machine's `run` share (`host.zig`) and the machine's first process reads there
//! (`guest.zig`, `freebsd/guest.zig`). Both sides take the names from `File` and the bytes from
//! `text` and `parse`, so a run of any kind, a program's or an install's, writes every file its
//! machine reads.
const std = @import("std");

/// The files that describe a run, each named as its tag.
pub const File = enum {
    /// The program and its arguments.
    argv,
    /// The program's environment, `NAME=value` each.
    environ,
    /// The directories the machine has for the program, those above before those beneath: each
    /// one's path on the machine, then what is there, the host's own path or `memory_mark`.
    mounts,
    /// The directory the program runs in.
    cwd,
    /// The user the program runs as: `uid gid`.
    user,

    /// Whether the file is a list, each of its strings ended by a NUL, and not one line.
    pub fn isList(file: File) bool {
        return switch (file) {
            .argv, .environ, .mounts => true,
            .cwd, .user => false,
        };
    }
};

/// The file, empty, whose presence asks the riscv64 machine for its network.
pub const network = "network";

/// What stands for the host's path in `mounts` where the directory is the machine's memory. A
/// host's path is absolute, so none is this.
const memory_mark = "memory";

/// The ids a program runs as.
pub const User = struct { uid: u32, gid: u32 };

/// A directory the machine has for the program at `path`: the host's, at its path there with no
/// link in it, or, where that is null, the machine's memory.
pub const Mount = struct { path: [:0]const u8, host: ?[:0]const u8 };

pub const Run = struct {
    argv: []const [:0]const u8,
    environ: []const [:0]const u8,
    mounts: []const Mount,
    cwd: []const u8,
    user: User,

    /// What `file` holds for this run, the caller's.
    pub fn text(run: Run, gpa: std.mem.Allocator, file: File) std.mem.Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        switch (file) {
            .argv, .environ => for (if (file == .argv) run.argv else run.environ) |each| try entry(gpa, &out, each),
            .mounts => for (run.mounts) |each| {
                try entry(gpa, &out, each.path);
                try entry(gpa, &out, each.host orelse memory_mark);
            },
            .cwd => try out.appendSlice(gpa, run.cwd),
            .user => try out.print(gpa, "{d} {d}\n", .{ run.user.uid, run.user.gid }),
        }
        return out.toOwnedSlice(gpa);
    }
};

fn entry(gpa: std.mem.Allocator, out: *std.ArrayList(u8), string: []const u8) std.mem.Allocator.Error!void {
    try out.appendSlice(gpa, string);
    try out.append(gpa, 0);
}

pub const ParseError = std.mem.Allocator.Error || error{ UnterminatedList, NoProgram, UnpairedMount, BadUser };

/// The run its files describe, `files` what each holds. `arena` keeps the lists; their strings
/// are views of `files`.
pub fn parse(arena: std.mem.Allocator, files: *const std.EnumArray(File, []const u8)) ParseError!Run {
    const argv = try list(arena, files.get(.argv));
    if (argv.len == 0) return error.NoProgram;
    const pairs = try list(arena, files.get(.mounts));
    if (pairs.len % 2 != 0) return error.UnpairedMount;
    const mounts = try arena.alloc(Mount, pairs.len / 2);
    for (mounts, 0..) |*mount, index| {
        const path, const host = pairs[2 * index ..][0..2].*;
        mount.* = .{ .path = path, .host = if (std.mem.eql(u8, host, memory_mark)) null else host };
    }
    var ids = std.mem.tokenizeAny(u8, files.get(.user), " \n");
    return .{
        .argv = argv,
        .environ = try list(arena, files.get(.environ)),
        .mounts = mounts,
        .cwd = files.get(.cwd),
        .user = .{ .uid = try id(ids.next()), .gid = try id(ids.next()) },
    };
}

fn id(word: ?[]const u8) error{BadUser}!u32 {
    return std.fmt.parseUnsigned(u32, word orelse return error.BadUser, 10) catch error.BadUser;
}

fn list(arena: std.mem.Allocator, bytes: []const u8) ParseError![]const [:0]const u8 {
    var strings: std.ArrayList([:0]const u8) = .empty;
    var rest = bytes;
    while (std.mem.findScalar(u8, rest, 0)) |end| {
        try strings.append(arena, rest[0..end :0]);
        rest = rest[end + 1 ..];
    }
    if (rest.len != 0) return error.UnterminatedList;
    return strings.items;
}

test "a run reads back from its files as it was written, and one its files do not describe is refused by name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run: Run = .{
        .argv = &.{ "/pkg/test", "", "a word" },
        .environ = &.{ "CI=true", "EMPTY=" },
        .mounts = &.{ .{ .path = "/pkg", .host = "/real/pkg" }, .{ .path = "/pkg/.zig-cache/tmp", .host = null } },
        .cwd = "/pkg",
        .user = .{ .uid = 1001, .gid = 127 },
    };
    var files: std.EnumArray(File, []const u8) = .initUndefined();
    for (std.enums.values(File)) |file| files.set(file, try run.text(a, file));
    try std.testing.expectEqualDeep(run, try parse(a, &files));
    for ([_]struct { File, []const u8, ParseError }{
        .{ .argv, "", error.NoProgram },
        .{ .argv, "/pkg/test", error.UnterminatedList },
        .{ .environ, "CI=true\x00CUT", error.UnterminatedList },
        .{ .mounts, "/pkg\x00", error.UnpairedMount },
        .{ .user, "1001\n", error.BadUser },
        .{ .user, "root wheel\n", error.BadUser },
    }) |case| {
        var spoiled = files;
        spoiled.set(case[0], case[1]);
        try std.testing.expectError(case[2], parse(a, &spoiled));
    }
}
