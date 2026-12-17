//! The actions a GitHub workflow uses: every `uses` key of its YAML, in block style or flow
//! style (`- {uses: o/r@v1}`), with the value it names. Read by strand's YAML parser, so the
//! keys and values are what YAML makes of them: an escaped or quoted key, an alias, an explicit
//! `?` key and a folded scalar are read as YAML decodes them, and a block scalar's text (a
//! `run: |` script) is text, not keys. A workflow YAML refuses, and a `uses` naming no string,
//! is an error at its line, as a check that skipped it would pass it.
const std = @import("std");
const strand = @import("strand");
const Value = strand.yaml.Value;

pub const Use = struct { value: []const u8, line: usize };

/// Why a workflow could not be read, and where.
pub const Problem = struct { line: usize, what: []const u8 };

pub const Error = error{ Unreadable, OutOfMemory };

/// Every `uses` value of the YAML `text`, in order.
pub fn uses(a: std.mem.Allocator, text: []const u8, problem: *Problem) Error![]const Use {
    var diagnostics: strand.core.Diagnostics = .{};
    const document = strand.yaml.parseLeaky(Value, a, text, .{ .diagnostics = &diagnostics }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // GitHub refuses the whole file at load, every job of the run with it, before a step.
        error.DuplicateField => return fail(problem, diagnostics.line orelse 1, "a key is given twice in one mapping, which GitHub refuses as it loads the file"),
        else => return fail(problem, diagnostics.line orelse 1, "the YAML does not parse"),
    };
    var found: Found = .{ .a = a, .text = text, .problem = problem };
    try found.walk(document, 1);
    return found.out.items;
}

/// The `uses` values read so far, and where in the text the last one was found.
const Found = struct {
    a: std.mem.Allocator,
    text: []const u8,
    problem: *Problem,
    out: std.ArrayList(Use) = .empty,
    /// Where the search for a value YAML decoded, and so copied, goes on from.
    after: usize = 0,

    fn walk(found: *Found, value: Value, line: usize) Error!void {
        switch (value) {
            .sequence => |items| for (items) |item| try found.walk(item, line),
            .mapping => |entries| for (entries) |entry| {
                if (entry.key == .string and std.mem.eql(u8, entry.key.string, "uses")) {
                    if (entry.value != .string) return fail(found.problem, found.lineNear(line), "`uses` names no action as a string");
                    try found.out.append(found.a, .{ .value = entry.value.string, .line = found.lineOf(entry.value.string) });
                    continue;
                }
                try found.walk(entry.value, line);
            },
            else => {},
        }
    }

    /// The line `value` was read from: where it lies in the text when the parser borrowed it,
    /// else where it is next written as it reads, past the last one found.
    fn lineOf(found: *Found, value: []const u8) usize {
        const start = @intFromPtr(found.text.ptr);
        const at = @intFromPtr(value.ptr);
        const offset = if (at >= start and at - start <= found.text.len)
            at - start
        else
            std.mem.findPos(u8, found.text, found.after, value) orelse found.after;
        found.after = offset;
        return lineAt(found.text, offset);
    }

    /// The line of the last value found, for a `uses` that names none.
    fn lineNear(found: *const Found, fallback: usize) usize {
        return if (found.out.items.len == 0) fallback else lineAt(found.text, found.after);
    }
};

/// The line, from 1, that `offset` of `text` is on.
fn lineAt(text: []const u8, offset: usize) usize {
    return std.mem.countScalar(u8, text[0..@min(offset, text.len)], '\n') + 1;
}

fn fail(problem: *Problem, line: usize, what: []const u8) error{Unreadable} {
    problem.* = .{ .line = line, .what = what };
    return error.Unreadable;
}

fn expectUses(text: []const u8, want: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problem: Problem = .{ .line = 0, .what = "" };
    const got = try uses(arena.allocator(), text, &problem);
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |value, use| try std.testing.expectEqualStrings(value, use.value);
}

fn expectUnreadable(text: []const u8, what: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problem: Problem = .{ .line = 0, .what = "" };
    try std.testing.expectError(error.Unreadable, uses(arena.allocator(), text, &problem));
    try std.testing.expect(std.mem.find(u8, problem.what, what) != null);
}

