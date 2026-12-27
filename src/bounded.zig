//! The one bound on every child process preflight starts that may run long: a run of the tests
//! step that is no test (`bound.zig`, which the build puts before the run's command), and each
//! nested build the gate runs (`checks.command.execute`, a cross-compile's targets among them).
//! The program and every process it starts are one tree (`runner/tree.zig`); its output reaches
//! this process's own streams, and the last of it is kept. Once its tree makes no progress for
//! its bound (it uses no CPU time: `watchdog.watch`), or when the hosted job's deadline
//! (`PREFLIGHT_DEADLINE`) comes, the tree is killed and the run named: its step or target, its
//! command, and the last line it printed (two strand cross-compile jobs hung to the job's limit,
//! and the host kept no log). A run a busy machine slows still makes progress, and runs on. Zig's `--test-timeout` bounds unit tests
//! alone, so an example that never ended ran 45 hours. Std alone.
const std = @import("std");
const builtin = @import("builtin");
const watchdog = @import("watchdog.zig");
const process_tree = @import("runner/tree.zig");
const cpu_time = @import("runner/cputime.zig");
const inbound = @import("runner/input.zig");
const proc_stat = @import("runner/proc_stat.zig");
const whole_output = @import("whole.zig");
const ErrorLine = @import("error_line.zig").ErrorLine;

/// What to run, and the name its timeout gives it.
pub const Command = struct {
    /// The step or target, as the build or the plan names it.
    name: []const u8,
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    environ_map: ?*const std.process.Environ.Map = null,
    /// The run's own bound: how long its tree may make no progress; null bounds it by the job's
    /// deadline alone.
    limit: ?std.Io.Duration,
    /// The hosted job's deadline, whole seconds of the real clock; null outside a hosted job.
    deadline: ?i64,
    /// The CPU time its tree must use within `limit` to make progress.
    floor: std.Io.Duration = watchdog.progress_floor,
    /// What the timeout's message says after the run is named: how to give it longer.
    hint: []const u8 = "",
    /// Whether to keep the peak of the memory the run's tree holds (`Tree.memory`), sampled
    /// while it runs: what a plan sizes the jobs a build runs at once by.
    measure: bool = false,
    /// Whether each stream of the run's output goes whole to its own once it ends,
    /// under stderr's lock: builds run side by side write each its own block, where their
    /// lines would interleave. False forwards the output as it comes.
    whole: bool = false,
    /// Where the last of what an ended run printed goes, for a caller that reads why it failed.
    said: ?*Said = null,
    /// Whether a run that prints nothing for a while is named while it waits (`Quiet`); null
    /// names none, as a test's run does, whose stderr is the test's.
    quiet: ?Quiet = null,
};

/// A run that prints nothing for `first`, and again for each `every` after, is named in a line:
/// how long it has printed nothing and has run, the CPU time its processes used since the last
/// line, and their command lines. A wait the run's bound lets go on (a transfer trickling, a
/// compile with nothing to say) is then never silent: preflight's fetch once printed nothing
/// for 305 s inside a bay fetching a package, and the job's log never said which (relic's ci
/// 50379205725).
pub const Quiet = struct {
    first: std.Io.Duration = .fromSeconds(30),
    every: std.Io.Duration = .fromSeconds(60),
    /// Where the lines go; null: this process's stderr, under its lock.
    to: ?*std.Io.Writer = null,
};

/// The last a run printed, both its streams together: at most `tail_len` bytes. And the first
/// compile error it printed (`ErrorLine`), which a long build leaves far above its last lines.
pub const Said = struct {
    buffer: [Output.tail_len]u8 = undefined,
    len: usize = 0,
    first: ErrorLine = .{},

    pub fn text(s: *const Said) []const u8 {
        return s.buffer[0..s.len];
    }

    /// The first compile error's line, empty where the run printed none.
    pub fn firstError(s: *const Said) []const u8 {
        return s.first.text();
    }
};

/// How a run ended: of itself, or at its bound, named.
pub const Ended = union(enum) {
    exited: struct {
        term: std.process.Child.Term,
        /// Windows' exit status whole, where `term` keeps its low byte.
        status: u32,
        /// The most memory the run's tree held, and any one process of it, where `measure` asked
        /// for it and the system's is read (`Tree.memory`); null otherwise.
        peak: ?process_tree.Usage = null,
    },
    expired,

    /// Whether the run ended of itself with status 0.
    pub fn passed(ended: Ended) bool {
        return ended == .exited and ended.exited.term == .exited and ended.exited.term.exited == 0;
    }
};

