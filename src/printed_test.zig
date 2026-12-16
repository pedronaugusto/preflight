//! What the supervisor writes of what a test printed (`runner/printed.zig`), by the module name the
//! gate gives every test: the runner holds the file, and naming it by path would hold it twice.
const std = @import("std");
const Printed = @import("preflight_printed").Printed;
const Mark = @import("preflight_printed").Mark;

fn expectPrinted(expected: []const u8, given: []const u8) !void {
    // However the bytes are cut as they come, what is written is the same.
    for ([_]usize{ 1, 2, 3, 7, given.len }) |piece| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var printed: Printed = .{};
        var pieces = std.mem.window(u8, given, piece, piece);
        while (pieces.next()) |next| try printed.write(&out.writer, next);
        try printed.end(&out.writer);
        try std.testing.expectEqualStrings(expected, out.written());
    }
}

test "text passes as it came, its characters, colors and unended line too" {
    const given = "expected 1, found 2\n\x1b[31mred\x1b[0m\ttab\r\n\u{2403} caf\u{e9} \u{1f600}\nno end";
    try expectPrinted(given, given);
}

test "bytes that are no text are counted, through the short text among them, up to the next line" {
    try expectPrinted("found this:\nab[14 bytes that are no text]\nsrc/a.zig:1:1: failed here\n", "found this:\nab\x00\xff\x01text\nELF\n\x7f\nsrc/a.zig:1:1: failed here\n");
    // A character cut short, and what ends in no text.
    try expectPrinted("ab[2 bytes that are no text]\n", "ab\xe2\x90");
}

test "a dispatcher's fence after bytes that are no text is still a line of its own" {
    var buffer: [128]u8 = undefined;
    const fence = try std.mem.print(&buffer, "\n{s}:{d}\n", .{ "0123456789abcdef", 7 });
    const given = try std.mem.concat(std.testing.allocator, u8, &.{ "\x00\x01\x02", fence });
    defer std.testing.allocator.free(given);
    try expectPrinted("[4 bytes that are no text]\n0123456789abcdef:7\n", given);
}

test "a mark is taken out of the output however it is cut, and what only starts as one stays" {
    const token = "0123456789abcdef";
    const whole: Mark = .of(token);
    const other: Mark = .of("fedcba9876543210");
    const given = try std.mem.concat(std.testing.allocator, u8, &.{ &whole.text, "said", &whole.text, &whole.text, "\x00pre", whole.text[0..20], &whole.text, &other.text, "end", whole.text[0..5] });
    defer std.testing.allocator.free(given);
    const expected = try std.mem.concat(std.testing.allocator, u8, &.{ "|said||\x00pre", whole.text[0..20], "|", &other.text, "end", whole.text[0..5] });
    defer std.testing.allocator.free(expected);
    for ([_]usize{ 1, 2, 3, 7, 36, given.len }) |piece| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var mark: Mark = .of(token);
        var pieces = std.mem.window(u8, given, piece, piece);
        while (pieces.next()) |next| {
            var rest = next;
            while (rest.len != 0) {
                const step = mark.step(rest);
                try out.writer.writeAll(step.text);
                if (step.whole) try out.writer.writeByte('|');
                rest = rest[step.taken..];
            }
        }
        try out.writer.writeAll(mark.rest());
        try std.testing.expectEqualStrings(expected, out.written());
    }
}
