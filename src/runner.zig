//! Zig's test protocol with per-root test counts, shard selection, a
//! watchdog and the package's log level. The fuzzer is upstream's; each fuzz
//! input runs as a test does, on its own allocator and Io, and a fuzz test that
//! never reaches the fuzzer in the fuzzing build fails by name.
const std = @import("std");
const builtin = @import("builtin");
const upstream = @import("preflight_default_test_runner");
const timings = @import("preflight_timings");
const order_module = @import("preflight_order");
const passed = @import("preflight_passed");
const results = @import("preflight_results");
const options = @import("preflight_runner_options");
const bound = @import("preflight_watchdog");
const inbound = @import("runner/input.zig");
const Printed = @import("preflight_printed").Printed;
const Mark = @import("preflight_printed").Mark;
const process_tree = @import("runner/tree.zig");
const dispatch = @import("runner/dispatch.zig");
const cpu_time = @import("preflight_cputime");
const test_timeout: std.Io.Duration = .fromNanoseconds(options.test_timeout_ns);
const testing = std.testing;
const io = std.Io.Threaded.global_single_threaded.io();
pub const std_options: std.Options = .{ .logFn = log };
/// std.debug's, whose stack captures are no cancelation point (`runner/debug_io.zig`).
pub const std_options_debug_io: std.Io = @import("runner/debug_io.zig").of(std.Io.Threaded.global_single_threaded.io());
/// The options module carries its own copy of the enum.
const log_level = @field(std.log.Level, @tagName(options.test_log_level));

/// The errors the running test, or fuzz input, logged, and those it said it would.
const Logged = struct {
    var count: std.atomic.Value(usize) = .init(0);
    var expected: std.atomic.Value(usize) = .init(0);
    /// The runner's own lines about the test that could not be written: apart, as one is never an
    /// error the test expected.
    var lost: std.atomic.Value(usize) = .init(0);

    const Counts = struct { count: usize = 0, expected: usize = 0, lost: usize = 0 };

    fn begin() void {
        restore(.{});
    }

    fn restore(counts: Counts) void {
        count.store(counts.count, .monotonic);
        expected.store(counts.expected, .monotonic);
        lost.store(counts.lost, .monotonic);
    }

    fn now() Counts {
        return .{ .count = count.load(.monotonic), .expected = expected.load(.monotonic), .lost = lost.load(.monotonic) };
    }

    /// Whether the test fails for what was logged, too few errors as too many, saying so where it
    /// had named a number. One that `skipped` before it logged any owes none.
    fn failed(name: []const u8, skipped: bool) bool {
        const counts = now();
        if (counts.lost != 0) return true;
        if (counts.count == counts.expected or (skipped and counts.count == 0)) return false;
        if (counts.expected != 0) report("preflight: {s} logged {d} errors and said it would log {d}\n", .{ name, counts.count, counts.expected });
        return true;
    }
};

/// Says that the running test, or fuzz input, logs `count` errors more (`std.log.err`): it fails
/// where it logged another number of them by its end, its Io's included. A test reaches this as
/// `@import("root").expectErrors`, in a binary this runner is the root of.
pub fn expectErrors(count: usize) void {
    _ = Logged.expected.fetchAdd(count, .monotonic);
}

/// Waits until no other test of `group` runs, and keeps the others waiting until this one has
/// ended, its Io's end included: for tests that share what only one may use at a time, a port or a
/// device. A group is one of a package's build in one clone, whichever of its binaries and of their
/// processes run the tests; a binary run by hand runs its tests one after another anyway. A test is
/// in one group at most, and says so in its first line, `try @import("root").aloneIn("ports")`:
/// what it did before that stood beside the others. The wait is no part of the test's time, nor of
/// its watchdog's.
pub fn aloneIn(group: []const u8) Alone.Error!void {
    return Alone.enter(group);
}

/// The group the running test is alone in: a lock on the group's file among the build's records,
/// which the system takes back from a process that ends holding it.
const Alone = struct {
    var held: ?struct { file: std.Io.File, key: u64 } = null;
    /// What the running test waited, in nanoseconds.
    var waited: i96 = 0;

    const Error = std.Io.Dir.CreateDirPathError || std.Io.File.OpenError || std.Io.File.LockError || std.Thread.SpawnError || error{ InTwoGroups, JobTimeRanOut };
    /// How often a waiting test asks again.
    const every: std.Io.Duration = .fromMilliseconds(5);

    fn enter(group: []const u8) Error!void {
        const key = std.hash.Wyhash.hash(0, group);
        // Again in one test: a run of it repeated, or run again for its leaks' traces.
        if (held) |has| return if (has.key == key) {} else error.InTwoGroups;
        const directory = records orelse return;
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.mem.print(&buffer, "{s}/alone-{x:0>16}", .{ directory, key }) catch return error.NameTooLong;
        try std.Io.Dir.cwd().createDirPath(io, directory);
        const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
        errdefer file.close(io);
        if (!try file.tryLock(io, .exclusive)) try wait(file);
        held = .{ .file = file, .key = key };
    }

    fn wait(file: std.Io.File) Error!void {
        // The test makes no progress and is not stalled: the one it waits for has a watchdog.
        const watchdog = Watchdog.running;
        if (watchdog) |its| its.stop();
        const begun: std.Io.Clock.Timestamp = .now(io, .awake);
        const had = while (true) {
            if (timeOver()) break false;
            try io.sleep(every, .awake);
            if (try file.tryLock(io, .exclusive)) break true;
        };
        waited += begun.untilNow(io).raw.nanoseconds;
        if (watchdog) |its| {
            its.* = .{ .name = its.name };
            try its.start();
        }
        if (!had) return error.JobTimeRanOut;
    }

    /// As the test has ended, passed or not.
    fn leave() void {
        const has = held orelse return;
        held = null;
        has.file.unlock(io);
        has.file.close(io);
    }
};

var order: []usize = &.{};
/// The job's deadline, `PREFLIGHT_DEADLINE`, which a hosted job's runner sets.
var job_deadline: ?i64 = null;
/// Where the watchdog asks the supervisor for the CPU time of the tests' process tree, its
/// reading of a test's progress (`Supervisor.Readings`); null in a process no supervisor started.
var readings: ?Supervisor.Readings = null;
/// As upstream's runner sets up `std.testing.allocator` for each test.
const allocator_options: std.heap.SafeAllocator.Options = .{ .canary = 0xc3a701ba, .check_write_after_free = true };

/// The `std.testing.allocator` of every run but one of named tests at the desk (`traced`): the
/// same checks, with no stack trace recorded per allocation. std records seven frames for
/// each, and on macOS each is a DWARF unwind whose working memory is never given back: in
/// probe's proofs that was most of the run (5 min to 37 s with none, peak 2 GiB to 16 MiB).
/// Leaks, double frees and a damaged footer are still found; a test that leaks runs again
/// with the traces (`traceLeaks`).
const untraced_options: std.heap.SafeAllocator.Options = .{ .canary = allocator_options.canary, .check_write_after_free = allocator_options.check_write_after_free, .stack_trace_frames = 0 };

/// Whether each allocation of a test records where it was made: in a run of the tests a filter
/// names, at the desk. A double free then says where the block was allocated and first freed,
/// which a run of them all, or a hosted job's (one with a deadline), pays for at every block.
fn traced() bool {
    return options.filtered and job_deadline == null;
}

/// What `std.testing.allocator` takes its memory from, one per test and one per fuzz
/// input: the page allocator, as upstream's runner does, or in the hardened run the
/// package's shakedown's quarantine, a mapping per block with an inaccessible page after
/// it, whose address is not handed out again before the test or the input ends. Then a
/// block std's allocator takes whole (one larger than three quarters of its buckets) faults at the line on a
/// read or write after it is freed or past the page it ends on, and a bucket of
/// smaller blocks does once every block in it is freed; std's allocator still
/// reports leaks, double frees and a damaged block footer. Every run fails the same way.
const Backing = struct {
    const Quarantine = if (options.quarantine) @import("preflight_quarantine").alloc.Quarantine else void;
    /// The running test's, and the running fuzz input's, which the test's stands aside for. An
    /// input's end gives back every block it freed: on the test's, each stayed reserved until
    /// the campaign ended, and the system came to refuse an input a mapping.
    var of_test: Backing = undefined;
    var of_input: Backing = undefined;

    quarantine: Quarantine,

    fn begin(backing: *Backing) std.mem.Allocator {
        @disableInstrumentation();
        if (!options.quarantine) return std.heap.page_allocator;
        backing.quarantine = .init(.{ .guard = .after });
        return backing.quarantine.allocator();
    }

    fn end(backing: *Backing) void {
        @disableInstrumentation();
        if (options.quarantine) backing.quarantine.deinit();
    }
};

pub fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (level == .err) _ = Logged.count.fetchAdd(1, .monotonic);
    // Upstream's log counts errors in a counter only upstream's own loop
    // resets. This loop runs every test but a fuzzing build's, so here the
    // count is `Logged`'s, reset per test: through upstream's, one failed
    // test's error would still be counted when a later test fuzzes, and
    // upstream's `fuzz` panics on it, crashing a test that did nothing
    // wrong and every test after it in the process.
    if (builtin.fuzz) return upstream.log(level, scope, format, args);
    if (@backingInt(level) > @backingInt(testing.log_level)) return;
    report("[" ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args);
}

/// Whether the test running now called `std.testing.fuzz`. A build finds
/// its fuzz tests by running them unfuzzed first and asking each whether it
/// was one; the fuzzing build asks it again of each test it runs (`Fuzzing`).
var fuzz_called: bool = false;

pub fn fuzz(
    context: anytype,
    comptime testOne: fn (context: @TypeOf(context), *std.testing.Smith) anyerror!void,
    fuzz_options: testing.FuzzInputOptions,
) anyerror!void {
    @disableInstrumentation();
    fuzz_called = true;
    if (!builtin.fuzz) return upstream.fuzz(context, testOne, fuzz_options);
    return Inputs(@TypeOf(context), testOne).fuzz(context, fuzz_options);
}

/// A fuzz test's inputs in the fuzzing build, each checked as a test is: its own
/// `std.testing.allocator`, on memory of its own (`Backing`), and its own
/// `std.testing.io`, the Io ended before the allocator's leaks are counted. Upstream's
/// loop gives each input a fresh allocator but keeps the test's Io, whose threads outlive the input: a task of an `Io.Group`
/// wakes its awaiter and only then frees itself on its worker, so a group the input
/// awaited could still hold its task when the input's leaks were counted, and that
/// free then went to the next input's allocator (bzip2's
/// and snappy's parallel decoders). Ending the Io joins its threads first.
fn Inputs(comptime Context: type, comptime testOne: fn (context: Context, *std.testing.Smith) anyerror!void) type {
    return struct {
        var ctx: Context = undefined;
        var argv0: std.Io.Threaded.Argv0 = undefined;

        fn fuzz(context: Context, fuzz_options: testing.FuzzInputOptions) anyerror!void {
            @disableInstrumentation();
            const abi = std.Build.abi.fuzz;
            ctx = context;
            argv0 = testing.io_instance.argv0;
            // The test's own allocator and Io stand aside for the inputs, and come back
            // for the rest of the test and its own checks.
            testing.io_instance.deinit();
            const test_allocator = testing.allocator_instance;
            defer {
                testing.allocator_instance = test_allocator;
                testing.io_instance = .init(testing.allocator, .{ .argv0 = argv0, .environ = testing.environ });
            }
            abi.fuzzer_set_test(&one);
            for (fuzz_options.corpus) |input| abi.fuzzer_new_input(.fromSlice(input));
            abi.fuzzer_start_test();
        }

        /// One input, as the fuzzer calls it: true where the test skipped it. Its allocator
        /// records no stack trace (`untraced_options`), wherever it runs: on macOS Zig 0.17's
        /// unwinder keeps what it works out for each trace in a debug-info arena it never frees,
        /// and the fuzzer runs inputs without end, so hold's extraction property grew its fuzzer
        /// by about 200 MB a minute, and stays flat untraced. An input that leaks still fails the
        /// session, the fuzzer keeping it (`f/crash`); a test run of it records the traces.
        fn one() callconv(.c) bool {
            @disableInstrumentation();
            testing.allocator_instance = .init(Backing.of_input.begin(), untraced_options);
            testing.io_instance = .init(testing.allocator, .{ .argv0 = argv0, .environ = testing.environ });
            Logged.begin();
            const outcome = testOne(ctx, @constCast(&testing.Smith{ .in = null }));
            testing.io_instance.deinit();
            const leaks = testing.allocator_instance.deinit();
            Backing.of_input.end();
            const skipped = if (outcome) |_| false else |err| switch (err) {
                error.SkipZigTest => true,
                else => {
                    if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
                    report("preflight: fuzz input failed with error.{t}\n", .{err});
                    std.process.exit(1);
                },
            };
            if (leaks != 0) {
                report("preflight: fuzz input leaked {d} allocations\n", .{leaks});
                std.process.exit(1);
            }
            if (Logged.failed("fuzz input", skipped)) {
                report("preflight: fuzz input logged {d} errors\n", .{Logged.now().count});
                std.process.exit(1);
            }
            // What the test itself logs after its inputs is counted from here.
            Logged.begin();
            return skipped;
        }
    };
}