/// How long the output of a run that has ended may still be held by a process it left: one
/// that is ending lets go well within it, as the test runner's supervisor allows.
const release: std.Io.Duration = .fromSeconds(2);

/// What the forwarding of a run's output needs, this process's own: forwarding left to itself
/// (`run`) uses it after the run has returned, when a caller's memory may be gone (a worker's
/// arena, `checks.command.SideBySide`).
const forwarding = std.heap.smp_allocator;

/// Runs `command` under its bound. When a process outside the tree (one that made a session of
/// its own) still holds the run's output past `release`, the forwarding is left to end with this
/// process, and what it holds with it. The tree ends with this process, however this one ends
/// (`Lifeline`), and with a run that fails here once its program has started.
pub fn run(io: std.Io, command: Command) !Ended {
    var wait = watchdog.bound(io, command.limit, command.deadline);
    wait.floor = command.floor;
    if (wait.job) |left| if (left.nanoseconds == 0) {
        try say(command, .not_started, wait, "");
        return .expired;
    };
    const output = try forwarding.create(Output);
    output.* = .{ .io = io, .whole = command.whole, .reads = command.said != null };
    var held = false;
    defer if (!held) forwarding.destroy(output);
    // Before the program, so nothing has started where it cannot be held.
    var lifeline = try Lifeline.open(io);
    defer lifeline.dismiss(io);
    // std, not conduit: preflight-bound is built in every package's build, which must not take conduit and reactor with it.
    var child = try std.process.spawn(io, .{
        .argv = command.argv,
        .cwd = command.cwd,
        .environ_map = command.environ_map,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = if (builtin.target.os.tag == .windows) null else 0,
        .start_suspended = builtin.target.os.tag == .windows,
    });
    const tree = try process_tree.Tree.hold(&child);
    // The pipes are the forwarding's: `wait` closes what the child still names.
    const streams = [2]std.Io.File{ child.stdout.?, child.stderr.? };
    child.stdout = null;
    child.stderr = null;
    var beside: Beside = .{
        .watch = .{ .bound = wait, .tree = tree },
        .measure = .{ .tree = tree },
        .hush = .{ .command = command, .tree = tree, .output = output, .started = .now(io, .awake) },
    };
    const started = beside.start(io, command, &lifeline, streams);
    // A run that cannot be held or watched is ended, and its ending waited for as any other's.
    if (std.meta.isError(started)) tree.kill();
    const status = process_tree.waitStatus(&child);
    const waited = child.wait(io);
    // The wait was canceled, or failed: the run goes no further than it.
    if (std.meta.isError(waited)) tree.kill();
    beside.finish(io);
    tree.end(io);
    held = watchdog.expired(io, &output.ended, release);
    for (beside.forwarders, streams) |forwarder, stream| {
        const thread = forwarder orelse {
            stream.close(io);
            continue;
        };
        // Held past `release`: the forwarding, and `output`, are left to end with this process.
        if (held) {
            thread.detach();
        } else {
            thread.join();
            stream.close(io);
        }
    }
    try started;
    if (beside.watch.expired.load(.acquire)) {
        try say(command, beside.watch.ending, wait, output.lastLine());
        return .expired;
    }
    if (command.said) |said| output.copy(said);
    return .{ .exited = .{ .term = try waited, .status = status, .peak = beside.measure.peak } };
}

