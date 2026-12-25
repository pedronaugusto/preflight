//! The `-j` of the build this process is a run of. Zig keeps it in the program that runs a build's
//! steps, its Maker, and tells neither the build script nor a run: it is read from the Maker's
//! command line, which the system keeps. The two programs a run of preflight's starts with ask
//! here, `bound.zig` and `main.zig`, and hand it on as `PREFLIGHT_JOBS` (`jobs.zig`). Std alone,
//! as the test runner.
const std = @import("std");
const builtin = @import("builtin");
const jobs = @import("jobs.zig");
const cpu_time = @import("runner/cputime.zig");

/// The longest command line read: Linux's largest, on a stack of its usual 8 MiB.
const longest = 2 * 1024 * 1024;

/// The jobs a build this process starts, or anything it runs starts, runs at once: the fewer of
/// what `environ` names (`PREFLIGHT_JOBS`) and the `-j` of the build that runs this process. Null
/// is Zig's own default. `a` is an arena.
pub fn given(io: std.Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map) error{ InvalidJobs, OutOfMemory }!?u32 {
    const named = try jobs.from(environ);
    const cpus = std.Thread.getCpuCount() catch std.math.maxInt(u32);
    return jobs.fewer(named, jobs.ofBuild(try parent(io, a) orelse &.{}, cpus));
}

/// The words the process that started this one was started with. Null where the system has no such
/// reading here (NetBSD, OpenBSD, DragonFly), or does not give it: a parent that ended, or
/// another user's.
fn parent(io: std.Io, a: std.mem.Allocator) error{OutOfMemory}!?[]const []const u8 {
    switch (builtin.target.os.tag) {
        .linux => {
            var path: [32]u8 = undefined;
            const name = std.mem.print(&path, "/proc/{d}/cmdline", .{std.posix.getppid()}) catch unreachable; // safe: a process's number has ten digits at most
            const text = std.Io.Dir.cwd().readFileAlloc(io, name, a, .limited(longest)) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => return null,
            };
            return try jobs.words(a, text);
        },
        .macos => {
            const held = cpu_time.Arguments.init(a) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.ArgumentsUnsized => return null,
            };
            return try jobs.words(a, held.words(std.posix.getppid()) orelse return null);
        },
        .freebsd => {
            const mib = [_]c_int{ 1, 14, 7, std.c.getppid() }; // CTL_KERN, KERN_PROC, KERN_PROC_ARGS
            const text = try a.alloc(u8, longest);
            var size: usize = text.len;
            if (std.c.sysctl(&mib, mib.len, text.ptr, &size, null, 0) != 0) return null;
            return try jobs.words(a, text[0..size]);
        },
        .windows => return Windows.parent(a),
        else => return null,
    }
}

const Windows = struct {
    const windows = std.os.windows;
    const process_query_limited_information = 0x1000;
    extern "kernel32" fn OpenProcess(access: windows.DWORD, inherit: windows.BOOL, pid: windows.DWORD) callconv(.winapi) ?windows.HANDLE;

    fn parent(a: std.mem.Allocator) error{OutOfMemory}!?[]const []const u8 {
        var basic: windows.PROCESS.BASIC_INFORMATION = undefined;
        if (windows.ntdll.NtQueryInformationProcess(windows.GetCurrentProcess(), .BasicInformation, &basic, @sizeOf(windows.PROCESS.BASIC_INFORMATION), null) != .SUCCESS) return null;
        const process = OpenProcess(process_query_limited_information, .FALSE, @truncate(basic.InheritedFromUniqueProcessId)) orelse return null;
        defer windows.CloseHandle(process);
        // The string's header, then its characters: at most the 64 KiB its length counts.
        const room = try a.alignedAlloc(u8, .of(windows.UNICODE_STRING), @sizeOf(windows.UNICODE_STRING) + std.math.maxInt(u16) + 1);
        if (windows.ntdll.NtQueryInformationProcess(process, .CommandLineInformation, room.ptr, @intCast(room.len), null) != .SUCCESS) return null;
        const line: *const windows.UNICODE_STRING = @ptrCast(room.ptr);
        var iterator: std.process.Args.Iterator.Windows = try .init(a, line.slice());
        var list: std.ArrayList([]const u8) = .empty;
        while (iterator.next()) |word| try list.append(a, word);
        return list.items;
    }
};
