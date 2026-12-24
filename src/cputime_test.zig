//! The CPU time of a process tree, as preflight's watchdog reads it (`runner/cputime.zig`),
//! and the `/proc` lines it parses: tested through the module the runner imports, which a test
//! root reaches by its name alone, since a file is one module's.
const std = @import("std");
const builtin = @import("builtin");
const cpu_time = @import("preflight_cputime");

const os = builtin.target.os.tag;

/// This process's tree's CPU time less this thread's, which reads it.
fn others(io: std.Io, root: cpu_time.Root) !u64 {
    const used = try cpu_time.tree(io, std.testing.allocator, root);
    return used -| (std.math.cast(u64, std.Io.Clock.cpu_thread.now(io).nanoseconds) orelse 0);
}

/// Reads until the tree has grown by `by`, or 30 s have passed; what it grew by.
fn growth(io: std.Io, root: cpu_time.Root, by: u64) !u64 {
    const from = try others(io, root);
    const start: std.Io.Clock.Timestamp = .now(io, .awake);
    while (start.untilNow(io).raw.toSeconds() < 30) {
        try io.sleep(.fromMilliseconds(50), .awake);
        const grown = (try others(io, root)) -| from;
        if (grown >= by) return grown;
    }
    return (try others(io, root)) -| from;
}

/// This process, the root of the tree a POSIX test reads, as the runner's supervisor reads the
/// tests' process by its id.
fn self() cpu_time.Root {
    return if (os == .linux and !builtin.link_libc) std.os.linux.getpid() else std.c.getpid();
}

const floor_ns = 50 * std.time.ns_per_ms; // `watchdog.progress_floor`

/// A shell line that spins until the kernel ends it: XCPU at its soft limit of a second of CPU
/// time, and on Linux KILL at its hard limit of three. Linux sends KILL alone where the two
/// limits are equal, as `ulimit -t` alone sets them, and macOS XCPU: the test holds what the
/// limits guarantee, that the spin ends by a signal. The soft limit is set first: macOS refuses
/// a hard limit below the soft one in force.
const spin = "ulimit -S -t 1; ulimit -H -t 3; while :; do :; done";

test "a tree's CPU time grows while a process it started works in a group of its own, and not while one is stopped" {
    if (os == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const root = self();
    // A grandchild in a process group of its own (job control's), as a nested preflight run's
    // tests are: found by its parent links. It ends of itself, after a second of CPU time.
    var working = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "set -m; /bin/sh -c '" ++ spin ++ "' & wait" } });
    // Every path ends and reaps it: a failed read leaves no spinning grandchild behind (its
    // CPU limits end it, its parent then).
    errdefer working.kill(io);
    const grown = growth(io, root, floor_ns);
    _ = try working.wait(io);
    try std.testing.expect(try grown >= floor_ns);
    // A stopped child uses none: half a second of it grows the tree by less than the floor.
    var stopped = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "kill -STOP $$" } });
    // A stopped process takes no TERM, which `kill` sends: KILL first, which it takes stopped.
    defer {
        _ = std.posix.system.kill(stopped.id.?, .KILL);
        stopped.kill(io);
    }
    try io.sleep(.fromMilliseconds(100), .awake);
    const from = try others(io, root);
    try io.sleep(.fromMilliseconds(500), .awake);
    try std.testing.expect((try others(io, root)) -| from < floor_ns);
}