/// The threads beside a run: its output's forwarders, and those that watch, measure and name
/// it where its command asks. Each is null until it has started.
const Beside = struct {
    watch: Watch,
    measure: Measure,
    hush: Hush,
    forwarders: [2]?std.Thread = .{ null, null },
    watcher: ?std.Thread = null,
    measurer: ?std.Thread = null,
    husher: ?std.Thread = null,

    /// Gives `lifeline` the run's tree, and starts the threads. Where one cannot start, those
    /// that did go on until `finish`, and a stream with no forwarder counts as ended.
    fn start(beside: *Beside, io: std.Io, command: Command, lifeline: *Lifeline, streams: [2]std.Io.File) !void {
        const output = beside.hush.output;
        errdefer for (beside.forwarders) |forwarder| if (forwarder == null) output.end();
        try lifeline.hold(io, beside.watch.tree);
        for (streams, [2]std.Io.File{ .stdout(), .stderr() }, &beside.forwarders) |from, to, *thread| thread.* = try std.Thread.spawn(.{}, Output.forward, .{ output, from, to });
        if (command.limit != null or command.deadline != null) beside.watcher = try std.Thread.spawn(.{}, Watch.run, .{ &beside.watch, io });
        if (command.measure) beside.measurer = try std.Thread.spawn(.{}, Measure.run, .{ &beside.measure, io });
        if (command.quiet != null) beside.husher = try std.Thread.spawn(.{}, Hush.run, .{ &beside.hush, io });
    }

    /// Ends the threads that watch, measure and name the run, which has ended.
    fn finish(beside: *Beside, io: std.Io) void {
        beside.watch.done.set(io);
        if (beside.watcher) |thread| thread.join();
        beside.hush.done.set(io);
        if (beside.husher) |thread| thread.join();
        beside.measure.done.set(io);
        if (beside.measurer) |thread| {
            thread.join();
            // Windows' job keeps its own peak: read once more, all of the run in it.
            beside.measure.take(io);
        }
    }
};

/// The argument that makes a program holding this module a run's lifeline (`holdLifeline`).
const lifeline_flag = "--preflight-lifeline";

/// What ends a run's tree once this process is gone, however it went: a signal a terminal sends
/// its foreground group, which the run, a group of its own, is no part of, or a kill no process
/// outlives to act on. POSIX: a second process of this program, in a group of its own and
/// holding none of this one's streams, that reads a pipe whose write end this process alone
/// holds; the pipe's end with no word before it is this process's. Windows: the tree's job
/// ends its processes when this process's handle to it closes.
const Lifeline = struct {
    holder: if (builtin.target.os.tag == .windows) void else std.process.Child,

    fn open(io: std.Io) !Lifeline {
        if (builtin.target.os.tag == .windows) return .{ .holder = {} };
        const self = try std.process.executablePathAlloc(io, forwarding);
        defer forwarding.free(self);
        // std, not conduit, as the run itself.
        return .{ .holder = try std.process.spawn(io, .{ .argv = &.{ self, lifeline_flag }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore, .pgid = 0 }) };
    }

    /// Names the tree that ends with this process.
    fn hold(lifeline: *Lifeline, io: std.Io, tree: process_tree.Tree) !void {
        if (builtin.target.os.tag == .windows) return;
        try lifeline.holder.stdin.?.writeStreamingAll(io, std.mem.asBytes(&tree.group));
    }

    /// Lets the tree go, which has ended: one more byte says so.
    fn dismiss(lifeline: *Lifeline, io: std.Io) void {
        if (builtin.target.os.tag == .windows) return;
        // A cancel the tree's end armed again (`Tree.end`) stays the caller's to meet.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        const end = lifeline.holder.stdin.?;
        lifeline.holder.stdin = null;
        // glint-ignore: Z026 -- a holder that is gone, or hears the pipe's end alone, finds a tree that has ended
        end.writeStreamingAll(io, ".") catch {};
        end.close(io);
        // glint-ignore: Z026 -- the holder ends of itself at the pipe's end, waited for or not
        _ = lifeline.holder.wait(io) catch {};
    }
};

/// Where this process was started as a run's lifeline (`Lifeline.open`), is one: never returns,
/// and once the process that started it is gone, ends the tree it was given. Returns in any
/// other process. The first call of every program that calls `run`.
pub fn holdLifeline(init: std.process.Init) !void {
    if (builtin.target.os.tag == .windows) return;
    // This module's own argument, not a command line's.
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2 or !std.mem.eql(u8, args[1], lifeline_flag)) return;
    const io = init.io;
    const words: std.Io.File = .stdin();
    var group: [@sizeOf(std.posix.pid_t)]u8 = undefined;
    var filled: usize = 0;
    // The pipe ending first means no program was started, or none was named.
    while (filled < group.len) filled += inbound.chunk(io, words, group[filled..]) catch std.process.exit(0);
    const tree: process_tree.Tree = .{ .job = {}, .group = std.mem.bytesToValue(std.posix.pid_t, &group) };
    var word: [1]u8 = undefined;
    // A byte dismisses it; the end, or a read that fails, is its starter's end.
    const dismissed = while (true) {
        const n = inbound.chunk(io, words, &word) catch break false;
        if (n != 0) break true;
    };
    if (!dismissed) tree.end(io);
    std.process.exit(0);
}

