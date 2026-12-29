//! `[--zig ZIG] [--limit SECONDS] [--within SECONDS] [--wait SECONDS] -- <zig build arguments>`: the packages a build of preflight
//! from its source asks for, fetched before that build, so the build itself never goes to the
//! network. A hosted job that has none of preflight's programs yet (the toolchain job, which
//! builds them, and the Zig master job) runs it first; every other job has `preflight fetch`.
//! It configures the build it is given and builds nothing (`--list-steps`), as `preflight
//! fetch` does: Zig fetches what that configuration asks for, and what it compiles to configure
//! the build then finds made. Zig's Maker, which a cold first `zig build` compiles before it
//! configures anything, is compiled first, from a blank build that asks for nothing, bounded only
//! by the job's own limit (`Build.compileMaker`). A try that fails or outlasts its limit is made again,
//! and the last one's words are the failure's. The tries together have a bound that fits the job's
//! limit (`held.fetchSeconds`, PREFLIGHT_JOB_TIMEOUT), so a network that is down ends the job by
//! name, early; one that gave a package is not down, and starts it again, to half the job's limit
//! (`tries.Tries.brought`). Std alone: run with `zig run`.
const std = @import("std");
const held = @import("held/toolchain.zig");
const tries = @import("held/tries.zig");
const input = @import("held/toolchain/input.zig");

const usage = "packages-fetch: usage: [--zig ZIG] [--limit SECONDS] [--within SECONDS] [--wait SECONDS] -- <zig build arguments>";

const Given = struct {
    zig: []const u8 = "zig",
    /// How long one try may take, in place of two thirds of what they may take together: room
    /// for a cold one, which compiles Zig's Maker first (65 s on a hosted Linux runner), and for
    /// another after one that stalls, which finds the Maker made.
    limit: ?std.Io.Duration = null,
    /// How many seconds they may take together, in place of `held.fetchSeconds`.
    within: ?u31 = null,
    /// The wait before each retry, in place of `held.backoff` and of a refused try's.
    wait: ?std.Io.Duration = null,
    build: []const []const u8,
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const given = parse(a, try init.minimal.args.toSlice(a)) catch |err| fail("{s} ({t})\n", .{ usage, err });
    const within_seconds = given.within orelse (held.fetchSeconds(init.environ_map.get("PREFLIGHT_JOB_TIMEOUT")) catch fail("packages-fetch: PREFLIGHT_JOB_TIMEOUT is no whole number of minutes\n", .{}));
    const within: std.Io.Duration = .fromSeconds(within_seconds);
    const half = held.jobHalf(io, init.environ_map.get("PREFLIGHT_JOB_TIMEOUT"), init.environ_map.get("PREFLIGHT_STARTED")) catch |err| fail("packages-fetch: the job's limit or its start is no whole number ({t})\n", .{err});
    var short = held.backoff;
    if (given.wait) |wait| short = @splat(wait);
    const unfetched = try fetch(a, io, Build{
        .a = a,
        .io = io,
        .zig = given.zig,
        .argv = try std.mem.concat(a, []const u8, &.{ &.{ given.zig, "build" }, given.build, &.{"--list-steps"} }),
        .environ = init.environ_map,
    }, .{
        .one = given.limit orelse .{ .nanoseconds = @divTrunc(within.nanoseconds * 2, 3) },
        .within = within,
        .short = &short,
        .first = given.wait orelse tries.first_refusal,
        .last = if (half) |left| std.Io.Timestamp.now(io, .awake).addDuration(left) else null,
    }) orelse return;
    fail("packages-fetch: the packages preflight's build asks for could not be fetched, {f}\n", .{unfetched});
}

/// How long the tries may take and what they wait.
const Bounds = struct {
    /// One try at the most.
    one: std.Io.Duration,
    /// All of them, their waits among them, without a package.
    within: std.Io.Duration,
    /// The waits after failures that are no refusal, and the shortest after a refusal.
    short: []const std.Io.Duration,
    first: std.Io.Duration,
    /// Past which they end whatever they bring.
    last: ?std.Io.Timestamp = null,
};

