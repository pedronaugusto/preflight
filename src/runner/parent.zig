//! The command line of the process that started this one, as each system keeps it: what `outer.zig`
//! finds a build's `-j` in. The system's calls and nothing else, each reading as the system wrote
//! it. Std alone, as the bound program it is compiled into.
const std = @import("std");
const builtin = @import("builtin");
const cpu_time = @import("cputime.zig");
const pseudo_file = @import("pseudo_file.zig");

const os = builtin.target.os.tag;

/// The longest command line read: Linux's largest, on a stack of its usual 8 MiB.
const longest = 2 * 1024 * 1024;

/// A command line: on Windows the string itself, elsewhere its words, each ended by a NUL.
pub const Line = []const if (os == .windows) u16 else u8;

/// The parent's command line, `a`'s, an arena. Null where the system has no such reading here
/// (NetBSD, OpenBSD, DragonFly), or does not give it: a parent that ended, or another user's.
pub fn commandLine(io: std.Io, a: std.mem.Allocator) error{OutOfMemory}!?Line {
    return switch (os) {
        .linux => pseudo_file.read(io, .cwd(), try a.print("/proc/{d}/cmdline", .{std.posix.getppid()}), a, longest) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => null,
        },
        .macos => {
            const held = cpu_time.Arguments.init(a) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.ArgumentsUnsized => return null,
            };
            return held.words(std.posix.getppid());
        },
        .freebsd => {
            const mib = [_]c_int{ 1, 14, 7, std.c.getppid() }; // CTL_KERN, KERN_PROC, KERN_PROC_ARGS
            const text = try a.alloc(u8, longest);
            var size: usize = text.len;
            if (std.c.sysctl(&mib, mib.len, text.ptr, &size, null, 0) != 0) return null;
            return text[0..size];
        },
        .windows => Windows.commandLine(a),
        else => null,
    };
}

const Windows = struct {
    const windows = std.os.windows;
    const process_query_limited_information = 0x1000;
    extern "kernel32" fn OpenProcess(access: windows.DWORD, inherit: windows.BOOL, pid: windows.DWORD) callconv(.winapi) ?windows.HANDLE;

    fn commandLine(a: std.mem.Allocator) error{OutOfMemory}!?Line {
        var basic: windows.PROCESS.BASIC_INFORMATION = undefined;
        if (windows.ntdll.NtQueryInformationProcess(windows.GetCurrentProcess(), .BasicInformation, &basic, @sizeOf(windows.PROCESS.BASIC_INFORMATION), null) != .SUCCESS) return null;
        const process = OpenProcess(process_query_limited_information, .FALSE, @truncate(basic.InheritedFromUniqueProcessId)) orelse return null;
        defer windows.CloseHandle(process);
        // The string's header, then its characters: at most the 64 KiB its length counts.
        const room = try a.alignedAlloc(u8, .of(windows.UNICODE_STRING), @sizeOf(windows.UNICODE_STRING) + std.math.maxInt(u16) + 1);
        if (windows.ntdll.NtQueryInformationProcess(process, .CommandLineInformation, room.ptr, @intCast(room.len), null) != .SUCCESS) return null;
        const line: *const windows.UNICODE_STRING = @ptrCast(room.ptr);
        return line.slice();
    }
};
