//! A run of a test binary that dispatches its tests to workers. Zig's build runner asks a
//! binary for one test at a time and takes its result before it asks for the next, so one run
//! of a binary used one core of a runner's. Here the process the build talks to asks no test
//! of itself: it starts workers, each this binary again as a supervised runner of its own (its
//! watchdog reads its own process tree), speaking Zig's test protocol over pipes. Each worker
//! is handed the next test of one queue as it finishes one, in the order the build asks for
//! them, and the build is answered in that order, each test with what it wrote. A test's
//! output is fenced: its worker writes a line naming the test after it, so no output lands on
//! another test. A worker that ends mid-test, a crash or its watchdog, fails that test with
//! what it wrote and is started again for the tests after it. A worker's own ending is the
//! run's, as the tests' process's is with no workers: one that ends otherwise than by exiting 0
//! once its tests are done (a process a test left holding their output, a race a sanitizer
//! reported, coverage it could not write) fails the run. Tests that collide when they
//! run at once on one machine are isolation bugs of their package's, as across jobs.
//! Compiled into every package's test binaries: std alone, as the runner.
const std = @import("std");
const inbound = @import("input.zig");
const process_tree = @import("tree.zig");
const Io = std.Io;
/// What a worker sends: it is the server of Zig's protocol.
const FromWorker = std.zig.Server.Message;
/// What a worker is sent: its client's messages.
const ToWorker = std.zig.Client.Message;

/// The argument that makes a run of a test binary dispatch its tests to at most `n` workers
/// (`--preflight-workers=4`): the build helper's (`chosen.zig`, `-Dci-workers`), or the supervisor's
/// in a hosted job where the build names no count (`job_workers_flag`).
pub const workers_flag = "--preflight-workers=";
/// The argument that asks for a worker per core in a hosted job, and for one process at the desk.
pub const job_workers_flag = "--preflight-job-workers";
/// The argument that makes a process one of a dispatcher's workers: the token its fence names.
pub const worker_flag = "--preflight-worker=";

/// A test's outcome as its worker answered it, and what it wrote.
pub const Result = struct {
    flags: FromWorker.TestResults.Flags,
    output: []u8,
    /// Whether the test was not run, the time for the tests having run out before its turn, or a test
    /// before it having ended the run.
    late: bool = false,
    /// How long its worker had it.
    took: Io.Duration = .zero,

    /// A test not run: a skip to the build, which starts no process for it; the run fails for it
    /// as it ends.
    pub const not_run: Result = .{ .flags = .{ .status = .skip, .fuzz = false, .log_err_count = 0, .leak_count = 0 }, .output = &.{}, .late = true };
};

/// How the workers ended once every test was answered (`Dispatch.finish`).
pub const Ending = struct {
    /// Whether every worker exited 0.
    passed: bool,
    /// What each wrote after its last test's output, and how each that did not exit 0 ended.
    output: []const u8,
};

/// The workers `wanted` names (`--preflight-workers=n`), or null where none are wanted. A
/// count that is no number is refused by the dispatcher's caller.
pub fn wanted(args: []const [:0]const u8) error{InvalidWorkers}!?usize {
    var count: ?usize = null;
    for (args[1..]) |arg| if (std.mem.startsWith(u8, arg, workers_flag)) {
        count = std.fmt.parseUnsigned(usize, arg[workers_flag.len..], 10) catch return error.InvalidWorkers;
        if (count.? == 0) return error.InvalidWorkers;
    };
    return count;
}

/// The fence token a worker was given (`--preflight-worker=token`), or null in a process that
/// is no worker.
pub fn token(args: []const [:0]const u8) ?[]const u8 {
    for (args[1..]) |arg| if (std.mem.startsWith(u8, arg, worker_flag)) return arg[worker_flag.len..];
    return null;
}

/// The fence a worker writes after test `index`'s output, `buffer` holding it.
pub fn fence(buffer: []u8, fence_token: []const u8, index: u32) error{NoSpaceLeft}![]const u8 {
    return std.mem.print(buffer, "\n{s}:{d}\n", .{ fence_token, index });
}

