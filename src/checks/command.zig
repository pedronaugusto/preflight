//! Running the commands a gate is made of: once, or retried with backoff
//! where the network may fail them.
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const conduit = @import("conduit");
const src = @import("source.zig");
const held = @import("../held/toolchain.zig");
const tries = @import("../held/tries.zig");
const phases = @import("phases.zig");
const seam = @import("input.zig");

/// Runs `argv` in the context's directory under preflight's bound (`Context.runChild`), named
/// `name` should the job's time run out, and fails unless it exits 0. Its output reaches this
/// process's streams.
pub fn execute(c: src.Context, name: []const u8, argv: []const []const u8) !void {
    if (!try c.runChild(.{ .name = name, .argv = argv, .cwd = c.childCwd(), .environ_map = c.environ_map })) return error.CommandFailed;
}

/// Builds run side by side (the release tier's cross job's): each worker takes the next build
/// until none is left, each with an allocator of its own, the caller's arena being one task's.
/// Each build runs in the context's directory under preflight's bound, timed as a phase; its
/// output reaches stderr whole once it ends (`Child.whole`), where the builds' lines would
/// interleave, and a build's failure is named once it ends. A build the system ended by KILL,
/// as Linux's out-of-memory killer ends the largest process, runs again alone once the others
/// have ended, with the machine's memory to itself. The workers report at once, so the context
/// holds no `held` writer, which is one task's.
pub const SideBySide = struct {
    /// A build: what its phase line names it, and its command.
    pub const Build = struct { label: []const u8, argv: []const []const u8 };

    c: src.Context,
    log: phases.Log,
    builds: []const Build,
    /// Each build's `-j`, for its phase's line.
    jobs: u32,
    /// The next build a worker takes, by index, and how many failed.
    next: aegis.Atomic(Builds) = .init(.fromRaw(0)),
    failed: aegis.Atomic(Builds) = .init(.fromRaw(0)),
    /// The builds the system killed, by index, `killed` of them: each runs again alone.
    again: []usize = &.{},
    killed: aegis.Atomic(Builds) = .init(.fromRaw(0)),
    /// Each build's seconds and whether it passed, by index, where the caller asks for them (as
    /// many as `builds`): a build the system killed, its run alone.
    ended: []Ended = &.{},

    pub const Ended = struct { seconds: f64 = 0, passed: bool = false };

    /// A count of builds, or a build's index.
    pub const Builds = aegis.units.Count(enum { builds }, usize);

    /// Runs the builds on `at_once` workers, this task one of them; fewer where the `Io` has no
    /// more to run at once. Then each build the system killed, one at a time. Fails once every
    /// build has ended, if any failed.
    pub fn run(side: *SideBySide, at_once: u32) !void {
        const io = side.c.io;
        side.again = try side.c.a.alloc(usize, side.builds.len);
        var group: std.Io.Group = .init;
        var workers: usize = 1;
        while (workers < at_once) : (workers += 1) group.concurrent(io, work, .{side}) catch |err| {
            // The builds still all run, on the workers there are.
            side.c.report("preflight: {d} builds at once of the {d} asked for ({t})\n", .{ workers, at_once, err });
            break;
        };
        work(side) catch |err| {
            group.cancel(io);
            return err;
        };
        try group.await(io);
        for (side.again[0..side.killed.load(.monotonic).raw()]) |index| {
            if (try side.one(side.c, index) == .done) continue;
            _ = taken(&side.failed);
            side.c.report("preflight: {s}: the system killed it alone too\n", .{side.builds[index].label});
        }
        const failed = side.failed.load(.monotonic);
        if (!failed.eql(.fromRaw(0))) {
            side.c.report("preflight: {d} of {d} builds failed\n", .{ failed.raw(), side.builds.len });
            return error.CommandFailed;
        }
    }

    fn work(side: *SideBySide) std.Io.Cancelable!void {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        var c = side.c;
        c.a = arena.allocator();
        while (true) {
            const index = taken(&side.next);
            if (index >= side.builds.len) return;
            if (try side.one(c, index) == .killed) {
                side.again[taken(&side.killed)] = index;
                c.report("preflight: {s}: the system killed it beside other builds (out of memory); it runs again alone once they end\n", .{side.builds[index].label});
            }
        }
    }

    /// Adds one to `cell`, and returns what it held: a build's index, or the count before.
    fn taken(cell: *aegis.Atomic(Builds)) usize {
        const before = cell.fetchAdd(.fromRaw(1), .monotonic) catch aegis.assert.never("no more builds than a usize counts");
        return before.raw();
    }

    /// Runs `build` as a phase: its failure is counted, but for a kill by the system, which the
    /// caller decides on.
    fn one(side: *SideBySide, c: src.Context, index: usize) std.Io.Cancelable!enum { done, killed } {
        const build = side.builds[index];
        // The build's tree at its most, with the jobs it ran at once, in the job's summary.
        var peak: ?src.Peak = null;
        var ended: ?conduit.Term = null;
        var measured = c;
        measured.peak = &peak;
        measured.ended = &ended;
        const timer = phases.Timer.begin(c, build.label);
        defer timer.endWith(c, side.log, if (peak) |p| phases.Memory.sampled(p.tree, p.single, side.jobs) else null);
        const passed = measured.runChild(.{ .name = build.label, .argv = build.argv, .cwd = c.childCwd(), .environ_map = c.environ_map, .whole = true }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {
                _ = taken(&side.failed);
                c.report("preflight: {s}: failed ({t})\n", .{ build.label, err });
                return .done;
            },
        };
        if (side.ended.len != 0) side.ended[index] = .{ .seconds = timer.seconds(c), .passed = passed };
        if (passed) return .done;
        // Windows' runs end by status, never by a signal.
        if (builtin.target.os.tag != .windows) if (ended) |term| if (term == .signal and term.signal == .KILL) return .killed;
        _ = taken(&side.failed);
        c.report("preflight: {s}: failed\n", .{build.label});
        return .done;
    }
};

