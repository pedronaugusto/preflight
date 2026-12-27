//! How many jobs a build that preflight starts runs at once: as many as the build it is started
//! in, whose `-j` `outer.zig` reads and hands on as `PREFLIGHT_JOBS`, by every run's environment
//! and every run within it. A machine that gives a build two cores gives it two in all its builds.
//! Each build is started with `held`, the one place its `-j` is written.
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

/// Whether `argv` runs a Zig build: `zig build`, or bay's development build.
pub fn builds(argv: []const []const u8) bool {
    if (argv.len < 2) return false;
    const program = std.Io.Dir.path.stem(argv[0]);
    return (std.mem.eql(u8, program, "zig") and std.mem.eql(u8, argv[1], "build")) or (std.mem.eql(u8, program, "bay") and std.mem.eql(u8, argv[1], "dev"));
}

/// The fewer of two counts, null being Zig's own default, a job per CPU.
pub fn fewer(one: ?u32, other: ?u32) ?u32 {
    return @min(one orelse return other, other orelse return one);
}

/// What each of `among` builds that start side by side runs at once, so that together they run no
/// more jobs than `count`, null being a job per CPU of `cpus`. Each gets one at least: the build they
/// start in holds how many of them run at once by its own jobs. A build runs one step past its
/// jobs, on the thread that finds them all taken.
pub fn dealt(count: ?u32, among: u32, cpus: usize) ?u32 {
    if (among <= 1) return count;
    return @max(1, (count orelse std.math.lossyCast(u32, cpus)) / among);
}

/// The `-j` in `line`, the words a process was started with, where that process is Zig's Maker
/// running a build (`<maker> build --zig-lib=<dir> ... <what zig build was given>`): the last one
/// before `--`, as Zig reads it. Null for any other process, for a build given none, and for one
/// that holds it to nothing on a machine of `cpus`: a compile apart's (`compiling.jobs`) is far
/// past them, and a build within it runs a job per CPU as any other.
pub fn ofBuild(line: []const []const u8, cpus: usize) ?u32 {
    if (line.len < 3 or !std.mem.eql(u8, line[1], "build") or !std.mem.startsWith(u8, line[2], "--zig-lib=")) return null;
    var count: ?u32 = null;
    for (line[3..]) |word| {
        if (std.mem.eql(u8, word, "--")) break;
        const text = std.mem.cutPrefix(u8, word, "-j") orelse continue;
        // glint-ignore: Z026 -- the Maker refuses any other -j, so a word that is no count is another option's value
        count = std.fmt.parseUnsigned(u32, text, 10) catch continue;
    }
    const found = count orelse return null;
    return if (found == 0 or found >= cpus) null else found;
}

/// `text`, a command line as a system keeps it, each word ended by a NUL, as its words.
pub fn words(a: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if (text.len == 0) return list.items;
    var parts = std.mem.splitScalar(u8, if (text[text.len - 1] == 0) text[0 .. text.len - 1] else text, 0);
    while (parts.next()) |part| try list.append(a, part);
    return list.items;
}

test "the jobs of the build a run is in are the last -j its Maker was given, and no other program's" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const maker = "/cache/o/6cab/maker\x00build\x00--zig-lib=/z/lib\x00--zig=/z/zig\x00--global-cache=/g\x00--seed=0x1\x00";
    for ([_]struct { []const u8, ?u32 }{
        .{ maker ++ "-j3\x00lint\x00", 3 },
        .{ maker ++ "lint\x00-j3\x00-Dcpu=\x00-j2\x00", 2 },
        .{ maker ++ "test\x00-j2\x00--\x00-j5\x00", 2 },
        .{ maker ++ "test\x00--\x00-j5\x00", null },
        .{ maker ++ "lint\x00", null },
        // As many as the CPUs, or more, holds a build to nothing.
        .{ maker ++ "-j8\x00", null },
        .{ maker ++ "-j64\x00", null },
        .{ "preflight-bound\x000\x00lint\x00--\x00preflight\x00lint\x00-j3\x00", null },
        .{ "make\x00build\x00-j3\x00", null },
        .{ "", null },
    }) |case| try std.testing.expectEqual(case[1], ofBuild(try words(arena.allocator(), case[0]), 8));
    for ([_][3]?u32{ .{ null, null, null }, .{ 2, null, 2 }, .{ null, 3, 3 }, .{ 2, 3, 2 }, .{ 4, 1, 1 } }) |case| try std.testing.expectEqual(case[2], fewer(case[0], case[1]));
}

test "builds side by side are dealt the jobs of the build they start in" {
    for ([_]struct { ?u32, u32, ?u32 }{ .{ null, 1, null }, .{ 3, 1, 3 }, .{ 1, 4, 1 }, .{ 2, 4, 1 }, .{ 8, 4, 2 }, .{ 9, 4, 2 }, .{ null, 4, 2 }, .{ null, 20, 1 } }) |case|
        try std.testing.expectEqual(case[2], dealt(case[0], case[1], 10));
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
    for ([_][]const []const u8{ &.{ "/z/0.17.1/zig", "build", "check" }, &.{ "zig", "build" }, &.{ "/b/bay", "dev", "ci-test" } }) |argv| try std.testing.expect(builds(argv));
    for ([_][]const []const u8{ &.{ "/z/zig", "fmt", "build" }, &.{"bay"}, &.{ "/p/preflight-checks", "build" }, &.{ "bay", "tidy" } }) |argv| try std.testing.expect(!builds(argv));
}
