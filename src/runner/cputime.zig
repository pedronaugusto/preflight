//! The CPU time a process and every process started under it have used: what a watchdog
//! (`watchdog.zig`) reads as a tree's progress. Each system's own reading, found by parent
//! links, so a process that makes a group or session of its own (a nested preflight run's
//! tests) still counts: Linux's `/proc`, macOS's libproc, the BSDs' process tables, Windows' job
//! accounting. Every target a package of the family names has its reading, and a target with
//! none fails to compile, by name. Std alone: compiled into every package's test binaries, as
//! the runner.
const std = @import("std");
const builtin = @import("builtin");
/// Linux's `/proc/<pid>/stat` parsed, which `cputime_test.zig` tests through this module.
pub const proc_stat = @import("proc_stat.zig");
/// What started this process, whose build's jobs the runner deals its tests by.
pub const starter = @import("parent.zig");
/// One process's `/proc/<pid>/stat` line read from a `/proc` the caller opened, null for a process
/// that ended since the listing: Linux's, which `cputime_test.zig` tests against a `/proc` of its own.
pub const proc_stat_line = Linux.statLine;
/// Every process of a `/proc` the caller opened, Linux's, which `cputime_test.zig` tests as the line.
pub const proc_processes = Linux.processes;

const os = builtin.target.os.tag;

/// What a tree is read by: its first process on POSIX, the job that holds it on Windows. The
/// runner's supervisor reads the tests' tree so, from outside it.
pub const Root = if (os == .windows) std.os.windows.HANDLE else std.posix.pid_t;

/// What a tree has had of the machine's processors, in nanoseconds.
pub const Reading = struct {
    /// CPU time used, the ended processes' their parents have waited for among it.
    cpu: u64,
    /// Time the live processes' threads were ready to run while every processor was another's:
    /// a busy machine's doing and not the tree's, which `cpu` alone reads as rest. A process that
    /// ends takes its own along. 0 where `tells_waiting` is false.
    waited: u64 = 0,
};

/// Whether this system counts the time a thread waits for a processor: Linux's run delay
/// (`/proc/<pid>/task/<tid>/schedstat`; a kernel built without it reads as none) and macOS's
/// runnable time. Windows and the BSDs say only what state a thread is in when asked.
pub const tells_waiting = os == .linux or os == .macos;

/// Nanoseconds of CPU time `root` and every process under it have used (`Reading.cpu`).
pub fn tree(io: std.Io, gpa: std.mem.Allocator, root: Root) !u64 {
    return (try read(io, gpa, root)).cpu;
}

/// What `root` and every process under it have had of the processors. A process that ends while
/// the tree is read is counted with its parent once that parent has waited for it.
pub fn read(io: std.Io, gpa: std.mem.Allocator, root: Root) !Reading {
    return switch (os) {
        .linux => Linux.tree(io, gpa, root),
        .macos => Darwin.tree(gpa, root),
        .windows => .{ .cpu = try Windows.tree(root) },
        .freebsd, .netbsd, .openbsd, .dragonfly => .{ .cpu = try Bsd.tree(gpa, root) },
        else => @compileError("preflight's watchdog has no reading of a process tree's CPU time on " ++ @tagName(os)),
    };
}

/// A live process of a tree: what it used itself, the ended children it has waited for not
/// among it, the memory it holds resident, and the command line it was started with.
pub const Live = struct { pid: u64, cpu: u64, memory: u64, line: []const u8 };

/// `root` and every live process whose parent links lead to it, the root first and each after its
/// parent; on Windows every live process of the job, the first started first. A process that ends
/// while the tree is read, or that is not this user's to read, is left out. What a run that says
/// nothing is waiting in (`describe`, and `bounded.zig`'s quiet line): Linux's `/proc`, macOS's
/// libproc and `KERN_PROCARGS2`, Windows' process list of the job; `error.Unsupported` on a system
/// with no such reading here. Allocates for an arena: nothing is freed apart.
pub fn live(io: std.Io, arena: std.mem.Allocator, root: Root) ![]const Live {
    return switch (os) {
        .linux => Linux.live(io, arena, root),
        .macos => Darwin.live(arena, root),
        .windows => Windows.live(arena, root),
        else => error.Unsupported,
    };
}

/// The most processes `describe` names.
pub const described = 24;

/// Says what `root`'s tree has used and is made of, a line for the whole and one for each live
/// process: what a test that runs on is waiting in. The whole's names the time of processes that
/// have ended apart, so the lines of the live ones account for the rest. A process the reading
/// misses is one line less; a reading that fails is said in its place.
pub fn describe(io: std.Io, arena: std.mem.Allocator, root: Root, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const used = tree(io, arena, root) catch |err| return w.print("its processes' CPU time is unread ({t})\n", .{err});
    const processes = live(io, arena, root) catch |err| return w.print("its processes used {d:.1} s of CPU time; which run is unread ({t})\n", .{ inSeconds(used), err });
    var own: u64 = 0;
    for (processes) |process| own +|= process.cpu;
    try w.print("its processes used {d:.1} s of CPU time, {d:.1} s of it in ones that have ended; {d} run:\n", .{ inSeconds(used), inSeconds(used -| own), processes.len });
    for (processes[0..@min(processes.len, described)]) |process| {
        try w.print("  pid {d}, {d:.1} s, {d} MiB: ", .{ process.pid, inSeconds(process.cpu), process.memory / (1024 * 1024) });
        try writeShort(w, process.line);
        try w.writeByte('\n');
    }
    if (processes.len > described) try w.print("  and {d} more\n", .{processes.len - described});
}

