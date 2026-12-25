//! The watchdog's waits on a clock the test moves: a test that ends stops
//! the watch, only the whole bound expires a wait, and a watch ends a tree
//! that made no progress for its whole limit, and no tree that did.
const std = @import("std");
const Clock = @import("shakedown").Clock;
const watchdog = @import("preflight_watchdog");

const Watch = struct {
    done: std.Io.Event = .unset,
    expired: ?bool = null,

    fn run(w: *Watch, io: std.Io, limit: std.Io.Duration) void {
        w.expired = watchdog.expired(io, &w.done, limit);
    }
};

/// A real-time bound on each barrier, so a broken watch fails the test
/// rather than hanging it.
const barrier: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };

test "a test that ends stops the watch with no time passing" {
    var clock: Clock = .init(std.testing.io, .{});
    const io = clock.io();
    var w: Watch = .{};
    const thread = try std.Thread.spawn(.{}, Watch.run, .{ &w, io, std.Io.Duration.fromSeconds(120) });
    try clock.awaitArmed(1, barrier);
    w.done.set(io);
    thread.join();
    try std.testing.expectEqual(false, w.expired.?);
}

test "the watch expires when the whole bound has passed, and not a nanosecond before" {
    var clock: Clock = .init(std.testing.io, .{});
    const io = clock.io();
    const start = clock.read(.awake);
    var w: Watch = .{};
    const thread = try std.Thread.spawn(.{}, Watch.run, .{ &w, io, std.Io.Duration.fromMilliseconds(300) });
    try clock.awaitArmed(1, barrier);
    const deadline = clock.nextDeadline().?;
    try std.testing.expectEqual(start.nanoseconds + 300 * std.time.ns_per_ms, deadline.raw.nanoseconds);
    // A wake that leaves the test running waits on for what is left.
    io.futexWake(std.Io.Event, &w.done, 1);
    clock.advance(.fromNanoseconds(300 * std.time.ns_per_ms - 1));
    try clock.awaitArmed(1, barrier);
    try std.testing.expectEqual(deadline.raw.nanoseconds, clock.nextDeadline().?.raw.nanoseconds);
    clock.advance(.fromNanoseconds(1));
    thread.join();
    try std.testing.expectEqual(true, w.expired.?);
}

test "a job's deadline gives the run what is left of the job, and none once it has passed" {
    var clock: Clock = .init(std.testing.io, .{ .real = .fromNanoseconds(1_000 * std.time.ns_per_s) });
    const io = clock.io();
    const limit: std.Io.Duration = .fromSeconds(120);
    try std.testing.expectEqual(watchdog.Bound{ .limit = limit, .job = null }, watchdog.bound(io, limit, null));
    try std.testing.expectEqual(watchdog.Bound{ .limit = limit, .job = .fromSeconds(30) }, watchdog.bound(io, limit, 1_030));
    try std.testing.expectEqual(watchdog.Bound{ .limit = null, .job = .fromSeconds(0) }, watchdog.bound(io, null, 900));
    // Only a job whose time has run out is out of it: not one with time left, nor a run in no job.
    try std.testing.expect(watchdog.bound(io, null, 900).outOfTime());
    try std.testing.expect(!watchdog.bound(io, null, 1_030).outOfTime());
    try std.testing.expect(!watchdog.bound(io, limit, null).outOfTime());
}

/// A tree's CPU time, and its time waiting for a processor, as the test sets them, or a reading
/// that fails.
const Tree = struct {
    ns: std.atomic.Value(u64) = .init(0),
    waited: std.atomic.Value(u64) = .init(0),
    fails: bool = false,

    pub fn read(tree: *Tree) !struct { cpu: u64, waited: u64 } {
        if (tree.fails) return error.ProcessTableUnread;
        return .{ .cpu = tree.ns.load(.acquire), .waited = tree.waited.load(.acquire) };
    }
};

const Watched = struct {
    done: std.Io.Event = .unset,
    ending: ?watchdog.Ending = null,

    fn run(w: *Watched, io: std.Io, b: watchdog.Bound, tree: *Tree) void {
        w.ending = watchdog.watch(io, &w.done, b, tree);
    }
};

