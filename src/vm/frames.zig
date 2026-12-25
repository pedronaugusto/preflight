//! The host's input as preflight-vm sends it to a machine (`host.zig`): frames, each a
//! little-endian u32 length and that many bytes, and an empty one at the input's end. Both
//! machines' first processes (`guest.zig`, `freebsd/guest.zig`) read them here and give the
//! program each byte as it takes it: what its pipe has no room for waits, and the first
//! process goes on carrying what the program writes, which it may want taken before it reads.
const std = @import("std");

pub const Frames = struct {
    /// The length bytes of a frame not wholly arrived.
    header: [4]u8 = undefined,
    header_len: usize = 0,
    /// What is left of the frame being given.
    left: usize = 0,
    /// What came from the host and is not given yet, the caller's.
    waiting: []const u8 = "",
    /// Whether the empty frame came: the program's input ends.
    ended: bool = false,

    /// Takes `bytes` as the host sent them, the last ones all given (`next` said null). They
    /// stay the caller's, unchanged until all are given.
    pub fn arrived(f: *Frames, bytes: []const u8) void {
        if (f.waiting.len != 0) @panic("the host's input was read on before what came was given");
        f.waiting = bytes;
    }

    /// The program's next bytes; null once all that arrived are given, or the input ended.
    pub fn next(f: *Frames) ?[]const u8 {
        while (f.waiting.len > 0 and !f.ended) {
            if (f.left > 0) return f.waiting[0..@min(f.left, f.waiting.len)];
            const take = @min(f.header.len - f.header_len, f.waiting.len);
            @memcpy(f.header[f.header_len..][0..take], f.waiting[0..take]);
            f.header_len += take;
            f.waiting = f.waiting[take..];
            if (f.header_len < f.header.len) break;
            f.header_len = 0;
            f.left = std.mem.readInt(u32, &f.header, .little);
            f.ended = f.left == 0;
        }
        f.waiting = "";
        return null;
    }

    /// The program took the first `count` of `next`'s bytes.
    pub fn given(f: *Frames, count: usize) void {
        f.left -= count;
        f.waiting = f.waiting[count..];
    }
};

test "input arrives whole at a program that takes a few bytes at a time, however its frames were cut on the way" {
    const sent = "\x05\x00\x00\x00hello\x01\x00\x00\x00 \x05\x00\x00\x00world\x00\x00\x00\x00";
    for (1..sent.len + 1) |cut| for (1..4) |room| {
        var frames: Frames = .{};
        var taken: std.ArrayList(u8) = .empty;
        defer taken.deinit(std.testing.allocator);
        var chunks = std.mem.window(u8, sent, cut, cut);
        while (chunks.next()) |chunk| {
            try std.testing.expect(!frames.ended);
            frames.arrived(chunk);
            while (frames.next()) |bytes| {
                // The pipe has room for these alone; the rest waits, still there to be asked for.
                const count = @min(bytes.len, room);
                try taken.appendSlice(std.testing.allocator, bytes[0..count]);
                frames.given(count);
            }
            try std.testing.expectEqual(@as(usize, 0), frames.waiting.len);
        }
        try std.testing.expectEqualStrings("hello world", taken.items);
        try std.testing.expect(frames.ended);
    };
}
