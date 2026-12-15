//! `[--zig ZIG] [--limit SECONDS] [--within SECONDS] [--wait SECONDS] -- <zig build arguments>`: the packages a build of preflight
//! from its source asks for, fetched before that build, so the build itself never goes to the
//! network. A hosted job that has none of preflight's programs yet (the toolchain job, which
//! builds them, and the Zig master job) runs it first; every other job has `preflight fetch`.
//! It configures the build it is given and builds nothing (`--list-steps`), as `preflight
//! fetch` does: Zig fetches what that configuration asks for, and what it compiles to configure
//! the build then finds made. A try that fails or outlasts its limit is made again, and the
//! last one's words are the failure's. The tries together have a bound that fits the job's
//! limit (`held.fetchSeconds`, PREFLIGHT_JOB_TIMEOUT), so a network that is down ends the job by
//! name, early. Std alone: run with `zig run`.
const std = @import("std");
const held = @import("held/toolchain.zig");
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
    /// The wait before each retry, in place of `held.backoff`.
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
    const end = std.Io.Timestamp.now(io, .awake).addDuration(within);
    const argv = try std.mem.concat(a, []const u8, &.{ &.{ given.zig, "build" }, given.build, &.{"--list-steps"} });
    var said: []const u8 = "";
    var tries: usize = 0;
    while (tries < held.attempts) {
        if (tries != 0) {
            const wait = given.wait orelse held.backoff[tries - 1];
            // No try is left the time to be made once its wait is over.
            if (std.Io.Timestamp.now(io, .awake).durationTo(end).nanoseconds <= wait.nanoseconds) break;
            std.debug.print("packages-fetch: {s}\npackages-fetch: try {d}/{d}\n", .{ said, tries + 1, held.attempts });
            try std.Io.sleep(io, wait, .awake);
        }
        tries += 1;
        const left = std.Io.Timestamp.now(io, .awake).durationTo(end);
        const limit: std.Io.Duration = if (left.nanoseconds < one.nanoseconds) left else one;
        const ran = input.run(a, io, argv, init.environ_map, .configure, .{ .duration = .{ .raw = limit, .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {
                said = try a.print("no answer in {d} s", .{limit.toSeconds()});
                continue;
            },
            else => |e| fail("packages-fetch: {s} could not be run: {t}\n", .{ given.zig, e }),
        };
        if (ran.term == .exited and ran.term.exited == 0) return;
        said = std.mem.trim(u8, ran.stderr, " \t\r\n");
        if (said.len == 0) said = try a.print("zig build ended {any} and said nothing", .{ran.term});
    }
    fail("packages-fetch: the packages preflight's build asks for could not be fetched, {d} of {d} tries within {d} s: {s}\n", .{ tries, held.attempts, within_seconds, said });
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

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format, args);
    std.process.exit(1);
}