/// The fuzzing build's side of the protocol. The build finds its fuzz tests
/// in their unfuzzed build, then hands their names to this one, which runs
/// upstream's fuzzer over them as upstream's runner does, but for one thing.
/// A test spends its share of a bounded campaign only inside the fuzzer, so
/// one that ends here without calling `std.testing.fuzz`, as a test that
/// skips when `builtin.fuzz` is set does, would be selected again forever:
/// upstream's runner returns from such a skip quietly. Here it fails, by name.
const Fuzzing = if (builtin.fuzz) struct {
    const abi = std.Build.abi.fuzz;
    var input: [4096]u8 = undefined;
    var output: [4096]u8 = undefined;
    var reader: std.Io.File.Reader = undefined;
    var writer: std.Io.File.Writer = undefined;
    var server: std.zig.Server = undefined;
    var process: std.process.Init.Minimal = undefined;
    /// The Io the fuzzer's own tasks run on: the poller of the build's inputs.
    var threaded: std.Io.Threaded = undefined;
    var poller: std.Io.Future(std.Io.Cancelable!void) = undefined;
    /// The fuzz tests the build named, as indexes into the test functions.
    var indexes: []u32 = &.{};
    const gpa = std.heap.page_allocator;

    fn main(init: std.process.Init.Minimal) void {
        @disableInstrumentation();
        listen(init) catch |err| std.debug.panic("preflight test runner, fuzzing: {t}", .{err});
    }

    fn listen(init: std.process.Init.Minimal) !void {
        @disableInstrumentation();
        process = init;
        const args = try readArgs(init);
        run_args = args;
        var cache_dir: ?[]const u8 = null;
        for (args[1..]) |arg| {
            if (std.mem.startsWith(u8, arg, "--seed=")) testing.random_seed = try std.fmt.parseUnsigned(u32, arg["--seed=".len..], 0);
            if (std.mem.startsWith(u8, arg, "--cache-dir=")) cache_dir = arg["--cache-dir=".len..];
        }
        abi.fuzzer_init(.fromSlice(cache_dir orelse return error.MissingCacheDir));
        const protocol = try Protocol.claim();
        reader = inbound.protocol(io, protocol.in, &input);
        writer = protocol.out.writerStreaming(io, &output);
        server = .{ .in = &reader.interface, .out = &writer.interface };
        try server.serveStringMessage(.zig_version, builtin.zig_version_string);
        while (true) {
            const header = try server.receiveMessage();
            switch (header.tag) {
                .exit => std.process.exit(0),
                .start_fuzzing => return start(),
                // The build runs the tests themselves in their unfuzzed build.
                else => return error.UnexpectedRunnerMessage,
            }
        }
    }

    fn start() !void {
        @disableInstrumentation();
        threaded = .init(gpa, .{ .argv0 = .init(process.args), .environ = process.environ });
        const mode: abi.LimitKind = @fromBackingInt(@intCast(try server.receiveBody_u8()));
        const amount = try server.receiveBody_u64();
        // One process of a bounded campaign, or the first of an unbounded one.
        const main_instance = mode == .iterations or amount == 0;
        if (main_instance) {
            const coverage = abi.fuzzer_coverage();
            try server.serveCoverageIdMessage(coverage.id, coverage.runs, coverage.unique, coverage.seen);
        }
        const count = try server.receiveBody_u32();
        indexes = try gpa.alloc(u32, count);
        var long_name: std.ArrayList(u8) = .empty;
        defer long_name.deinit(gpa);
        for (indexes) |*index| {
            const length = try server.receiveBody_u32();
            const name = if (length <= server.in.buffer.len) try server.in.take(length) else long: {
                try long_name.resize(gpa, length);
                try server.in.readSliceAll(long_name.items);
                break :long long_name.items;
            };
            index.* = for (builtin.test_functions, 0..) |test_fn, i| {
                if (std.mem.eql(u8, name, test_fn.name)) break @intCast(i); // safe: test functions are counted in u32
            } else std.debug.panic("preflight: fuzz test {s} no longer exists", .{name});
            if (main_instance) try server.serveU64Message(.fuzz_start_addr, abi.fuzzer_unslide_address(@intFromPtr(builtin.test_functions[index.*].func)));
        }
        abi.fuzzer_main(count, testing.random_seed, mode, amount);
        // An unbounded campaign runs until the build ends it.
        std.process.exit(0);
    }

    fn fail(comptime format: []const u8, args: anytype) noreturn {
        @disableInstrumentation();
        report(format, args);
        std.process.exit(1);
    }

    export fn runner_test_run(i: u32) void {
        @disableInstrumentation();
        server.serveU32Message(.fuzz_test_change, i) catch |err| fail("preflight test runner, fuzzing: {t}\n", .{err});
        const test_fn = builtin.test_functions[indexes[i]];
        testing.environ = testsEnviron(process.environ);
        testing.log_level = log_level;
        testing.allocator_instance = .init(Backing.of_test.begin(), allocator_options);
        testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(process.args), .environ = testing.environ });
        Logged.begin();
        fuzz_called = false;
        const outcome: anyerror!void = test_fn.func();
        testing.io_instance.deinit();
        const leaks = testing.allocator_instance.deinit();
        Backing.of_test.end();
        outcome catch |err| if (err != error.SkipZigTest) {
            report("{s}: {t}; seed {d}\n", .{ test_fn.name, err, testing.random_seed });
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            std.process.exit(1);
        };
        if (!fuzz_called) fail("preflight: fuzz test {s} {s} without calling std.testing.fuzz in the fuzzing build, though it called it in the unfuzzed one, where the build found it a fuzz test; the fuzzer would select it again forever\n", .{ test_fn.name, if (outcome == error.SkipZigTest) "skipped" else "ended" });
        if (leaks != 0) fail("preflight: fuzz test {s} leaked {d} allocations\n", .{ test_fn.name, leaks });
        if (Logged.failed(test_fn.name, false)) fail("preflight: fuzz test {s} logged {d} errors\n", .{ test_fn.name, Logged.now().count });
    }

    export fn runner_test_name(i: u32) abi.Slice {
        @disableInstrumentation();
        return .fromSlice(builtin.test_functions[indexes[i]].name);
    }

    export fn runner_broadcast_input(test_i: u32, bytes: abi.Slice) void {
        @disableInstrumentation();
        server.serveBroadcastFuzzInputMessage(test_i, bytes.toSlice()) catch |err| fail("preflight test runner, fuzzing: {t}\n", .{err});
    }

    export fn runner_start_input_poller() void {
        @disableInstrumentation();
        poller = threaded.io().concurrent(poll, .{}) catch fail("preflight test runner, fuzzing: no thread to read the build's inputs on\n", .{});
    }

    export fn runner_stop_input_poller() void {
        @disableInstrumentation();
        // The poller ends only when canceled, or when reading fails, which ends the process:
        // held in every build, as the fuzzer's next step relies on it.
        const ended = poller.cancel(threaded.io());
        if (ended != error.Canceled) fail("preflight test runner, fuzzing: the build's inputs stopped before their poller was canceled\n", .{});
    }

    export fn runner_futex_wait(ptr: *const u32, expected: u32) bool {
        @disableInstrumentation();
        return threaded.io().futexWait(u32, ptr, expected) == error.Canceled;
    }

    export fn runner_futex_wake(ptr: *const u32, waiters: u32) void {
        @disableInstrumentation();
        threaded.io().futexWake(u32, ptr, waiters);
    }

    /// Hands the fuzzer each input another process of the campaign found,
    /// as the build forwards it, until the campaign ends.
    fn poll() std.Io.Cancelable!void {
        @disableInstrumentation();
        switch (receiveInputs()) {
            error.Canceled => |e| return e,
            error.ReadFailed => {
                const err = reader.err.?;
                if (err == error.Canceled) return error.Canceled;
                fail("preflight test runner, fuzzing: reading the build's inputs: {t}\n", .{err});
            },
            error.EndOfStream => fail("preflight test runner, fuzzing: the build's stream ended\n", .{}),
        }
    }

    fn receiveInputs() (std.Io.Cancelable || std.Io.Reader.Error) {
        @disableInstrumentation();
        var long_input: std.ArrayList(u8) = .empty;
        defer long_input.deinit(gpa);
        while (true) {
            const header = try server.receiveMessage();
            if (header.tag != .new_fuzz_input) fail("preflight test runner, fuzzing: unexpected message {x}\n", .{@backingInt(header.tag)});
            const test_i = try server.receiveBody_u32();
            const length = header.bytes_len - 4;
            const bytes = if (length <= server.in.buffer.len) try server.in.take(length) else long: {
                long_input.resize(gpa, length) catch fail("preflight test runner, fuzzing: out of memory for an input\n", .{});
                try server.in.readSliceAll(long_input.items);
                break :long long_input.items;
            };
            if (abi.fuzzer_receive_input(test_i, .fromSlice(bytes))) return error.Canceled;
        }
    }
} else void;

/// Where the runner's own lines go: a copy of the process's stderr taken when it starts (above
/// 2, closed on exec), not descriptor 2 itself, which a test may hold for the length of a test.
/// conduit's tests that hand a child this process's own descriptors put files at 1 and 2, and a
/// watchdog's line written to 2 then went into the test's file: its end showed as a bare exit 1
/// (conduit's fuzz job). Null before `main` takes it, and in a fuzzing build.
var diagnostics: ?std.Io.File = null;

fn diagnosticsFile() std.Io.File {
    return diagnostics orelse .stderr();
}

/// Takes `diagnostics`. Windows keeps its standard error handle: a test there names a child's
/// handles in an attribute list and borrows no standard one.
fn takeDiagnostics() void {
    if (builtin.target.os.tag == .windows) return;
    const fd = Protocol.private(std.posix.STDERR_FILENO) catch |err| std.debug.panic("preflight test runner: a copy of stderr for its own lines: {t}", .{err});
    diagnostics = .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

/// The runner's own lines, to `diagnostics`, under the stderr lock `std.log` and a panic take,
/// so a line is never cut into another's. Written through std.debug's Io, as std's own log is: a
/// test's task logs here, and one whose cancel is pending writes its line and keeps the cancel.
fn report(comptime format: []const u8, args: anytype) void {
    _ = std.debug.lockStderr(&.{});
    defer std.debug.unlockStderr();
    var buffer: [64]u8 = undefined;
    var writer = diagnosticsFile().writerStreaming(std_options_debug_io, &buffer);
    // The runner reports here: a line lost is counted, so the test it was about fails rather than
    // passing with what it said lost.
    writer.interface.print(format, args) catch {
        _ = Logged.lost.fetchAdd(1, .monotonic);
        return;
    };
    writer.interface.flush() catch {
        _ = Logged.lost.fetchAdd(1, .monotonic);
    };
}

/// Ends the process when one test, its Io teardown included, makes no progress for the
/// package's `test_timeout` (its process tree uses no CPU time: a deadlock, a wait nothing
/// completes, and none of it waits for a processor), uses more CPU time than a test is given (`bound.testWork`: it spins), or runs when
/// the job's deadline nears, and says which test and phase it was in.
/// A test on a busy machine still uses CPU time, however slowly, and runs on.
const Watchdog = struct {
    name: []const u8,
    phase: std.atomic.Value(Phase) = .init(.body),
    done: std.Io.Event = .unset,
    thread: ?std.Thread = null,

    /// The running test's.
    var running: ?*Watchdog = null;

    const Phase = enum(u8) { body, io_teardown, reporting };

    fn start(watchdog: *Watchdog) std.Thread.SpawnError!void {
        running = watchdog;
        // The build refuses a single-threaded build with a watchdog.
        if (builtin.single_threaded or options.test_timeout_ns == 0) return;
        if (!Supervisor.possible) @compileError("preflight's watchdog reads the tests' process tree through the runner's supervisor, a process this target cannot start: give the package `.test_timeout = .{ .off = \"...\" }`");
        watchdog.thread = try std.Thread.spawn(.{}, watch, .{watchdog});
    }

    fn stop(watchdog: *Watchdog) void {
        running = null;
        const thread = watchdog.thread orelse return;
        watchdog.thread = null;
        watchdog.done.set(io);
        thread.join();
    }

    fn watch(watchdog: *Watchdog) void {
        var wait = bound.bound(io, test_timeout, job_deadline);
        wait.work = bound.testWork(test_timeout);
        wait.floor = bound.testFloor(test_timeout);
        // The global single-threaded Io never cancels a wait.
        var reading: Progress = .{ .name = watchdog.name, .started = .now(io, .awake) };
        const ending = bound.watch(io, &watchdog.done, wait, &reading);
        if (ending == .done) return;
        // Its readings ended with the supervisor: the run is over, and the tree ends with this
        // process once the line is out, as the lifeline's end ends it, not this process alone.
        const orphaned = switch (ending) {
            .unread => |err| Supervisor.gone(err),
            else => false,
        };
        // Not through the stderr lock: a test stalled in a crash handler
        // that hangs holds it, and the watchdog must still say what ran
        // out and end the process.
        var line: [512]u8 = undefined;
        var text: std.Io.Writer = .fixed(&line);
        const name = watchdog.name;
        const phase = watchdog.phase.load(.acquire);
        // A line longer than the buffer is written as far as it fits, and ends marked cut.
        switch (ending) {
            .done => unreachable,
            .not_started => text.print("\npreflight: watchdog: {s} did not start: the job's time had run out before its turn; seed {d}\n", .{ name, testing.random_seed }) catch cut(&text),
            .job_ran_out => text.print("\npreflight: watchdog: {s} was running when the job's time ran out, {f} into it; phase {t}; seed {d}\n", .{ name, wait.job.?, phase, testing.random_seed }) catch cut(&text),
            .stalled => text.print("\npreflight: watchdog: {s} made no progress for {f}: its processes used under {f} of CPU time in it{s}; phase {t}; seed {d}\n", .{ name, test_timeout, wait.floor, if (wait.floor.nanoseconds > bound.progress_floor.nanoseconds) ", a tenth of the limit" else "", phase, testing.random_seed }) catch cut(&text),
            .spun => text.print("\npreflight: watchdog: {s} spins, or is too much for one test: its processes used {f} of CPU time, five times its limit of {f}; phase {t}; seed {d}\n", .{ name, wait.work.?, test_timeout, phase, testing.random_seed }) catch cut(&text),
            .unread => |err| text.print("\npreflight: watchdog: {s}: its processes' CPU time is unread ({t}), so its progress is unknown; phase {t}; seed {d}\n", .{ name, err, phase, testing.random_seed }) catch cut(&text),
        }
        // First in the job's log, as it happens: the build holds the tests' stderr until their run
        // ends, so a job its deadline ends in the next stalled test named neither.
        progress.line(io, "{s}", .{std.mem.trim(u8, text.buffered(), "\n")});
        var stderr = diagnosticsFile().writerStreaming(io, &.{});
        // The process ends next either way: a line lost on stderr has nowhere else to go.
        stderr.interface.writeAll(text.buffered()) catch if (orphaned) Supervisor.lost() else process_tree.endNow(1);
        if (orphaned) Supervisor.lost();
        // The stalled test may hold a lock an exit waits for.
        process_tree.endNow(1);
    }

    /// A test's progress: the CPU time of the tests' process tree, and its time waiting for a
    /// processor (this thread's own too, a moment each sampling), as the supervisor reads it
    /// outside the tree, less the watchdog thread's own, whose asking is no work of the test's.
    /// Read before this thread's, so the asking's own cost is taken off whole.
    const Progress = struct {
        name: []const u8,
        started: std.Io.Clock.Timestamp,
        /// When the test is next named as running: at the watchdog's limit or a minute, the
        /// sooner, then each time it has run twice as long.
        named_at: i96 = @min(test_timeout.nanoseconds, std.time.ns_per_min),

        pub fn read(reading: *Progress) !cpu_time.Reading {
            reading.nameRunning();
            const asked = readings orelse return error.Unsupervised;
            const had = try asked.read();
            const watching = std.Io.Clock.cpu_thread.now(io).nanoseconds;
            return .{ .cpu = had.cpu -| (std.math.cast(u64, watching) orelse 0), .waited = had.waited };
        }

        /// Names a test that runs on in the job's log while it runs, long before its bounds end it,
        /// with what its processes have used and each of them, so that a stall says what waits: the
        /// lines of two such times, apart by their processes' numbers, say which of them worked between.
        fn nameRunning(reading: *Progress) void {
            const ran = reading.started.untilNow(io).raw.nanoseconds;
            if (ran < reading.named_at) return;
            while (reading.named_at <= ran) reading.named_at *= 2;
            var text: [Supervisor.Readings.description_most]u8 = undefined;
            // Unsaid where the supervisor is gone: the reading after this one ends the test for it.
            const said = if (readings) |asked| asked.describe(&text) catch "" else "";
            var lines = std.mem.tokenizeScalar(u8, said, '\n');
            progress.line(io, "{s}: still running after {d:.1}s; {s}", .{ reading.name, seconds(ran), lines.next() orelse "its processes are unread" });
            while (lines.next()) |line| progress.line(io, "{s}", .{line});
        }
    };

    /// Ends a line that filled `text`, a fixed buffer, with a mark that it was cut.
    fn cut(text: *std.Io.Writer) void {
        const mark = "...\n";
        const at = @min(text.end, text.buffer.len - mark.len);
        @memcpy(text.buffer[at..][0..mark.len], mark);
        text.end = at + mark.len;
    }
};

/// The run's arguments, kept as long as the process. A package adds what it likes to its tests'
/// run (`given_flag`), so their length is the system's to bound and not the runner's.
fn readArgs(init: std.process.Init.Minimal) ![]const [:0]const u8 {
    @disableInstrumentation();
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    // Zig's test-runner protocol, which the build writes, not a command line: std, as libtest and Go's testing read theirs.
    return init.args.toSlice(arena.allocator());
}

pub fn main(init: std.process.Init.Minimal) void {
    @disableInstrumentation();
    if (builtin.fuzz) return Fuzzing.main(init);
    takeDiagnostics();
    const args = readArgs(init) catch |err| std.debug.panic("preflight test runner: its arguments: {t}", .{err});
    var listen = false;
    var lifeline: ?[]const u8 = null;
    run_args = args;
    worker_token = dispatch.token(args);
    workers = dispatch.wanted(args) catch |err| std.debug.panic("preflight test runner: {s}: {t}", .{ dispatch.workers_flag, err });
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--listen=-")) listen = true;
        if (std.mem.startsWith(u8, arg, order_module.records_flag)) records = arg[order_module.records_flag.len..];
        if (std.mem.startsWith(u8, arg, Supervisor.flag)) lifeline = arg[Supervisor.flag.len..];
        if (std.mem.startsWith(u8, arg, order_module.part_flag)) part = arg[order_module.part_flag.len..];
        if (std.mem.startsWith(u8, arg, results.flag)) Results.directory = arg[results.flag.len..];
        if (std.mem.startsWith(u8, arg, passed.flag)) Passing.name = arg[passed.flag.len..];
        if (std.mem.eql(u8, arg, passed.unpassed_flag)) Passing.unpassed = true;
        if (std.mem.startsWith(u8, arg, order_module.repeat_flag)) Repeat.runs = std.fmt.parseUnsigned(u64, arg[order_module.repeat_flag.len..], 10) catch |err| std.debug.panic("preflight test runner: {s}: {t}", .{ arg, err });
        if (std.mem.startsWith(u8, arg, order_module.repeat_seconds_flag)) Repeat.limit = .fromSeconds(std.fmt.parseUnsigned(u32, arg[order_module.repeat_seconds_flag.len..], 10) catch |err| std.debug.panic("preflight test runner: {s}: {t}", .{ arg, err }));
    }
    if (Supervisor.possible) if (lifeline) |handles| Supervisor.follow(handles) catch |err| std.debug.panic("preflight test runner: the supervisor's lifeline and readings: {t}", .{err});
    if (lifeline == null and Supervisor.possible) Supervisor.run(init, args);
    order = order_module.init(io, init, args, builtin.test_functions, !listen, options.unsharded) catch |err| std.debug.panic("test runner seed, shard and order: {t}", .{err});
    job_deadline = bound.innerDeadline(readDeadline(init.environ) catch |err| std.debug.panic("test runner PREFLIGHT_DEADLINE: {t}", .{err}));
    FuzzNames.read(init.environ) catch |err| std.debug.panic("test runner PREFLIGHT_FUZZ_NAMES: {t}", .{err});
    Coverage.read(init.environ) catch |err| std.debug.panic("test runner {s}: {t}", .{ Coverage.variable, err });
    if (!listen) return terminal(init) catch |err| std.debug.panic("preflight test runner: {t}", .{err});
    serve(init) catch |err| std.debug.panic("preflight test runner: {t}", .{err});
}