/// The builds that run a package's extra checks (`extra_checks`, each a `zig build` and its
/// words): one per set of options, each check with those options a step of it, which Zig's build
/// runner runs side by side. A check's options are its words that start with `-`, and every word
/// from `--` on, which go to its steps' runs; a check with options of its own builds alone, as
/// a check with them would apply them to every other step (cloak's filtered ReleaseFast test).
pub const Extra = struct {
    /// The build's options, in the order the first of its checks gives them.
    options: []const []const u8,
    /// Its steps, each once, in the order the checks name them.
    steps: []const []const u8,

    /// `commands`, the configuration's `extra_checks`, as their builds, in the order each set
    /// of options first appears. One not `zig build` is refused.
    pub fn merged(a: std.mem.Allocator, commands: []const src.Value) ![]const Extra {
        var builds: std.array_hash_map.String(struct { options: []const []const u8, steps: std.array_hash_map.String(void) }) = .empty;
        for (commands) |command| {
            const words = try src.strings(a, command);
            if (words.len < 2 or !std.mem.eql(u8, words[0], "zig") or !std.mem.eql(u8, words[1], "build")) return error.CheckMustUseZigBuild;
            var options: std.ArrayList([]const u8) = .empty;
            var steps: std.ArrayList([]const u8) = .empty;
            var passed = false;
            for (words[2..]) |word| {
                if (std.mem.eql(u8, word, "--")) passed = true;
                if (passed or std.mem.startsWith(u8, word, "-")) try options.append(a, word) else try steps.append(a, word);
            }
            // The words joined by a byte no argument holds: the set's key.
            const key = try std.mem.join(a, "\x00", options.items);
            const build = try builds.getOrPut(a, key);
            if (!build.found_existing) build.value_ptr.* = .{ .options = options.items, .steps = .empty };
            for (steps.items) |step| try build.value_ptr.steps.put(a, step, {});
        }
        const extras = try a.alloc(Extra, builds.count());
        for (extras, builds.values()) |*extra, build| extra.* = .{ .options = build.options, .steps = build.steps.keys() };
        return extras;
    }
};

