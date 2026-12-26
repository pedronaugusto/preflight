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

test "a file whose stated size is 0 is read to its end, and one past the limit is refused" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const line = "maker\x00build\x00--zig-lib=/" ++ @as([400]u8, @splat('z')) ++ "\x00-j3\x00";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "cmdline", .data = line });
    // An Io that states every file's size as /proc states its own.
    var vtable = testing.io.vtable.*;
    vtable.fileStat = struct {
        fn stat(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            var stated = try testing.io.vtable.fileStat(userdata, file);
            stated.size = 0;
            return stated;
        }
    }.stat;
    const io: std.Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    const held = try read(io, tmp.dir, "cmdline", testing.allocator, line.len);
    defer testing.allocator.free(held);
    try testing.expectEqualStrings(line, held);
    try testing.expectError(error.StreamTooLong, read(io, tmp.dir, "cmdline", testing.allocator, line.len - 1));
}