/// How often the tree's memory is sampled for its peak: a compile's peak lasts seconds.
const sample_every: std.Io.Duration = .fromMilliseconds(250);

/// The thread that samples the run's tree for the most memory it holds, until the run ends.
const Measure = struct {
    tree: process_tree.Tree,
    done: std.Io.Event = .unset,
    peak: ?process_tree.Usage = null,

    fn run(measure: *Measure, io: std.Io) void {
        while (true) {
            measure.take(io);
            if (!watchdog.expired(io, &measure.done, sample_every)) return;
        }
    }

    fn take(measure: *Measure, io: std.Io) void {
        const now = (if (builtin.target.os.tag == .linux) groupResident(io, measure.tree.group) else measure.tree.memory()) orelse return;
        const was = measure.peak orelse now;
        measure.peak = .{ .tree = @max(was.tree, now.tree), .single = @max(was.single, now.single) };
    }
};

/// The resident bytes of every process whose group is `group`, and the most any one of them
/// has held, read from `/proc`; null where `/proc` cannot be listed. A process that ends while
/// it is read is not counted.
fn groupResident(io: std.Io, group: std.posix.pid_t) ?process_tree.Usage {
    var proc = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch return null;
    defer proc.close(io);
    var entries = proc.iterate();
    var pages: u64 = 0;
    var single: u64 = 0;
    var buffer: [1024]u8 = undefined;
    while (entries.next(io) catch return null) |entry| {
        // A process's directory is its number; the others (self, net) are the kernel's.
        if (entry.name.len == 0 or std.mem.findNone(u8, entry.name, "0123456789") != null) continue;
        var process = proc.openDir(io, entry.name, .{}) catch |err| switch (err) {
            // A process that ended since the listing holds nothing.
            error.FileNotFound => continue,
            // Any other failure leaves the tree's memory unread rather than counted short.
            else => return null,
        };
        defer process.close(io);
        const line = inbound.file(io, process, "stat", &buffer) catch |err| switch (err) {
            error.FileNotFound => continue, // it ended since it was opened
            else => return null, // unread rather than counted short
        };
        const read = proc_stat.groupPages(line) orelse return null;
        if (read.group != group) continue;
        pages +|= read.pages;
        const status = inbound.file(io, process, "status", &buffer) catch |err| switch (err) {
            error.FileNotFound => continue, // it ended since its stat was read
            else => return null, // unread rather than counted short
        };
        single = @max(single, proc_stat.highWater(status) orelse (read.pages *| std.heap.pageSize()));
    }
    return .{ .tree = pages *| std.heap.pageSize(), .single = single };
}

/// The thread that ends the run's tree once it makes no progress for its bound, or the job's
/// time runs out.
const Watch = struct {
    bound: watchdog.Bound,
    tree: process_tree.Tree,
    done: std.Io.Event = .unset,
    expired: std.atomic.Value(bool) = .init(false),
    /// How the watch ended, once `expired` is set.
    ending: watchdog.Ending = .done,

    fn run(watch: *Watch, io: std.Io) void {
        const ending = watchdog.watch(io, &watch.done, watch.bound, Progress{ .io = io, .tree = watch.tree });
        if (ending == .done) return;
        watch.ending = ending;
        watch.expired.store(true, .release);
        watch.tree.kill();
    }

    /// The run's progress: its tree's CPU time, and its time waiting for a processor. The watching thread is this process's, outside
    /// the tree; it reads with an allocator of its own, the caller's being the caller's thread's.
    const Progress = struct {
        io: std.Io,
        tree: process_tree.Tree,

        pub fn read(progress: Progress) !cpu_time.Reading {
            const root = if (builtin.target.os.tag == .windows) progress.tree.job else progress.tree.group;
            return cpu_time.read(progress.io, std.heap.page_allocator, root);
        }
    };
};