/// How long an extra check's build may make no progress (its processes use no CPU time) before
/// it is ended, named: a check that builds a consumer from an empty cache fetches inside its
/// nested build, where nothing of preflight's bounds the fetch, and Zig's fetch has no read
/// timeout (uplink's check-cold-consumer waited 60 minutes on a stalled GitHub read). A build
/// that compiles makes progress, however long it takes.
pub const extra_stall = Wait.literal("300s").toIoDuration();

/// Runs the build of extra checks `argv`, named `name`, ended once it stalls (`extra_stall`).
pub fn runExtra(c: src.Context, name: []const u8, argv: []const []const u8) !void {
    return within(c, name, argv, extra_stall);
}

/// Runs `argv` as `execute` does, ended as a failure once its tree makes no progress for `limit`.
pub fn within(c: src.Context, name: []const u8, argv: []const []const u8, limit: std.Io.Duration) !void {
    if (!try c.runChild(.{ .name = name, .argv = argv, .cwd = c.childCwd(), .environ_map = c.environ_map, .limit = limit })) return error.CommandFailed;
}

/// Whether a finished child exited with status 0.
pub fn succeeded(result: seam.Ran) bool {
    return conduit.succeeded(result.term);
}

/// A wait between attempts, in whole seconds.
const Wait = aegis.units.Duration(.second, u32);

/// The waits between attempts the network did not refuse: 5 s, then 10 s.
pub const backoff = [_]std.Io.Duration{ Wait.literal("5s").toIoDuration(), Wait.literal("10s").toIoDuration() };

/// How long an attempt of a fetch may make no progress (its tree uses no CPU time) before it is
/// ended and tried again: a fetch stalled on the network waits, silent, until the job's time
/// runs out (warp's documented snippets, run 46899732754: 588 s in its fetch, where every
/// other job's took 15 to 33 s from the same packages).
pub const stall = stall_wait.toIoDuration();
const stall_wait = Wait.literal("60s");

/// How long an attempt that only waits on the network, a git's, may make no progress (its tree
/// uses no CPU time) before it is ended and tried again. git leaves a connection that never
/// completes to curl, whose own bound is 300 s: conduit's pinned job 155522968217 waited that
/// for aegis's remote in `preflight pin`, then failed red, on its first try.
pub const net_stall = net_stall_wait.toIoDuration();
const net_stall_wait = Wait.literal("30s");

/// How long the tries of a fetch may wait out a network that refuses them (`held.fetchSeconds`).
pub fn refusalsWithin(c: src.Context) !std.Io.Duration {
    return Wait.fromRaw(try held.fetchSeconds(if (c.environ_map) |environ| environ.get("PREFLIGHT_JOB_TIMEOUT") else null)).toIoDuration();
}

/// Runs `argv` for a fetch the network may fail or stall, again after each failure until the
/// waits are used (`tries.Tries`): up to three times, `backoff` between them on `c.io`, where an
/// attempt that makes no progress for `stall` fails; and for as long as `refusalsWithin` where
/// what it printed says the network refused it. Each retry names the command it runs again.
pub fn retry(c: src.Context, name: []const u8, argv: []const []const u8) !void {
    var waits: tries.Tries = .init(c.io, &backoff, try refusalsWithin(c));
    while (true) {
        var said: []const u8 = "";
        if (try c.runChild(.{ .name = name, .argv = argv, .cwd = c.childCwd(), .environ_map = c.environ_map, .limit = stall, .said = &said })) return;
        const failure = tries.read(said);
        const wait = waits.next(failure) orelse return error.CommandFailed;
        const whole = try std.mem.join(c.a, " ", argv);
        switch (failure) {
            .refused => c.report("preflight: {s} (`{s}`): the network refused it; try {d} in {f}\n", .{ name, whole, waits.failed() + 1, wait }),
            .other => c.report("preflight: {s} (`{s}`) failed or made no progress for {d} s; try {d} in {f}\n", .{ name, whole, stall_wait.raw(), waits.failed() + 1, wait }),
        }
        try std.Io.sleep(c.io, wait, .awake);
    }
}