test "a tree that uses no CPU time is ended once the whole limit has passed, and not a sample before" {
    var clock: Clock = .init(std.testing.io, .{});
    const io = clock.io();
    const start = clock.read(.awake);
    var tree: Tree = .{};
    var w: Watched = .{};
    const thread = try std.Thread.spawn(.{}, Watched.run, .{ &w, io, watchdog.Bound{ .limit = .fromMilliseconds(800), .job = null }, &tree });
    // Read every eighth of the limit: the eighth reading finds the whole limit gone.
    for (0..8) |_| {
        try clock.awaitArmed(1, barrier);
        try std.testing.expectEqual(null, w.ending);
        _ = clock.advanceToNext();
    }
    thread.join();
    try std.testing.expectEqual(watchdog.Ending.stalled, w.ending.?);
    try std.testing.expectEqual(@as(i96, 800 * std.time.ns_per_ms), start.durationTo(clock.read(.awake)).nanoseconds);
}

test "a build or fetch whose tree keeps using CPU time, however little in each reading, runs on past any number of limits" {
    var clock: Clock = .init(std.testing.io, .{});
    const io = clock.io();
    var tree: Tree = .{};
    var w: Watched = .{};
    const thread = try std.Thread.spawn(.{}, Watched.run, .{ &w, io, watchdog.Bound{ .limit = .fromMilliseconds(800), .job = null }, &tree });
    // 7 ms a reading, under the floor in any one: 56 ms by the limit's end, past it.
    for (0..800) |_| {
        try clock.awaitArmed(1, barrier);
        _ = tree.ns.fetchAdd(7 * std.time.ns_per_ms, .acq_rel);
        _ = clock.advanceToNext();
    }
    try clock.awaitArmed(1, barrier);
    try std.testing.expectEqual(null, w.ending);
    w.done.set(io);
    thread.join();
    try std.testing.expectEqual(watchdog.Ending.done, w.ending.?);
}

test "a test whose tree uses CPU time at a steady rate under a tenth of a core is ended once the whole limit has passed, as a sanitizer's runtime thread uses it in a hung test" {
    var clock: Clock = .init(std.testing.io, .{});
    const io = clock.io();
    const start = clock.read(.awake);
    var tree: Tree = .{};
    var w: Watched = .{};
    const limit: std.Io.Duration = .fromMilliseconds(800);
    try std.testing.expectEqual(@as(i96, 80 * std.time.ns_per_ms), watchdog.testFloor(limit).nanoseconds);
    const thread = try std.Thread.spawn(.{}, Watched.run, .{ &w, io, watchdog.Bound{ .limit = limit, .job = null, .floor = watchdog.testFloor(limit) }, &tree });
    // 9 ms a reading, 9 % of a core: past the 50 ms a build's floor asks of a limit, short of the
    // test's 80 ms. ThreadSanitizer's thread used 2.4 % in relic's hung tests.
    for (0..8) |_| {
        try clock.awaitArmed(1, barrier);
        try std.testing.expectEqual(null, w.ending);
        _ = tree.ns.fetchAdd(9 * std.time.ns_per_ms, .acq_rel);
        _ = clock.advanceToNext();
    }
    thread.join();
    try std.testing.expectEqual(watchdog.Ending.stalled, w.ending.?);
    try std.testing.expectEqual(@as(i96, 800 * std.time.ns_per_ms), start.durationTo(clock.read(.awake)).nanoseconds);
}

test "a test whose tree uses more than a tenth of a core runs on past any number of limits, and a short limit's floor is a build's" {
    try std.testing.expectEqual(watchdog.progress_floor.nanoseconds, watchdog.testFloor(.fromMilliseconds(300)).nanoseconds);
    var clock: Clock = .init(std.testing.io, .{});
    const io = clock.io();
    var tree: Tree = .{};
    var w: Watched = .{};
    const limit: std.Io.Duration = .fromMilliseconds(800);
    const thread = try std.Thread.spawn(.{}, Watched.run, .{ &w, io, watchdog.Bound{ .limit = limit, .job = null, .floor = watchdog.testFloor(limit) }, &tree });
    // 11 ms a reading: 80 ms within each limit.
    for (0..800) |_| {
        try clock.awaitArmed(1, barrier);
        _ = tree.ns.fetchAdd(11 * std.time.ns_per_ms, .acq_rel);
        _ = clock.advanceToNext();
    }
    try clock.awaitArmed(1, barrier);
    try std.testing.expectEqual(null, w.ending);
    w.done.set(io);
    thread.join();
    try std.testing.expectEqual(watchdog.Ending.done, w.ending.?);
}