fn inSeconds(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

/// A command line as a line of a log names it: whole where it is short, else its start and its
/// end, since a compile's begins with its root and ends with its name. A line break in it is a space.
pub fn writeShort(w: *std.Io.Writer, line: []const u8) std.Io.Writer.Error!void {
    const start = 200;
    const end = 100;
    if (line.len <= start + end) return writeOnOneLine(w, line);
    try writeOnOneLine(w, line[0..start]);
    try w.writeAll(" ... ");
    try writeOnOneLine(w, line[line.len - end ..]);
}

fn writeOnOneLine(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |byte| try w.writeByte(if (byte == '\n' or byte == '\r') ' ' else byte);
}

/// A command line as the system keeps it, its words split by NULs, joined by spaces; empty
/// where it keeps none (a process that is ending).
pub fn joined(gpa: std.mem.Allocator, words: []const u8) ![]const u8 {
    const text = try gpa.dupe(u8, std.mem.trimEnd(u8, words, "\x00"));
    std.mem.replaceScalar(u8, text, 0, ' ');
    return text;
}

/// The words processes were started with, macOS's by `KERN_PROCARGS2`: what `live` reads
/// there, and what the runner names a process that holds the tests' output by.
pub const Arguments = struct {
    /// As long as the system's longest arguments and environment (`kern.argmax`), as `ps` reads
    /// them: a process's arguments are copied with its environment, and into less room than the
    /// two take goes their end, which is the environment's, with nothing said of it.
    room: []u8,

    pub fn init(gpa: std.mem.Allocator) !Arguments {
        var mib = [_]c_int{ std.c.CTL.KERN, std.c.KERN.ARGMAX };
        var argmax: c_int = 0;
        var size: usize = @sizeOf(c_int);
        if (std.c.sysctl(&mib, mib.len, &argmax, &size, null, 0) != 0 or argmax <= 0) return error.ArgumentsUnsized;
        return .{ .room = try gpa.alloc(u8, @intCast(argmax)) };
    }

    pub fn deinit(held: Arguments, gpa: std.mem.Allocator) void {
        gpa.free(held.room);
    }

    /// `pid`'s words, each ending in a NUL, in the room until the next are read. The system
    /// writes their count, the executable's path, NULs to align, then the words. Null for a
    /// process that ended or is not this user's to read.
    pub fn words(held: Arguments, pid: std.posix.pid_t) ?[]u8 {
        var mib = [_]c_int{ std.c.CTL.KERN, std.c.KERN.PROCARGS2, pid };
        var size: usize = held.room.len;
        if (std.c.sysctl(&mib, mib.len, held.room.ptr, &size, null, 0) != 0 or size < @sizeOf(c_int)) return null;
        const text = held.room[0..size];
        const count: usize = @intCast(@max(0, std.mem.readInt(c_int, text[0..@sizeOf(c_int)], builtin.target.cpu.arch.endian())));
        var at = std.mem.findScalarPos(u8, text, @sizeOf(c_int), 0) orelse return null;
        while (at < text.len and text[at] == 0) at += 1;
        const start = at;
        var seen: usize = 0;
        while (at < text.len and seen < count) : (at += 1) {
            if (text[at] == 0) seen += 1;
        }
        return text[start..at];
    }
};

/// One process of a system's table: its parent, the CPU time it and the children it has waited
/// for have used, and, where `live` reads them, its own part of that time and its resident memory.
const Process = struct { pid: std.posix.pid_t, parent: std.posix.pid_t, ns: u64, own: u64 = 0, memory: u64 = 0 };

/// What `root` and every process whose parent links lead to it have used, of `table`.
fn sum(gpa: std.mem.Allocator, table: []const Process, root: std.posix.pid_t) !u64 {
    const taken = try under(gpa, table, root);
    defer gpa.free(taken);
    var total: u64 = 0;
    for (table, taken) |process, is| if (is) {
        total +|= process.ns;
    };
    return total;
}

/// Which processes of `table` are `root` or have parent links that lead to it.
fn under(gpa: std.mem.Allocator, table: []const Process, root: std.posix.pid_t) ![]bool {
    var members: std.AutoHashMapUnmanaged(std.posix.pid_t, void) = .empty;
    defer members.deinit(gpa);
    try members.put(gpa, root, {});
    const taken = try gpa.alloc(bool, table.len);
    errdefer gpa.free(taken);
    @memset(taken, false);
    // One pass per generation: a process is taken once its parent is.
    var grew = true;
    while (grew) {
        grew = false;
        for (table, taken) |process, *is| {
            if (is.* or !(process.pid == root or members.contains(process.parent))) continue;
            is.* = true;
            grew = true;
            try members.put(gpa, process.pid, {});
        }
    }
    return taken;
}

const Linux = struct {
    const getauxval = if (builtin.link_libc) std.c.getauxval else std.os.linux.getauxval;

    fn tree(io: std.Io, gpa: std.mem.Allocator, root: Root) !Reading {
        const hz = getauxval(std.elf.AT.CLKTCK);
        if (hz == 0) return error.ClockTicksUnknown;
        var proc = try std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true });
        defer proc.close(io);
        const table = try processes(io, gpa, proc, root, hz);
        defer gpa.free(table);
        const taken = try under(gpa, table, root);
        defer gpa.free(taken);
        var reading: Reading = .{ .cpu = 0 };
        for (table, taken) |process, is| if (is) {
            reading.cpu +|= process.ns;
            reading.waited +|= try waited(io, proc, process.pid);
        };
        return reading;
    }

    /// Every process `proc` lists, its CPU time from ticks of which a second has `hz`. One that
    /// ended since the listing is left out: what it used is its parent's once waited for. So is
    /// one that is not this user's to read, as on macOS: a `/proc` mounted `hidepid=1`, or a
    /// security policy, lists every user's processes and refuses their files, and which of them
    /// are the tree's is known only once all are read. `root` itself refused is a reading that
    /// failed.
    fn processes(io: std.Io, gpa: std.mem.Allocator, proc: std.Io.Dir, root: std.posix.pid_t, hz: usize) ![]Process {
        var table: std.ArrayList(Process) = .empty;
        errdefer table.deinit(gpa);
        var entries = proc.iterate();
        var buffer: [1024]u8 = undefined;
        while (try entries.next(io)) |entry| {
            // A process's directory is its number; the others (self, net) are the kernel's.
            if (entry.name.len == 0 or std.mem.findNone(u8, entry.name, "0123456789") != null) continue;
            const pid = std.fmt.parseInt(std.posix.pid_t, entry.name, 10) catch return error.ProcessNumberUnread;
            const line = (statLine(io, proc, entry.name, &buffer) catch |err| switch (err) {
                error.AccessDenied, error.PermissionDenied => if (pid == root) return err else continue,
                else => return err,
            }) orelse continue;
            const stat = proc_stat.cpuTicks(line) orelse return error.ProcessStatUnread;
            const parent = std.math.cast(std.posix.pid_t, stat.parent) orelse return error.ProcessStatUnread;
            try table.append(gpa, .{ .pid = pid, .parent = parent, .ns = stat.ticks *| (std.time.ns_per_s / hz), .own = stat.own *| (std.time.ns_per_s / hz), .memory = stat.pages *| std.heap.pageSize() });
        }
        return table.toOwnedSlice(gpa);
    }

    /// The run delay of `pid`'s threads together: a process's own `schedstat` is its first
    /// thread's alone. What cannot be read (a thread that ended, a kernel that keeps none) counts
    /// as none: waiting only ever lengthens a watch's patience, and the CPU time stands without it.
    fn waited(io: std.Io, proc: std.Io.Dir, pid: std.posix.pid_t) (std.Io.Cancelable || std.mem.PrintError)!u64 {
        var path: [32]u8 = undefined;
        var threads = proc.openDir(io, try std.mem.print(&path, "{d}/task", .{pid}), .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return 0,
        };
        defer threads.close(io);
        var total: u64 = 0;
        var entries = threads.iterate();
        while (entries.next(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return total,
        }) |entry| {
            total +|= threadDelay(io, threads, entry.name) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
        }
        return total;
    }

    fn threadDelay(io: std.Io, threads: std.Io.Dir, thread: []const u8) !u64 {
        var path: [32]u8 = undefined;
        const file = try threads.openFile(io, try std.mem.print(&path, "{s}/schedstat", .{thread}), .{});
        defer file.close(io);
        var text: [96]u8 = undefined;
        return switch (readAll(file, &text)) {
            .read => |n| proc_stat.runDelay(text[0..n]) orelse error.ScheduleUnread,
            .failed => error.ScheduleUnread,
        };
    }

    fn live(io: std.Io, arena: std.mem.Allocator, root: Root) ![]const Live {
        const hz = getauxval(std.elf.AT.CLKTCK);
        if (hz == 0) return error.ClockTicksUnknown;
        var proc = try std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true });
        defer proc.close(io);
        const table = try processes(io, arena, proc, root, hz);
        // The root first, then each generation as its parent is taken.
        var members: std.ArrayList(Process) = .empty;
        for (table) |process| if (process.pid == root) try members.append(arena, process);
        var next: usize = 0;
        while (next < members.items.len) : (next += 1) {
            for (table) |process| if (process.parent == members.items[next].pid and process.pid != root) try members.append(arena, process);
        }
        var lines: std.ArrayList(Live) = .empty;
        var text: [4096]u8 = undefined;
        for (members.items) |process| {
            var path: [32]u8 = undefined;
            var number: [16]u8 = undefined;
            const name = try std.mem.print(&number, "{d}", .{process.pid});
            // One that ended since the listing, or while it is read, has no command line to name.
            const file = proc.openFile(io, try std.mem.print(&path, "{s}/cmdline", .{name}), .{}) catch |err| {
                if (try ended(io, proc, name)) continue;
                return err;
            };
            defer file.close(io);
            const n = switch (readAll(file, &text)) {
                .read => |n| n,
                .failed => |e| {
                    if (try ended(io, proc, name)) continue;
                    return unread(e);
                },
            };
            const line = try joined(arena, text[0..n]);
            if (line.len != 0) try lines.append(arena, .{ .pid = @intCast(process.pid), .cpu = process.own, .memory = process.memory, .line = line }); // safe: a listed process's number is positive
        }
        return lines.toOwnedSlice(arena);
    }

    /// The `/proc/<pid>/stat` line of the process `name` names, or null for one that ended
    /// since the listing. A process ends between the listing and the read in more ways than one
    /// errno says: procfs answers the open with ENOENT (Zig's FileNotFound), or with ENOTDIR
    /// once the entry being torn down is no directory (conduit's nightly run on the
    /// riscv64 kernel), or, once the file is open, the read with ESRCH,
    /// which Zig's reader takes for an unexpected errno. So a failed open or read
    /// is asked again of the listing: a process whose `/proc/<pid>` is gone, or no longer a
    /// directory, has ended, whatever the errno; one still there is a reading that failed. The
    /// read is the system's own here, its errno read. Only Linux has the `/proc` it is given, but
    /// it reads any directory laid out as one, so its tests run on every POSIX host.
    fn statLine(io: std.Io, proc: std.Io.Dir, name: []const u8, buffer: []u8) !?[]const u8 {
        var path: [32]u8 = undefined;
        const file = proc.openFile(io, try std.mem.print(&path, "{s}/stat", .{name}), .{}) catch |err| {
            if (try ended(io, proc, name)) return null;
            return err;
        };
        defer file.close(io);
        switch (readAll(file, buffer)) {
            .read => |n| return buffer[0..n],
            .failed => |e| {
                if (try ended(io, proc, name)) return null;
                return unread(e);
            },
        }
    }

    /// Fills `buffer` from `file` by the system's own read: how much it holds, or the errno the read
    /// ended with, of which Zig's reader prints a trace where it is one it does not expect.
    fn readAll(file: std.Io.File, buffer: []u8) union(enum) { read: usize, failed: std.posix.E } {
        var filled: usize = 0;
        while (filled < buffer.len) {
            const count = std.posix.system.read(file.handle, buffer[filled..].ptr, buffer.len - filled);
            switch (std.posix.system.errno(count)) {
                .SUCCESS => if (count == 0) break else {
                    filled += @intCast(count); // safe: a successful read returns the bytes it read
                },
                .INTR => continue,
                else => |e| return .{ .failed = e },
            }
        }
        return .{ .read = filled };
    }

    /// The error of a read that ended with `e` of a process still there.
    fn unread(e: std.posix.E) error{ IsDir, AccessDenied, PermissionDenied, Unexpected } {
        return switch (e) {
            .ISDIR => error.IsDir,
            .ACCES => error.AccessDenied,
            .PERM => error.PermissionDenied,
            else => std.posix.unexpectedErrno(e),
        };
    }

    /// Whether the process `name` names has ended: its `/proc` entry gone, or no directory.
    fn ended(io: std.Io, proc: std.Io.Dir, name: []const u8) !bool {
        const stat = proc.statFile(io, name, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return true,
            else => |e| return e,
        };
        return stat.kind != .directory;
    }
};