/// A coverage build's (`-Dci-coverage`): its package's files instrumented with counters
/// (`checks/instrument.zig`), each a byte of the counters module, which the tests' process
/// dumps as it ends into the directory `PREFLIGHT_COVERAGE` names, read before any test runs:
/// `<id>.map`, the map the counters are numbered by, once for every process of the build, and
/// `<random>.counts`, this process's (`checks/coverage.zig` reads both). Each file appears whole
/// or not at all. A coverage build run with no directory set dumps nothing, as a test run
/// outside `ci-coverage` does.
const Coverage = struct {
    const counters = if (options.coverage) @import("preflight_coverage") else struct {};
    const variable = "PREFLIGHT_COVERAGE";
    /// A dump's first line, which names its form; then the map's id, then a byte per counter.
    const header = "preflight coverage counts 1\n";
    var directory: ?[]const u8 = null;
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;

    fn read(environ: std.process.Environ) !void {
        if (!options.coverage) return;
        var env = try environ.createMap(std.heap.page_allocator);
        defer env.deinit();
        const value = env.get(variable) orelse return;
        if (value.len == 0) return;
        if (value.len > directory_buffer.len) return error.NameTooLong;
        @memcpy(directory_buffer[0..value.len], value);
        directory = directory_buffer[0..value.len];
    }

    /// This process's dump, once its tests have run: a dump that cannot be written fails the
    /// run, as a report missing a process's counters would be wrong, not short.
    fn write() void {
        if (!options.coverage) return;
        const path = directory orelse return;
        dump(path) catch |err| {
            report("preflight: the coverage dump in {s}: {t}\n", .{ path, err });
            std.process.exit(1);
        };
    }

    fn dump(path: []const u8) !void {
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
        defer dir.close(io);
        var name: [64]u8 = undefined;
        // The map, by its id: the first process of the build to end leaves it, the rest find it.
        var map = try dir.createFileAtomic(io, try std.mem.print(&name, "{s}.map", .{counters.id}), .{});
        defer map.deinit(io);
        try map.file.writeStreamingAll(io, counters.map);
        map.link(io) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => |e| return e,
        };
        var random: [8]u8 = undefined;
        io.random(&random);
        var counts = try dir.createFileAtomic(io, try std.mem.print(&name, "{x}.counts", .{&random}), .{});
        defer counts.deinit(io);
        var buffer: [4096]u8 = undefined;
        var out = counts.file.writerStreaming(io, &buffer);
        try out.interface.writeAll(header);
        try out.interface.print("{s}\n", .{counters.id});
        // A thread a test left running may still set a counter: each is read as one byte.
        for (&counters.counts) |*counter| try out.interface.writeByte(@atomicLoad(u8, counter, .monotonic));
        try out.interface.flush();
        try counts.link(io);
    }
};

/// A fuzz campaign's claims on its fuzz tests' names. Zig keeps a fuzz
/// test's corpus by the test's name alone, so two test binaries of one
/// campaign with a fuzz test of the same name contend for it, and the second
/// fuzzer panics mid-campaign ("corpus of ... is in use by another fuzzer").
/// `fuzz-campaign` names a directory of its own in `PREFLIGHT_FUZZ_NAMES`; in
/// the unfuzzed run, where the build finds its fuzz tests, each binary claims
/// the names of its own there, and a name another binary holds fails its test,
/// naming both, before any fuzzer starts.
const FuzzNames = struct {
    var directory: ?[]const u8 = null;
    var directory_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    /// This run's claim: a number of its own, then its executable's path.
    /// Two runs of one binary contend as two binaries do.
    var claim_buffer: [17 + std.Io.Dir.max_path_bytes]u8 = undefined;
    var own: []const u8 = &.{};

    fn read(environ: std.process.Environ) !void {
        var env = try environ.createMap(std.heap.page_allocator);
        defer env.deinit();
        const value = env.get("PREFLIGHT_FUZZ_NAMES") orelse return;
        if (value.len > directory_buffer.len) return error.NameTooLong;
        @memcpy(directory_buffer[0..value.len], value);
        directory = directory_buffer[0..value.len];
        var run: [8]u8 = undefined;
        io.random(&run);
        const prefix = try std.mem.print(&claim_buffer, "{x} ", .{&run});
        own = claim_buffer[0 .. prefix.len + try std.process.executablePath(io, claim_buffer[prefix.len..])];
    }

    /// Claims `name` for this run; the executable of the run that holds it
    /// already, if another does ("another test binary" before it has
    /// written its claim).
    fn claim(name: []const u8, buffer: []u8) !?[]const u8 {
        const path = directory orelse return null;
        var dir = try std.Io.Dir.openDirAbsolute(io, path, .{});
        defer dir.close(io);
        var key_buffer: [16]u8 = undefined;
        const key = try std.mem.print(&key_buffer, "{x:0>16}", .{std.hash.Wyhash.hash(0, name)});
        if (dir.createFile(io, key, .{ .exclusive = true })) |file| {
            defer file.close(io);
            try file.writeStreamingAll(io, own);
            return null;
        } else |err| switch (err) {
            error.PathAlreadyExists => {},
            else => |e| return e,
        }
        const holder = try inbound.file(io, dir, key, buffer);
        if (std.mem.eql(u8, holder, own)) return null;
        const space = std.mem.findScalar(u8, holder, ' ') orelse return "another test binary";
        return holder[space + 1 ..];
    }
};

/// The environment the tests run in, and so what a process a test starts inherits: the
/// runner's without preflight's controls (`PREFLIGHT_` and a name). This run's shard, seed and
/// deadline, and the hosted job's settings, are the runner's, read before any test runs; a
/// build a test starts is a run of its own. One that inherited the shard ran its share of its
/// tests alone and passed with the rest unrun. The process's own environment is the same one:
/// what starts a child with no map of its own hands it that, as conduit does, and libc's
/// `getenv` reads it (a test's `check` skipped the targets its hosted job leaves to others).
/// On Windows there is no other.
///
/// The run's paths (`--preflight-env=NAME=PATH`, `given_flag`) join it, each as NAME.
fn testsEnviron(environ: std.process.Environ) std.process.Environ {
    if (tests_environ) |made| return made;
    const gpa = std.heap.page_allocator;
    var env = processEnviron(environ).createMap(gpa) catch |err| std.debug.panic("preflight test runner: the tests' environment: {t}", .{err});
    var controls: std.ArrayList([]const u8) = .empty;
    for (env.keys()) |name| if (std.mem.startsWith(u8, name, control_prefix)) controls.append(gpa, name) catch @panic("OOM");
    const given = givenPaths(gpa);
    if (builtin.target.os.tag == .windows) {
        for (controls.items) |name| setProcessVariable(gpa, name, null);
        for (given) |pair| setProcessVariable(gpa, pair[0], pair[1]);
        tests_environ = environ;
    } else {
        for (controls.items) |name| _ = env.swapRemove(name);
        for (given) |pair| env.put(pair[0], pair[1]) catch @panic("OOM");
        tests_environ = .{ .block = env.createPosixBlock(gpa, .{}) catch @panic("OOM") };
        if (builtin.link_libc) std.c.environ = processVariables(gpa, &env) catch @panic("OOM");
    }
    return tests_environ.?;
}

/// The process's environment as it stands: libc's list where the tests link it, as a library's
/// constructor changes that one before `main` (`setenv`), and never the list `main` was `given`.
fn processEnviron(given: std.process.Environ) std.process.Environ {
    if (!builtin.link_libc or builtin.target.os.tag == .windows) return given;
    return .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
}