/// How a try ended: with every package there, by its limit, or as Zig said.
const Tried = union(enum) { fetched, silent, failed: []const u8 };

/// The tries that ended without the packages, and the last one's words.
const Unfetched = struct {
    waits: tries.Tries,
    said: []const u8,

    pub fn format(unfetched: Unfetched, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d} tries ({f}): {s}", .{ unfetched.waits.failed(), std.fmt.alt(unfetched.waits, .writeStopped), unfetched.said });
    }
};

/// Zig's Maker compiled, then the packages `build` asks for tried until they are there, which is
/// null, or no other try is to be made. `build` is a `Build`, or what stands for one in a test,
/// whose clock is `io`'s.
fn fetch(a: std.mem.Allocator, io: std.Io, build: anytype, bounds: Bounds) !?Unfetched {
    build.compileMaker();
    // From here: the Maker's compile is the job's, not the tries'. Counted from before it, a cold
    // compile took most of the budget and left the first try what remained and no second one
    // (a macOS toolchain job: "1 of 3 tries within 150 s: no answer
    // in 56 s", the Maker's compile the other 94 s).
    var waits: tries.Tries = .init(io, bounds.short, bounds.within);
    waits.first = bounds.first;
    waits.last = bounds.last;
    while (true) {
        const before = build.stored();
        const left = std.Io.Timestamp.now(io, .awake).durationTo(waits.end);
        const limit: std.Io.Duration = if (left.nanoseconds < bounds.one.nanoseconds) left else bounds.one;
        const said = switch (build.tried(limit)) {
            .fetched => return null,
            .silent => try a.print("no answer in {d} s", .{limit.toSeconds()}),
            .failed => |said| said,
        };
        waits.brought(before, build.stored());
        const wait = waits.next(tries.read(said)) orelse return .{ .waits = waits, .said = said };
        // No try is left the time to be made once its wait is over.
        if (std.Io.Timestamp.now(io, .awake).durationTo(waits.end).nanoseconds <= wait.nanoseconds) {
            waits.stopped = if (waits.at_last) .job else .time;
            return .{ .waits = waits, .said = said };
        }
        build.again(said, waits.failed() + 1, wait);
        try std.Io.sleep(io, wait, .awake);
    }
}