test "a test kept waiting for a processor runs on however little CPU time it gets, and spends none of what it is given by waiting" {
    var clock: Clock = .init(std.testing.io, .{});
    const io = clock.io();
    var tree: Tree = .{};
    var w: Watched = .{};
    const limit: std.Io.Duration = .fromMilliseconds(800);
    const thread = try std.Thread.spawn(.{}, Watched.run, .{ &w, io, watchdog.Bound{ .limit = limit, .job = null, .floor = watchdog.testFloor(limit), .work = watchdog.testWork(limit) }, &tree });
    // A niced process beside a load: 5 ms of CPU time in each reading, 5 % of a core and half the
    // test's floor, and ready for the rest. Its waiting comes to 38 s, and 4 s of work are its due.
    for (0..400) |_| {
        try clock.awaitArmed(1, barrier);
        try std.testing.expectEqual(null, w.ending);
        _ = tree.ns.fetchAdd(5 * std.time.ns_per_ms, .acq_rel);
        _ = tree.waited.fetchAdd(95 * std.time.ns_per_ms, .acq_rel);
        _ = clock.advanceToNext();
    }
    try clock.awaitArmed(1, barrier);
    try std.testing.expectEqual(null, w.ending);
    w.done.set(io);
    thread.join();
    try std.testing.expectEqual(watchdog.Ending.done, w.ending.?);
}

test "a hung test whose sanitizer thread waits a while for a processor at each wake is ended once the whole limit has passed" {
    var clock: Clock = .init(std.testing.io, .{});
    const io = clock.io();
    const start = clock.read(.awake);
    var tree: Tree = .{};
    var w: Watched = .{};
    const limit: std.Io.Duration = .fromMilliseconds(800);
    const thread = try std.Thread.spawn(.{}, Watched.run, .{ &w, io, watchdog.Bound{ .limit = limit, .job = null, .floor = watchdog.testFloor(limit) }, &tree });
    // 2.4 % of a core, and ten times that waiting for one: ready for a quarter of the limit, past
    // the floor of CPU time and short of half.
    for (0..8) |_| {
        try clock.awaitArmed(1, barrier);
        try std.testing.expectEqual(null, w.ending);
        _ = tree.ns.fetchAdd(2_400 * std.time.ns_per_us, .acq_rel);
        _ = tree.waited.fetchAdd(24 * std.time.ns_per_ms, .acq_rel);
        _ = clock.advanceToNext();
    }
    thread.join();
    try std.testing.expectEqual(watchdog.Ending.stalled, w.ending.?);
    try std.testing.expectEqual(@as(i96, 800 * std.time.ns_per_ms), start.durationTo(clock.read(.awake)).nanoseconds);
}

test "a tree that uses all the CPU time it is given is ended, and one that waits or whose processes leave uses none of it" {
    var clock: Clock = .init(std.testing.io, .{});
    const io = clock.io();
    var tree: Tree = .{};
    tree.ns.store(50 * std.time.ns_per_s, .release);
    var w: Watched = .{};
    const limit: std.Io.Duration = .fromMilliseconds(800);
    const thread = try std.Thread.spawn(.{}, Watched.run, .{ &w, io, watchdog.Bound{ .limit = limit, .job = null, .work = watchdog.testWork(limit) }, &tree });
    // 100 ms of CPU time in each reading, a whole core, and a process that leaves with 30 s of it:
    // the fortieth finds the four seconds used.
    for (0..40) |reading| {
        try clock.awaitArmed(1, barrier);
        try std.testing.expectEqual(null, w.ending);
        // A reading with no rise uses nothing, and is no stall yet.
        _ = clock.advanceToNext();
        try clock.awaitArmed(1, barrier);
        if (reading == 20) {
            tree.ns.store(20 * std.time.ns_per_s, .release);
            _ = clock.advanceToNext();
            try clock.awaitArmed(1, barrier);
        }
        _ = tree.ns.fetchAdd(100 * std.time.ns_per_ms, .acq_rel);
        _ = clock.advanceToNext();
    }
    thread.join();
    try std.testing.expectEqual(watchdog.Ending.spun, w.ending.?);
}