/// `env` as libc keeps a process's: a list of `NAME=VALUE`, which lives as long as the process.
fn processVariables(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![*:null]?[*:0]u8 {
    const list = try gpa.allocSentinel(?[*:0]u8, env.count(), null);
    for (list, env.keys(), env.values()) |*slot, name, value| {
        const text = try gpa.allocSentinel(u8, name.len + 1 + value.len, 0);
        @memcpy(text[0..name.len], name);
        text[name.len] = '=';
        @memcpy(text[name.len + 1 ..], value);
        slot.* = text.ptr;
    }
    return list.ptr;
}

/// Sets `name` in this process's environment, or takes it out where `value` is null: Windows',
/// which the tests' environment is there. Where the tests link libc, its runtime keeps a copy of
/// that environment, made as the process started, which its `getenv` reads: the copy is changed
/// too (`_wputenv_s`, an empty value taking a name out), as Windows' own block alone left every
/// control in it (a test's build ran its shard's share).
fn setProcessVariable(gpa: std.mem.Allocator, name: []const u8, value: ?[]const u8) void {
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(gpa, name) catch |err| std.debug.panic("preflight test runner: {s}: {t}", .{ name, err });
    const wide_value: ?[*:0]const u16 = if (value) |text| (std.unicode.wtf8ToWtf16LeAllocZ(gpa, text) catch |err| std.debug.panic("preflight test runner: {s}: {t}", .{ name, err })).ptr else null;
    if (SetEnvironmentVariableW(wide, wide_value) == .FALSE) std.debug.panic("preflight test runner: {s} is not set in the tests' environment as the run asks", .{name});
    if (builtin.link_libc) {
        const empty = [_:0]u16{};
        if (crt.setVariable(wide, wide_value orelse &empty) != 0) std.debug.panic("preflight test runner: {s} is not set in the C runtime's environment as the run asks", .{name});
    }
}

/// What the C runtime keeps of its own on Windows, for tests that link libc: its copy of the
/// environment, and its descriptors, bound to the process's standard handles before `main`.
const crt = struct {
    extern "c" fn _wputenv_s(name: [*:0]const u16, value: [*:0]const u16) c_int;
    extern "c" fn _open(path: [*:0]const u8, flags: c_int, ...) c_int;
    extern "c" fn _dup2(from: c_int, to: c_int) c_int;
    extern "c" fn _close(descriptor: c_int) c_int;
    extern "c" fn _get_osfhandle(descriptor: c_int) isize;

    fn setVariable(name: [*:0]const u16, value: [*:0]const u16) c_int {
        return _wputenv_s(name, value);
    }

    /// Points descriptor 0 at the null device and 1 at what 2 is, which closes the handles they
    /// held: the caller has copies of its own. Where the process has no standard error, 1 is the
    /// null device too.
    fn leaveProtocol() !void {
        const read_write = 0x2;
        const empty = _open("NUL", read_write);
        if (empty < 0) return error.ProtocolStream;
        defer if (empty > 2) {
            _ = _close(empty);
        };
        if (_dup2(empty, 0) != 0) return error.ProtocolStream;
        if (_dup2(if (_get_osfhandle(2) >= 0) 2 else empty, 1) != 0) return error.ProtocolStream;
    }
};

/// `--preflight-env=NAME=PATH`: a path of the run's, which the tests read from their
/// environment as NAME. A package's build adds it to its tests' run with the path the build
/// makes (`run.addPrefixedFileArg("--preflight-env=NAME=", helper.getEmittedBin())`), so the
/// tests find a program the build compiles without their compile waiting on it, as a build
/// option naming its path makes it wait: the two compile side by side. Zig writes the path
/// relative to the directory the run starts in; the runner makes it absolute against that
/// directory, so a test that starts a program elsewhere hands it a path that holds there. The
/// path resolves on the machine that runs the step, as a hosted job that takes another's
/// compiles runs it. Workers and the supervisor run with the same arguments, so each reads the
/// same paths.
const given_flag = "--preflight-env=";

/// The run's `given_flag` arguments, each its name and its path made absolute.
fn givenPaths(gpa: std.mem.Allocator) []const [2][]const u8 {
    var given: std.ArrayList([2][]const u8) = .empty;
    var start: ?[]const u8 = null;
    for (if (run_args.len > 0) run_args[1..] else run_args) |arg| {
        if (!std.mem.startsWith(u8, arg, given_flag)) continue;
        const pair = arg[given_flag.len..];
        const equals = std.mem.findScalar(u8, pair, '=') orelse std.debug.panic("preflight test runner: {s} names no path: {s}NAME=PATH", .{ arg, given_flag });
        if (equals == 0 or equals + 1 == pair.len) std.debug.panic("preflight test runner: {s} needs a name and a path: {s}NAME=PATH", .{ arg, given_flag });
        const path = pair[equals + 1 ..];
        const absolute = if (std.Io.Dir.path.isAbsolute(path)) path else resolved: {
            const here = start orelse here: {
                start = std.process.currentPathAlloc(io, gpa) catch |err| std.debug.panic("preflight test runner: the directory {s} resolves against: {t}", .{ arg, err });
                break :here start.?;
            };
            break :resolved std.Io.Dir.path.resolveAlloc(gpa, &.{ here, path }) catch @panic("OOM");
        };
        given.append(gpa, .{ pair[0..equals], absolute }) catch @panic("OOM");
    }
    return given.items;
}
var tests_environ: ?std.process.Environ = null;
const control_prefix = "PREFLIGHT_";
extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) std.os.windows.BOOL;

/// The job's own deadline, `PREFLIGHT_DEADLINE`.
fn readDeadline(environ: std.process.Environ) !?i64 {
    var env = try environ.createMap(std.heap.page_allocator);
    defer env.deinit();
    return bound.parseDeadline(env.get("PREFLIGHT_DEADLINE"));
}

fn serve(init: std.process.Init.Minimal) !void {
    var input: [4096]u8 = undefined;
    var output: [4096]u8 = undefined;
    const protocol = try Protocol.claim();
    var reader = inbound.protocol(io, protocol.in, &input);
    var writer = protocol.out.writerStreaming(io, &output);
    var server: std.zig.Server = .{ .in = &reader.interface, .out = &writer.interface };
    try server.serveStringMessage(.zig_version, builtin.zig_version_string);
    progress = .open(io, init.environ, options.artifact);
    defer progress.close(io);
    // Read before any test runs: on Windows the tests' environment is the process's own, which
    // the runner takes preflight's controls out of then (`testsEnviron`).
    timed = .read(init.environ);
    run_shard = try .read(std.heap.page_allocator, init.environ);
    defer timed.close(io);
    try Passing.open();
    const started: std.Io.Clock.Timestamp = .now(io, .awake);
    while (true) {
        const header = try server.receiveMessage();
        switch (header.tag) {
            .exit => {
                Coverage.write();
                if (skipped_tests.items.len != 0) try counted();
                try Passing.say(.ending, "");
                try Results.write(started);
                if (dispatcher) |d| {
                    const ending = d.finish();
                    try forward(passed_output.items);
                    try forward(ending.output);
                    progress.line(io, "{d} tests across {d} workers in {d:.1}s", .{ order.len, d.workers.len, seconds(started.untilNow(io).raw.nanoseconds) });
                    endNotRun();
                    if (!ending.passed) std.process.exit(1);
                    return;
                }
                progress.line(io, "{d} tests in {d:.1}s, the {d} under a second taking {d:.1}s of it", .{ tests_timed, seconds(started.untilNow(io).raw.nanoseconds), tests_timed - tests_slow, seconds(quick_ns) });
                endNotRun();
                return;
            },
            .query_test_metadata => {
                try metadata(&server);
                // A worker's tests are its dispatcher's, which counts them.
                if (worker_token == null) {
                    try Passing.begin();
                    try counted();
                    try Results.begin();
                }
                if (dispatching()) dispatcher = try startDispatch(init);
            },
            .run_test => {
                const index = try server.receiveBody_u32();
                if (Passing.before(index)) |word| {
                    try noteSkipped(index, if (word == .skipped) .skip else .pass);
                    Results.leaveOut(index);
                    try server.serveStringMessage(.test_started, &.{});
                    try server.serveTestResults(.{ .index = index, .flags = .{ .status = .skip, .fuzz = false, .log_err_count = 0, .leak_count = 0 } });
                } else if (dispatcher) |d| try answer(&server, d, index) else try runTest(&server, init, index);
            },
            else => return error.UnexpectedRunnerMessage,
        }
    }
}