test "a child's CPU time stays in the tree once it has ended and been waited for" {
    if (os == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const root = self();
    var before: [1024]u8 = undefined;
    const stat_before = try statOf(io, root, &before);
    // The tree whole, this thread in it: a lower bound needs no reader taken off. `others`
    // takes off this thread's time after its whole walk of `/proc`, where the tree held it only
    // up to the walk's reading of this process: with a busy system's hundreds of processes
    // (Linux's suite parts, the fixtures' builds beside it), the rest of the walk is taken off
    // uncounted, tens of milliseconds a reading (nightly 46497202045, part 1).
    const from = try cpu_time.tree(io, std.testing.allocator, root);
    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", spin }, .request_resource_usage_statistics = true });
    const term = try child.wait(io);
    // Ended by its limits, XCPU or KILL: never of itself.
    if (term != .signal) std.debug.print("the spin ended {any}\n", .{term});
    try std.testing.expect(term == .signal);
    try std.testing.expect(term.signal == .XCPU or term.signal == .KILL);
    // The child's time as the kernel counts it, which the wait returned: what the tree's
    // reading of this process holds for it once reaped (Linux's cutime and cstime, macOS's
    // child times). Not the limit that ended it: Linux holds RLIMIT_CPU to whole ticks, each
    // charged to whichever task held the CPU when it fired, and reports a reaped child's time
    // as the scheduler measured it, so a spin on a loaded system takes ticks it ran only part
    // of and is ended with less than a second run (870 ms, nightly 46925684235, part 2).
    const usage = child.resource_usage_statistics.rusage orelse return error.TestUnexpectedResult;
    const used = nsOf(usage.utime) +| nsOf(usage.stime);
    // A child that ran, so a tree that drops it fails: half its soft limit at least.
    try std.testing.expect(used >= 500 * std.time.ns_per_ms);
    // All of it in the tree, less a clock tick each of its user and system times round off
    // (`/proc`'s, a hundredth of a second).
    const after = try cpu_time.tree(io, std.testing.allocator, root);
    if ((after -| from) +| 2 * tick_ns < used) {
        var buffer: [1024]u8 = undefined;
        std.debug.print("the child used {d} ns; the tree read {d} ns, then {d} ns; this process's stat read\n{s}then\n{s}", .{ used, from, after, stat_before, try statOf(io, root, &buffer) });
        return error.TestUnexpectedResult;
    }
}

test "a niced process beside more work than there are processors is read as waiting for one, and a sleeping one is not" {
    if (!cpu_time.tells_waiting) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    // Two spins a processor, each ended by its CPU limit if by nothing else.
    const load = try gpa.alloc(std.process.Child, 2 * try std.Thread.getCpuCount());
    defer gpa.free(load);
    var started: usize = 0;
    defer for (load[0..started]) |*child| child.kill(io);
    for (load) |*child| {
        child.* = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", spin } });
        started += 1;
    }
    var niced = try std.process.spawn(io, .{ .argv = &.{ "/usr/bin/nice", "-n", "19", "/bin/sh", "-c", spin } });
    defer niced.kill(io);
    var asleep = try std.process.spawn(io, .{ .argv = &.{ "/bin/sleep", "60" } });
    defer asleep.kill(io);
    const start: std.Io.Clock.Timestamp = .now(io, .awake);
    const from = try cpu_time.read(io, gpa, asleep.id.?);
    // Linux adds a wait to its count once the thread gets its turn.
    const waited = while (start.untilNow(io).raw.toSeconds() < 30) {
        try io.sleep(.fromMilliseconds(50), .awake);
        const had = try cpu_time.read(io, gpa, niced.id.?);
        if (had.waited >= 200 * std.time.ns_per_ms) break had.waited;
    } else 0;
    try std.testing.expect(waited != 0);
    const rested = try cpu_time.read(io, gpa, asleep.id.?);
    // Its start may still wait for a turn; its sleep does not.
    try std.testing.expect(rested.waited -| from.waited < waited);
}

test "a thread's wait for a processor is its schedstat's second number" {
    try std.testing.expectEqual(@as(?u64, 7_250_113), cpu_time.proc_stat.runDelay("41903312 7250113 88\n"));
    try std.testing.expectEqual(@as(?u64, null), cpu_time.proc_stat.runDelay("41903312\n"));
    try std.testing.expectEqual(@as(?u64, null), cpu_time.proc_stat.runDelay(""));
}

/// `/proc`'s clock tick (USER_HZ), the unit its times are rounded down to.
const tick_ns = 10 * std.time.ns_per_ms;

fn nsOf(t: anytype) u64 {
    const sec = std.math.cast(u64, t.sec) orelse 0;
    const usec = std.math.cast(u64, t.usec) orelse 0;
    return sec *| std.time.ns_per_s +| usec *| std.time.ns_per_us;
}

/// `pid`'s `/proc/<pid>/stat` line where there is a `/proc`, for a failure to show what the
/// reading read.
fn statOf(io: std.Io, pid: cpu_time.Root, buffer: []u8) ![]const u8 {
    if (os != .linux) return "(no /proc)\n";
    var proc = try std.Io.Dir.openDirAbsolute(io, "/proc", .{});
    defer proc.close(io);
    var name: [24]u8 = undefined;
    return (try cpu_time.proc_stat_line(io, proc, try std.mem.print(&name, "{d}", .{pid}), buffer)) orelse "(ended)\n";
}

test "a Windows job's CPU time grows while a process in it works" {
    if (os != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    // A job holding the working process, as the runner's supervisor's holds the tests' process.
    const job = Windows.CreateJobObjectW(null, null) orelse return error.JobUncreated;
    defer std.os.windows.CloseHandle(job);
    var working = try std.process.spawn(io, .{ .argv = &.{ "cmd.exe", "/c", "for /L %i in (0,0,1) do @rem" } });
    defer working.kill(io);
    if (Windows.AssignProcessToJobObject(job, working.id.?) == .FALSE) return error.JobUnassigned;
    try std.testing.expect(try growth(io, job, floor_ns) >= floor_ns);
}

const Windows = struct {
    extern "kernel32" fn CreateJobObjectW(security: ?*std.os.windows.SECURITY_ATTRIBUTES, name: ?[*:0]const u16) callconv(.winapi) ?std.os.windows.HANDLE;
    extern "kernel32" fn AssignProcessToJobObject(job: std.os.windows.HANDLE, process: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;
};

test "a process's group and resident pages are read past a command holding spaces and parentheses" {
    const line = "4242 (zig (build) x) S 4200 4100 4100 0 -1 4194560 100 0 0 0 5 1 0 0 20 0 3 0 777 1234567 2048 18446744073709551615 1 1 0 0 0 0 0 0 0 0 0 17 2 0 0 0 0 0\n";
    const read = cpu_time.proc_stat.groupPages(line).?;
    try std.testing.expectEqual(@as(i64, 4100), read.group);
    try std.testing.expectEqual(@as(u64, 2048), read.pages);
    try std.testing.expectEqual(null, cpu_time.proc_stat.groupPages("4242 (cut) S 1 2"));
    try std.testing.expectEqual(null, cpu_time.proc_stat.groupPages("no parenthesis"));
    try std.testing.expectEqual(@as(?u64, 9_018_311 * 1024), cpu_time.proc_stat.highWater("Name:\tzig\nVmPeak:\t 12000000 kB\nVmHWM:\t 9018311 kB\nVmRSS:\t 100 kB\n"));
    try std.testing.expectEqual(@as(?u64, null), cpu_time.proc_stat.highWater("Name:\tzig\n"));
}

test "a process's parent and CPU ticks, its waited-for children's among them, are read past a command holding spaces and parentheses" {
    const line = "4242 (zig (build) x) S 4200 4100 4100 0 -1 4194560 100 0 0 0 5 1 7 3 20 0 3 0 777 1234567 2048 18446744073709551615 1 1 0 0 0 0 0 0 0 0 0 17 2 0 0 0 0 0\n";
    const read = cpu_time.proc_stat.cpuTicks(line).?;
    try std.testing.expectEqual(@as(i64, 4200), read.parent);
    try std.testing.expectEqual(@as(u64, 5 + 1 + 7 + 3), read.ticks);
    try std.testing.expectEqual(null, cpu_time.proc_stat.cpuTicks("4242 (cut) S 1 2 3"));
    try std.testing.expectEqual(null, cpu_time.proc_stat.cpuTicks("4242 (neg) S 1 2 3 0 -1 0 0 0 0 0 5 1 -7 3"));
}

test "a process whose /proc entry is gone, or no directory, when its stat is read has ended, whatever the errno" {
    if (os == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var proc = std.testing.tmpDir(.{});
    defer proc.cleanup();
    // A /proc of the test's own, its processes as procfs leaves them mid-walk: 100 torn down to an
    // entry that is no directory (ENOTDIR at the open, conduit's riscv64 nightly 46422883802), 200
    // gone since the listing (ENOENT), 300 alive, and 400 still there with a stat no read gets.
    try proc.dir.writeFile(io, .{ .sub_path = "100", .data = "" });
    try proc.dir.createDirPath(io, "300");
    const line = "300 (sh) S 1 300 300 0 -1 4194560 100 0 0 0 5 1 0 0 20 0 1 0 777 1234567 2048\n";
    try proc.dir.writeFile(io, .{ .sub_path = "300/stat", .data = line });
    try proc.dir.createDirPath(io, "400/stat");
    var buffer: [1024]u8 = undefined;
    try std.testing.expectEqual(null, try cpu_time.proc_stat_line(io, proc.dir, "100", &buffer));
    try std.testing.expectEqual(null, try cpu_time.proc_stat_line(io, proc.dir, "200", &buffer));
    try std.testing.expectEqualStrings(line, (try cpu_time.proc_stat_line(io, proc.dir, "300", &buffer)).?);
    // A process still listed whose stat cannot be read is a failed reading, not an ended one.
    if (cpu_time.proc_stat_line(io, proc.dir, "400", &buffer)) |_| return error.TestUnexpectedResult else |_| {}
}

test "a /proc that refuses another user's stat is read without that process, and refused where it is the tree's first" {
    // As under a /proc mounted hidepid=1: 500 is listed, and its stat is not this user's to read.
    if (os == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var proc = std.testing.tmpDir(.{ .iterate = true });
    defer proc.cleanup();
    for ([_]struct { []const u8, []const u8 }{
        .{ "300", "300 (sh) S 1 300 300 0 -1 4194560 100 0 0 0 5 1 0 0 20 0 1 0 777 1234567 2048\n" },
        .{ "310", "310 (zig) S 300 300 300 0 -1 4194560 100 0 0 0 7 2 0 0 20 0 1 0 778 1234567 2048\n" },
    }) |process| {
        try proc.dir.createDirPath(io, process[0]);
        var dir = try proc.dir.openDir(io, process[0], .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "stat", .data = process[1] });
    }
    try proc.dir.createDirPath(io, "500");
    try proc.dir.writeFile(io, .{ .sub_path = "500/stat", .data = "500 (init) S 1 500\n", .flags = .{ .permissions = .fromMode(0) } });
    // Every file is root's to read.
    if (proc.dir.openFile(io, "500/stat", .{})) |file| {
        file.close(io);
        return error.SkipZigTest;
    } else |_| {}
    const read = try cpu_time.proc_processes(io, gpa, proc.dir, 300, 100);
    defer gpa.free(read);
    try std.testing.expectEqual(@as(usize, 2), read.len);
    for (read) |process| {
        try std.testing.expect(process.pid == 300 or process.pid == 310);
        try std.testing.expectEqual(@as(u64, if (process.pid == 300) 6 else 9) * tick_ns, process.ns);
    }
    try std.testing.expectError(error.AccessDenied, cpu_time.proc_processes(io, gpa, proc.dir, 500, 100));
}

test "a tree that holds a setuid program it started is read, that one process's time left out" {
    // macOS refuses one user a setuid program's rusage (EPERM): /usr/bin/top is setuid there. The
    // reading failed whole, and the watchdog ended the test as TreeUnread; the program is alive, so
    // it is no ended process either, and its children are still the tree's.
    if (os != .macos) return error.SkipZigTest;
    const io = std.testing.io;
    var top = try std.process.spawn(io, .{ .argv = &.{ "/usr/bin/top", "-l", "5", "-s", "1" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer top.kill(io);
    // Past its exec, setuid: read while it runs.
    try io.sleep(.fromMilliseconds(300), .awake);
    _ = try cpu_time.tree(io, std.testing.allocator, self());
}

test "a command line kept with NULs between its words reads as its words with spaces" {
    const a = std.testing.allocator;
    const line = try cpu_time.joined(a, "zig\x00build\x00--fetch\x00");
    defer a.free(line);
    try std.testing.expectEqualStrings("zig build --fetch", line);
}

test "a tree's command lines are its live processes', the root's first" {
    if (os != .linux and os != .macos) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    // A shell that waits on a sleep it started: two processes, the sleep the shell's child.
    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30; :" }, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);
    var lines: []const []const u8 = &.{};
    // The sleep may not have started yet: read until it has, a few seconds at most. The shell's
    // child is the shell's command line until it executes the sleep (nightly 50679133023 read
    // it forked and not yet the sleep), so two processes are not yet the sleep started.
    for (0..100) |_| {
        lines = try cpu_time.commandLines(io, a, child.id.?, 8);
        if (lines.len >= 2 and std.mem.eql(u8, lines[1], "sleep 30")) break;
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    try std.testing.expect(lines.len >= 2);
    try std.testing.expectEqualStrings("/bin/sh -c sleep 30; :", lines[0]);
    try std.testing.expectEqualStrings("sleep 30", lines[1]);
}

test "a command line is read whole and alone, however large the environment beside it" {
    if (os != .linux and os != .macos) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(a);
    const large = try a.alloc(u8, 32 * 1024);
    @memset(large, 'x');
    try env.put("LARGE", large);
    try env.put("KEPT", "to itself");
    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sleep", "30" }, .environ_map = &env, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);
    var lines: []const []const u8 = &.{};
    // The child may not have executed the sleep yet: read until it has, a few seconds at most.
    for (0..100) |_| {
        lines = try cpu_time.commandLines(io, a, child.id.?, 8);
        if (lines.len == 1 and std.mem.eql(u8, lines[0], "/bin/sleep 30")) break;
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expectEqualStrings("/bin/sleep 30", lines[0]);
}
