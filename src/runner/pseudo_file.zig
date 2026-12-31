//! A file the kernel writes as it is read (Linux's `/proc`), read whole. Its stated size is 0
//! whatever it holds, and a read that asks for the size first, as std's `Dir.readFileAlloc` does,
//! ends there with nothing and no error. Std alone, as the bound program it is compiled into.
const std = @import("std");

/// What the file at `path` under `dir` holds to its end, at most `limit` bytes of it, the
/// caller's. A stream's read, which asks for no size.
pub fn read(io: std.Io, dir: std.Io.Dir, path: []const u8, gpa: std.mem.Allocator, limit: usize) std.Io.Dir.ReadFileAllocError![]u8 {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var reader = file.readerStreaming(io, &.{});
    return reader.interface.allocRemaining(gpa, .limited(limit)) catch |err| switch (err) {
        error.ReadFailed => reader.err.?, // safe: the reader names the error of every read it fails
        else => |e| e,
    };
}