/// The process started to run the tests, wherever the runner can start a
/// process. It runs the tests in a process of their own, and reads that
/// process's tree for its watchdog (`Readings`). Serving the build, that
/// process takes the build's protocol from it (`Protocol`) and writes everything else, its
/// own and its tests' output and a crash's report alike, into a pipe this
/// process forwards to the build. A process a test started that outlives the
/// tests holds that pipe, never the build's stderr: the build would wait for
/// it, and kill the runner a minute later outside any test (conduit's
/// ThreadSanitizer job). Here the tests' process ending is the end: what it
/// wrote is forwarded whole, a process still holding the pipe a moment later
/// is named and fails the run, and the tests' ending, an exit or a signal,
/// becomes this process's own.
const Supervisor = struct {
    /// What the supervisor adds to the tests' process's arguments, before
    /// the descriptors (handles, on Windows) the tests' process holds of it,
    /// in decimal: the lifeline's, then the readings' question and answer
    /// ends, then the end it hears on (`heard`); and the mark's token; apart by commas.
    const flag = "--preflight-supervised=";
    /// In the tests' process: where the supervisor says that the build has read what was written
    /// before the mark.
    var heard: ?std.Io.File = null;
    var mark: Mark = undefined;
    /// In the tests' process: the mark's token, which no other process was given.
    var own_name: []const u8 = "";
    /// Starting a process, and forwarding while waiting for one, take threads.
    const possible = std.process.can_spawn and !builtin.single_threaded;
    /// How long a process the tests left may hold their output after the
    /// tests' process has ended: one that is ending lets go well within it.
    const release: std.Io.Duration = .fromSeconds(2);
    /// More than any system's pipe holds: what the tests' process wrote before its end is less.
    const pipe_most = 1024 * 1024;

    fn run(init: std.process.Init.Minimal, args: []const [:0]const u8) noreturn {
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{ .environ = init.environ });
        const sio = threaded.io();
        const job = readDeadline(init.environ) catch |err| std.debug.panic("test runner PREFLIGHT_DEADLINE: {t}", .{err});
        const hands = Hands.of(sio, init.environ, args) catch |err| std.debug.panic("preflight test runner: the workers its tests are dealt to: {t}", .{err});
        const ending = supervise(sio, args, hands, bound.supervised(sio, job, worker_token != null)) catch |err| std.debug.panic("preflight test runner: supervising the tests: {t}", .{err});
        if (!ending.passed()) Passing.spoil(sio, args, &ending.by) catch |err| std.debug.panic("preflight test runner: the tests' process ended badly, and what passed could not be begun anew: {t}", .{err});
        exitAs(ending);
    }

    const Ending = struct {
        term: std.process.Child.Term,
        /// Windows' exit status whole, where `term` keeps its low byte.
        status: u32,
        /// Whether a process the tests started still held their output.
        held: bool,
        /// The name the tests' process keeps what passed by (`Passing`).
        by: [Mark.token_length]u8,

        fn passed(ending: Ending) bool {
            return !ending.held and ending.status == 0 and ending.term == .exited and ending.term.exited == 0;
        }
    };

    /// Runs the tests in a process of their own to its end, ended with every process it started
    /// once `left` is over (null: a run with no job's deadline).
    fn supervise(sio: std.Io, args: []const [:0]const u8, hands: ?usize, left: ?std.Io.Duration) !Ending {
        const gpa = std.heap.page_allocator;
        const self = try std.process.executablePathAlloc(sio, gpa);
        defer gpa.free(self);
        var room = try gpa.alloc([]const u8, args.len + 2);
        defer gpa.free(room);
        room[0] = self;
        for (args[1..], room[1..args.len]) |arg, *slot| slot.* = arg;
        var workers_text: [64]u8 = undefined;
        if (hands) |count| room[args.len + 1] = try std.mem.print(&workers_text, "{s}{d}", .{ dispatch.workers_flag, count });
        const argv = room[0 .. args.len + 1 + @intFromBool(hands != null)];
        // The tests' process ends with this one, however this one ends: the
        // build kills it, not the tests', when a test outlasts a timeout given
        // by hand. The lifeline's write end is this process's alone, so its
        // read end ends as this process does.
        const lifeline = try Pipe.open();
        defer lifeline.write.close(sio);
        // The watchdog's questions, and this process's answers: the tests'
        // process writes the one and reads the other.
        const questions = try Pipe.open();
        defer questions.read.close(sio);
        const answers = try Pipe.open();
        // The answering closes its end as it ends; until it starts, this does.
        var answering_end: ?std.Io.File = answers.write;
        defer if (answering_end) |end| end.close(sio);
        const hearing = try Pipe.open();
        defer hearing.write.close(sio);
        var random: [Mark.token_length / 2]u8 = undefined;
        sio.random(&random);
        const token = std.fmt.bytesToHex(random, .lower);
        var forwarder: Forwarder = .{ .mark = .of(&token), .heard = hearing.write };
        var number: [160]u8 = undefined;
        argv[args.len] = try std.mem.print(&number, flag ++ "{d},{d},{d},{d},{s}", .{ Pipe.number(lifeline.read), Pipe.number(questions.write), Pipe.number(answers.read), Pipe.number(hearing.read), &token });
        var child = spawn: {
            defer lifeline.read.close(sio);
            defer questions.write.close(sio);
            defer hearing.read.close(sio);
            defer answers.read.close(sio);
            // std, not conduit: the test runner is built into every package's tests, which must not take conduit and reactor with them.
            break :spawn try std.process.spawn(sio, .{
                .argv = argv,
                .stderr = .pipe,
                .inherit_files = &.{ lifeline.read, questions.write, answers.read, hearing.read },
                .pgid = if (builtin.target.os.tag == .windows) null else 0,
                .start_suspended = builtin.target.os.tag == .windows,
            });
        };
        // Ends what is left of the tests' processes when this returns: after
        // the holders of their output are named.
        const tree = try Tree.hold(&child);
        defer tree.end(sio);
        var overdue: Overdue = .{ .tree = tree };
        var overseeing = if (left) |given| try sio.concurrent(Overdue.watch, .{ &overdue, sio, given }) else null;
        // On a way out before the tests' process is waited for.
        defer if (overseeing) |*o| o.cancel(sio);
        // Answered until the tests' process ends, its questions' end with it:
        // the tree its process leads (POSIX), the job that holds it (Windows).
        const root: cpu_time.Root = if (builtin.target.os.tag == .windows) tree.job else tree.group;
        var answering = try sio.concurrent(Readings.answer, .{ sio, questions.read, answers.write, root });
        answering_end = null;
        // Only on a way out before the tests' process is waited for, failing
        // with its own error.
        errdefer _ = answering.cancel(sio);
        // The pipe is this process's, not the child's: `wait` closes what the
        // child still names, and the forwarding outlives the wait.
        const output = child.stderr.?;
        child.stderr = null;
        defer output.close(sio);
        const stderr = std.Io.File.stderr();
        var forwarding = try sio.concurrent(pump, .{ sio, output, stderr, &forwarder, .none });
        // Everything the tests' process wrote is in the pipe once it has
        // ended. The forwarding stops then, losing nothing it read, and the
        // rest is read here, until the pipe ends or `release` is over with a
        // process still holding it, however much that one goes on writing.
        const status = process_tree.waitStatus(&child);
        const term = try child.wait(sio);
        overdue.ended.set(sio);
        // Its line, where it ended the tests, is written before what is left of theirs.
        if (overseeing) |*o| o.await(sio);
        // The tests' process held the questions' only write end, closed on exec
        // there: it has ended, and the answering with it.
        const answered = answering.await(sio);
        const forwarded = try forwarding.cancel(sio);
        const held = switch (forwarded) {
            .ended => false,
            .held => unreachable, // forwarding has no end of its own
            .canceled => try pump(sio, output, stderr, &forwarder, .{ .deadline = .fromNow(sio, .{ .raw = release, .clock = .awake }) }) == .held,
        };
        if (held) try nameHolders(sio, output, stderr);
        // The tests' output is through first: a failed answering is the run's error after it.
        if (answered) |failed| return failed;
        if (overdue.unsaid) |failed| return failed;
        return .{ .term = term, .status = status, .held = held, .by = token };
    }

    const Tree = process_tree.Tree;

    /// Ends the tests' tree once the supervisor's time for it is over. Their watchdog ends them
    /// first and names the test; this is for a tests' process whose watchdog cannot: one stopped
    /// whole, or stuck between its tests or as it exits.
    const Overdue = struct {
        tree: Tree,
        /// Set once the tests' process has ended.
        ended: std.Io.Event = .unset,
        /// Why stderr did not take the line that says it ended them: the run's error.
        unsaid: ?std.Io.Writer.Error = null,

        fn watch(overdue: *Overdue, sio: std.Io, left: std.Io.Duration) void {
            if (!bound.expired(sio, &overdue.ended, left)) return;
            // Before the line: a stderr nobody reads takes none, and the tests end all the same.
            overdue.tree.kill();
            say(sio, left) catch |err| {
                overdue.unsaid = err;
            };
        }

        fn say(sio: std.Io, left: std.Io.Duration) std.Io.Writer.Error!void {
            var line: [256]u8 = undefined;
            var stderr = std.Io.File.stderr().writerStreaming(sio, &line);
            try stderr.interface.print("\npreflight test runner: the job's time is running out and the tests' process, {f} after it started, was not ended by its own watchdog: it is ended with every process it started\n", .{left});
            try stderr.interface.flush();
        }
    };

    /// A pipe of the supervisor's and the tests' process's: the lifeline, whose
    /// write end only the supervisor holds and whose read end, the tests'
    /// process's, ends when the supervisor does; and the readings' two.
    const Pipe = struct {
        read: std.Io.File,
        write: std.Io.File,

        /// Both ends close on exec and are not inherited; the spawn passes the
        /// tests' process its end alone.
        fn open() !Pipe {
            if (builtin.target.os.tag == .windows) {
                var read: std.os.windows.HANDLE = std.os.windows.INVALID_HANDLE_VALUE;
                var write: std.os.windows.HANDLE = std.os.windows.INVALID_HANDLE_VALUE;
                if (CreatePipe(&read, &write, null, 0) == .FALSE) return error.PipeUnopened;
                return .{ .read = file(read), .write = file(write) };
            }
            const ends = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
            return .{ .read = file(ends[0]), .write = file(ends[1]) };
        }

        fn file(handle: std.Io.File.Handle) std.Io.File {
            return .{ .handle = handle, .flags = .{ .nonblocking = false } };
        }

        fn number(end: std.Io.File) usize {
            return if (builtin.target.os.tag == .windows) @intFromPtr(end.handle) else @intCast(end.handle);
        }

        extern "kernel32" fn CreatePipe(read: *std.os.windows.HANDLE, write: *std.os.windows.HANDLE, security: ?*std.os.windows.SECURITY_ATTRIBUTES, size: std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL;
    };

    /// The watchdog's readings of the tests' process tree, taken by the
    /// supervisor, outside the tree. Taken in the tests' process, Linux's
    /// reading opened /proc and each process's stat there, and a test that
    /// counted its process's descriptors saw them move under it (airlock
    /// 0.8.0's leak tests: "expected 15, found 13"). The
    /// tests' process asks with a byte; the answer is the tree's CPU time and
    /// its time waiting for a processor, in nanoseconds, eight bytes
    /// little-endian each, the first `unread` for a reading that failed, which the supervisor says on its stderr.
    /// Another byte asks what the tree is made of (`cpu_time.describe`), and its text answers, after its
    /// length in four bytes.
    const Readings = struct {
        questions: std.Io.File,
        answers: std.Io.File,

        /// The answer to a question whose reading failed.
        const unread = std.math.maxInt(u64);
        /// The questions: what the tree had of the processors, and what it is made of.
        const had_byte = '?';
        const describe_byte = '!';
        /// More than a description's lines come to: what is past it is left out.
        const description_most = 16 * 1024;

        /// In the tests' process: what the tree had of the processors, asked of the supervisor.
        fn read(r: Readings) !cpu_time.Reading {
            try r.questions.writeStreamingAll(io, &.{had_byte});
            var answer_bytes: [16]u8 = undefined;
            try r.fill(&answer_bytes);
            const used = std.mem.readInt(u64, answer_bytes[0..8], .little);
            return if (used == unread) error.TreeUnread else .{ .cpu = used, .waited = std.mem.readInt(u64, answer_bytes[8..16], .little) };
        }

        /// In the tests' process: what the tree is made of, in lines, asked of the supervisor.
        fn describe(r: Readings, text: *[description_most]u8) ![]const u8 {
            try r.questions.writeStreamingAll(io, &.{describe_byte});
            var length_bytes: [4]u8 = undefined;
            try r.fill(&length_bytes);
            const length = std.mem.readInt(u32, &length_bytes, .little);
            if (length > text.len) return error.InvalidSupervision;
            try r.fill(text[0..length]);
            return text[0..length];
        }

        fn fill(r: Readings, bytes: []u8) !void {
            var filled: usize = 0;
            while (filled < bytes.len) filled += try inbound.chunk(io, r.answers, bytes[filled..]);
        }

        /// In the supervisor: answers each question until the questions end
        /// with the tests' process. A plain read: the end comes of itself, and
        /// a batch's concurrent read takes a handle opened for it, which
        /// Windows' pipes here are not. Whatever ends the answering closes the
        /// answers, so a watchdog waiting on one reads their end and ends the
        /// tests saying their progress is unknown.
        /// Null when the tests' process ended the answering; the supervisor
        /// fails with any other end, once the tests' process has.
        fn answer(sio: std.Io, questions: std.Io.File, answers: std.Io.File, root: cpu_time.Root) ?Failed {
            defer answers.close(sio);
            answerAll(sio, questions, answers, root) catch |err| switch (err) {
                // The questions' end, the tests' process ended; or its end while
                // its question was answered: nothing more is asked.
                error.EndOfStream, error.BrokenPipe => return null,
                else => |failed| return failed,
            };
        }

        const Failed = std.Io.File.ReadStreamingError || std.Io.File.Writer.Error || error{NoSpaceLeft};

        fn answerAll(sio: std.Io, questions: std.Io.File, answers: std.Io.File, root: cpu_time.Root) Failed!noreturn {
            var question: [1]u8 = undefined;
            while (true) {
                if (try inbound.chunk(sio, questions, &question) == 0) continue;
                if (question[0] == describe_byte) {
                    try replyDescription(sio, answers, root);
                    continue;
                }
                const had = cpu_time.read(sio, std.heap.page_allocator, root) catch |err| {
                    // The watchdog ends the tests on this answer, saying the reading
                    // failed; this line, before it, says why.
                    var line: [128]u8 = undefined;
                    try std.Io.File.stderr().writeStreamingAll(sio, try std.mem.print(&line, "preflight test runner: the tests' CPU time is unread: {t}\n", .{err}));
                    try reply(sio, answers, .{ .cpu = unread });
                    continue;
                };
                try reply(sio, answers, had);
            }
        }

        fn replyDescription(sio: std.Io, answers: std.Io.File, root: cpu_time.Root) !void {
            var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer arena.deinit();
            var bytes: [4 + description_most]u8 = undefined;
            var text: std.Io.Writer = .fixed(bytes[4..]);
            // The lines that fit are the answer, its end marked where one did not.
            cpu_time.describe(sio, arena.allocator(), root, &text) catch Watchdog.cut(&text);
            std.mem.writeInt(u32, bytes[0..4], @intCast(text.end), .little); // safe: at most `description_most`
            try answers.writeStreamingAll(sio, bytes[0 .. 4 + text.end]);
        }

        fn reply(sio: std.Io, answers: std.Io.File, had: cpu_time.Reading) !void {
            var bytes: [16]u8 = undefined;
            std.mem.writeInt(u64, bytes[0..8], had.cpu, .little);
            std.mem.writeInt(u64, bytes[8..16], had.waited, .little);
            try answers.writeStreamingAll(sio, &bytes);
        }
    };

    /// In the tests' process, before any test: keeps what it holds of the
    /// supervisor (the lifeline and the readings' ends) from every process it
    /// starts, so a child a test starts holds none of them; and ends this
    /// process when the lifeline ends, the supervisor gone.
    fn follow(text: []const u8) !void {
        var numbers = std.mem.splitScalar(u8, text, ',');
        const end = try kept(numbers.next());
        readings = .{ .questions = try kept(numbers.next()), .answers = try kept(numbers.next()) };
        heard = try kept(numbers.next());
        const token = numbers.next() orelse return error.InvalidSupervision;
        if (token.len != Mark.token_length or numbers.next() != null) return error.InvalidSupervision;
        mark = .of(token[0..Mark.token_length]);
        own_name = token;
        const watch = try std.Thread.spawn(.{}, awaitEnd, .{end});
        watch.detach();
    }

    /// The descriptor (handle, on Windows) `text` names in decimal, kept from
    /// the processes this one starts.
    fn kept(text: ?[]const u8) !std.Io.File {
        const value = std.fmt.parseUnsigned(usize, text orelse return error.InvalidSupervision, 10) catch return error.InvalidSupervision;
        const end: std.Io.File = if (builtin.target.os.tag == .windows)
            Pipe.file(@ptrFromInt(value))
        else
            Pipe.file(std.math.cast(std.posix.fd_t, value) orelse return error.InvalidSupervision);
        if (builtin.target.os.tag == .windows) {
            if (Protocol.SetHandleInformation(end.handle, Protocol.handle_flag_inherit, 0) == .FALSE) return error.InvalidSupervision;
        } else if (std.posix.errno(std.posix.system.fcntl(end.handle, std.posix.F.SETFD, @as(usize, std.posix.FD_CLOEXEC))) != .SUCCESS) return error.InvalidSupervision;
        return end;
    }

    fn awaitEnd(end: std.Io.File) void {
        var byte: [1]u8 = undefined;
        // Nothing is ever written: a read returns when the write end closes.
        if (inbound.chunk(io, end, &byte)) |_| {
            // A byte, which nothing writes, still means the lifeline is done.
        } else |err| switch (err) {
            error.EndOfStream => {},
            // A read that failed leaves the supervisor unheard: ended on as if it were gone.
            else => |e| report("preflight test runner: the lifeline failed ({t}): ending the tests as their supervisor would\n", .{e}),
        }
        lost();
    }

    /// In the tests' process, the supervisor gone, which alone ended the tree after it: this
    /// process leads its group, and ends with every process in it. On Windows the job did when
    /// the supervisor's handle to it closed. Whichever thread hears of it first ends them all:
    /// the lifeline's, or the watchdog's, whose readings end with the supervisor too. The
    /// watchdog that heard first ended this process alone, and a test's children ran on after
    /// the build had killed the run (the gate of preflight ae13677, under load).
    fn lost() noreturn {
        if (builtin.target.os.tag != .windows) _ = std.posix.system.kill(0, .KILL);
        process_tree.endNow(1);
    }

    /// Whether a reading's error is the supervisor's end: the answers' pipe ended, or the
    /// questions' found no reader.
    fn gone(err: anyerror) bool {
        return err == error.EndOfStream or err == error.BrokenPipe;
    }

    /// In the tests' process: waits until the build has read all this process has written, as it
    /// must have before the result of the failed test that wrote it. The build takes results and
    /// output from two pipes, and gives a result what it has read of the output by then; the
    /// output comes through the supervisor, so the result was there first: a failure was reported
    /// with none of its words or half of them, and the rest stood under the next failed test.
    fn awaitRead() !void {
        const end = heard orelse return;
        {
            _ = std.debug.lockStderr(&.{});
            defer std.debug.unlockStderr();
            try diagnosticsFile().writeStreamingAll(io, &mark.text);
        }
        var byte: [1]u8 = undefined;
        while (try inbound.chunk(io, end, &byte) == 0) {}
    }

    /// What the supervisor forwards: its bytes that are no text as their count, and the marks in
    /// it taken out and answered.
    const Forwarder = struct {
        printed: Printed = .{},
        mark: Mark,
        heard: std.Io.File,

        /// How long the build is waited for to read what is written: it reads as it waits for
        /// the result, so one that has not by then reads no more, and the result goes all the same.
        const patience: std.Io.Duration = .fromSeconds(10);
        /// Between two looks at what is left unread.
        const look: std.Io.Duration = .fromMilliseconds(1);

        fn write(f: *Forwarder, sio: std.Io, out: *std.Io.File.Writer, bytes: []const u8) !void {
            const w = &out.interface;
            var rest = bytes;
            while (rest.len != 0) {
                const step = f.mark.step(rest);
                try f.printed.write(w, step.text);
                rest = rest[step.taken..];
                if (!step.whole) continue;
                try f.printed.end(w);
                try w.flush();
                try awaitBuild(sio, out.file);
                f.heard.writeStreamingAll(sio, "!") catch |err| switch (err) {
                    // The tests' process has ended since: nothing waits for the answer.
                    error.BrokenPipe => {},
                    else => |e| return e,
                };
            }
            try w.flush();
        }

        /// Forwards what nothing comes after.
        fn end(f: *Forwarder, w: *std.Io.Writer) !void {
            try f.printed.write(w, f.mark.rest());
            try f.printed.end(w);
            try w.flush();
        }

        /// Waits until the build has read what is written to `to`, where the system says: the
        /// BSDs' does not, and what is written there before a result is at least in its pipe first.
        fn awaitBuild(sio: std.Io, to: std.Io.File) !void {
            if (builtin.target.os.tag == .windows) {
                // Returns once the pipe is read. What cannot be flushed (no pipe, or one whose
                // reader is gone) is waited for no longer.
                _ = FlushFileBuffers(to.handle);
                return;
            }
            const started: std.Io.Clock.Timestamp = .now(sio, .awake);
            while (started.untilNow(sio).raw.nanoseconds < patience.nanoseconds) {
                if ((unread(to) orelse 0) == 0) return;
                try sio.sleep(look, .awake);
            }
        }

        /// The bytes written to the pipe `to` and not read yet; null where `to` is no pipe, or
        /// the system does not say of a pipe's write end.
        fn unread(to: std.Io.File) ?usize {
            if (builtin.target.os.tag == .macos) return Darwin.unread(to);
            if (builtin.target.os.tag != .linux) return null;
            const linux = std.os.linux;
            var count: c_int = 0;
            if (linux.errno(linux.ioctl(to.handle, linux.T.FIONREAD, @intFromPtr(&count))) != .SUCCESS) return null;
            return std.math.cast(usize, count);
        }

        extern "kernel32" fn FlushFileBuffers(file: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;
    };

    /// How forwarding stopped.
    const Pumped = enum { ended, held, canceled };

    /// Forwards `from` to `to` until `from` ends, `until` is over (`.none`:
    /// never), or the task is canceled. What is in the pipe as `until` ends is
    /// read first, so a supervisor that got no processor meanwhile finds the
    /// pipe's end and names nobody; a writer that never stops is `held` once
    /// more came than a pipe holds. Every byte read is written
    /// however it stops, through `forwarder`, which a pump that goes on from a canceled one
    /// takes over: a read is canceled through its batch, which still
    /// yields a read that completed as it was canceled, and the write that
    /// follows is never canceled.
    fn pump(sio: std.Io, from: std.Io.File, to: std.Io.File, forwarder: *Forwarder, until: std.Io.Timeout) !Pumped {
        var out_buffer: [4096]u8 = undefined;
        var out = to.writerStreaming(sio, &out_buffer);
        const w = &out.interface;
        var buffer: [4096]u8 = @splat(0);
        const data: [1][]u8 = .{&buffer};
        var storage: [1]std.Io.Operation.Storage = undefined;
        var batch: std.Io.Batch = .init(&storage);
        defer batch.cancel(sio);
        var late: usize = 0;
        while (true) {
            batch.addAt(0, inbound.streaming(from, &data));
            var stop: ?Pumped = null;
            batch.awaitConcurrent(sio, until) catch |err| switch (err) {
                error.Timeout => stop = .held,
                error.Canceled => stop = .canceled,
                else => |e| return e,
            };
            const protection = sio.swapCancelProtection(.blocked);
            defer _ = sio.swapCancelProtection(protection);
            if (stop != null) batch.cancel(sio);
            const read = batch.next() orelse {
                // A canceled pump is followed by one that reads the rest.
                if (stop == .held) try forwarder.end(w);
                return stop orelse error.ReadVanished;
            };
            const n = read.result.file_read_streaming catch |err| switch (err) {
                error.EndOfStream => {
                    try forwarder.end(w);
                    return .ended;
                },
                else => |e| return e,
            };
            try forwarder.write(sio, &out, buffer[0..n]);
            // Bytes came as it stopped: a cancel stops here, and an end looks once more.
            if (stop == .canceled) return .canceled;
            const left = until.toDurationFromNow(sio) orelse continue;
            if (left.raw.nanoseconds > 0) continue;
            late += n;
            if (late > pipe_most) {
                try forwarder.end(w);
                return .held;
            }
        }
    }

    /// Says that processes the tests started hold their output, and on Linux
    /// which, by the processes whose descriptors name the pipe.
    fn nameHolders(sio: std.Io, output: std.Io.File, to: std.Io.File) !void {
        var buffer: [1024]u8 = undefined;
        var writer = to.writerStreaming(sio, &buffer);
        const w = &writer.interface;
        try w.print("\npreflight: the tests' process ended, and processes it started still hold its output {f} later:\n", .{release});
        switch (builtin.target.os.tag) {
            .linux => try listHolders(sio, output, w),
            .macos => try Darwin.listHolders(output, w),
            else => try w.writeAll("  (this system does not say which)\n"),
        }
        try w.flush();
    }

    fn listHolders(sio: std.Io, output: std.Io.File, w: *std.Io.Writer) !void {
        const stat = try output.stat(sio);
        var name: [64]u8 = undefined;
        const pipe = try std.mem.print(&name, "pipe:[{d}]", .{stat.inode});
        var proc = try std.Io.Dir.openDirAbsolute(sio, "/proc", .{ .iterate = true });
        defer proc.close(sio);
        var processes = proc.iterate();
        var own_number: [16]u8 = undefined;
        const own_pid = try std.mem.print(&own_number, "{d}", .{std.os.linux.getpid()});
        while (try processes.next(sio)) |process| {
            // A process's entry is named by its number; the others (self, net) are no process.
            const pid = process.name;
            if (pid.len == 0 or std.mem.findNone(u8, pid, "0123456789") != null) continue;
            if (std.mem.eql(u8, pid, own_pid)) continue;
            var path: [64]u8 = undefined;
            var fds = proc.openDir(sio, try std.mem.print(&path, "{s}/fd", .{pid}), .{ .iterate = true }) catch |err| switch (err) {
                // A process that ended since the listing has no descriptors left to read, and
                // another user's are not this one's to read.
                error.FileNotFound, error.AccessDenied, error.PermissionDenied => continue,
                error.Canceled => |e| return e,
                else => |e| {
                    try w.print("  pid {s}: its descriptors unread: {t}\n", .{ pid, e });
                    continue;
                },
            };
            defer fds.close(sio);
            var descriptors = fds.iterate();
            const holds = while (descriptors.next(sio) catch |err| switch (err) {
                error.Canceled => |e| return e,
                // A process that ends mid-listing leaves the rest of its descriptors unread.
                else => null,
            }) |fd| {
                var target: [64]u8 = @splat(0);
                const named = inbound.link(sio, fds, fd.name, &target) catch |err| switch (err) {
                    // A descriptor closed since the listing names nothing, and one whose
                    // target outgrows the buffer is no pipe: a pipe's name fits it.
                    error.FileNotFound, error.NameTooLong => continue,
                    error.Canceled => |e| return e,
                    else => |e| {
                        try w.print("  pid {s}: descriptor {s} unread: {t}\n", .{ pid, fd.name, e });
                        continue;
                    },
                };
                if (std.mem.eql(u8, named, pipe)) break true;
            } else false;
            if (!holds) continue;
            var line: [512]u8 = @splat(0);
            const command = inbound.file(sio, proc, try std.mem.print(&path, "{s}/cmdline", .{pid}), &line) catch line[0..0];
            for (command) |*byte| if (byte.* == 0) {
                byte.* = ' ';
            };
            try w.print("  pid {s}: {s}\n", .{ pid, std.mem.trimEnd(u8, command, " ") });
        }
    }

    /// libproc's view of the processes holding a pipe: a writer's descriptor
    /// names the read end this process holds as its peer.
    const Darwin = struct {
        const list_fds = 1; // PROC_PIDLISTFDS
        const pipe_info = 6; // PROC_PIDFDPIPEINFO
        const fd_type_pipe = 6; // PROX_FDTYPE_PIPE
        const FdInfo = extern struct { fd: i32, type: u32 };
        /// `struct pipe_fdinfo`: a `proc_fileinfo`, then `pipe_info` with a
        /// `vinfo_stat` before the two ends' handles.
        const PipeFdInfo = extern struct {
            file: [24]u8,
            stat: [136]u8,
            handle: u64,
            peer: u64,
            status: i32,
            reserved: i32,
        };
        extern "c" fn proc_listallpids(buffer: ?*anyopaque, size: c_int) c_int;
        extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: ?*anyopaque, size: c_int) c_int;
        extern "c" fn proc_pidfdinfo(pid: c_int, fd: c_int, flavor: c_int, buffer: ?*anyopaque, size: c_int) c_int;

        fn listHolders(output: std.Io.File, w: *std.Io.Writer) !void {
            const own = pipeOf(std.c.getpid(), output.handle) orelse return error.PipeUnnamed;
            var pids: [8192]c_int = @splat(0);
            const count = proc_listallpids(&pids, @sizeOf(@TypeOf(pids)));
            if (count <= 0) return error.ProcessesUnlisted;
            const arguments: cpu_time.Arguments = try .init(std.heap.page_allocator);
            defer arguments.deinit(std.heap.page_allocator);
            for (pids[0..@min(@as(usize, @intCast(count)), pids.len)]) |pid| {
                if (pid == std.c.getpid() or !holds(pid, own.handle)) continue;
                try w.print("  pid {d}: {s}\n", .{ pid, commandLine(pid, arguments) });
            }
        }

        fn holds(pid: c_int, handle: u64) bool {
            var fds: [512]FdInfo = std.mem.zeroes([512]FdInfo);
            const size = proc_pidinfo(pid, list_fds, 0, &fds, @sizeOf(@TypeOf(fds)));
            if (size <= 0) return false;
            for (fds[0..@min(@as(usize, @intCast(size)) / @sizeOf(FdInfo), fds.len)]) |fd| {
                if (fd.type != fd_type_pipe) continue;
                const pipe = pipeOf(pid, fd.fd) orelse continue;
                if (pipe.peer == handle) return true;
            }
            return false;
        }

        /// Where `vinfo_stat` holds its size: of either end of a pipe, the bytes in it.
        const stat_size = 88;

        /// The bytes written to the pipe `to` and not read; null where it is no pipe.
        fn unread(to: std.Io.File) ?usize {
            const pipe = pipeOf(std.c.getpid(), to.handle) orelse return null;
            return std.math.cast(usize, std.mem.readInt(i64, pipe.stat[stat_size..][0..8], .little));
        }

        fn pipeOf(pid: c_int, fd: c_int) ?PipeFdInfo {
            var info: PipeFdInfo = std.mem.zeroes(PipeFdInfo);
            if (proc_pidfdinfo(pid, fd, pipe_info, &info, @sizeOf(PipeFdInfo)) != @sizeOf(PipeFdInfo)) return null;
            return info;
        }

        fn commandLine(pid: c_int, arguments: cpu_time.Arguments) []const u8 {
            const line = arguments.words(pid) orelse return "(its arguments unread)";
            for (line) |*byte| if (byte.* == 0) {
                byte.* = ' ';
            };
            return std.mem.trimEnd(u8, line, " ");
        }
    };

    /// Ends this process as the tests' process ended: with its exit status,
    /// or by its signal, so the build reads the tests' ending as its own.
    /// Held output fails a run that would have passed.
    fn exitAs(ending: Ending) noreturn {
        const status: u32 = if (ending.status == 0 and ending.held) 1 else ending.status;
        const term: std.process.Child.Term = switch (ending.term) {
            .exited => |code| .{ .exited = if (code == 0 and ending.held) 1 else code },
            else => ending.term,
        };
        process_tree.exitAs(term, status, "preflight test runner: the tests' process");
    }
};