/// The fetch a job makes: configure the build it runs and build nothing.
/// Zig fetches what that configuration asks for and no more, so a lazy
/// dependency only another job asks for is never fetched and its build
/// script never compiles here (a Zig it does not support cannot stop this
/// job's tests). The first pass takes no arguments: an option a lazy
/// dependency declares (`-Dci-lint`) is unknown until it is fetched, and Zig
/// refuses an unknown option before it fetches anything. The second takes
/// the job's, for what they ask for besides.
pub fn fetches(a: std.mem.Allocator, whole: []const []const u8, build_args: []const u8) ![]const []const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, whole);
    try argv.append(a, "--list-steps");
    const bare = argv.items.len;
    var tokens = std.mem.tokenizeAny(u8, build_args, " \t\r\n");
    while (tokens.next()) |token| try argv.append(a, token);
    if (argv.items.len == bare) return a.dupe([]const []const u8, &.{argv.items});
    return a.dupe([]const []const u8, &.{ argv.items[0..bare], argv.items });
}

test "builds side by side each run, never more at once than the workers; a failure fails the run once every build has ended, and a build the system kills runs again alone" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Each build says how many builds were running as it started, holds a moment, and ends.
    const counted = [_][]const u8{ "/bin/sh", "-c", "touch running.$$; ls running.* | wc -l >> seen; sleep 0.2; rm running.$$; echo >> done" };
    var builds: [6]SideBySide.Build = @splat(.{ .label = "a build", .argv = &counted });
    var side: SideBySide = .{ .c = .{ .a = a, .io = io, .dir = .of(tmp.dir) }, .log = .{}, .builds = &builds, .jobs = 1 };
    try side.run(2);
    const seen = try tmp.dir.readFileAlloc(io, "seen", a, .limited(1 << 10));
    var lines = std.mem.tokenizeScalar(u8, seen, '\n');
    var starts: usize = 0;
    while (lines.next()) |line| : (starts += 1) {
        const running = try std.fmt.parseUnsigned(usize, std.mem.trim(u8, line, " \t"), 10);
        try std.testing.expect(running >= 1 and running <= 2);
    }
    try std.testing.expectEqual(builds.len, starts);
    // One build fails: the others still run, and the run fails with one counted.
    try tmp.dir.deleteFile(io, "done");
    builds[1].argv = &.{ "/bin/sh", "-c", "exit 1" };
    var failing: SideBySide = .{ .c = .{ .a = a, .io = io, .dir = .of(tmp.dir) }, .log = .{}, .builds = &builds, .jobs = 1 };
    try std.testing.expectError(error.CommandFailed, failing.run(2));
    try std.testing.expectEqual(@as(usize, 1), failing.failed.load(.monotonic).raw());
    try std.testing.expectEqual(builds.len - 1, std.mem.count(u8, try tmp.dir.readFileAlloc(io, "done", a, .limited(1 << 10)), "\n"));
    // One build the system kills, as its out-of-memory killer would: it runs again alone, after
    // the others, and passing then, the run passes.
    try tmp.dir.deleteFile(io, "done");
    builds[1].argv = &.{ "/bin/sh", "-c", "if [ -e killed ]; then ls running.* 2> /dev/null | wc -l > alone; echo >> done; else touch killed; kill -KILL $$; fi" };
    var killed: SideBySide = .{ .c = .{ .a = a, .io = io, .dir = .of(tmp.dir) }, .log = .{}, .builds = &builds, .jobs = 1 };
    try killed.run(2);
    try std.testing.expectEqual(@as(usize, 1), killed.killed.load(.monotonic).raw());
    try std.testing.expectEqual(@as(usize, 0), killed.failed.load(.monotonic).raw());
    try std.testing.expectEqual(builds.len, std.mem.count(u8, try tmp.dir.readFileAlloc(io, "done", a, .limited(1 << 10)), "\n"));
    try std.testing.expectEqualStrings("0", std.mem.trim(u8, try tmp.dir.readFileAlloc(io, "alone", a, .limited(64)), " \t\n"));
    // Killed alone too, it fails the run.
    builds[1].argv = &.{ "/bin/sh", "-c", "kill -KILL $$" };
    var again: SideBySide = .{ .c = .{ .a = a, .io = io, .dir = .of(tmp.dir) }, .log = .{}, .builds = &builds, .jobs = 1 };
    try std.testing.expectError(error.CommandFailed, again.run(2));
    try std.testing.expectEqual(@as(usize, 1), again.failed.load(.monotonic).raw());
}

