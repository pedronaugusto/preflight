//! The errors at a place in what a program prints, for a caller that names why it failed: a long
//! build leaves the first far above the last lines that are kept of a run (`bounded.Said`). Std alone.
const std = @import("std");

/// Reads a stream for the lines that say an error at its place, as Zig and Clang print one:
/// `<file>:<line>:<column>: error: <what>`: the first of them, kept to its first `most` bytes, and
/// how many there are.
pub const PrintedErrors = struct {
    count: usize = 0,
    kept: [most]u8 = undefined,
    kept_len: usize = 0,
    /// The line being read, as much of it as is kept.
    line: [most]u8 = undefined,
    len: usize = 0,

    const most = 600;

    /// Takes the stream's next `bytes`, wherever they were cut; whether an error's line ended in them.
    pub fn read(e: *PrintedErrors, bytes: []const u8) bool {
        const before = e.count;
        var rest = bytes;
        while (true) {
            const end = std.mem.findScalar(u8, rest, '\n');
            const piece = rest[0 .. end orelse rest.len];
            const part = piece[0..@min(piece.len, most - e.len)];
            @memcpy(e.line[e.len..][0..part.len], part);
            e.len += part.len;
            if (end == null) return e.count != before;
            const line = std.mem.trimEnd(u8, e.line[0..e.len], "\r");
            if (std.mem.find(u8, line, ": error: ") != null) e.add(line, 1);
            e.len = 0;
            rest = rest[end.? + 1 ..];
        }
    }

    /// Counts `count` more errors, the first of them `line`.
    pub fn add(e: *PrintedErrors, line: []const u8, count: usize) void {
        if (e.count == 0) {
            @memcpy(e.kept[0..line.len], line);
            e.kept_len = line.len;
        }
        e.count += count;
    }

    /// The first error's line, empty where there was none.
    pub fn first(e: *const PrintedErrors) []const u8 {
        return e.kept[0..e.kept_len];
    }
};

test "a run's errors are read from its output however that is cut: the first and how many, and only of lines that have their place" {
    const printed = "error: 1 compilation errors\nfailed command: zig build-obj\nsrc/a.zig:3:9: error: not testing\r\nsrc/b.zig:1:1: error: a later one\nBuild Summary: 1/3 steps succeeded\n";
    for (1..printed.len) |size| {
        var errors: PrintedErrors = .{};
        var said = false;
        var pieces = std.mem.window(u8, printed, size, size);
        while (pieces.next()) |piece| said = errors.read(piece) or said;
        try std.testing.expect(said);
        try std.testing.expectEqualStrings("src/a.zig:3:9: error: not testing", errors.first());
        try std.testing.expectEqual(@as(usize, 2), errors.count);
    }
    var none: PrintedErrors = .{};
    try std.testing.expect(!none.read("error: 1 compilation errors\nsrc/a.zig:3:9: error: cut before its end"));
    try std.testing.expectEqualStrings("", none.first());
    // A line longer than what is kept of one is found by its start.
    var long: PrintedErrors = .{};
    try std.testing.expect(long.read("a.zig:1:1: error: " ++ @as([4000]u8, @splat('x')) ++ "\n"));
    try std.testing.expect(std.mem.startsWith(u8, long.first(), "a.zig:1:1: error: xxx"));
}
