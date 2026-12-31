//! The least of itself a package has its tests run, and the coverage report held to it.
const std = @import("std");
const src = @import("source.zig");
const counted = @import("coverage_report.zig");

/// The least share of the package's lines and branches its tests are to run, in percent
/// (`ci/preflight.json`'s `coverage`); none where the package asks for none.
pub const Least = struct {
    lines: ?u8 = null,
    branches: ?u8 = null,

    pub const key = "coverage";

    /// What `value`, the key's, asks; refused where it is no such object.
    pub fn parse(value: src.Value) error{InvalidLeast}!Least {
        if (value != .object or value.object.len == 0) return error.InvalidLeast;
        var least: Least = .{};
        for (value.object) |member| {
            const share = std.math.cast(u8, src.integer(member.value) orelse return error.InvalidLeast) orelse return error.InvalidLeast;
            if (share == 0 or share > 100) return error.InvalidLeast;
            if (std.mem.eql(u8, member.key, "lines")) least.lines = share else if (std.mem.eql(u8, member.key, "branches")) least.branches = share else return error.InvalidLeast;
        }
        return least;
    }

    pub fn read(c: *src.Context) !?Least {
        const value = src.get(try c.options("ci/preflight.json"), key);
        if (value == .null_value) return null;
        return parse(value) catch {
            c.fail("ci/preflight.json: `" ++ key ++ "` " ++ wanted, .{});
            return null;
        };
    }

    pub const wanted = "is the least percent of the package's `lines`, of its `branches` or of both that its tests run, each a whole number from 1 to 100";

    /// Fails the run for each share under its least. Compared as counts, so no rounding passes one.
    pub fn hold(least: Least, c: *src.Context, report: counted.Report) void {
        const whole = counted.totals(report);
        for ([_]struct { []const u8, ?u8, counted.Tally }{ .{ "lines", least.lines, whole.lines }, .{ "branches", least.branches, whole.branches } }) |each| {
            const name, const asked, const tally = each;
            const share = asked orelse continue;
            if (tally.of == 0 or @as(u128, tally.ran) * 100 >= @as(u128, tally.of) * share) continue;
            c.fail("ci-coverage: the tests run {d} of {d} {s}, {d:.2}%, under the {d}% `" ++ key ++ "` in ci/preflight.json asks", .{ tally.ran, tally.of, name, tally.percent(), share });
        }
    }
};

test "a least share of the lines or branches fails a report under it, by its counts, and none asks nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var report: counted.Report = .{};
    // Two lines of three, one branch of two.
    const file = try report.file(a, "a.zig");
    for ([_]bool{ true, true, false }, 1..) |ran, line| try file.mark(a, @intCast(line), ran);
    for ([_]bool{ true, false }, 0..) |ran, ordinal| try file.branch(a, .{ .line = 1, .column = 1, .ordinal = @intCast(ordinal) }, ran);
    for ([_]struct { asks: []const u8, said: []const u8 }{
        .{ .asks = "{\"lines\": 66}", .said = "" },
        .{ .asks = "{\"lines\": 67}", .said = "the tests run 2 of 3 lines, 66.67%, under the 67% `coverage` in ci/preflight.json asks" },
        .{ .asks = "{\"lines\": 1, \"branches\": 50}", .said = "" },
        .{ .asks = "{\"branches\": 51}", .said = "the tests run 1 of 2 branches, 50.00%, under the 51%" },
    }) |case| {
        var held: std.Io.Writer.Allocating = .init(a);
        var c: src.Context = .{ .a = a, .io = std.testing.io, .held = &held };
        const least: Least = try .parse(try src.parseValue(a, case.asks));
        least.hold(&c, report);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.said.len != 0)), c.errors);
        try std.testing.expect(std.mem.find(u8, held.written(), case.said) != null);
    }
    for ([_][]const u8{ "80", "{}", "{\"lines\": 0}", "{\"lines\": 101}", "{\"lines\": \"80\"}", "{\"functions\": 80}" }) |bad| try std.testing.expectError(error.InvalidLeast, Least.parse(try src.parseValue(a, bad)));
}