test "a run inside the job's build ends before the gate ends the build" {
    try std.testing.expectEqual(@as(?i64, null), watchdog.innerDeadline(null));
    try std.testing.expectEqual(@as(?i64, 1_000 - watchdog.naming_s), watchdog.innerDeadline(1_000));
}

test "a run with no limit of its own is bounded by the job's deadline, and by its progress where no job sets one" {
    const hour: std.Io.Duration = .fromSeconds(3600);
    const desk = watchdog.progressOf(null, null);
    try std.testing.expectEqual(@as(?std.Io.Duration, watchdog.desk_limit), desk.limit);
    // Over what twenty idle watchers inside it use, half a millisecond a second each.
    try std.testing.expect(desk.floor.nanoseconds >= 20 * 500 * std.time.ns_per_us * @divExact(watchdog.desk_limit.nanoseconds, std.time.ns_per_s));
    try std.testing.expectEqual(@as(?std.Io.Duration, null), watchdog.progressOf(null, 1_000).limit);
    for ([_]?i64{ null, 1_000 }) |deadline| {
        const own = watchdog.progressOf(hour, deadline);
        try std.testing.expectEqual(@as(?std.Io.Duration, hour), own.limit);
        try std.testing.expectEqual(watchdog.progress_floor, own.floor);
    }
}

test "a supervisor ends its tests after their own watchdog had its turn, a worker's before the dispatcher's, and gives tests that start late a moment to be named" {
    const io = std.testing.io;
    try std.testing.expect(watchdog.naming_s > watchdog.worker_supervising_s);
    try std.testing.expect(watchdog.worker_supervising_s > watchdog.supervising_s);
    try std.testing.expect(watchdog.supervising_s > 0);
    try std.testing.expectEqual(@as(?std.Io.Duration, null), watchdog.supervised(io, null, false));
    try std.testing.expectEqual(@as(?std.Io.Duration, watchdog.supervised_least), watchdog.supervised(io, 1, false));
    const far = 4_102_444_800;
    const whole = watchdog.bound(io, null, far).job.?;
    const worker = watchdog.supervised(io, far, true).?;
    const dispatcher = watchdog.supervised(io, far, false).?;
    try std.testing.expect(worker.nanoseconds < dispatcher.nanoseconds);
    try std.testing.expect(dispatcher.nanoseconds < whole.nanoseconds);
}

test "a tree whose CPU time falls, a process leaving it with its time, makes progress only from there" {
    var clock: Clock = .init(std.testing.io, .{});
    const io = clock.io();
    var tree: Tree = .{};
    tree.ns.store(10 * std.time.ns_per_s, .release);
    var w: Watched = .{};
    const thread = try std.Thread.spawn(.{}, Watched.run, .{ &w, io, watchdog.Bound{ .limit = .fromMilliseconds(800), .job = null }, &tree });
    try clock.awaitArmed(1, barrier);
    tree.ns.store(1 * std.time.ns_per_s, .release);
    _ = clock.advanceToNext();
    // From the fall, 60 ms is progress: the limit starts over at the fifth reading.
    for (0..3) |_| {
        try clock.awaitArmed(1, barrier);
        _ = clock.advanceToNext();
    }
    try clock.awaitArmed(1, barrier);
    tree.ns.store(1 * std.time.ns_per_s + 60 * std.time.ns_per_ms, .release);
    _ = clock.advanceToNext();
    // Past where the first limit ended it still runs, and the whole limit after the progress ends it.
    for (0..7) |_| {
        try clock.awaitArmed(1, barrier);
        try std.testing.expectEqual(null, w.ending);
        _ = clock.advanceToNext();
    }
    try clock.awaitArmed(1, barrier);
    try std.testing.expectEqual(null, w.ending);
    _ = clock.advanceToNext();
    thread.join();
    try std.testing.expectEqual(watchdog.Ending.stalled, w.ending.?);
}