/// Whether a test that fails is one of the run's failures, or ends the run: no test is handed out
/// after it, and those the workers hold end first.
pub const Failure = enum { fails_alone, ends_the_run };

pub const Dispatch = struct {
    gpa: std.mem.Allocator,
    io: Io,
    /// A worker's command line: this binary, the run's own arguments but the dispatcher's
    /// and the supervisor's, then the fence token and the seed the dispatcher ordered by.
    argv: []const []const u8,
    fence_token: []const u8,
    /// The tests' names, in the order the build asks for them.
    names: []const []const u8,
    /// Which of them the run leaves out: no worker is handed one, and the build is answered for it
    /// by the run.
    left_out: []const bool,
    /// Whether the time for the tests is over: no test is handed out then.
    over: *const fn () bool,
    /// What a test's failure does to those after it.
    failure: Failure,
    /// Whether a test has failed, under the lock.
    failed: bool = false,
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    /// The next test a worker is handed; `names.len` once every one is.
    next: usize = 0,
    results: []?Result,
    workers: []Worker,
    started: Io.Clock.Timestamp,

    /// Starts `count` workers, at most one per test they run, for the tests `names`, but those
    /// `left_out`, in the order the build asks for them. `args` is the run's own command line, `seed` its order's seed.
    pub fn start(gpa: std.mem.Allocator, io: Io, args: []const [:0]const u8, names: []const []const u8, left_out: []const bool, count: usize, seed: u32, drop_prefixes: []const []const u8, over: *const fn () bool, failure: Failure) !*Dispatch {
        const d = try gpa.create(Dispatch);
        var token_bytes: [8]u8 = undefined;
        io.random(&token_bytes);
        const fence_token = try gpa.print("preflight-fence-{x}", .{&token_bytes});
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(gpa, try std.process.executablePathAlloc(io, gpa));
        next_arg: for (args[1..]) |arg| {
            if (std.mem.startsWith(u8, arg, workers_flag) or std.mem.eql(u8, arg, job_workers_flag)) continue;
            for (drop_prefixes) |prefix| if (std.mem.startsWith(u8, arg, prefix)) continue :next_arg;
            try argv.append(gpa, arg);
        }
        try argv.append(gpa, try gpa.print("{s}{s}", .{ worker_flag, fence_token }));
        // The order's seed last, as the dispatcher's: a later --seed wins.
        try argv.append(gpa, try gpa.print("--seed={d}", .{seed}));
        const results = try gpa.alloc(?Result, names.len);
        @memset(results, null);
        d.* = .{
            .gpa = gpa,
            .io = io,
            .argv = argv.items,
            .fence_token = fence_token,
            .names = names,
            .left_out = left_out,
            .over = over,
            .failure = failure,
            .results = results,
            .workers = try gpa.alloc(Worker, @min(count, std.mem.count(bool, left_out, &.{false}))),
            .started = .now(io, .awake),
        };
        for (d.workers) |*w| {
            w.* = .{ .dispatch = d };
            try w.spawn();
            w.thread = try std.Thread.spawn(.{}, Worker.run, .{w});
        }
        return d;
    }

    /// Test `index`'s result, waited for: the build asks for the tests in the queue's order.
    pub fn result(d: *Dispatch, index: u32) Result {
        d.mutex.lockUncancelable(d.io);
        defer d.mutex.unlock(d.io);
        while (d.results[index] == null) d.wait();
        const answered = d.results[index].?;
        d.results[index] = .{ .flags = answered.flags, .output = &.{} };
        return answered;
    }

    /// Ends the workers once each has finished the test it holds: no test is handed out after.
    /// How they ended is the run's to report, no test's.
    pub fn finish(d: *Dispatch) Ending {
        d.mutex.lockUncancelable(d.io);
        d.next = d.names.len;
        d.mutex.unlock(d.io);
        var passed = true;
        var output: std.ArrayList(u8) = .empty;
        for (d.workers) |*w| {
            if (w.thread) |thread| thread.join();
            // Its threads have ended: nothing else reads or writes the worker's fields.
            output.appendSlice(d.gpa, w.output.items) catch @panic("OOM");
            if (w.status == 0 and w.term == .exited and w.term.exited == 0) continue;
            passed = false;
            output.print(d.gpa, "\npreflight: a worker's tests were done and it ended ({any}), not by exiting 0: the run fails\n", .{w.term}) catch @panic("OOM");
        }
        return .{ .passed = passed, .output = output.items };
    }

    /// Waits, under the lock, for a result or an output to change. The dispatcher's Io is its
    /// own, which nothing cancels.
    fn wait(d: *Dispatch) void {
        d.changed.wait(d.io, &d.mutex) catch |err| std.debug.panic("preflight test runner: the dispatcher's wait was canceled: {t}", .{err});
    }

    fn take(d: *Dispatch) ?u32 {
        d.mutex.lockUncancelable(d.io);
        defer d.mutex.unlock(d.io);
        while (d.next < d.names.len and d.left_out[d.next]) d.next += 1;
        if (d.next >= d.names.len) return null;
        defer d.next += 1;
        return @intCast(d.next);
    }

    fn endedByFailure(d: *Dispatch) bool {
        if (d.failure == .fails_alone) return false;
        d.mutex.lockUncancelable(d.io);
        defer d.mutex.unlock(d.io);
        return d.failed;
    }

    fn put(d: *Dispatch, index: u32, answered: Result) void {
        d.mutex.lockUncancelable(d.io);
        defer d.mutex.unlock(d.io);
        d.results[index] = answered;
        d.failed = d.failed or answered.flags.status == .fail or answered.flags.leak_count != 0 or answered.flags.log_err_count != 0;
        d.changed.broadcast(d.io);
    }
};