/// The build whose packages are fetched, run by the job's Zig.
const Build = struct {
    a: std.mem.Allocator,
    io: std.Io,
    zig: []const u8,
    argv: []const []const u8,
    environ: *const std.process.Environ.Map,

    /// The build configured, ended after `limit`.
    fn tried(build: Build, limit: std.Io.Duration) Tried {
        const ran = input.run(build.a, build.io, build.argv, .inherit, build.environ, .configure, .{ .duration = .{ .raw = limit, .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => return .silent,
            else => |e| fail("packages-fetch: {s} could not be run: {t}\n", .{ build.zig, e }),
        };
        if (ran.term == .exited and ran.term.exited == 0) return .fetched;
        const said = std.mem.trim(u8, ran.stderr, " \t\r\n");
        if (said.len != 0) return .{ .failed = said };
        return .{ .failed = build.a.print("zig build ended {any} and said nothing", .{ran.term}) catch |err| fail("packages-fetch: {t}\n", .{err}) };
    }

    /// How many packages the job's store holds, null where it has none of its own.
    fn stored(build: Build) ?usize {
        return tries.stored(build.io, build.environ.get("ZIG_GLOBAL_CACHE_DIR") orelse return null);
    }

    fn again(_: Build, said: []const u8, number: usize, wait: std.Io.Duration) void {
        note("packages-fetch: {s}\npackages-fetch: try {d} in {f}\n", .{ said, number, wait });
    }

    /// Zig's Maker compiled into the job's global cache by a build of nothing, which asks for no
    /// package: cold, it is most of a first `zig build` (74 to 107 s on a hosted Windows runner), and
    /// inside a try it outlasted the try's limit, sized for the network, and a try cut short keeps
    /// none of it, so every try compiled it again (a Windows toolchain job's
    /// two tries each ended "no answer in 100 s" and failed the run). Here it is bounded by the job
    /// alone, and the tries are the network's.
    fn compileMaker(build: Build) void {
        const io = build.io;
        const cwd = std.Io.Dir.cwd();
        const blank = ".zig-cache/packages-fetch-maker";
        cwd.deleteTree(io, blank) catch |err| fail("packages-fetch: {s} could not be cleared: {t}\n", .{ blank, err });
        cwd.createDirPath(io, blank) catch |err| fail("packages-fetch: {s} could not be made: {t}\n", .{ blank, err });
        defer cwd.deleteTree(io, blank) catch |err| note("packages-fetch: {s} left behind ({t})\n", .{ blank, err });
        cwd.writeFile(io, .{ .sub_path = blank ++ "/build.zig", .data = "pub fn build(_: *@import(\"std\").Build) void {}\n" }) catch |err| fail("packages-fetch: {s}/build.zig could not be written: {t}\n", .{ blank, err });
        const ran = input.run(build.a, io, &.{ build.zig, "build", "--build-file", blank ++ "/build.zig", "--cache-dir", blank ++ "/.zig-cache", "--list-steps" }, .inherit, build.environ, .configure, .none) catch |err| fail("packages-fetch: {s} could not be run to compile Zig's Maker: {t}\n", .{ build.zig, err });
        if (ran.term != .exited or ran.term.exited != 0) fail("packages-fetch: Zig's Maker could not be compiled, from a build that asks for nothing: {s}\n", .{std.mem.trim(u8, ran.stderr, " \t\r\n")});
    }
};

fn parse(a: std.mem.Allocator, args: []const [:0]const u8) !Given {
    var given: Given = .{ .build = &.{} };
    var index: usize = 1;
    while (index < args.len) : (index += 2) {
        if (std.mem.eql(u8, args[index], "--")) {
            if (index + 1 == args.len) return error.MissingBuild;
            const build = try a.alloc([]const u8, args.len - index - 1);
            for (build, args[index + 1 ..]) |*to, from| to.* = from;
            given.build = build;
            return given;
        }
        if (index + 1 == args.len) return error.MissingValue;
        if (std.mem.eql(u8, args[index], "--zig")) {
            given.zig = args[index + 1];
        } else if (std.mem.eql(u8, args[index], "--limit")) {
            given.limit = .fromSeconds(try std.fmt.parseInt(u31, args[index + 1], 10));
        } else if (std.mem.eql(u8, args[index], "--within")) {
            given.within = try std.fmt.parseInt(u31, args[index + 1], 10);
        } else if (std.mem.eql(u8, args[index], "--wait")) {
            given.wait = .fromSeconds(try std.fmt.parseInt(u31, args[index + 1], 10));
        } else return error.UnknownOption;
    }
    return error.MissingBuild;
}

/// Written to stderr.
fn note(comptime format: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    // glint-ignore: Z026 -- a stderr that takes no line loses only the line: the status says the rest
    stderr.file_writer.interface.print(format, args) catch return;
    // glint-ignore: Z026 -- a stderr that takes no line loses only the line: the status says the rest
    stderr.file_writer.interface.flush() catch return;
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    note(format, args);
    std.process.exit(1);
}

/// The clock of the tests below, moved by the tries and the waits alone, so what they decide is
/// the same on a machine of any speed.
const moved = struct {
    var seconds: i64 = 0;

    fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
        return .{ .nanoseconds = @as(i96, seconds) * std.time.ns_per_s };
    }

    fn sleep(_: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        seconds += timeout.duration.raw.toSeconds();
    }
};

/// Stands for a build: its Maker and each of its tries take the seconds told.
const Told = struct {
    maker: i64 = 0,
    tries: []const Try,
    made: usize = 0,
    packages: usize = 0,

    const Try = struct {
        takes: i64,
        /// What a slow machine takes to end it, once its limit is over.
        ending: i64 = 0,
        brings: usize = 0,
        ends: Tried = .fetched,
    };

    fn compileMaker(told: *Told) void {
        moved.seconds += told.maker;
    }

    fn stored(told: *Told) ?usize {
        return told.packages;
    }

    fn tried(told: *Told, limit: std.Io.Duration) Tried {
        const one = told.tries[told.made];
        told.made += 1;
        if (one.takes > limit.toSeconds()) {
            moved.seconds += limit.toSeconds() + one.ending;
            return .silent;
        }
        moved.seconds += one.takes;
        told.packages += one.brings;
        return one.ends;
    }

    fn again(_: *Told, _: []const u8, _: usize, _: std.Io.Duration) void {}
};

/// Holds that a fetch with no waits, its tries as `told`, ends after `seconds` with `said`, or
/// with every package where that is null.
fn expectEnd(said: ?[]const u8, seconds: i64, told: Told, one: i64, within: i64, last: ?i64) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var vtable = std.testing.io.vtable.*;
    vtable.now = moved.now;
    vtable.sleep = moved.sleep;
    moved.seconds = 0;
    var build = told;
    const unfetched = try fetch(a, .{ .userdata = std.testing.io.userdata, .vtable = &vtable }, &build, .{
        .one = .fromSeconds(one),
        .within = .fromSeconds(within),
        .short = &@as([2]std.Io.Duration, @splat(.zero)),
        .first = .zero,
        .last = if (last) |at| .{ .nanoseconds = @as(i96, at) * std.time.ns_per_s } else null,
    });
    if (said) |words| {
        try std.testing.expectEqualStrings(words, try a.print("{f}", .{unfetched orelse return error.TestUnexpectedResult}));
    } else try std.testing.expect(unfetched == null);
    try std.testing.expectEqual(told.tries.len, build.made);
    try std.testing.expectEqual(seconds, moved.seconds);
}

