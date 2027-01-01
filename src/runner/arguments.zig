//! A process's words as macOS keeps them: what the CPU time's reading (`cputime.zig`) and the
//! command line of the process that started this one (`parent.zig`) both read. The system's calls
//! alone, and std's, as the programs they are compiled into.
const std = @import("std");
const builtin = @import("builtin");

/// The words processes were started with, macOS's by `KERN_PROCARGS2`.
pub const Arguments = struct {
    /// As long as the system's longest arguments and environment (`kern.argmax`), as `ps` reads
    /// them: a process's arguments are copied with its environment, and into less room than the
    /// two take goes their end, which is the environment's, with nothing said of it.
    room: []u8,

    pub fn init(gpa: std.mem.Allocator) !Arguments {
        var mib = [_]c_int{ std.c.CTL.KERN, std.c.KERN.ARGMAX };
        var argmax: c_int = 0;
        var size: usize = @sizeOf(c_int);
        if (std.c.sysctl(&mib, mib.len, &argmax, &size, null, 0) != 0 or argmax <= 0) return error.ArgumentsUnsized;
        return .{ .room = try gpa.alloc(u8, @intCast(argmax)) };
    }

    pub fn deinit(held: Arguments, gpa: std.mem.Allocator) void {
        gpa.free(held.room);
    }

    /// `pid`'s words, each ending in a NUL, in the room until the next are read. The system
    /// writes their count, the executable's path, NULs to align, then the words. Null for a
    /// process that ended or is not this user's to read.
    pub fn words(held: Arguments, pid: std.posix.pid_t) ?[]u8 {
        var mib = [_]c_int{ std.c.CTL.KERN, std.c.KERN.PROCARGS2, pid };
        var size: usize = held.room.len;
        if (std.c.sysctl(&mib, mib.len, held.room.ptr, &size, null, 0) != 0 or size < @sizeOf(c_int)) return null;
        const text = held.room[0..size];
        const count: usize = @intCast(@max(0, std.mem.readInt(c_int, text[0..@sizeOf(c_int)], builtin.target.cpu.arch.endian())));
        var at = std.mem.findScalarPos(u8, text, @sizeOf(c_int), 0) orelse return null;
        while (at < text.len and text[at] == 0) at += 1;
        const start = at;
        var seen: usize = 0;
        while (at < text.len and seen < count) : (at += 1) {
            if (text[at] == 0) seen += 1;
        }
        return text[start..at];
    }
};