const Worker = struct {
    dispatch: *Dispatch,
    child: std.process.Child = undefined,
    thread: ?std.Thread = null,
    draining: ?std.Thread = null,
    input_buffer: [64]u8 = undefined,
    protocol_buffer: [4096]u8 = undefined,
    /// What the worker wrote and no test has taken yet, under the dispatcher's lock.
    output: std.ArrayList(u8) = .empty,
    /// Whether the worker's output has ended: it and its supervisor are gone.
    ended: bool = false,
    /// How the worker ended once its tests were done (`stop`), and its exit status whole, which
    /// only Windows' is not in the term (`process_tree.waitStatus`).
    term: std.process.Child.Term = .{ .exited = 0 },
    status: u32 = 0,

    fn spawn(w: *Worker) !void {
        const d = w.dispatch;
        w.child = try std.process.spawn(d.io, .{ .argv = d.argv, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
        w.ended = false;
        w.output.clearRetainingCapacity();
        w.draining = try std.Thread.spawn(.{}, drain, .{w});
    }

    /// Reads what the worker writes, until it ends, into `output`.
    fn drain(w: *Worker) void {
        const d = w.dispatch;
        var buffer: [4096]u8 = undefined;
        while (true) {
            const n = inbound.chunk(d.io, w.child.stderr.?, &buffer) catch 0;
            d.mutex.lockUncancelable(d.io);
            defer d.mutex.unlock(d.io);
            if (n == 0) {
                w.ended = true;
                d.changed.broadcast(d.io);
                return;
            }
            w.output.appendSlice(d.gpa, buffer[0..n]) catch @panic("OOM");
            d.changed.broadcast(d.io);
        }
    }

    fn run(w: *Worker) void {
        const d = w.dispatch;
        while (d.take()) |index| d.put(index, if (d.over() or d.endedByFailure()) .not_run else w.timed(index));
        w.stop();
    }

    fn timed(w: *Worker, index: u32) Result {
        const started: Io.Clock.Timestamp = .now(w.dispatch.io, .awake);
        var answered = w.one(index);
        answered.took = started.untilNow(w.dispatch.io).raw;
        return answered;
    }

    /// Test `index`, run on this worker: its result and output, or, where the worker ended
    /// in it, a failure with what it wrote, the worker started again after it.
    fn one(w: *Worker, index: u32) Result {
        const flags = w.ask(index) catch return w.died(index);
        const d = w.dispatch;
        var fence_buffer: [128]u8 = undefined;
        const mark = fence(&fence_buffer, d.fence_token, index) catch |err| std.debug.panic("preflight test runner: the fence of {s}: {t}", .{ d.names[index], err });
        d.mutex.lockUncancelable(d.io);
        defer d.mutex.unlock(d.io);
        while (true) {
            if (std.mem.find(u8, w.output.items, mark)) |at| {
                const written = d.gpa.dupe(u8, w.output.items[0..at]) catch @panic("OOM");
                w.output.replaceRangeAssumeCapacity(0, at + mark.len, &.{});
                return .{ .flags = flags, .output = written };
            }
            // A worker that answered and ended before its fence was read wrote all it will.
            if (w.ended) {
                const written = d.gpa.dupe(u8, w.output.items) catch @panic("OOM");
                w.output.clearRetainingCapacity();
                return .{ .flags = flags, .output = written };
            }
            d.wait();
        }
    }

    /// Asks the worker for test `index` and reads its answer.
    fn ask(w: *Worker, index: u32) !FromWorker.TestResults.Flags {
        const d = w.dispatch;
        var input = w.child.stdin.?.writerStreaming(d.io, &w.input_buffer);
        try input.interface.writeStruct(ToWorker.Header{ .tag = .run_test, .bytes_len = @sizeOf(u32) }, .little);
        try input.interface.writeInt(u32, index, .little);
        try input.interface.flush();
        var reader = inbound.protocol(d.io, w.child.stdout.?, &w.protocol_buffer);
        const r = &reader.interface;
        while (true) {
            const header = try r.takeStruct(FromWorker.Header, .little);
            switch (header.tag) {
                .test_results => {
                    const results = try r.takeStruct(FromWorker.TestResults, .little);
                    if (results.index != index) return error.WorkerOutOfOrder;
                    return results.flags;
                },
                else => try r.discardAll(header.bytes_len),
            }
        }
    }

    /// The failure of test `index`, whose worker ended in it: what it wrote and how it ended.
    /// The worker is started again for the tests after it.
    fn died(w: *Worker, index: u32) Result {
        const d = w.dispatch;
        if (w.draining) |thread| thread.join();
        w.draining = null;
        const term = w.child.wait(d.io) catch |err| std.debug.panic("preflight test runner: waiting for the worker that ran {s}: {t}", .{ d.names[index], err });
        d.mutex.lockUncancelable(d.io);
        const written = d.gpa.print("{s}\npreflight: the worker running {s} ended ({any}) before it answered\n", .{ w.output.items, d.names[index], term }) catch @panic("OOM");
        d.mutex.unlock(d.io);
        w.spawn() catch |err| std.debug.panic("preflight test runner: starting a worker again after {s}: {t}", .{ d.names[index], err });
        return .{ .flags = .{ .status = .fail, .fuzz = false, .log_err_count = 0, .leak_count = 0 }, .output = written };
    }

    /// Tells the worker the tests are done, waits for it and keeps how it ended.
    fn stop(w: *Worker) void {
        const d = w.dispatch;
        // A worker that is gone already reads no exit: its end is waited for all the same.
        _ = w.sayExit();
        if (w.draining) |thread| thread.join();
        w.draining = null;
        w.status = process_tree.waitStatus(&w.child);
        w.term = w.child.wait(d.io) catch |err| std.debug.panic("preflight test runner: waiting for a worker as the tests end: {t}", .{err});
    }

    /// Whether the worker was told the tests are done.
    fn sayExit(w: *Worker) bool {
        var input = w.child.stdin.?.writerStreaming(w.dispatch.io, &w.input_buffer);
        input.interface.writeStruct(ToWorker.Header{ .tag = .exit, .bytes_len = 0 }, .little) catch return false;
        input.interface.flush() catch return false;
        return true;
    }
};