test "a network that answers nothing is tried again for as long as the tries have, and a machine slow to end one has no time for the next" {
    try expectEnd("2 tries (no time for another in the 3 s they have without a package): no answer in 1 s", 3, .{ .tries = &.{ .{ .takes = 60 }, .{ .takes = 60 } } }, 2, 3, null);
    try expectEnd("1 tries (no time for another in the 3 s they have without a package): no answer in 2 s", 4, .{ .tries = &.{.{ .takes = 60, .ending = 2 }} }, 2, 3, null);
}

test "a try that brought a package gives the next all of the tries' time again, to the last they have" {
    const cut: Tried = .{ .failed = "error: unable to unpack tarball to temporary directory: ReadFailed" };
    // Five of the eight seconds each: the three the first left are too few for the second.
    try expectEnd(null, 10, .{ .tries = &.{ .{ .takes = 5, .brings = 1, .ends = cut }, .{ .takes = 5 } } }, 8, 8, null);
    try expectEnd("2 tries (no time for another in the 8 s they have without a package): no answer in 3 s", 8, .{ .tries = &.{ .{ .takes = 5, .ends = cut }, .{ .takes = 5 } } }, 8, 8, null);
    try expectEnd("2 tries (no time for another in the 8 s they have after the last package that came): no answer in 8 s", 13, .{ .tries = &.{ .{ .takes = 5, .brings = 1, .ends = cut }, .{ .takes = 60 } } }, 8, 8, null);
    try expectEnd("2 tries (no time for another in half the job's limit, where they end whatever they bring): no answer in 4 s", 9, .{ .tries = &.{ .{ .takes = 5, .brings = 1, .ends = cut }, .{ .takes = 60 } } }, 8, 8, 9);
}

test "the tries' time starts once Zig's Maker is compiled: a slow compile leaves them all of it" {
    // Counted from before the compile, the first try would have 56 s and there would be no second.
    try expectEnd(null, 94 + 100 + 2, .{ .maker = 94, .tries = &.{ .{ .takes = 600 }, .{ .takes = 2 } } }, 100, 150, null);
}