test "a job's deadline ends a run that is still making progress, and one past it never starts" {
    var clock: Clock = .init(std.testing.io, .{});
    const io = clock.io();
    var tree: Tree = .{};
    var w: Watched = .{};
    const start = clock.read(.awake);
    const thread = try std.Thread.spawn(.{}, Watched.run, .{ &w, io, watchdog.Bound{ .limit = .fromSeconds(120), .job = .fromMilliseconds(300) }, &tree });
    try clock.awaitArmed(1, barrier);
    _ = tree.ns.fetchAdd(std.time.ns_per_s, .acq_rel);
    _ = clock.advanceToNext();
    thread.join();
    try std.testing.expectEqual(watchdog.Ending.job_ran_out, w.ending.?);
    try std.testing.expectEqual(@as(i96, 300 * std.time.ns_per_ms), start.durationTo(clock.read(.awake)).nanoseconds);
    var never: Watched = .{};
    never.run(io, .{ .limit = .fromSeconds(120), .job = .fromSeconds(0) }, &tree);
    try std.testing.expectEqual(watchdog.Ending.not_started, never.ending.?);
}

test "a run whose tree's CPU time cannot be read is ended, named, at once" {
    var clock: Clock = .init(std.testing.io, .{});
    const io = clock.io();
    var tree: Tree = .{ .fails = true };
    var w: Watched = .{};
    w.run(io, .{ .limit = .fromSeconds(120), .job = null }, &tree);
    try std.testing.expectEqual(error.ProcessTableUnread, w.ending.?.unread);
}

test "a job's deadline is whole seconds, or unset" {
    try std.testing.expectEqual(@as(?i64, null), try watchdog.parseDeadline(null));
    try std.testing.expectEqual(@as(?i64, 1_700_000_000), try watchdog.parseDeadline("1700000000"));
    try std.testing.expectError(error.InvalidDeadline, watchdog.parseDeadline("soon"));
}

test "a hosted job's deadline is its start and limit, less what it does after its tests" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(@as(?i64, null), try watchdog.jobDeadline(&env));
    try env.put("PREFLIGHT_STARTED", "1700000000");
    try std.testing.expectError(error.IncompleteJobDeadline, watchdog.jobDeadline(&env));
    try env.put("PREFLIGHT_JOB_TIMEOUT", "20");
    try std.testing.expectEqual(@as(?i64, 1700000000 + 20 * 60 - watchdog.after_tests_s), try watchdog.jobDeadline(&env));
    // What follows the tests holds the caches' save (two minutes) and a minute for the rest:
    // a job its deadline ended still warms the next run. The planner sizes every job's work
    // with it (checks/matrix.zig's `save_seconds`, 180): a change here is one there.
    try std.testing.expectEqual(@as(i64, 180), watchdog.after_tests_s);
    // A job that saves nothing after its tests keeps a minute for its steps' ends.
    try env.put("PREFLIGHT_SAVES", "false");
    try std.testing.expectEqual(@as(?i64, 1700000000 + 20 * 60 - 60), try watchdog.jobDeadline(&env));
    try env.put("PREFLIGHT_SAVES", "true");
    try std.testing.expectEqual(@as(?i64, 1700000000 + 20 * 60 - 180), try watchdog.jobDeadline(&env));
    try env.put("PREFLIGHT_SAVES", "yes");
    try std.testing.expectError(error.InvalidJobSaves, watchdog.jobDeadline(&env));
    _ = env.swapRemove("PREFLIGHT_SAVES");
    try env.put("PREFLIGHT_JOB_TIMEOUT", "twenty");
    try std.testing.expectError(error.InvalidJobTimeout, watchdog.jobDeadline(&env));
    // Values past i64's seconds are refused, not wrapped.
    try env.put("PREFLIGHT_JOB_TIMEOUT", "9223372036854775807");
    try std.testing.expectError(error.InvalidJobTimeout, watchdog.jobDeadline(&env));
    try env.put("PREFLIGHT_JOB_TIMEOUT", "0");
    try env.put("PREFLIGHT_STARTED", "-9223372036854775808");
    try std.testing.expectError(error.InvalidJobStart, watchdog.jobDeadline(&env));
}