/// The thread that names a run once it has printed nothing for its `Quiet`, until it ends.
pub const Hush = struct {
    command: Command,
    /// Null: the run's own command alone is named, and no CPU time.
    tree: ?process_tree.Tree,
    output: *Output,
    started: std.Io.Clock.Timestamp,
    done: std.Io.Event = .unset,
    /// Why the last line could not be written, where one could not.
    unsaid: ?std.Io.Writer.Error = null,

    /// The most processes a line names.
    const most = 8;

    pub fn run(hush: *Hush, io: std.Io) void {
        const quiet = hush.command.quiet orelse return;
        var heard = hush.output.heard.load(.acquire);
        // How long past what it last printed the next line is due.
        var due = quiet.first;
        var mark: ?u64 = hush.cpu(io);
        while (true) {
            const since: i96 = if (heard == 0) hush.started.raw.nanoseconds else heard;
            const at: std.Io.Clock.Timestamp = .{ .raw = .{ .nanoseconds = since + due.nanoseconds }, .clock = .awake };
            const left = std.Io.Clock.Timestamp.now(io, .awake).durationTo(at).raw;
            // The run ended (or the wait was canceled) before the line was due.
            if (left.nanoseconds > 0 and !watchdog.expired(io, &hush.done, left)) return;
            if (hush.done.isSet()) return;
            const now: std.Io.Clock.Timestamp = .now(io, .awake);
            const latest = hush.output.heard.load(.acquire);
            if (latest != heard) {
                // It printed: quiet is counted again from there.
                heard = latest;
                due = quiet.first;
                continue;
            }
            if (now.raw.nanoseconds < at.raw.nanoseconds) continue; // woken early
            const reading = hush.cpu(io);
            hush.say(io, quiet, .fromNanoseconds(now.raw.nanoseconds - since), hush.started.durationTo(now).raw, if (reading != null and mark != null) reading.? -| mark.? else null) catch |err| {
                // A stream that takes no line loses only the line: the run goes on, bounded.
                hush.unsaid = err;
            };
            mark = reading;
            due = .fromNanoseconds(due.nanoseconds + quiet.every.nanoseconds);
        }
    }

    /// The tree's CPU time, null where it is unread.
    fn cpu(hush: *Hush, io: std.Io) ?u64 {
        const tree = hush.tree orelse return null;
        const root = if (builtin.target.os.tag == .windows) tree.job else tree.group;
        return cpu_time.tree(io, std.heap.page_allocator, root) catch null;
    }

    fn say(hush: *Hush, io: std.Io, quiet: Quiet, silent: std.Io.Duration, running: std.Io.Duration, used: ?u64) std.Io.Writer.Error!void {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const processes: []const cpu_time.Live = processes: {
            const tree = hush.tree orelse break :processes &.{};
            const root = if (builtin.target.os.tag == .windows) tree.job else tree.group;
            break :processes cpu_time.live(io, a, root) catch &.{};
        };
        var buffer: [256]u8 = undefined;
        const locked = if (quiet.to == null) std.debug.lockStderr(&buffer) else null;
        defer if (locked != null) std.debug.unlockStderr();
        const w = quiet.to orelse &locked.?.file_writer.interface;
        try w.print("preflight: `{s}` has printed nothing for {d} s, {d} s since it started", .{ hush.command.name, @divTrunc(silent.nanoseconds, std.time.ns_per_s), @divTrunc(running.nanoseconds, std.time.ns_per_s) });
        if (used) |ns| try w.print("; its processes used {d} ms of CPU time since the last line", .{ns / std.time.ns_per_ms});
        if (processes.len == 0) {
            try w.writeAll("; it runs");
            for (hush.command.argv) |arg| try w.print(" {s}", .{arg});
        } else {
            try w.writeAll("; running:");
            for (processes[0..@min(processes.len, most)], 0..) |process, index| {
                try w.writeAll(if (index == 0) " " else "; ");
                try cpu_time.writeShort(w, process.line);
            }
            if (processes.len > most) try w.print("; and {d} more", .{processes.len - most});
        }
        try w.writeAll("\n");
        try w.flush();
    }
};