test "uses is read in block style and flow style alike, quoted or not, a comment beside it" {
    try expectUses(
        \\jobs:
        \\  a:
        \\    steps:
        \\      - uses: actions/checkout@v4 # v4
        \\      - {uses: mlugg/setup-zig@v2, with: {version: 0.17.0}}
        \\      - "uses": 'o/r@main'
        \\    uses: "o/r/.github/workflows/zig.yml@main"
        \\  b: {steps: [{"uses":"x/y@v1"}, {run: echo}]}
        \\
    , &.{ "actions/checkout@v4", "mlugg/setup-zig@v2", "o/r@main", "o/r/.github/workflows/zig.yml@main", "x/y@v1" });
}

test "a block scalar's text holds no keys, however it is indented past its key" {
    try expectUses(
        \\steps:
        \\  - run: |
        \\      echo uses: not/an@action
        \\    uses: o/r@v1
        \\  - name: >-
        \\        uses: still/text@v0
        \\
        \\        uses: and/more@v0
        \\    uses: p/q@v2
        \\
    , &.{ "o/r@v1", "p/q@v2" });
}

test "a block scalar is measured from its entry's indentation, past a non-ASCII anchor before its key" {
    try expectUses(
        \\&ä run: |
        \\  uses: not/an@action
        \\steps:
        \\  - &ünïcode run: |
        \\      uses: still/text@v0
        \\    uses: o/r@v1
        \\  - |
        \\    uses: text/too@v0
        \\uses: p/q@v2
        \\
    , &.{ "o/r@v1", "p/q@v2" });
}

test "each use is named at its line, borrowed from the text or found there once YAML decoded it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problem: Problem = .{ .line = 0, .what = "" };
    const got = try uses(arena.allocator(), "steps:\n  - uses: o/r@v1\n  - run: echo\n  - uses: \"o/r@\\x6dain\"\n", &problem);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqual(@as(usize, 2), got[0].line);
    try std.testing.expectEqualStrings("o/r@main", got[1].value);
    try std.testing.expect(got[1].line >= 2);
}

test "what YAML decodes is read as YAML reads it, an alias and an escaped key among them" {
    try expectUses("a: &checkout actions/checkout@v4\nsteps:\n  - uses: *checkout\n", &.{"actions/checkout@v4"});
    try expectUses("steps:\n  - \"u\\x73es\": o/r@main\n", &.{"o/r@main"});
    try expectUses("steps:\n  - ? uses\n    : o/r@v1\n", &.{"o/r@v1"});
    try expectUses("steps:\n  - uses: 'o/r@it''s'\n", &.{"o/r@it's"});
    // A run script's escapes are its own: only keys and what `uses` names are read.
    try expectUses("steps:\n  - run: \"echo \\\"hi\\\"\"\n    uses: o/r@v1\n  - uses:\n      o/r@v2\n", &.{ "o/r@v1", "o/r@v2" });
}

test "a workflow YAML refuses, and a uses naming no string, are errors at their line" {
    try expectUnreadable("steps:\n  - uses: *nowhere\n", "does not parse");
    try expectUnreadable("steps: [{uses: o/r@v1}\n", "does not parse");
    try expectUnreadable("steps:\n  - uses:\n    with: {}\n", "names no action");
    try expectUnreadable("steps:\n  - uses: {o: r}\n", "names no action");
}

test "a key given twice in one mapping refuses, as GitHub refuses the file, at the second one's line" {
    // preflight a6b784b's setup action gave `compiled-count` two `default:` lines; every job of
    // its ci 50159536078 failed to load the action, and no local check read the file so.
    const text = "inputs:\n  compiled-count:\n    description: The archives\n    default: ''\n    default: ''\n  replay:\n    default: ''\n";
    try expectUnreadable(text, "a key is given twice");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problem: Problem = .{ .line = 0, .what = "" };
    try std.testing.expectError(error.Unreadable, uses(arena.allocator(), text, &problem));
    try std.testing.expectEqual(@as(usize, 5), problem.line);
}
