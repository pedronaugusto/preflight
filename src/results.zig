//! What each test of a run did, as files another program reads: JUnit's XML, which the CI services
//! show, and JSON. One of each for a run of a binary, written as the run ends, whatever its tests
//! did (`-Dci-results`).
const std = @import("std");

/// The argument that names the directory a run writes its files in.
pub const flag = "--preflight-results=";

pub const Outcome = enum {
    passed,
    failed,
    skipped,
    /// Left out, as it had passed in an earlier run (`-Dci-unpassed`).
    passed_before,
    /// Never handed out: the time for the tests was over, or a repeated test had failed.
    not_run,
};

pub const Case = struct {
    /// The test's full name, as Zig gives it: its file's path, dotted, then `test.` and its own.
    test_name: []const u8,
    outcome: Outcome = .not_run,
    seconds: f64 = 0,
    leaks: usize = 0,
    logged_errors: usize = 0,
    /// What a failed one wrote.
    output: []const u8 = "",
};

pub const Suite = struct {
    artifact: []const u8,
    root: []const u8,
    /// `2/5`, or empty for all of the tests.
    shard: []const u8,
    seed: u32,
    seconds: f64,
    cases: []const Case,

    fn count(suite: Suite, outcomes: []const Outcome) usize {
        var found: usize = 0;
        for (suite.cases) |case| for (outcomes) |outcome| {
            found += @intFromBool(case.outcome == outcome);
        };
        return found;
    }
};

pub fn json(suite: Suite, w: *std.Io.Writer) std.Io.Writer.Error!void {
    // std.json, not strand: the test runner imports nothing but std.
    try std.json.Stringify.value(suite, .{ .whitespace = .indent_2 }, w);
    try w.writeByte('\n');
}

/// JUnit's form, as the services read it: a suite of cases, each by the container it is in
/// (`classname`) and its own name. A test that did not run is a skipped one, and says why.
pub fn junit(suite: Suite, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const failures = suite.count(&.{.failed});
    const skipped = suite.count(&.{ .skipped, .passed_before, .not_run });
    try w.print("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites tests=\"{d}\" failures=\"{d}\" skipped=\"{d}\" time=\"{d:.3}\">\n  <testsuite name=\"", .{ suite.cases.len, failures, skipped, suite.seconds });
    try escaped(w, suite.artifact, .attribute);
    try w.print("\" tests=\"{d}\" failures=\"{d}\" errors=\"0\" skipped=\"{d}\" time=\"{d:.3}\">\n    <properties>\n", .{ suite.cases.len, failures, skipped, suite.seconds });
    for ([_][2][]const u8{ .{ "root", suite.root }, .{ "shard", suite.shard } }) |property| {
        try w.print("      <property name=\"{s}\" value=\"", .{property[0]});
        try escaped(w, property[1], .attribute);
        try w.writeAll("\"/>\n");
    }
    try w.print("      <property name=\"seed\" value=\"{d}\"/>\n    </properties>\n", .{suite.seed});
    for (suite.cases) |case| {
        const container, const own = parts(case.test_name);
        try w.writeAll("    <testcase classname=\"");
        try escaped(w, if (container.len == 0) suite.artifact else container, .attribute);
        try w.writeAll("\" name=\"");
        try escaped(w, own, .attribute);
        try w.print("\" time=\"{d:.3}\"", .{case.seconds});
        switch (case.outcome) {
            .passed => try w.writeAll("/>\n"),
            .skipped => try w.writeAll("><skipped/></testcase>\n"),
            .passed_before => try w.writeAll("><skipped message=\"passed in an earlier run\"/></testcase>\n"),
            .not_run => try w.writeAll("><skipped message=\"did not run\"/></testcase>\n"),
            .failed => {
                try w.writeAll("><failure message=\"");
                if (case.leaks != 0) try w.print("leaked {d} allocations", .{case.leaks}) else if (case.logged_errors != 0) try w.print("logged {d} errors", .{case.logged_errors}) else try w.writeAll("failed");
                try w.writeAll("\">");
                try escaped(w, case.output, .text);
                try w.writeAll("</failure></testcase>\n");
            },
        }
    }
    try w.writeAll("  </testsuite>\n</testsuites>\n");
}

/// A test's container and its own name: `checks.glint` and `a name` of `checks.glint.test.a name`,
/// of `decltest` alike; one with no name is `test_0` of its container.
fn parts(name: []const u8) struct { []const u8, []const u8 } {
    for ([_][]const u8{ "test.", "decltest." }) |word| {
        if (std.mem.startsWith(u8, name, word)) return .{ "", name[word.len..] };
    }
    var at: ?usize = null;
    var after: usize = 0;
    // The first: a test's own name may hold the word too.
    for ([_][]const u8{ ".test.", ".decltest." }) |word| if (std.mem.find(u8, name, word)) |found| {
        if (at == null or found < at.?) {
            at = found;
            after = found + word.len;
        }
    };
    if (at) |end| return .{ name[0..end], name[after..] };
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return .{ "", name };
    return .{ name[0..dot], name[dot + 1 ..] };
}

/// `text` with U+FFFD for each byte that is no UTF-8, so JSON holds it as a string; `gpa`'s.
pub fn valid(gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    return gpa.print("{f}", .{std.unicode.fmtUtf8(text)});
}

/// `text` as XML 1.0 holds it, between tags or in an attribute, whose own line ends a reader makes
/// spaces of. What XML has no form for, a control
/// character or a byte that is no UTF-8, is U+FFFD.
fn escaped(w: *std.Io.Writer, text: []const u8, place: enum { text, attribute }) std.Io.Writer.Error!void {
    var at: usize = 0;
    while (at < text.len) {
        const length = std.unicode.utf8ByteSequenceLength(text[at]) catch 0;
        const point = text[at..@min(at + length, text.len)];
        if (length == 0 or !std.unicode.utf8ValidateSlice(point)) {
            try w.writeAll("\u{FFFD}");
            at += 1;
            continue;
        }
        if (length > 1) {
            const none = std.mem.eql(u8, point, "\u{FFFE}") or std.mem.eql(u8, point, "\u{FFFF}");
            try w.writeAll(if (none) "\u{FFFD}" else point);
        } else switch (text[at]) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\t', '\n' => |space| if (place == .text) try w.writeByte(space) else try w.print("&#{d};", .{space}),
            '\r' => try w.writeAll("&#13;"),
            0...8, 11, 12, 14...31 => try w.writeAll("\u{FFFD}"),
            else => |plain| try w.writeByte(plain),
        }
        at += length;
    }
}