/// The build's protocol, on streams of the runner's own. Zig hands the runner
/// the protocol as its stdin and stdout, which every process a test starts
/// with inherited streams would share: a descendant still running after the
/// last test holds the build's end open, so the build waits for an ending that
/// never comes and kills the runner a minute later, outside any test and past
/// the watchdog (conduit's ThreadSanitizer job); one that writes to its stdout
/// writes into the protocol. The runner keeps the protocol on streams no
/// process inherits, and gives the tests an empty stdin and its stderr as
/// their stdout, where what they and their processes write reaches the build
/// as a test's output.
const Protocol = struct {
    in: std.Io.File,
    out: std.Io.File,

    fn claim() !Protocol {
        if (builtin.target.os.tag == .windows) return claimWindows();
        const in = try private(std.posix.STDIN_FILENO);
        const out = try private(std.posix.STDOUT_FILENO);
        const empty = try std.Io.Dir.cwd().openFile(io, "/dev/null", .{});
        defer empty.close(io);
        try std.Io.Threaded.dup2(empty.handle, std.posix.STDIN_FILENO);
        try std.Io.Threaded.dup2(std.posix.STDERR_FILENO, std.posix.STDOUT_FILENO);
        return .{ .in = .{ .handle = in, .flags = .{ .nonblocking = false } }, .out = .{ .handle = out, .flags = .{ .nonblocking = false } } };
    }

    /// F_DUPFD_CLOEXEC: Zig 0.17's OpenBSD table has none, and OpenBSD's
    /// <sys/fcntl.h> defines it as 10.
    const dupfd_cloexec = if (builtin.target.os.tag == .openbsd and !@hasDecl(std.c.F, "DUPFD_CLOEXEC")) 10 else std.c.F.DUPFD_CLOEXEC;

    /// A copy of `fd` above the standard streams that closes on exec.
    fn private(fd: std.posix.fd_t) !std.posix.fd_t {
        const rc = if (builtin.target.os.tag == .linux)
            std.os.linux.fcntl(fd, std.os.linux.F.DUPFD_CLOEXEC, 3)
        else
            std.c.fcntl(fd, dupfd_cloexec, @as(c_int, 3));
        if (std.posix.errno(rc) != .SUCCESS) return error.ProtocolStream;
        return @intCast(rc); // safe: a successful fcntl(F_DUPFD_CLOEXEC) returns a descriptor
    }

    /// On Windows a process starts with what its parent names as its standard
    /// handles and every inheritable handle: the protocol's handles stop being
    /// inheritable, the process's standard input becomes the null device and
    /// its standard output its standard error. The C runtime took both handles as its
    /// descriptors 0 and 1 before `main`, and closes one it is told to replace: where the tests
    /// link it, the protocol goes to copies, and the descriptors go where the handles do, so C's
    /// `stdout` is no part of the protocol and a test that redirects it closes nothing of it.
    fn claimWindows() !Protocol {
        const windows = std.os.windows;
        const parameters = windows.peb().ProcessParameters;
        var in = parameters.hStdInput;
        var out = parameters.hStdOutput;
        for ([_]windows.HANDLE{ in, out }) |handle| {
            if (SetHandleInformation(handle, handle_flag_inherit, 0) == .FALSE) return error.ProtocolStream;
        }
        if (builtin.link_libc) {
            for ([_]*windows.HANDLE{ &in, &out }) |handle| {
                const here = windows.GetCurrentProcess();
                if (DuplicateHandle(here, handle.*, here, handle, 0, .FALSE, duplicate_same_access) == .FALSE) return error.ProtocolStream;
            }
            // Before the process's own handles below: the runtime sets those as it replaces 0 and 1.
            try crt.leaveProtocol();
        }
        var inherited: windows.SECURITY_ATTRIBUTES = .{ .nLength = @sizeOf(windows.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = null, .bInheritHandle = .TRUE };
        const empty = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("NUL"), generic_read, file_share_read | file_share_write, &inherited, open_existing, 0, null);
        if (empty == windows.INVALID_HANDLE_VALUE) return error.ProtocolStream;
        parameters.hStdInput = empty;
        parameters.hStdOutput = parameters.hStdError;
        return .{ .in = .{ .handle = in, .flags = .{ .nonblocking = false } }, .out = .{ .handle = out, .flags = .{ .nonblocking = false } } };
    }

    const handle_flag_inherit = 0x1;
    const duplicate_same_access = 0x2;
    const generic_read = 0x80000000;
    const file_share_read = 0x1;
    const file_share_write = 0x2;
    const open_existing = 3;
    extern "kernel32" fn SetHandleInformation(handle: std.os.windows.HANDLE, mask: std.os.windows.DWORD, flags: std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn DuplicateHandle(
        from: std.os.windows.HANDLE,
        source: std.os.windows.HANDLE,
        to: std.os.windows.HANDLE,
        target: *std.os.windows.HANDLE,
        access: std.os.windows.DWORD,
        inherit: std.os.windows.BOOL,
        options: std.os.windows.DWORD,
    ) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn CreateFileW(
        name: [*:0]const u16,
        access: std.os.windows.DWORD,
        share: std.os.windows.DWORD,
        security: ?*std.os.windows.SECURITY_ATTRIBUTES,
        disposition: std.os.windows.DWORD,
        flags: std.os.windows.DWORD,
        template: ?std.os.windows.HANDLE,
    ) callconv(.winapi) std.os.windows.HANDLE;
};

fn metadata(server: *std.zig.Server) !void {
    const a = std.heap.page_allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    try bytes.append(a, 0);
    const names = try a.alloc(u32, order.len);
    defer a.free(names);
    const panics = try a.alloc(u32, order.len);
    defer a.free(panics);
    @memset(panics, 0);
    for (order, names) |index, *name| {
        const test_fn = builtin.test_functions[index];
        name.* = @intCast(bytes.items.len);
        try bytes.appendSlice(a, test_fn.name);
        try bytes.append(a, 0);
    }
    try server.serveTestMetadata(.{ .names = names, .expected_panic_msgs = panics, .string_bytes = bytes.items });
}

/// Where this run writes its count (`--preflight-records`); null for a binary run by hand.
var records: ?[]const u8 = null;
/// This run's part of its job's tests (`--preflight-part`, `2/4`), empty for the whole.
var part: []const u8 = "";

/// The count of this binary's tests, for the build's count of its tests per root: written
/// when the build asks which tests there are, so a run that starts writes it, and again as it
/// ends where a test skipped itself, naming each.
fn counted() !void {
    const directory = records orelse return;
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const stem = std.mem.print(&buffer, "{s}/{s}", .{ directory, options.counts }) catch return error.NameTooLong;
    try timings.count(io, run_shard, stem, part, .{ .root = options.root, .artifact = options.artifact, .filtered = options.filtered, .tests = builtin.test_functions.len, .selected = order.len, .skipped = skipped_tests.items, .names = if (timed.directory.len != 0) &.{} else try heldNames(), .left_out = Passing.leftOut() });
}

/// What this run's tests have passed, kept beside its count for a run of only what has not
/// (`passed.zig`), and what such a run leaves out. A fuzzing build keeps none, nor does a binary
/// run by hand.
const Passing = struct {
    /// The file's name in the records' directory, and whether this run leaves out what has passed.
    var name: ?[]const u8 = null;
    var unpassed = false;
    var kept: ?passed.Kept = null;
    /// What each test of `order` did before this run, where it leaves out those that passed. Read
    /// as the process starts: the build starts one again after a test that ended its process, and
    /// the tests it has yet to ask for are as they were.
    var earlier: []const ?passed.Word = &.{};

    fn open() !void {
        const directory = records orelse return;
        const file = name orelse return;
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.mem.print(&buffer, "{s}/{s}", .{ directory, file }) catch return error.NameTooLong;
        const by = try std.heap.page_allocator.dupe(u8, if (Supervisor.own_name.len != 0) Supervisor.own_name else &randomName());
        kept = try passed.Kept.open(io, path, by);
        // A worker runs each test it is handed: its dispatcher has left out the others.
        if (!unpassed or worker_token != null) return;
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const done = kept.?.done(io, arena.allocator()) catch |err| return unkept(err);
        const words = try std.heap.page_allocator.alloc(?passed.Word, order.len);
        for (words, order) |*word, index| word.* = done.get(builtin.test_functions[index].name);
        earlier = words;
    }

    /// Begins the file anew where this run is whole: it runs every test the package has here.
    fn begin() !void {
        const file = kept orelse return;
        if (!unpassed and !options.filtered and order.len == builtin.test_functions.len) file.begin(io) catch |err| return unkept(err);
    }

    /// Keeps nothing from here on where the file system has no locks: no run there ever kept a
    /// thing, so one of only what has not passed runs every test.
    fn unkept(err: passed.Error) passed.Error!void {
        if (err != error.FileLocksUnsupported) return err;
        kept = null;
    }

    fn say(word: passed.Word, test_name: []const u8) !void {
        const file = kept orelse return;
        file.say(io, word, test_name) catch |err| return unkept(err);
    }

    /// What the test at `index` did before this run, where the run leaves it out.
    fn before(index: u32) ?passed.Word {
        return if (earlier.len == 0) null else earlier[index];
    }

    fn leftOut() usize {
        var count: usize = 0;
        for (earlier) |word| count += @intFromBool(word != null);
        return count;
    }

    /// The supervisor's, as the tests' process `by` ended otherwise than one whose tests passed: a
    /// test it ran last has said so itself, and where none was running the run as a whole failed,
    /// which no test's name can say (`Kept.spoil`).
    fn spoil(sio: std.Io, args: []const [:0]const u8, by: []const u8) !void {
        var directory: ?[]const u8 = null;
        var file: ?[]const u8 = null;
        for (args[1..]) |arg| {
            if (std.mem.startsWith(u8, arg, order_module.records_flag)) directory = arg[order_module.records_flag.len..];
            if (std.mem.startsWith(u8, arg, passed.flag)) file = arg[passed.flag.len..];
        }
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.mem.print(&buffer, "{s}/{s}", .{ directory orelse return, file orelse return }) catch return error.NameTooLong;
        const its: passed.Kept = try .open(sio, path, by);
        defer its.close(sio);
        its.spoil(sio) catch |err| if (err != error.FileLocksUnsupported) return err;
    }

    /// A name for a process no supervisor gave one.
    fn randomName() [16]u8 {
        var bytes: [8]u8 = undefined;
        std.Io.random(io, &bytes);
        return std.fmt.bytesToHex(bytes, .lower);
    }
};

/// The name of every test this binary holds.
fn heldNames() ![]const []const u8 {
    const names = try std.heap.page_allocator.alloc([]const u8, builtin.test_functions.len);
    for (names, builtin.test_functions) |*name, test_fn| name.* = test_fn.name;
    return names;
}

/// This run's shard, read before any test runs, as `timed` is.
var run_shard: timings.Shard = .{ .name = "", .part = "all" };

/// The names of the tests that skipped themselves, in this process or in its workers.
var skipped_tests: std.ArrayList([]const u8) = .empty;

/// Keeps the name of the test at `index` where it skipped itself. A fuzzing build skips the tests
/// that fuzz nothing, which its unfuzzed one runs: those are left out.
fn noteSkipped(index: u32, status: std.zig.Server.Message.TestResults.Status) !void {
    if (status != .skip or worker_token != null) return;
    const name = builtin.test_functions[order[index]].name;
    if (options.fuzz_only and !fuzzTest(name)) return;
    try skipped_tests.append(std.heap.page_allocator, name);
}

/// The tests not run, the time for them having run out before their turn, or a test having failed
/// in a run that ends by it (`Repeat`), and the first's name.
var not_run: usize = 0;
var first_not_run: []const u8 = "";

/// Whether the time a job has for its tests is over. The build starts a process again for each
/// test after one that ended its own, so a test the watchdog then ended for having no time to
/// start cost a process each, 8 s on a virtual machine, and read as a failure of its own: relic's
/// FreeBSD job was at its 24th when the host cancelled it.
fn timeOver() bool {
    const left = bound.bound(io, null, job_deadline).job orelse return false;
    return left.nanoseconds == 0;
}

fn noteNotRun(index: u32) void {
    if (not_run == 0) first_not_run = builtin.test_functions[order[index]].name;
    not_run += 1;
}

/// Says which tests were not run, in one line, and fails the run for them as it ends where the time
/// for them ran out; the one the watchdog ended as the
/// time ran out is named by it.
fn endNotRun() void {
    if (not_run == 0) return;
    // The test that failed fails the run.
    if (Repeat.failed) |name| return report("preflight: {d} test{s} did not run, {s} the first: {s} had failed\n", .{ not_run, if (not_run == 1) "" else "s", first_not_run, name });
    report("preflight: {d} test{s} did not run, {s} the first: the job's time was up\n", .{ not_run, if (not_run == 1) "" else "s", first_not_run });
    progress.line(io, "{d} test{s} did not run, {s} the first: the job's time was up", .{ not_run, if (not_run == 1) "" else "s", first_not_run });
    std.process.exit(1);
}

/// This process's progress file, which a hosted job prints as it lands (`timings.Progress`), and
/// what it has timed: the tests, the slow ones among them, and the time the rest took.
var progress: timings.Progress = .{};
/// This process's file of each test's time, which a hosted job gathers into its timings.
var timed: timings.Tests = .{};
var tests_timed: usize = 0;
var tests_slow: usize = 0;
var quick_ns: i96 = 0;

fn seconds(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

/// How many workers this run hands its tests to, where the build leaves it to the run
/// (`dispatch.binaries_flag`): the jobs of the build it is in are in no configuration, which Zig
/// keeps. Asked by the supervisor, the process the build started.
const Hands = struct {
    fn of(sio: std.Io, environ: std.process.Environ, args: []const [:0]const u8) !?usize {
        if (worker_token != null) return null;
        const binaries = for (args[1..]) |arg| {
            if (std.mem.startsWith(u8, arg, dispatch.binaries_flag)) break try std.fmt.parseUnsigned(usize, arg[dispatch.binaries_flag.len..], 10);
        } else return null;
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const env = try environ.createMap(a);
        const cpus = std.Thread.getCpuCount() catch 1;
        const hosted = if (env.get("PREFLIGHT_JOB")) |job| job.len != 0 else false;
        const outer = try cpu_time.starter.jobs(sio, a, cpus);
        const named = if (env.get("PREFLIGHT_JOBS")) |text| if (text.len == 0) null else try std.fmt.parseUnsigned(u32, text, 10) else null;
        const jobs = if (named) |held| @min(held, outer orelse held) else outer;
        return cpu_time.starter.workers(binaries, hosted, jobs, cpus);
    }
};

/// The run's own command line, which a dispatcher's workers take.
var run_args: []const [:0]const u8 = &.{};
/// The fence token a worker writes after each test's output; null in a process that is no worker.
var worker_token: ?[]const u8 = null;
/// The workers the build asks this run to dispatch its tests to (`dispatch.workers_flag`).
var workers: ?usize = null;
/// The dispatch serving the build's requests, where this run dispatches.
var dispatcher: ?*dispatch.Dispatch = null;
/// The Io of the dispatcher's threads and workers.
var dispatch_threaded: std.Io.Threaded = undefined;

/// Whether this run hands its tests to workers: the build asked for more than one, there are
/// more tests than one, and this process can start others.
fn dispatching() bool {
    if (!Supervisor.possible or worker_token != null) return false;
    const left = order.len - Passing.leftOut();
    // The dispatcher has what each test wrote, one that ended its process too.
    if (Results.asked()) return left > 0;
    const count = workers orelse return false;
    return count > 1 and left > 1;
}

fn startDispatch(init: std.process.Init.Minimal) !*dispatch.Dispatch {
    const gpa = std.heap.page_allocator;
    dispatch_threaded = .init(gpa, .{ .environ = init.environ });
    const names = try gpa.alloc([]const u8, order.len);
    for (order, names) |index, *name| name.* = builtin.test_functions[index].name;
    const left_out = try gpa.alloc(bool, order.len);
    for (left_out, 0..) |*out, index| out.* = Passing.before(@intCast(index)) != null; // safe: the protocol's own index of a test is a u32
    return dispatch.Dispatch.start(gpa, dispatch_threaded.io(), run_args, names, left_out, workers orelse 1, testing.random_seed, &.{Supervisor.flag}, timeOver, if (Repeat.asked()) .ends_the_run else .fails_alone);
}

/// What each test of this run did, written as the run ends into the directory the build names
/// (`results.zig`, `-Dci-results`). A worker's tests are its dispatcher's to tell.
const Results = struct {
    var directory: ?[]const u8 = null;
    /// A case for each test of `order`.
    var cases: []results.Case = &.{};

    fn asked() bool {
        return directory != null and worker_token == null;
    }

    fn begin() !void {
        if (!asked()) return;
        cases = try std.heap.page_allocator.alloc(results.Case, order.len);
        for (cases, order) |*case, index| case.* = .{ .test_name = builtin.test_functions[index].name };
    }

    fn leaveOut(index: u32) void {
        if (cases.len != 0) cases[index].outcome = .passed_before;
    }

    fn note(index: u32, answered: dispatch.Result) !void {
        if (cases.len == 0 or answered.late) return;
        const case = &cases[index];
        case.seconds = seconds(answered.took.nanoseconds);
        case.leaks = answered.flags.leak_count;
        case.logged_errors = answered.flags.log_err_count;
        if (reported(answered.flags)) {
            case.outcome = .failed;
            case.output = try results.valid(std.heap.page_allocator, answered.output);
        } else case.outcome = if (answered.flags.status == .skip) .skipped else .passed;
    }

    /// `<name>.xml` and `<name>.json`, `name` the run's own among the build's (`record.passedName`)
    /// and its shard, each in place of an earlier run's.
    fn write(started: std.Io.Clock.Timestamp) !void {
        if (!asked()) return;
        const a = std.heap.page_allocator;
        const own = std.mem.cutSuffix(u8, Passing.name orelse return, ".passed") orelse return error.UnnamedRun;
        const stem = if (run_shard.name.len == 0) own else try a.print("{s}-{s}", .{ own, run_shard.part });
        const suite: results.Suite = .{ .artifact = options.artifact, .root = options.root, .shard = run_shard.name, .seed = testing.random_seed, .seconds = seconds(started.untilNow(io).raw.nanoseconds), .cases = cases };
        try std.Io.Dir.cwd().createDirPath(io, directory.?);
        for ([_]struct { []const u8, *const fn (results.Suite, *std.Io.Writer) std.Io.Writer.Error!void }{ .{ "xml", results.junit }, .{ "json", results.json } }) |form| {
            var text: std.Io.Writer.Allocating = .init(a);
            defer text.deinit();
            try form[1](suite, &text.writer);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try a.print("{s}/{s}.{s}", .{ directory.?, stem, form[0] }), .data = text.written() });
        }
    }
};

