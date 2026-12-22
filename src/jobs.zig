//! How many jobs a build that preflight starts runs at once. The `-j` of the build that starts it
//! cannot reach it: Zig's maker keeps the count, and neither the build script nor a run's
//! environment is told of it. `PREFLIGHT_JOBS` is, by every run's environment and every run within
//! it, so a machine that gives a build two cores gives it two in all its builds.
const std = @import("std");

pub const variable = "PREFLIGHT_JOBS";

/// The count `environ` names, at least 1, or null for Zig's own default (a job per CPU) where it
/// is unset or empty. Anything else is refused.
pub fn from(environ: *const std.process.Environ.Map) error{InvalidJobs}!?u32 {
    const text = environ.get(variable) orelse return null;
    // A job the plan sizes none for is given the variable empty.
    if (text.len == 0) return null;
    const count = std.fmt.parseUnsigned(u32, text, 10) catch return error.InvalidJobs;
    if (count == 0) return error.InvalidJobs;
    return count;
}

/// `argv`, a command that builds, held to `count` jobs: `-j<count>` after its own words, before
/// those that go to the steps' runs (`--`). One that names its jobs itself keeps them.
pub fn held(a: std.mem.Allocator, argv: []const []const u8, count: ?u32) std.mem.Allocator.Error![]const []const u8 {
    const jobs = count orelse return a.dupe([]const u8, argv);
    const end = for (argv, 0..) |word, index| {
        if (std.mem.startsWith(u8, word, "-j")) return a.dupe([]const u8, argv);
        if (std.mem.eql(u8, word, "--")) break index;
    } else argv.len;
    return std.mem.concat(a, []const u8, &.{ argv[0..end], &.{try a.print("-j{d}", .{jobs})}, argv[end..] });
}

test "a build is held to the jobs PREFLIGHT_JOBS names, and to Zig's default where it names none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    try std.testing.expectEqual(null, try from(&environ));
    try environ.put(variable, "");
    try std.testing.expectEqual(null, try from(&environ));
    try environ.put(variable, "2");
    try std.testing.expectEqual(2, try from(&environ));
    for ([_][]const u8{ "0", "many", "-2" }) |bad| {
        try environ.put(variable, bad);
        try std.testing.expectError(error.InvalidJobs, from(&environ));
    }
    for ([_]struct { given: []const []const u8, count: ?u32 = 2, wanted: []const []const u8 }{
        .{ .given = &.{ "zig", "build", "check" }, .wanted = &.{ "zig", "build", "check", "-j2" } },
        .{ .given = &.{ "zig", "build", "check" }, .count = null, .wanted = &.{ "zig", "build", "check" } },
        .{ .given = &.{ "bay", "dev", "check", "--", "-j9" }, .wanted = &.{ "bay", "dev", "check", "-j2", "--", "-j9" } },
        .{ .given = &.{ "zig", "build", "-j1", "check" }, .wanted = &.{ "zig", "build", "-j1", "check" } },
    }) |case| try std.testing.expectEqualDeep(case.wanted, try held(a, case.given, case.count));
}
