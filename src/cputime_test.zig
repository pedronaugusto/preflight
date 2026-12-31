//! The CPU time of a process tree, as preflight's watchdog reads it (`runner/cputime.zig`),
//! and the `/proc` lines it parses: tested through the module the runner imports, which a test
//! root reaches by its name alone, since a file is one module's. So is the command line of the
//! build that started a run (`runner/parent.zig`).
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
    // uncounted, tens of milliseconds a reading (part 1).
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
    // of and is ended with less than a second run (870 ms).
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
    try std.testing.expectEqual(@as(u64, 5 + 1), read.own);
    try std.testing.expectEqual(@as(u64, 2048), read.pages);
    try std.testing.expectEqual(null, cpu_time.proc_stat.cpuTicks("4242 (cut) S 1 2 3"));
    try std.testing.expectEqual(null, cpu_time.proc_stat.cpuTicks("4242 (neg) S 1 2 3 0 -1 0 0 0 0 0 5 1 -7 3"));
}

test "a process whose /proc entry is gone, or no directory, when its stat is read has ended, whatever the errno" {
    if (os == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var proc = std.testing.tmpDir(.{});
    defer proc.cleanup();
    // A /proc of the test's own, its processes as procfs leaves them mid-walk: 100 torn down to an
    // entry that is no directory (ENOTDIR at the open, conduit's riscv64 nightly), 200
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

test "a tree's live processes are named, the root's first, each with its own time, its memory and its command line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    if (os == .windows) return liveInJob(a, io);
    if (os != .linux and os != .macos) return error.SkipZigTest;
    // A shell that spins until its limit of CPU time ends it (`spin`), and the shell that waits on it.
    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "/bin/sh -c '" ++ spin ++ "'; :" }, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);
    var processes: []const cpu_time.Live = &.{};
    // The second may not have started yet, or not be the shell it executes: read until it has worked.
    for (0..200) |_| {
        processes = try cpu_time.live(io, a, child.id.?);
        if (processes.len == 2 and processes[1].cpu >= floor_ns) break;
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
    try std.testing.expectEqual(@as(usize, 2), processes.len);
    try std.testing.expectEqual(@as(u64, @intCast(child.id.?)), processes[0].pid);
    try std.testing.expectEqualStrings("/bin/sh -c /bin/sh -c '" ++ spin ++ "'; :", processes[0].line);
    try std.testing.expectEqualStrings("/bin/sh -c " ++ spin, processes[1].line);
    // The work is the second's, not the one's that waits for it.
    try std.testing.expect(processes[1].cpu >= floor_ns);
    try std.testing.expect(processes[0].cpu < processes[1].cpu);
    for (processes) |process| try std.testing.expect(process.memory != 0);
}

/// The same of a job that holds a `cmd` waiting on a `ping`: Windows lists a job's processes.
fn liveInJob(a: std.mem.Allocator, io: std.Io) !void {
    if (os != .windows) unreachable; // unreachable: the caller asks on Windows alone
    const windows = std.os.windows;
    const job = Job.CreateJobObjectW(null, null) orelse return error.JobUncreated;
    defer windows.CloseHandle(job);
    var child = try std.process.spawn(io, .{ .argv = &.{ "cmd.exe", "/c", "ping -n 30 127.0.0.1" }, .stdout = .ignore, .stderr = .ignore, .start_suspended = true });
    defer {
        _ = Job.TerminateJobObject(job, 1);
        child.kill(io);
    }
    if (Job.AssignProcessToJobObject(job, child.id.?) == .FALSE) return error.JobUnassigned;
    if (Job.ResumeThread(child.thread_handle) == std.math.maxInt(windows.DWORD)) return error.ChildUnresumed;
    var processes: []const cpu_time.Live = &.{};
    // A console host may be among them: the ping is found by its name.
    const ping = found: for (0..200) |_| {
        processes = try cpu_time.live(io, a, job);
        for (processes) |process| if (std.ascii.findIgnoreCase(process.line, "cmd") == null and std.ascii.findIgnoreCase(process.line, "ping") != null) break :found process;
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    } else return error.PingUnlisted;
    try std.testing.expect(std.mem.endsWith(u8, processes[0].line, "/c \"ping -n 30 127.0.0.1\""));
    try std.testing.expect(std.mem.find(u8, ping.line, "-n 30 127.0.0.1") != null);
    try std.testing.expect(ping.pid != processes[0].pid);
    for (processes) |process| try std.testing.expect(process.memory != 0);
}