/// libproc: each process's children by `proc_listpids`, and what it and its waited-for
/// children used by `proc_pid_rusage`, in the Mach timebase's units.
const Darwin = struct {
    const ppid_only = 6; // PROC_PPID_ONLY
    const rusage_info_v4 = 4; // RUSAGE_INFO_V4
    /// `struct rusage_info_v4`.
    const RusageInfo = extern struct {
        uuid: [16]u8,
        user_time: u64,
        system_time: u64,
        pkg_idle_wkups: u64,
        interrupt_wkups: u64,
        pageins: u64,
        wired_size: u64,
        resident_size: u64,
        phys_footprint: u64,
        proc_start_abstime: u64,
        proc_exit_abstime: u64,
        child_user_time: u64,
        child_system_time: u64,
        child_pkg_idle_wkups: u64,
        child_interrupt_wkups: u64,
        child_pageins: u64,
        child_elapsed_abstime: u64,
        _0: [18]u64,
        /// How long its threads were running or ready to run.
        runnable_time: u64,
    };
    comptime {
        std.debug.assert(@sizeOf(RusageInfo) == 296);
        std.debug.assert(@offsetOf(RusageInfo, "runnable_time") == 288);
    }
    extern "c" fn proc_listpids(kind: u32, info: u32, buffer: ?*anyopaque, size: c_int) c_int;
    extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *RusageInfo) c_int;

    fn live(arena: std.mem.Allocator, root: Root) ![]const Live {
        const timebase = try readTimebase();
        var lines: std.ArrayList(Live) = .empty;
        var pending: std.ArrayList(std.posix.pid_t) = .empty;
        try pending.append(arena, root);
        var children: std.ArrayList(c_int) = .empty;
        try children.resize(arena, 64);
        const held: Arguments = try .init(arena);
        // The root first, then each generation as its parent is taken.
        var next: usize = 0;
        while (next < pending.items.len) : (next += 1) {
            const pid = pending.items[next];
            var info: RusageInfo = undefined;
            // One that ended, or is not this user's to read, is named by neither.
            if (held.words(pid)) |words| if (proc_pid_rusage(pid, rusage_info_v4, &info) == 0) {
                const line = try joined(arena, words);
                if (line.len != 0) try lines.append(arena, .{ .pid = @intCast(pid), .cpu = nanoseconds(@as(u128, info.user_time) + info.system_time, timebase), .memory = info.resident_size, .line = line }); // safe: a listed process's number is positive
            };
            try addChildren(arena, pid, &children, &pending);
        }
        return lines.toOwnedSlice(arena);
    }

    fn readTimebase() !std.c.mach_timebase_info_data {
        var timebase: std.c.mach_timebase_info_data = undefined;
        if (std.c.mach_timebase_info(&timebase) != 0 or timebase.denom == 0) return error.TimebaseUnread;
        return timebase;
    }

    /// Appends the children of `pid` to `pending`, listed through `children`.
    fn addChildren(gpa: std.mem.Allocator, pid: std.posix.pid_t, children: *std.ArrayList(c_int), pending: *std.ArrayList(std.posix.pid_t)) !void {
        while (true) {
            const room: c_int = @intCast(children.items.len * @sizeOf(c_int));
            const bytes = proc_listpids(ppid_only, @bitCast(pid), children.items.ptr, room);
            if (bytes < 0) return error.ChildrenUnlisted;
            const listed: usize = @intCast(@divTrunc(bytes, @sizeOf(c_int)));
            // A full buffer may have cut the list: list again into a larger one.
            if (listed >= children.items.len) {
                try children.resize(gpa, children.items.len * 2);
                continue;
            }
            for (children.items[0..listed]) |child| if (child > 0) try pending.append(gpa, child);
            return;
        }
    }

    fn tree(gpa: std.mem.Allocator, root: Root) !Reading {
        const timebase = try readTimebase();
        var pending: std.ArrayList(std.posix.pid_t) = .empty;
        defer pending.deinit(gpa);
        try pending.append(gpa, root);
        var children: std.ArrayList(c_int) = .empty;
        defer children.deinit(gpa);
        try children.resize(gpa, 64);
        var ticks: u128 = 0;
        var waited: u128 = 0;
        while (pending.pop()) |pid| {
            var info: RusageInfo = undefined;
            if (proc_pid_rusage(pid, rusage_info_v4, &info) == 0) {
                const own = @as(u128, info.user_time) + info.system_time;
                ticks +|= own + info.child_user_time + info.child_system_time;
                waited +|= info.runnable_time -| own;
            } else switch (std.posix.errno(-1)) {
                // It ended since its parent listed it: its parent counts it once it has waited.
                .SRCH => continue,
                // Alive, and not this user's to read: a setuid program a test started (/usr/bin/top,
                // /bin/ps). Its own time is left out; its children are still the tree's. The
                // reading failed whole, and the watchdog ended the test as TreeUnread.
                .PERM => {},
                else => return error.RusageUnread,
            }
            try addChildren(gpa, pid, &children, &pending);
        }
        return .{ .cpu = nanoseconds(ticks, timebase), .waited = nanoseconds(waited, timebase) };
    }

    fn nanoseconds(ticks: u128, timebase: std.c.mach_timebase_info_data) u64 {
        return std.math.cast(u64, ticks * timebase.numer / timebase.denom) orelse std.math.maxInt(u64);
    }
};

