//! The first compile error in what a program prints, for a caller that names why it failed: a long
//! build leaves it far above the last lines that are kept of a run (`bounded.Said`). Std alone.
const std = @import("std");

/// Reads a stream for the first line that says a compile error at its place, as Zig and Clang
/// print one: `<file>:<line>:<column>: error: <what>`. The line is kept to its first `most` bytes.
pub const ErrorLine = struct {
    line: [most]u8 = undefined,
    len: usize = 0,
    /// Whether `line` is that line; until then it is the line being read.
    found: bool = false,

    const most = 600;

    /// Takes the stream's next `bytes`, wherever they were cut; whether the line is found.
    pub fn read(e: *ErrorLine, bytes: []const u8) bool {
        var rest = bytes;
        while (!e.found) {
            const end = std.mem.findScalar(u8, rest, '\n');
            const piece = rest[0 .. end orelse rest.len];
            const kept = piece[0..@min(piece.len, most - e.len)];
            @memcpy(e.line[e.len..][0..kept.len], kept);
            e.len += kept.len;
            if (end == null) break;
            e.found = std.mem.find(u8, e.line[0..e.len], ": error: ") != null;
            if (!e.found) e.len = 0;
            rest = rest[end.? + 1 ..];
        }
        return e.found;
    }

    pub fn text(e: *const ErrorLine) []const u8 {
        return if (e.found) std.mem.trimEnd(u8, e.line[0..e.len], "\r") else "";
    }
};

test "a run's first compile error is read from its output however that is cut, and only a line that has its place" {
    const printed = "error: 1 compilation errors\nfailed command: zig build-obj\nsrc/a.zig:3:9: error: not testing\r\nsrc/b.zig:1:1: error: a later one\nBuild Summary: 1/3 steps succeeded\n";
    for (1..printed.len) |size| {
        var first: ErrorLine = .{};
        var pieces = std.mem.window(u8, printed, size, size);
        while (pieces.next()) |piece| if (first.read(piece)) break;
        try std.testing.expectEqualStrings("src/a.zig:3:9: error: not testing", first.text());
    }
    var none: ErrorLine = .{};
    try std.testing.expect(!none.read("error: 1 compilation errors\nsrc/a.zig:3:9: error: cut before its end"));
    try std.testing.expectEqualStrings("", none.text());
    // A line longer than what is kept of one is found by its start.
    var long: ErrorLine = .{};
    try std.testing.expect(long.read("a.zig:1:1: error: " ++ @as([4000]u8, @splat('x')) ++ "\n"));
    try std.testing.expect(std.mem.startsWith(u8, long.text(), "a.zig:1:1: error: xxx"));
}
