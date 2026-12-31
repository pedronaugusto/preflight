//! A coverage report in the forms other programs read: LCOV's, which editors, `genhtml` and the
//! coverage services take, and Cobertura's XML, GitLab's and Jenkins'. Each file by its path under
//! the package, its lines and its arms, which are LCOV's branches and Cobertura's conditions.
const std = @import("std");
const coverage = @import("coverage_report.zig");

/// A file's line and what is known of it: whether it ran, and its arms in order.
const Line = struct { number: u32, ran: bool, arms: []const bool };

/// The lines of `file` that hold code or an arm, in order; `a` is an arena. A line only an arm
/// starts on ran where one of its arms did.
fn linesOf(a: std.mem.Allocator, file: coverage.File) std.mem.Allocator.Error![]const Line {
    const Arm = struct { key: coverage.Branch, ran: bool };
    const arms = try a.alloc(Arm, file.branches.count());
    for (arms, file.branches.keys(), file.branches.values()) |*arm, key, ran| arm.* = .{ .key = key, .ran = ran };
    std.mem.sort(Arm, arms, {}, struct {
        fn before(_: void, x: Arm, y: Arm) bool {
            if (x.key.line != y.key.line) return x.key.line < y.key.line;
            if (x.key.column != y.key.column) return x.key.column < y.key.column;
            return x.key.ordinal < y.key.ordinal;
        }
    }.before);
    var numbers: std.array_hash_map.Auto(u32, bool) = .empty;
    for (file.lines.keys(), file.lines.values()) |number, ran| try numbers.put(a, number, ran);
    for (arms) |arm| {
        const entry = try numbers.getOrPut(a, arm.key.line);
        if (!entry.found_existing) entry.value_ptr.* = false;
        if (!file.lines.contains(arm.key.line)) entry.value_ptr.* = entry.value_ptr.* or arm.ran;
    }
    const lines = try a.alloc(Line, numbers.count());
    for (lines, numbers.keys(), numbers.values()) |*line, number, ran| {
        var own: std.ArrayList(bool) = .empty;
        for (arms) |arm| if (arm.key.line == number) try own.append(a, arm.ran);
        line.* = .{ .number = number, .ran = ran, .arms = own.items };
    }
    std.mem.sort(Line, lines, {}, struct {
        fn before(_: void, x: Line, y: Line) bool {
            return x.number < y.number;
        }
    }.before);
    return lines;
}