/// What the tests that passed wrote, in their order, until the run ends: the build gives a failed
/// test all it has read since the last one that failed, theirs with its own.
var passed_output: std.ArrayList(u8) = .empty;

/// Writes `text`, a test's, where the build reads it.
fn forward(text: []const u8) !void {
    if (text.len == 0) return;
    _ = std.debug.lockStderr(&.{});
    defer std.debug.unlockStderr();
    try std.Io.File.stderr().writeStreamingAll(io, text);
}

/// Answers the build's request for a test from the dispatch: what the test wrote, then its result.
fn answer(server: *std.zig.Server, d: *dispatch.Dispatch, index: u32) !void {
    try server.serveStringMessage(.test_started, &.{});
    const result = d.result(index);
    if (Repeat.asked() and Repeat.failed == null and reported(result.flags)) Repeat.failed = builtin.test_functions[order[index]].name;
    try Results.note(index, result);
    if (result.late) noteNotRun(index) else try noteSkipped(index, result.flags.status);
    if (reported(result.flags)) {
        try forward(result.output);
        try Supervisor.awaitRead();
    } else try passed_output.appendSlice(std.heap.page_allocator, result.output);
    try server.serveTestResults(.{ .index = index, .flags = result.flags });
}

/// Whether the build reports a test of this outcome, with what it has read of its output.
fn reported(flags: std.zig.Server.Message.TestResults.Flags) bool {
    return flags.status == .fail or flags.leak_count != 0 or flags.log_err_count != 0;
}