test "a fetch is retried twice, after 5 s and then 10 s, on the context's clock" {
    const Clock = @import("shakedown").Clock;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var clock: Clock = .init(std.testing.io, .{});
    // Every attempt fails at once, run by no process: the clock is the waits' alone.
    const Failing = struct {
        fn run(_: src.Context, _: src.Child) anyerror!bool {
            return false;
        }
    };
    const c: src.Context = .{ .a = arena.allocator(), .io = clock.io(), .bound = &Failing.run };
    const start = clock.read(.awake);
    const Attempt = struct {
        result: anyerror!void = {},
        const Self = @This();
        fn run(context: src.Context, attempt: *Self) void {
            attempt.result = retry(context, "fetch", &.{ "zig", "fetch" });
        }
    };
    var attempt: Attempt = .{};
    const thread = try std.Thread.spawn(.{}, Attempt.run, .{ c, &attempt });
    const barrier: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };
    var waited: i96 = 0;
    for (backoff) |wait| {
        try clock.awaitArmed(1, barrier);
        waited += wait.nanoseconds;
        try std.testing.expectEqual(start.nanoseconds + waited, clock.nextDeadline().?.raw.nanoseconds);
        clock.advance(wait);
    }
    thread.join();
    try std.testing.expectError(error.CommandFailed, attempt.result);
    try std.testing.expectEqual(null, clock.nextDeadline());
}

test "a fetch the network refused waits longer than its short waits, on the context's clock, and is tried until it is let in" {
    const Clock = @import("shakedown").Clock;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var clock: Clock = .init(std.testing.io, .{});
    const Refusing = struct {
        var calls: usize = 0;
        /// Refused four times, one more than the short waits allow, as Zig says it.
        fn run(_: src.Context, child: src.Child) anyerror!bool {
            calls += 1;
            if (calls == 5) return true;
            child.said.?.* = "build.zig.zon:9:20: error: unable to discover remote git server capabilities: ProtocolError\n";
            return false;
        }
    };
    Refusing.calls = 0;
    var held_text: std.Io.Writer.Allocating = .init(arena.allocator());
    const c: src.Context = .{ .a = arena.allocator(), .io = clock.io(), .bound = &Refusing.run, .held = &held_text };
    const Attempt = struct {
        result: anyerror!void = {},
        fn run(context: src.Context, attempt: *@This()) void {
            attempt.result = retry(context, "fetch", &.{ "zig", "build", "--list-steps" });
        }
    };
    var attempt: Attempt = .{};
    const thread = try std.Thread.spawn(.{}, Attempt.run, .{ c, &attempt });
    const barrier: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };
    for ([_]i64{ 10, 20, 40, 80 }) |least| {
        try clock.awaitArmed(1, barrier);
        const wait: std.Io.Duration = .{ .nanoseconds = clock.nextDeadline().?.raw.nanoseconds - clock.read(.awake).nanoseconds };
        try std.testing.expect(wait.toSeconds() >= least and wait.toMilliseconds() <= 2 * least * 1000);
        clock.advance(wait);
    }
    thread.join();
    try attempt.result;
    try std.testing.expectEqual(@as(usize, 5), Refusing.calls);
    try std.testing.expect(std.mem.find(u8, held_text.written(), "(`zig build --list-steps`): the network refused it; try 5 in ") != null);
}

