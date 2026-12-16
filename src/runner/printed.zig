//! What a test printed, on its way to the build: text as it comes, and a count in place of bytes
//! that are no text. A failed comparison prints what it compared, and one of a slice into freed
//! memory printed 80 MB of it into a hosted job's log, whose failure no one could then find
//! (nightly 49719822960). Std alone, as the runner.
const std = @import("std");

pub const Printed = struct {
    /// The bytes left out since the last text written; none while text passes.
    skipped: u64 = 0,
    /// Whether the line being left out holds a byte that is no text.
    broken: bool = false,
    /// The line that may end what is left out, text so far.
    line: [least]u8 = undefined,
    len: usize = 0,
    /// The start of a character whose other bytes have not come.
    part: [4]u8 = undefined,
    part_len: usize = 0,

    /// The text in one line that ends what is left out. Memory holds shorter text by chance; a
    /// dispatcher's fence, a line of its own, is longer (`dispatch.fence`).
    const least = 16;

    /// Writes `bytes`, what came next, to `w`.
    pub fn write(p: *Printed, w: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
        var rest = bytes;
        while (p.part_len != 0 and rest.len != 0) {
            p.part[p.part_len] = rest[0];
            p.part_len += 1;
            rest = rest[1..];
            const whole = p.part[0..p.part_len];
            switch (character(whole)) {
                .partial => {},
                .text => {
                    p.part_len = 0;
                    try p.text(w, whole);
                },
                .none => {
                    // The last byte may start a character of its own.
                    const left = p.part_len - 1;
                    const last = p.part[left];
                    p.part_len = 0;
                    p.other(left);
                    try p.write(w, &.{last});
                },
            }
        }
        // Text is written in the longest pieces it comes in.
        var from: usize = 0;
        var at: usize = 0;
        while (at < rest.len) {
            const length = std.unicode.utf8ByteSequenceLength(rest[at]) catch 1;
            const next = rest[at..@min(at + length, rest.len)];
            switch (character(next)) {
                .text => {
                    if (p.skipped != 0) {
                        try p.text(w, next);
                        from = at + next.len;
                    }
                    at += next.len;
                },
                .partial => {
                    try w.writeAll(rest[from..at]);
                    @memcpy(p.part[0..next.len], next);
                    p.part_len = next.len;
                    return;
                },
                .none => {
                    try w.writeAll(rest[from..at]);
                    p.other(1);
                    at += 1;
                    from = at;
                },
            }
        }
        try w.writeAll(rest[from..]);
    }

    /// Writes what is left once nothing more comes.
    pub fn end(p: *Printed, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (p.part_len != 0) p.other(p.part_len);
        p.part_len = 0;
        if (p.skipped != 0) try p.resumeText(w);
    }

    fn other(p: *Printed, count: usize) void {
        p.skipped += p.len + count;
        p.len = 0;
        p.broken = true;
    }

    fn text(p: *Printed, w: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
        if (p.skipped == 0) return w.writeAll(bytes);
        const line_end = bytes[0] == '\n';
        if (p.broken or line_end) {
            p.skipped += p.len + bytes.len;
            p.len = 0;
            if (line_end) p.broken = false;
            return;
        }
        if (p.len + bytes.len <= p.line.len) {
            @memcpy(p.line[p.len..][0..bytes.len], bytes);
            p.len += bytes.len;
            if (p.len < least) return;
            return p.resumeText(w);
        }
        try p.resumeText(w);
        return w.writeAll(bytes);
    }

    fn resumeText(p: *Printed, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("[{d} bytes that are no text]\n{s}", .{ p.skipped, p.line[0..p.len] });
        p.skipped = 0;
        p.len = 0;
        p.broken = false;
    }
};

/// What `bytes`, at most one character's, are.
fn character(bytes: []const u8) enum { text, partial, none } {
    const length = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .none;
    if (length == 1) return switch (bytes[0]) {
        // Escape colors a terminal's text.
        '\t', '\n', '\r', 0x1b => .text,
        0...8, 11, 12, 14...0x1a, 0x1c...0x1f, 0x7f => .none,
        else => .text,
    };
    for (bytes[1..]) |byte| if (byte & 0xc0 != 0x80) return .none;
    if (bytes.len < length) return .partial;
    return if (std.unicode.utf8ValidateSlice(bytes)) .text else .none;
}
