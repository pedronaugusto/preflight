//! `machine`, or `place <directory> <global cache>`: the toolchain job's Maker. That job has none of
//! preflight's programs until it has built them, and its first `zig build` compiled Zig's Maker
//! (65 s of a job whose limit is ten minutes) although the repository keeps one for each machine
//! its jobs ran on. `machine` writes the keys of the job's own (GITHUB_OUTPUT's native, machine and
//! zig), which the maker action's cache names a kept Maker by, and `place` moves the one restored
//! into Zig's global cache. None restored places nothing, and the build compiles its own. Std
//! alone: run with `zig run`.
const std = @import("std");
const builtin = @import("builtin");
const maker = @import("held/maker.zig");

const usage = "kept-maker: usage: machine, or place <directory> <global cache>";

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len == 2 and std.mem.eql(u8, args[1], "machine")) {
        const output = init.environ_map.get("GITHUB_OUTPUT") orelse fail("kept-maker: the step has no GITHUB_OUTPUT\n", .{});
        const self = try maker.machine(a, io);
        // The Zig that runs this is the one the job builds with.
        try append(io, output, try a.print("native={s}\nmachine={s}\nzig={s}\n", .{ self.key, self.name, builtin.zig_version_string }));
        return note("kept-maker: this is {s}\n", .{self.name});
    }
    if (args.len != 4 or !std.mem.eql(u8, args[1], "place")) fail("{s}\n", .{usage});
    // An empty one is an unset ZIG_GLOBAL_CACHE_DIR, where the build would look elsewhere.
    if (args[3].len == 0) fail("kept-maker: place names no global cache\n", .{});
    note("kept-maker: {d} files into {s}\n", .{ try maker.place(a, io, args[2], args[3]), args[3] });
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

/// Written to stderr. A program whose stderr takes no line ends there, its status saying it failed.
fn note(comptime format: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    stderr.file_writer.interface.print(format, args) catch std.process.exit(1);
    stderr.file_writer.interface.flush() catch std.process.exit(1);
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    note(format, args);
    std.process.exit(1);
}