test "the fetch configures the job's build, first with no options, then with its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const passes = try fetches(arena.allocator(), &.{ "zig", "build" }, " -Doptimize=debug\t-Dci-lint=false\n");
    try std.testing.expectEqual(@as(usize, 2), passes.len);
    try std.testing.expectEqual(@as(usize, 3), passes[0].len);
    try std.testing.expectEqualStrings("--list-steps", passes[0][2]);
    try std.testing.expectEqual(@as(usize, 5), passes[1].len);
    try std.testing.expectEqualStrings("-Dci-lint=false", passes[1][4]);
    try std.testing.expectEqual(@as(usize, 1), (try fetches(arena.allocator(), &.{ "zig", "build" }, "")).len);
}

test "each attempt of a fetch is bounded by the stall limit, and one that ends there is tried again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Bound = struct {
        var limits: [8]?std.Io.Duration = undefined;
        var calls: usize = 0;
        /// The bound ending each attempt at its limit, as a stalled fetch is ended.
        fn stalled(_: src.Context, child: src.Child) anyerror!bool {
            limits[calls] = child.limit;
            calls += 1;
            return false;
        }
    };
    Bound.calls = 0;
    var clock: @import("shakedown").Clock = .init(std.testing.io, .{});
    const c: src.Context = .{ .a = arena.allocator(), .io = clock.io(), .bound = Bound.stalled };
    const Attempt = struct {
        result: anyerror!void = {},
        fn run(context: src.Context, attempt: *@This()) void {
            attempt.result = retry(context, "fetch", &.{ "zig", "build", "--list-steps" });
        }
    };
    var attempt: Attempt = .{};
    const thread = try std.Thread.spawn(.{}, Attempt.run, .{ c, &attempt });
    const barrier: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } };
    for (backoff) |wait| {
        try clock.awaitArmed(1, barrier);
        clock.advance(wait);
    }
    thread.join();
    try std.testing.expectError(error.CommandFailed, attempt.result);
    try std.testing.expectEqual(backoff.len + 1, Bound.calls);
    for (Bound.limits[0..Bound.calls]) |limit| try std.testing.expectEqual(stall.nanoseconds, limit.?.nanoseconds);
}

test "an extra checks' build is bounded by its stall limit, and fails where the bound ends it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Bound = struct {
        var limit: ?std.Io.Duration = null;
        var name: []const u8 = "";
        /// The bound ending the build at its limit, as a stalled fetch inside it is ended.
        fn stalled(_: src.Context, child: src.Child) anyerror!bool {
            limit = child.limit;
            name = child.name;
            return false;
        }
    };
    const c: src.Context = .{ .a = arena.allocator(), .io = std.testing.io, .bound = Bound.stalled };
    try std.testing.expectError(error.CommandFailed, runExtra(c, "zig build check-cold-consumer", &.{ "zig", "build", "check-cold-consumer" }));
    try std.testing.expectEqual(extra_stall.nanoseconds, Bound.limit.?.nanoseconds);
    try std.testing.expectEqualStrings("zig build check-cold-consumer", Bound.name);
}

test "the extra checks with the same options are one build of all their steps, and a check with options of its own builds alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try src.parseValue(a,
        \\[["zig", "build", "check-consumer"], ["zig", "build", "check-freestanding", "check-32-bit"],
        \\ ["zig", "build", "test", "-Doptimize=fast", "-Dtest-filter=parser"], ["zig", "build", "check-consumer", "check-assets"],
        \\ ["zig", "build", "check-run", "--", "--seed", "1"]]
    );
    const extras = try Extra.merged(a, parsed.array);
    try std.testing.expectEqual(3, extras.len);
    try std.testing.expectEqual(0, extras[0].options.len);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "check-consumer", "check-freestanding", "check-32-bit", "check-assets" }), extras[0].steps);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "-Doptimize=fast", "-Dtest-filter=parser" }), extras[1].options);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"test"}), extras[1].steps);
    // What follows `--` is the run's, never a step.
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "--", "--seed", "1" }), extras[2].options);
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"check-run"}), extras[2].steps);
}

test "an extra check that is no zig build is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try src.parseValue(a, "[[\"make\", \"check\"]]");
    try std.testing.expectError(error.CheckMustUseZigBuild, Extra.merged(a, parsed.array));
}
