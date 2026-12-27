//! `[--zig ZIG] [--limit SECONDS] [--within SECONDS] [--wait SECONDS] -- <zig build arguments>`: the packages a build of preflight
//! from its source asks for, fetched before that build, so the build itself never goes to the
//! network. A hosted job that has none of preflight's programs yet (the toolchain job, which
//! builds them, and the Zig master job) runs it first; every other job has `preflight fetch`.
//! It configures the build it is given and builds nothing (`--list-steps`), as `preflight
//! fetch` does: Zig fetches what that configuration asks for, and what it compiles to configure
//! the build then finds made. Zig's Maker, which a cold first `zig build` compiles before it
//! configures anything, is compiled first, from a blank build that asks for nothing, bounded only
//! by the job's own limit (`compileMaker`). A try that fails or outlasts its limit is made again,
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
    const one: std.Io.Duration = given.limit orelse .{ .nanoseconds = @divTrunc(within.nanoseconds * 2, 3) };
    compileMaker(a, io, given.zig, init.environ_map);
    // From here: the Maker's compile is the job's, not the tries'. Counted from before it, a cold
    // compile took most of the budget and left the first try what remained and no second one
    // (preflight's ci 50426510644, a macOS toolchain job: "1 of 3 tries within 150 s: no answer
    // in 56 s", the Maker's compile the other 94 s).
    const store = init.environ_map.get("ZIG_GLOBAL_CACHE_DIR");
    const argv = try std.mem.concat(a, []const u8, &.{ &.{ given.zig, "build" }, given.build, &.{"--list-steps"} });
    var said: []const u8 = "";
    var short = held.backoff;
    if (given.wait) |wait| short = @splat(wait);
    var waits: tries.Tries = .init(io, &short, within);
    if (given.wait) |wait| waits.first = wait;
    const half = held.jobHalf(io, init.environ_map.get("PREFLIGHT_JOB_TIMEOUT"), init.environ_map.get("PREFLIGHT_STARTED")) catch |err| fail("packages-fetch: the job's limit or its start is no whole number ({t})\n", .{err});
    if (half) |left| waits.last = std.Io.Timestamp.now(io, .awake).addDuration(left);
    var before: ?usize = null;
    var failure: ?tries.Failure = null;
    while (true) {
        if (failure) |last| {
            if (store) |cache| waits.brought(before, tries.stored(io, cache));
            const wait = waits.next(last) orelse break;
            // No try is left the time to be made once its wait is over.
            if (std.Io.Timestamp.now(io, .awake).durationTo(waits.end).nanoseconds <= wait.nanoseconds) {
                waits.stopped = if (waits.at_last) .job else .time;
                break;
            }
            note("packages-fetch: {s}\npackages-fetch: try {d} in {f}\n", .{ said, waits.failed() + 1, wait });
            try std.Io.sleep(io, wait, .awake);
        }
        failure = .other;
        before = if (store) |cache| tries.stored(io, cache) else null;
        const left = std.Io.Timestamp.now(io, .awake).durationTo(waits.end);
        const limit: std.Io.Duration = if (left.nanoseconds < one.nanoseconds) left else one;
        const ran = input.run(a, io, argv, .inherit, init.environ_map, .configure, .{ .duration = .{ .raw = limit, .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {
                said = try a.print("no answer in {d} s", .{limit.toSeconds()});
                continue;
            },
            else => |e| fail("packages-fetch: {s} could not be run: {t}\n", .{ given.zig, e }),
        };
        if (ran.term == .exited and ran.term.exited == 0) return;
        said = std.mem.trim(u8, ran.stderr, " \t\r\n");
        failure = tries.read(said);
        if (said.len == 0) said = try a.print("zig build ended {any} and said nothing", .{ran.term});
    }
    fail("packages-fetch: the packages preflight's build asks for could not be fetched, {d} tries ({f}): {s}\n", .{ waits.failed(), std.fmt.alt(waits, .writeStopped), said });
}

/// Zig's Maker compiled into the job's global cache by a build of nothing, which asks for no
/// package: cold, it is most of a first `zig build` (74 to 107 s on a hosted Windows runner), and
/// inside a try it outlasted the try's limit, sized for the network, and a try cut short keeps
/// none of it, so every try compiled it again (warp's ci 50080053531: its Windows toolchain job's
/// two tries each ended "no answer in 100 s" and failed the run). Here it is bounded by the job
/// alone, and the tries are the network's.
fn compileMaker(a: std.mem.Allocator, io: std.Io, zig: []const u8, env: *const std.process.Environ.Map) void {
    const cwd = std.Io.Dir.cwd();
    const blank = ".zig-cache/packages-fetch-maker";
    cwd.deleteTree(io, blank) catch |err| fail("packages-fetch: {s} could not be cleared: {t}\n", .{ blank, err });
    cwd.createDirPath(io, blank) catch |err| fail("packages-fetch: {s} could not be made: {t}\n", .{ blank, err });
    defer cwd.deleteTree(io, blank) catch |err| note("packages-fetch: {s} left behind ({t})\n", .{ blank, err });
    cwd.writeFile(io, .{ .sub_path = blank ++ "/build.zig", .data = "pub fn build(_: *@import(\"std\").Build) void {}\n" }) catch |err| fail("packages-fetch: {s}/build.zig could not be written: {t}\n", .{ blank, err });
    const ran = input.run(a, io, &.{ zig, "build", "--build-file", blank ++ "/build.zig", "--cache-dir", blank ++ "/.zig-cache", "--list-steps" }, .inherit, env, .configure, .none) catch |err| fail("packages-fetch: {s} could not be run to compile Zig's Maker: {t}\n", .{ zig, err });
    if (ran.term != .exited or ran.term.exited != 0) fail("packages-fetch: Zig's Maker could not be compiled, from a build that asks for nothing: {s}\n", .{std.mem.trim(u8, ran.stderr, " \t\r\n")});
}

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