/// One run of a test, on an allocator and an Io of its own.
const Once = struct {
    status: std.zig.Server.Message.TestResults.Status,
    leaks: usize,
    /// The errors the build is told of.
    told: usize,
    took: i96,
    /// When its body ended.
    ended: i96,

    fn failed(ran: Once) bool {
        return ran.status == .fail or ran.leaks != 0 or ran.told != 0;
    }
};

fn once(test_fn: std.lang.TestFn, init: std.process.Init.Minimal, watchdog: *Watchdog) Once {
    testing.environ = testsEnviron(init.environ);
    testing.log_level = log_level;
    testing.allocator_instance = .init(Backing.of_test.begin(), if (traced()) allocator_options else untraced_options);
    testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init.args), .environ = testing.environ });
    Logged.begin();
    Alone.waited = 0;
    const started: std.Io.Clock.Timestamp = .now(io, .awake);
    const outcome = test_fn.func();
    const took = started.untilNow(io).raw.nanoseconds - Alone.waited;
    const ended = std.Io.Clock.real.now(io).nanoseconds;
    var status: std.zig.Server.Message.TestResults.Status = if (outcome) |_| .pass else |err| switch (err) {
        error.SkipZigTest => .skip,
        else => failure: {
            report("{s}: {t}; seed {d}\n", .{ test_fn.name, err, testing.random_seed });
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            break :failure .fail;
        },
    };
    watchdog.phase.store(.io_teardown, .release);
    testing.io_instance.deinit();
    const leaks = testing.allocator_instance.deinit();
    Backing.of_test.end();
    const mislogged = Logged.failed(test_fn.name, status == .skip);
    if (leaks != 0 or mislogged) report("preflight: failed test {s}; seed {d}\n", .{ test_fn.name, testing.random_seed });
    // The build fails a test by the errors it is told of: none are told where the test logged what
    // it said, and one that logged fewer is failed by its status.
    const told = if (mislogged) Logged.now().count +| Logged.now().lost else 0;
    if (mislogged and told == 0) status = .fail;
    if (leaks != 0 and !traced()) {
        watchdog.phase.store(.body, .release);
        traceLeaks(test_fn, init);
    }
    return .{ .status = status, .leaks = leaks, .told = told, .took = took, .ended = ended };
}

/// How often each test runs (`-Dci-repeat`): a number of times, or again until a time is over. The
/// first failure ends the run: the binary's other tests are not run.
const Repeat = struct {
    var runs: u64 = 1;
    var limit: ?std.Io.Duration = null;
    /// The test that failed.
    var failed: ?[]const u8 = null;

    fn asked() bool {
        return runs > 1 or limit != null;
    }

    /// Whether a test that has run `count` times since `begun` runs once more.
    fn again(count: u64, begun: std.Io.Clock.Timestamp) bool {
        if (limit) |time| return begun.untilNow(io).raw.nanoseconds < time.nanoseconds;
        return count < runs;
    }
};

fn runTest(server: *std.zig.Server, init: std.process.Init.Minimal, index: u32) !void {
    const test_fn = builtin.test_functions[order[index]];
    if (options.fuzz_only and !fuzzTest(test_fn.name)) {
        // A fuzzing build's: Zig's fuzzer runs each test once to find those that fuzz, and
        // these call neither the fuzzer nor a property in their own body (`fuzz/calls.zig`).
        try server.serveStringMessage(.test_started, &.{});
        try fence(index);
        try server.serveTestResults(.{ .index = index, .flags = .{ .status = .skip, .fuzz = false, .log_err_count = 0, .leak_count = 0 } });
        return;
    }
    // A worker is handed none then; one handed as the time runs out is ended by its watchdog.
    if (worker_token == null and (timeOver() or Repeat.failed != null)) {
        noteNotRun(index);
        try server.serveStringMessage(.test_started, &.{});
        try server.serveTestResults(.{ .index = index, .flags = dispatch.Result.not_run.flags });
        return;
    }
    var watchdog: Watchdog = .{ .name = test_fn.name };
    try watchdog.start();
    defer watchdog.stop();
    defer Alone.leave();
    fuzz_called = false;
    try server.serveStringMessage(.test_started, &.{});
    try Passing.say(.started, test_fn.name);
    const seed = testing.random_seed;
    defer testing.random_seed = seed;
    const begun: std.Io.Clock.Timestamp = .now(io, .awake);
    var ran = once(test_fn, init, &watchdog);
    var took = ran.took;
    var runs: u64 = 1;
    const skipped = ran.status == .skip;
    while (!skipped and !ran.failed() and Repeat.again(runs, begun)) {
        // Each run is a test of its own to the watchdog, and has a seed of its own.
        watchdog.stop();
        watchdog = .{ .name = test_fn.name };
        try watchdog.start();
        testing.random_seed +%= 1;
        ran = once(test_fn, init, &watchdog);
        took += ran.took;
        runs += 1;
    }
    if (ran.failed() and Repeat.asked()) {
        report("preflight: {s} failed in run {d} of it; PREFLIGHT_TEST_SEED={d} gives its first run the same seed\n", .{ test_fn.name, runs, testing.random_seed });
        Repeat.failed = test_fn.name;
    }
    var status = if (ran.status == .skip and !skipped) .pass else ran.status;
    tests_timed += 1;
    if (took >= timings.slow_ns) {
        tests_slow += 1;
        progress.line(io, "{s}: {d:.1}s", .{ test_fn.name, seconds(took) });
    } else quick_ns += took;
    watchdog.phase.store(.reporting, .release);
    if (fuzz_called) {
        var holder_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const holder = FuzzNames.claim(test_fn.name, &holder_buffer) catch |err| std.debug.panic("preflight test runner: claiming fuzz test {s} in the campaign: {t}", .{ test_fn.name, err });
        if (holder) |other| {
            report("preflight: fuzz test {s} runs twice in this campaign, in {s} and in {s}; Zig keeps a fuzz test's corpus by its name, so their fuzzers would contend for it. Give the test to one test run alone\n", .{ test_fn.name, other, FuzzNames.own[std.mem.findScalar(u8, FuzzNames.own, ' ').? + 1 ..] });
            status = .fail;
            // Not a fuzz test of this run: the build would still fuzz it here.
            fuzz_called = false;
        }
    }
    timed.record(io, .{
        .test_name = test_fn.name,
        .seconds = seconds(took),
        .ended = seconds(ran.ended),
        .status = @tagName(status),
        .root = options.root,
        .artifact = options.artifact,
        .shard = "",
        .part = part,
    });
    try fence(index);
    const flags: std.zig.Server.Message.TestResults.Flags = .{
        .status = status,
        .fuzz = fuzz_called,
        .log_err_count = std.math.lossyCast(@FieldType(std.zig.Server.Message.TestResults.Flags, "log_err_count"), ran.told),
        .leak_count = std.math.lossyCast(@FieldType(std.zig.Server.Message.TestResults.Flags, "leak_count"), ran.leaks),
    };
    try noteSkipped(index, status);
    if (!reported(flags)) try Passing.say(if (status == .skip) .skipped else .passed, test_fn.name);
    if (worker_token == null and reported(flags)) try Supervisor.awaitRead();
    try server.serveTestResults(.{ .index = index, .flags = flags });
}

/// A worker fences the test's output, the build's protocol after it: its dispatcher hands the
/// build what came before the fence as the test's.
fn fence(index: u32) !void {
    const fence_token = worker_token orelse return;
    var fence_buffer: [128]u8 = undefined;
    const mark = try dispatch.fence(&fence_buffer, fence_token, index);
    _ = std.debug.lockStderr(&.{});
    defer std.debug.unlockStderr();
    try diagnosticsFile().writeStreamingAll(io, mark);
}

/// Whether the test `name` is one a fuzzing build runs (`options.fuzz_tests`): its compiled name
/// ends with one of theirs (`test.<name>`, `decltest.<name>`), after a declaration path's dot.
fn fuzzTest(name: []const u8) bool {
    for (options.fuzz_tests) |own| {
        if (!std.mem.endsWith(u8, name, own)) continue;
        const before = name.len - own.len;
        if (before == 0 or name[before - 1] == '.') return true;
    }
    return false;
}

/// Runs a test that leaked under `untraced_options` again with the stack traces, so its
/// failure still says where each block it leaked was allocated, written before the test's
/// result as its own output. The result is the first run's: the second's errors, its leaks
/// among them, count for nothing.
fn traceLeaks(test_fn: std.lang.TestFn, init: std.process.Init.Minimal) void {
    report("preflight: {s} leaked; running it again to show where each block was allocated\n", .{test_fn.name});
    const first = Logged.now();
    defer Logged.restore(first);
    Logged.begin();
    testing.allocator_instance = .init(Backing.of_test.begin(), allocator_options);
    testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init.args), .environ = testing.environ });
    if (test_fn.func()) |_| {} else |err| report("preflight: {s} ended {t} when run again\n", .{ test_fn.name, err });
    testing.io_instance.deinit();
    const again = testing.allocator_instance.deinit();
    Backing.of_test.end();
    if (again == 0) report("preflight: {s} leaked nothing when run again: its leak depends on what ran before it\n", .{test_fn.name});
}

fn terminal(init: std.process.Init.Minimal) !void {
    run_shard = try .read(std.heap.page_allocator, init.environ);
    try counted();
    var failures: usize = 0;
    for (order) |index| {
        const test_fn = builtin.test_functions[index];
        var watchdog: Watchdog = .{ .name = test_fn.name };
        try watchdog.start();
        defer watchdog.stop();
        defer Alone.leave();
        testing.environ = testsEnviron(init.environ);
        testing.log_level = log_level;
        testing.allocator_instance = .init(Backing.of_test.begin(), if (traced()) allocator_options else untraced_options);
        testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init.args), .environ = testing.environ });
        Logged.begin();
        const status: []const u8 = if (test_fn.func()) |_| "pass" else |err| switch (err) {
            error.SkipZigTest => "skip",
            else => failed: {
                report("{s}: {t}; seed {d}\n", .{ test_fn.name, err, testing.random_seed });
                if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
                break :failed "fail";
            },
        };
        watchdog.phase.store(.io_teardown, .release);
        testing.io_instance.deinit();
        const leaks = testing.allocator_instance.deinit();
        Backing.of_test.end();
        const spoiled = Logged.failed(test_fn.name, std.mem.eql(u8, status, "skip")) or leaks != 0;
        if (leaks != 0 and !traced()) {
            watchdog.phase.store(.body, .release);
            traceLeaks(test_fn, init);
        }
        watchdog.phase.store(.reporting, .release);
        // A test that returned no error and leaked or logged one is named here, as `runTest` does.
        if (spoiled) report("preflight: failed test {s}; seed {d}\n", .{ test_fn.name, testing.random_seed });
        if (spoiled or std.mem.eql(u8, status, "fail")) failures += 1;
    }
    Coverage.write();
    if (failures != 0) {
        report("preflight: {d} failed tests; seed {d}\n", .{ failures, testing.random_seed });
        std.process.exit(1);
    }
}