/// The job's accounting: every process that was ever in it, those in jobs nested in it among
/// them, in units of 100 ns; and the job's list of its live processes, theirs among it too.
const Windows = struct {
    const windows = std.os.windows;
    const basic_accounting: c_int = 1; // JobObjectBasicAccountingInformation
    /// `JOBOBJECT_BASIC_ACCOUNTING_INFORMATION`.
    const Accounting = extern struct {
        total_user_time: i64,
        total_kernel_time: i64,
        this_period_total_user_time: i64,
        this_period_total_kernel_time: i64,
        total_page_fault_count: u32,
        total_processes: u32,
        active_processes: u32,
        total_terminated_processes: u32,
    };
    extern "kernel32" fn QueryInformationJobObject(job: std.os.windows.HANDLE, class: c_int, information: *anyopaque, length: std.os.windows.DWORD, returned: ?*std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL;

    fn tree(job: Root) !u64 {
        var accounting: Accounting = undefined;
        if (QueryInformationJobObject(job, basic_accounting, &accounting, @sizeOf(Accounting), null) == .FALSE) return error.JobUnread;
        const units = std.math.cast(u64, accounting.total_user_time +| accounting.total_kernel_time) orelse return error.JobUnread;
        return units *| 100;
    }

    const process_id_list: c_int = 3; // JobObjectBasicProcessIdList
    /// `JOBOBJECT_BASIC_PROCESS_ID_LIST`'s two counts, before the numbers.
    const Listed = extern struct { assigned: u32, listed: u32 };
    const query_limited_information: windows.DWORD = 0x1000; // PROCESS_QUERY_LIMITED_INFORMATION
    extern "kernel32" fn OpenProcess(access: windows.DWORD, inherit: windows.BOOL, pid: windows.DWORD) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn IsProcessInJob(process: windows.HANDLE, job: ?windows.HANDLE, result: *windows.BOOL) callconv(.winapi) windows.BOOL;

    /// The numbers of the job's live processes.
    fn processIds(arena: std.mem.Allocator, job: Root) ![]const usize {
        var most: usize = 64;
        while (most <= 64 * 1024) : (most *= 2) {
            const room = try arena.alignedAlloc(u8, .of(usize), @sizeOf(Listed) + most * @sizeOf(usize));
            const counts: *const Listed = @ptrCast(room.ptr);
            // A list longer than the room fails, or says that it lists fewer than the job holds.
            if (QueryInformationJobObject(job, process_id_list, room.ptr, @intCast(room.len), null) == .FALSE) {
                if (windows.GetLastError() == .MORE_DATA) continue;
                return error.JobUnlisted;
            }
            if (counts.listed < counts.assigned) continue;
            const ids: []const usize = @alignCast(std.mem.bytesAsSlice(usize, room[@sizeOf(Listed)..]));
            return ids[0..@min(counts.listed, most)];
        }
        return error.JobUnlisted;
    }

    fn live(arena: std.mem.Allocator, job: Root) ![]const Live {
        const Started = struct {
            at: i64,
            process: Live,

            fn before(_: void, a: @This(), b: @This()) bool {
                return a.at < b.at;
            }
        };
        var found: std.ArrayList(Started) = .empty;
        for (try processIds(arena, job)) |id| {
            // One that ended since the listing cannot be opened, or its number is another's by now,
            // a process outside the job.
            const process = OpenProcess(query_limited_information, .FALSE, std.math.cast(windows.DWORD, id) orelse continue) orelse continue;
            defer windows.CloseHandle(process);
            var member: windows.BOOL = .FALSE;
            if (IsProcessInJob(process, job, &member) == .FALSE or member == .FALSE) continue;
            var times: windows.KERNEL_USER_TIMES = undefined;
            if (windows.ntdll.NtQueryInformationProcess(process, .Times, &times, @sizeOf(windows.KERNEL_USER_TIMES), null) != .SUCCESS) continue;
            var memory: windows.PROCESS.VM_COUNTERS = undefined;
            if (windows.ntdll.NtQueryInformationProcess(process, .VmCounters, &memory, @sizeOf(windows.PROCESS.VM_COUNTERS), null) != .SUCCESS) continue;
            const line = try commandLine(arena, process) orelse continue;
            const units = std.math.cast(u64, times.UserTime +| times.KernelTime) orelse continue;
            try found.append(arena, .{ .at = times.CreationTime, .process = .{ .pid = id, .cpu = units *| 100, .memory = memory.WorkingSetSize, .line = line } });
        }
        std.mem.sort(Started, found.items, {}, Started.before);
        const processes = try arena.alloc(Live, found.items.len);
        for (found.items, processes) |each, *process| process.* = each.process;
        return processes;
    }

    /// The command line a process was started with, as the system keeps it, a `UNICODE_STRING` and
    /// its text after it; null for a process that is ending, which has none.
    fn commandLine(arena: std.mem.Allocator, process: windows.HANDLE) !?[]const u8 {
        // As long as a `UNICODE_STRING` holds.
        const room = try arena.alignedAlloc(u8, .of(windows.UNICODE_STRING), @sizeOf(windows.UNICODE_STRING) + std.math.maxInt(u16) + 1);
        if (windows.ntdll.NtQueryInformationProcess(process, .CommandLineInformation, room.ptr, @intCast(room.len), null) != .SUCCESS) return null;
        const text: *const windows.UNICODE_STRING = @ptrCast(room.ptr);
        if (text.isEmpty()) return null;
        return try std.unicode.wtf16LeToWtf8Alloc(arena, text.slice());
    }
};

/// The BSDs' process tables, one record per process, by `sysctl`: each layout written from the
/// system's own header (`sys/user.h`, `sys/sysctl.h`, `sys/kinfo.h`), its size asserted against
/// the header's, so a layout that drifts fails to compile.
const Bsd = struct {
    fn tree(gpa: std.mem.Allocator, root: Root) !u64 {
        const Record = Layout.Record;
        var mib = Layout.mib;
        var buffer: []align(@alignOf(Record)) u8 = &.{};
        defer gpa.free(buffer);
        // The table grows between the sizing and the read: read again into a larger buffer.
        const records = for (0..8) |_| {
            var size: usize = 0;
            if (std.c.sysctl(&mib, mib.len, null, &size, null, 0) != 0) return error.ProcessTableUnread;
            size += size / 4 + @sizeOf(Record);
            gpa.free(buffer);
            buffer = &.{};
            buffer = try gpa.alignedAlloc(u8, .of(Record), size);
            Layout.count(&mib, size);
            if (std.c.sysctl(&mib, mib.len, buffer.ptr, &size, null, 0) == 0) break std.mem.bytesAsSlice(Record, buffer[0 .. size - size % @sizeOf(Record)]);
            switch (std.posix.errno(-1)) {
                .NOMEM => continue,
                else => return error.ProcessTableUnread,
            }
        } else return error.ProcessTableUnread;
        const table = try gpa.alloc(Process, records.len);
        defer gpa.free(table);
        for (records, table) |*record, *process| process.* = try Layout.process(record);
        return sum(gpa, table, root);
    }

    const Layout = switch (os) {
        .freebsd => FreeBsd,
        .netbsd => NetBsd,
        .openbsd => OpenBsd,
        .dragonfly => DragonFly,
        else => void,
    };

    fn ns(seconds: anytype, microseconds: anytype) u64 {
        const s = std.math.cast(u64, seconds) orelse 0;
        const us = std.math.cast(u64, microseconds) orelse 0;
        return s *| std.time.ns_per_s +| us *| std.time.ns_per_us;
    }

    const Timeval = extern struct { sec: i64, usec: i64 };

    /// `struct rusage`: its two times, then fourteen longs.
    const Rusage = extern struct { utime: Timeval, stime: Timeval, rest: [14]i64 };

    /// FreeBSD's `struct kinfo_proc` (`sys/user.h`), by `KERN_PROC_PROC`: a record per process,
    /// not per thread.
    const FreeBsd = struct {
        const mib = [_]c_int{ 1, 14, 8 }; // CTL_KERN, KERN_PROC, KERN_PROC_PROC
        /// `KINFO_PROC_SIZE` of `machine/proc.h`: 1088 on every 64-bit target.
        const kinfo_proc_size = if (@sizeOf(usize) == 8) 1088 else @compileError("preflight's watchdog reads FreeBSD's process table on 64-bit targets alone");
        const Record = extern struct {
            structsize: c_int,
            _0: [68]u8,
            pid: i32,
            ppid: i32,
            _1: [248]u8,
            /// Microseconds the process has run.
            runtime: u64,
            _2: [272]u8,
            rusage: Rusage,
            /// What the children it has waited for used.
            rusage_ch: Rusage,
            _3: [192]u8,
        };
        comptime {
            std.debug.assert(@sizeOf(Record) == kinfo_proc_size);
            std.debug.assert(@offsetOf(Record, "pid") == 72);
            std.debug.assert(@offsetOf(Record, "ppid") == 76);
            std.debug.assert(@offsetOf(Record, "runtime") == 328);
            std.debug.assert(@offsetOf(Record, "rusage") == 608);
            std.debug.assert(@offsetOf(Record, "rusage_ch") == 752);
            std.debug.assert(@sizeOf(Rusage) == 144);
        }

        fn count(_: *[mib.len]c_int, _: usize) void {}

        fn process(record: *const Record) !Process {
            if (record.structsize != @sizeOf(Record)) return error.ProcessRecordUnread;
            const child = record.rusage_ch;
            return .{
                .pid = record.pid,
                .parent = record.ppid,
                .ns = record.runtime *| std.time.ns_per_us +| ns(child.utime.sec, child.utime.usec) +| ns(child.stime.sec, child.stime.usec),
            };
        }
    };

    /// The times NetBSD's and OpenBSD's records carry, each seconds and microseconds of 32 bits:
    /// the process's user and system time, valid while it lives (`p_uvalid`), and what the
    /// children it has waited for used, user and system together.
    const Times = extern struct {
        user_sec: u32,
        user_usec: u32,
        system_sec: u32,
        system_usec: u32,
    };

    /// A NetBSD or OpenBSD record's process: the record's size is fixed by its header on every
    /// architecture, and the call names the size and how many records fit (`count`).
    fn fixedRecord(record: anytype) Process {
        const alive: u64 = if (record.uvalid != 0) ns(record.times.user_sec, record.times.user_usec) +| ns(record.times.system_sec, record.times.system_usec) else 0;
        return .{ .pid = record.pid, .parent = record.ppid, .ns = alive +| ns(record.children_sec, record.children_usec) };
    }

    /// NetBSD's `struct kinfo_proc2` (`sys/sysctl.h`), by `KERN_PROC2` and `KERN_PROC_ALL`: a
    /// record per process, the same on every architecture.
    const NetBsd = struct {
        /// CTL_KERN, KERN_PROC2, KERN_PROC_ALL, its argument, the record's size, how many fit.
        const mib = [_]c_int{ 1, 47, 0, 0, @sizeOf(Record), std.math.maxInt(c_int) };
        const Record = extern struct {
            _0: [116]u8,
            pid: i32,
            ppid: i32,
            _1: [324]u8,
            uvalid: u32,
            _2: [12]u8,
            times: Times,
            _3: [112]u8,
            children_sec: u32,
            children_usec: u32,
            _4: [80]u8,
        };
        comptime {
            std.debug.assert(@sizeOf(Record) == 680);
            std.debug.assert(@offsetOf(Record, "pid") == 116);
            std.debug.assert(@offsetOf(Record, "ppid") == 120);
            std.debug.assert(@offsetOf(Record, "uvalid") == 448);
            std.debug.assert(@offsetOf(Record, "times") == 464);
            std.debug.assert(@offsetOf(Record, "children_sec") == 592);
        }

        fn count(given: *[mib.len]c_int, size: usize) void {
            given[5] = std.math.cast(c_int, size / @sizeOf(Record)) orelse std.math.maxInt(c_int);
        }

        fn process(record: *const Record) !Process {
            return fixedRecord(record);
        }
    };

    /// OpenBSD's `struct kinfo_proc` (`sys/sysctl.h`), by `KERN_PROC` and `KERN_PROC_ALL`: a
    /// record per process (its threads only with `KERN_PROC_SHOW_THREADS`), the same on every
    /// architecture.
    const OpenBsd = struct {
        /// CTL_KERN, KERN_PROC, KERN_PROC_ALL, its argument, the record's size, how many fit.
        const mib = [_]c_int{ 1, 66, 0, 0, @sizeOf(Record), std.math.maxInt(c_int) };
        const Record = extern struct {
            _0: [108]u8,
            pid: i32,
            ppid: i32,
            _1: [284]u8,
            uvalid: u32,
            _2: [16]u8,
            times: Times,
            _3: [116]u8,
            children_sec: u32,
            children_usec: u32,
            _4: [88]u8,
        };
        comptime {
            std.debug.assert(@sizeOf(Record) == 648);
            std.debug.assert(@offsetOf(Record, "pid") == 108);
            std.debug.assert(@offsetOf(Record, "ppid") == 112);
            std.debug.assert(@offsetOf(Record, "uvalid") == 400);
            std.debug.assert(@offsetOf(Record, "times") == 420);
            std.debug.assert(@offsetOf(Record, "children_sec") == 552);
        }

        fn count(given: *[mib.len]c_int, size: usize) void {
            given[5] = std.math.cast(c_int, size / @sizeOf(Record)) orelse std.math.maxInt(c_int);
        }

        fn process(record: *const Record) !Process {
            return fixedRecord(record);
        }
    };

    /// DragonFly's `struct kinfo_proc` (`sys/kinfo.h`), by `KERN_PROC_ALL`: a record per process,
    /// its threads summed into `kp_lwp` (`sysctl_out_proc` without `KERN_PROC_FLAG_LWP`). A live
    /// process's time is its threads' statclock time in microseconds (`kl_uticks`, `kl_sticks`):
    /// `kp_ru` holds only threads that have exited.
    const DragonFly = struct {
        const mib = [_]c_int{ 1, 14, 0 }; // CTL_KERN, KERN_PROC, KERN_PROC_ALL
        const Lwp = extern struct {
            _0: [40]u8,
            uticks: u64,
            sticks: u64,
            _1: [256]u8,
        };
        const Record = extern struct {
            _0: [220]u8,
            pid: i32,
            ppid: i32,
            _1: [284]u8,
            /// What the children it has waited for used.
            cru: Rusage,
            _2: [8]u8,
            lwp: Lwp,
            _3: [72]u8,
        };
        comptime {
            if (@sizeOf(usize) != 8) @compileError("preflight's watchdog reads DragonFly's process table on 64-bit targets alone");
            std.debug.assert(@sizeOf(Record) == 1048);
            std.debug.assert(@sizeOf(Lwp) == 312);
            std.debug.assert(@offsetOf(Record, "pid") == 220);
            std.debug.assert(@offsetOf(Record, "ppid") == 224);
            std.debug.assert(@offsetOf(Record, "cru") == 512);
            std.debug.assert(@offsetOf(Record, "lwp") == 664);
            std.debug.assert(@offsetOf(Lwp, "uticks") == 40);
            std.debug.assert(@offsetOf(Lwp, "sticks") == 48);
        }

        fn count(_: *[mib.len]c_int, _: usize) void {}

        fn process(record: *const Record) !Process {
            const child = record.cru;
            return .{
                .pid = record.pid,
                .parent = record.ppid,
                .ns = (record.lwp.uticks +| record.lwp.sticks) *| std.time.ns_per_us +| ns(child.utime.sec, child.utime.usec) +| ns(child.stime.sec, child.stime.usec),
            };
        }
    };
};