fn sortedPaths(a: std.mem.Allocator, report: coverage.Report) std.mem.Allocator.Error![]const []const u8 {
    const paths = try a.dupe([]const u8, report.files.keys());
    std.mem.sort([]const u8, paths, {}, struct {
        fn before(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.before);
    return paths;
}

/// What of `lines` and their arms ran.
const Ran = struct {
    lines: coverage.Tally = .{},
    arms: coverage.Tally = .{},

    fn add(ran: *Ran, lines: []const Line) void {
        for (lines) |line| {
            ran.lines.of += 1;
            ran.lines.ran += @intFromBool(line.ran);
            for (line.arms) |arm| {
                ran.arms.of += 1;
                ran.arms.ran += @intFromBool(arm);
            }
        }
    }
};

/// A share as Cobertura writes one, from 0 to 1.
fn rate(tally: coverage.Tally) f64 {
    return tally.percent() / 100;
}

/// LCOV's tracefile: a record a file. A counter says whether its code ran, never how often, so a
/// line that ran is given one run. `a` is an arena.
pub fn lcov(a: std.mem.Allocator, w: *std.Io.Writer, report: coverage.Report) (std.mem.Allocator.Error || std.Io.Writer.Error)!void {
    for (try sortedPaths(a, report)) |path| {
        const lines = try linesOf(a, report.files.get(path).?); // safe: the path is one of the report's
        var ran: Ran = .{};
        ran.add(lines);
        try w.print("TN:\nSF:{s}\n", .{path});
        for (lines) |line| for (line.arms, 0..) |arm, index| {
            // `-` where the line itself never ran, `0` where another way was taken.
            try w.print("BRDA:{d},0,{d},{s}\n", .{ line.number, index, if (arm) "1" else if (line.ran) "0" else "-" });
        };
        try w.print("BRF:{d}\nBRH:{d}\n", .{ ran.arms.of, ran.arms.ran });
        for (lines) |line| try w.print("DA:{d},{d}\n", .{ line.number, @intFromBool(line.ran) });
        try w.print("LF:{d}\nLH:{d}\nend_of_record\n", .{ ran.lines.of, ran.lines.ran });
    }
}

/// Cobertura's XML, a package a directory and a class a file, measured at `at`, seconds since the
/// epoch. `a` is an arena.
pub fn cobertura(a: std.mem.Allocator, w: *std.Io.Writer, report: coverage.Report, at: i64) (std.mem.Allocator.Error || std.Io.Writer.Error)!void {
    const Class = struct { path: []const u8, lines: []const Line, ran: Ran };
    var packages: std.array_hash_map.String(std.ArrayList(Class)) = .empty;
    var whole: Ran = .{};
    for (try sortedPaths(a, report)) |path| {
        const lines = try linesOf(a, report.files.get(path).?); // safe: the path is one of the report's
        var class: Class = .{ .path = path, .lines = lines, .ran = .{} };
        class.ran.add(lines);
        whole.add(lines);
        const entry = try packages.getOrPut(a, std.Io.Dir.path.dirnamePosix(path) orelse ".");
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(a, class);
    }
    try w.print("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE coverage SYSTEM \"http://cobertura.sourceforge.net/xml/coverage-04.dtd\">\n<coverage line-rate=\"{d:.4}\" branch-rate=\"{d:.4}\" lines-covered=\"{d}\" lines-valid=\"{d}\" branches-covered=\"{d}\" branches-valid=\"{d}\" complexity=\"0\" version=\"preflight\" timestamp=\"{d}\">\n  <sources><source>.</source></sources>\n  <packages>\n", .{ rate(whole.lines), rate(whole.arms), whole.lines.ran, whole.lines.of, whole.arms.ran, whole.arms.of, at });
    for (packages.keys(), packages.values()) |name, classes| {
        var ran: Ran = .{};
        for (classes.items) |class| ran.add(class.lines);
        try w.writeAll("    <package name=\"");
        try escaped(w, name);
        try w.print("\" line-rate=\"{d:.4}\" branch-rate=\"{d:.4}\" complexity=\"0\">\n      <classes>\n", .{ rate(ran.lines), rate(ran.arms) });
        for (classes.items) |class| {
            try w.writeAll("        <class name=\"");
            try escaped(w, std.Io.Dir.path.basenamePosix(class.path));
            try w.writeAll("\" filename=\"");
            try escaped(w, class.path);
            try w.print("\" line-rate=\"{d:.4}\" branch-rate=\"{d:.4}\" complexity=\"0\">\n          <methods/>\n          <lines>\n", .{ rate(class.ran.lines), rate(class.ran.arms) });
            for (class.lines) |line| {
                try w.print("            <line number=\"{d}\" hits=\"{d}\"", .{ line.number, @intFromBool(line.ran) });
                if (line.arms.len == 0) {
                    try w.writeAll(" branch=\"false\"/>\n");
                    continue;
                }
                var arms: coverage.Tally = .{ .of = line.arms.len };
                for (line.arms) |arm| arms.ran += @intFromBool(arm);
                try w.print(" branch=\"true\" condition-coverage=\"{d}% ({d}/{d})\"/>\n", .{ arms.ran * 100 / arms.of, arms.ran, arms.of });
            }
            try w.writeAll("          </lines>\n        </class>\n");
        }
        try w.writeAll("      </classes>\n    </package>\n");
    }
    try w.writeAll("  </packages>\n</coverage>\n");
}

/// A path as an attribute holds it.
fn escaped(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |byte| switch (byte) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        else => try w.writeByte(byte),
    };
}

fn example(a: std.mem.Allocator) !coverage.Report {
    var report: coverage.Report = .{};
    // Out of order, as merged dumps leave them.
    const nested = try report.file(a, "src/z.zig");
    try nested.mark(a, 9, false);
    try nested.mark(a, 3, true);
    try nested.branch(a, .{ .line = 3, .column = 20, .ordinal = 1 }, false);
    try nested.branch(a, .{ .line = 3, .column = 20, .ordinal = 0 }, true);
    try nested.branch(a, .{ .line = 9, .column = 4, .ordinal = 0 }, false);
    const root = try report.file(a, "root.zig");
    try root.mark(a, 1, true);
    try root.branch(a, .{ .line = 2, .column = 5, .ordinal = 0 }, true);
    return report;
}

test "LCOV's records hold each file's lines and arms in order, an arm of a line that never ran apart from one not taken" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.Io.Writer.Allocating = .init(a);
    try lcov(a, &text.writer, try example(a));
    try std.testing.expectEqualStrings(
        \\TN:
        \\SF:root.zig
        \\BRDA:2,0,0,1
        \\BRF:1
        \\BRH:1
        \\DA:1,1
        \\DA:2,1
        \\LF:2
        \\LH:2
        \\end_of_record
        \\TN:
        \\SF:src/z.zig
        \\BRDA:3,0,0,1
        \\BRDA:3,0,1,0
        \\BRDA:9,0,0,-
        \\BRF:3
        \\BRH:1
        \\DA:3,1
        \\DA:9,0
        \\LF:2
        \\LH:1
        \\end_of_record
        \\
    , text.written());
}

test "Cobertura's XML holds a package a directory and a class a file, a line's arms its conditions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.Io.Writer.Allocating = .init(a);
    try cobertura(a, &text.writer, try example(a), 1798675200);
    try std.testing.expectEqualStrings(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE coverage SYSTEM "http://cobertura.sourceforge.net/xml/coverage-04.dtd">
        \\<coverage line-rate="0.7500" branch-rate="0.5000" lines-covered="3" lines-valid="4" branches-covered="2" branches-valid="4" complexity="0" version="preflight" timestamp="1798675200">
        \\  <sources><source>.</source></sources>
        \\  <packages>
        \\    <package name="." line-rate="1.0000" branch-rate="1.0000" complexity="0">
        \\      <classes>
        \\        <class name="root.zig" filename="root.zig" line-rate="1.0000" branch-rate="1.0000" complexity="0">
        \\          <methods/>
        \\          <lines>
        \\            <line number="1" hits="1" branch="false"/>
        \\            <line number="2" hits="1" branch="true" condition-coverage="100% (1/1)"/>
        \\          </lines>
        \\        </class>
        \\      </classes>
        \\    </package>
        \\    <package name="src" line-rate="0.5000" branch-rate="0.3333" complexity="0">
        \\      <classes>
        \\        <class name="z.zig" filename="src/z.zig" line-rate="0.5000" branch-rate="0.3333" complexity="0">
        \\          <methods/>
        \\          <lines>
        \\            <line number="3" hits="1" branch="true" condition-coverage="50% (1/2)"/>
        \\            <line number="9" hits="0" branch="true" condition-coverage="0% (0/1)"/>
        \\          </lines>
        \\        </class>
        \\      </classes>
        \\    </package>
        \\  </packages>
        \\</coverage>
        \\
    , text.written());
}