const Job = struct {
    const windows = std.os.windows;
    extern "kernel32" fn CreateJobObjectW(security: ?*windows.SECURITY_ATTRIBUTES, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn AssignProcessToJobObject(job: windows.HANDLE, process: windows.HANDLE) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn TerminateJobObject(job: windows.HANDLE, code: windows.UINT) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn ResumeThread(thread: windows.HANDLE) callconv(.winapi) windows.DWORD;
};

test "a tree described says what it used, what of it ended processes did, and names each live one" {
    if (os != .linux and os != .macos) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    // A second's work by a process that has ended and been waited for, then a wait.
    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "/bin/sh -c '" ++ spin ++ "'; sleep 30; :" }, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);
    for (0..1200) |_| {
        const processes = try cpu_time.live(io, a, child.id.?);
        if (processes.len == 2 and std.mem.eql(u8, processes[1].line, "sleep 30")) break;
        try std.Io.sleep(io, .fromMilliseconds(25), .awake);
    }
    var text: std.Io.Writer.Allocating = .init(a);
    try cpu_time.describe(io, a, child.id.?, &text.writer);
    errdefer std.debug.print("{s}", .{text.written()});
    var lines = std.mem.tokenizeScalar(u8, text.written(), '\n');
    const whole = lines.next().?;
    var words = std.mem.tokenizeScalar(u8, whole["its processes used ".len..], ' ');
    const used = try std.fmt.parseFloat(f64, words.next().?);
    try std.testing.expect(used >= 0.9);
    const after = whole[std.mem.find(u8, whole, "CPU time, ").? + "CPU time, ".len ..];
    try std.testing.expect(try std.fmt.parseFloat(f64, after[0..std.mem.findScalar(u8, after, ' ').?]) >= 0.9);
    try std.testing.expect(std.mem.endsWith(u8, whole, " in ones that have ended; 2 run:"));
    try std.testing.expect(std.mem.startsWith(u8, lines.next().?, try a.print("  pid {d}, 0.", .{child.id.?})));
    const waiting = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, waiting, "  pid "));
    try std.testing.expect(std.mem.endsWith(u8, waiting, " MiB: sleep 30"));
    try std.testing.expectEqual(null, lines.next());
}

fn repeated(comptime byte: u8, comptime count: usize) *const [count]u8 {
    return comptime &@as([count]u8, @splat(byte));
}

test "a long command line is named by its start and its end, on one line" {
    var buffer: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    const start = "zig build-exe" ++ repeated('x', 187);
    const end = repeated('z', 84);
    try cpu_time.writeShort(&w, start ++ repeated('y', 900) ++ end ++ " --name\nchecks!!");
    try std.testing.expectEqualStrings(start ++ " ... " ++ end ++ " --name checks!!", w.buffered());
    w.end = 0;
    try cpu_time.writeShort(&w, "sleep 30");
    try std.testing.expectEqualStrings("sleep 30", w.buffered());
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
    var processes: []const cpu_time.Live = &.{};
    // The child may not have executed the sleep yet: read until it has, a few seconds at most.
    for (0..100) |_| {
        processes = try cpu_time.live(io, a, child.id.?);
        if (processes.len == 1 and std.mem.eql(u8, processes[0].line, "/bin/sleep 30")) break;
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    try std.testing.expectEqual(@as(usize, 1), processes.len);
    try std.testing.expectEqualStrings("/bin/sleep 30", processes[0].line);
}

test "a file whose stated size is 0 is read to its end, and one past the limit is refused" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const line = "maker\x00build\x00--zig-lib=/" ++ @as([400]u8, @splat('z')) ++ "\x00-j3\x00";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "cmdline", .data = line });
    // An Io that states every file's size as /proc states its own.
    var vtable = testing.io.vtable.*;
    vtable.fileStat = struct {
        fn stat(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            var stated = try testing.io.vtable.fileStat(userdata, file);
            stated.size = 0;
            return stated;
        }
    }.stat;
    const io: std.Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    const held = try cpu_time.starter.pseudo_file.read(io, tmp.dir, "cmdline", testing.allocator, line.len);
    defer testing.allocator.free(held);
    try testing.expectEqualStrings(line, held);
    try testing.expectError(error.StreamTooLong, cpu_time.starter.pseudo_file.read(io, tmp.dir, "cmdline", testing.allocator, line.len - 1));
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
    }) |case| try std.testing.expectEqual(case[1], cpu_time.starter.ofBuild(try cpu_time.starter.words(arena.allocator(), case[0]), 8));
}

test "a binary hands its tests to its share of the build's jobs at the desk, and in a hosted job to a worker per core" {
    const workers = cpu_time.starter.workers;
    for ([_]struct { binaries: usize, hosted: bool = false, jobs: ?u32, wanted: usize }{
        .{ .binaries = 1, .jobs = 2, .wanted = 2 },
        .{ .binaries = 1, .jobs = null, .wanted = 8 },
        .{ .binaries = 3, .jobs = null, .wanted = 2 },
        .{ .binaries = 3, .jobs = 2, .wanted = 1 },
        // More jobs than cores give no more workers than cores.
        .{ .binaries = 1, .jobs = 64, .wanted = 8 },
        .{ .binaries = 3, .hosted = true, .jobs = 1, .wanted = 8 },
    }) |case| try std.testing.expectEqual(case.wanted, workers(case.binaries, case.hosted, case.jobs, 8));
}