/// The run's output on its way to this process's streams, and the last of it.
pub const Output = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    tail: [tail_len]u8 = undefined,
    len: usize = 0,
    /// Set once both streams have ended.
    ended: std.Io.Event = .unset,
    open: std.atomic.Value(u8) = .init(2),
    /// When the run last printed, nanoseconds of the awake clock; zero: not yet.
    heard: std.atomic.Value(i64) = .init(0),
    /// Whether each stream's output is held for its forwarder until it ends (`Command.whole`).
    whole: bool,
    /// Whether the run's first compile error is looked for (`Said.first`), and it once found.
    reads: bool,
    first: ErrorLine = .{},

    const tail_len = 4096;

    fn forward(output: *Output, from: std.Io.File, to: std.Io.File) void {
        defer output.end();
        var buffer: [4096]u8 = undefined;
        // A stream this process can no longer write loses only the copy: the tail keeps the rest.
        var copying = true;
        var held: whole_output.Held = .init(forwarding, output.whole);
        defer held.deinit();
        var errors: ErrorLine = .{};
        var reading = output.reads;
        while (true) {
            // The stream's end and a read that fails alike end the forwarding.
            const n = inbound.chunk(output.io, from, &buffer) catch 0;
            if (n == 0) break;
            output.heard.store(@intCast(std.Io.Clock.Timestamp.now(output.io, .awake).raw.nanoseconds), .release);
            output.keep(buffer[0..n]);
            if (reading and errors.read(buffer[0..n])) {
                reading = false;
                output.found(errors);
            }
            if (held.keep(buffer[0..n])) continue;
            if (copying) to.writeStreamingAll(output.io, buffer[0..n]) catch {
                copying = false;
            };
        }
        // Before the stream counts as ended, so the run returns with its output written.
        held.release(output.io, to) catch {
            copying = false;
        };
    }

    /// One stream has ended, or has no forwarder; both have, once the second is counted.
    fn end(output: *Output) void {
        if (output.open.fetchSub(1, .acq_rel) == 1) output.ended.set(output.io);
    }

    fn keep(output: *Output, bytes: []const u8) void {
        output.mutex.lockUncancelable(output.io);
        defer output.mutex.unlock(output.io);
        const kept = bytes[bytes.len -| tail_len..];
        const room = tail_len - kept.len;
        if (output.len > room) {
            @memmove(output.tail[0..room], output.tail[output.len - room .. output.len]);
            output.len = room;
        }
        @memcpy(output.tail[output.len..][0..kept.len], kept);
        output.len += kept.len;
    }

    /// Keeps `line`, a stream's first compile error, where the other's came no sooner.
    fn found(output: *Output, line: ErrorLine) void {
        output.mutex.lockUncancelable(output.io);
        defer output.mutex.unlock(output.io);
        if (!output.first.found) output.first = line;
    }

    fn copy(output: *Output, to: *Said) void {
        output.mutex.lockUncancelable(output.io);
        defer output.mutex.unlock(output.io);
        to.first = output.first;
        @memcpy(to.buffer[0..output.len], output.tail[0..output.len]);
        to.len = output.len;
    }

    fn lastLine(output: *Output) []const u8 {
        output.mutex.lockUncancelable(output.io);
        defer output.mutex.unlock(output.io);
        return last(output.tail[0..output.len]);
    }
};

/// The last line of `text` that holds more than whitespace, at most its last 300 bytes.
fn last(text: []const u8) []const u8 {
    var lines = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len != 0) return trimmed[trimmed.len -| 300..];
    }
    return "";
}

/// Names the run whose wait is up, on stderr, where a failed run is read; a stderr that takes
/// none of it is the caller's error, the run failed either way.
fn say(command: Command, ending: watchdog.Ending, wait: watchdog.Bound, line: []const u8) std.Io.Writer.Error!void {
    var buffer: [256]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    const w = &stderr.file_writer.interface;
    try w.print("\npreflight: watchdog: `{s}` ", .{command.name});
    switch (ending) {
        .done => unreachable, // a run that ended of itself is not named
        .not_started => try w.writeAll("did not start: the job's time had run out before its turn"),
        .job_ran_out => try w.print("was running when the job's time ran out, {f} into it", .{wait.job.?}),
        .stalled => try w.print("made no progress for {f}: its processes used under {f} of CPU time in it", .{ wait.limit.?, wait.floor }),
        .spun => try w.print("used {f} of CPU time, all it was given", .{wait.work.?}),
        .unread => |err| try w.print("was ended: its processes' CPU time is unread ({t}), so its progress is unknown", .{err}),
    }
    try w.writeAll("; it runs");
    for (command.argv) |arg| try w.print(" {s}", .{arg});
    if (ending != .not_started) {
        if (line.len == 0) try w.writeAll("; it printed nothing") else try w.print("; its last line: {s}", .{line});
    }
    try w.print("{s}\n", .{command.hint});
    try w.flush();
}
