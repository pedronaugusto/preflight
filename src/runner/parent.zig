//! The command line of the process that started this one, as each system keeps it: what `outer.zig`
//! finds a build's `-j` in, and the test runner, which deals a binary's tests to as many workers.
//! The system's calls and nothing else, each reading as the system wrote it. Std alone, as the
//! programs it is compiled into.
const std = @import("std");
const builtin = @import("builtin");
const Arguments = @import("arguments.zig").Arguments;
/// Linux's `/proc` files, which `cputime_test.zig` tests through this module.
pub const pseudo_file = @import("pseudo_file.zig");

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
            const held = Arguments.init(a) catch |err| switch (err) {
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

/// The jobs of the build that started this process, where that process is Zig's Maker and its build
/// was given fewer than a machine of `cpus` has; null for any other, or where the system does not
/// say. `a` is an arena.
pub fn jobs(io: std.Io, a: std.mem.Allocator, cpus: usize) error{OutOfMemory}!?u32 {
    const line = try commandLine(io, a) orelse return null;
    if (os != .windows) return ofBuild(try words(a, line), cpus);
    var iterator: std.process.Args.Iterator.Windows = try .init(a, line);
    var list: std.ArrayList([]const u8) = .empty;
    while (iterator.next()) |word| try list.append(a, word);
    return ofBuild(list.items, cpus);
}

/// The workers a binary hands its tests to where the build has `binaries` of them and names no
/// count: a hosted job's, `hosted`, one per CPU of its machine; at the desk its share of the
/// build's jobs, `given`, null being one per CPU. One at least, which is the run itself.
pub fn workers(binaries: usize, hosted: bool, given: ?u32, cpus: usize) usize {
    if (hosted) return @max(1, cpus);
    return @max(1, @min(given orelse cpus, cpus) / @max(1, binaries));
}

/// The `-j` in `line`, the words a process was started with, where that process is Zig's Maker
/// running a build (`<maker> build --zig-lib=<dir> ... <what zig build was given>`): the last one
/// before `--`, as Zig reads it. Null for any other process, for a build given none, and for one
/// that holds it to nothing on a machine of `cpus`: a compile apart's (`compiling.jobs`) is far
/// past them, and a build within it runs a job per CPU as any other.
pub fn ofBuild(line: []const []const u8, cpus: usize) ?u32 {
    if (line.len < 3 or !std.mem.eql(u8, line[1], "build") or !std.mem.startsWith(u8, line[2], "--zig-lib=")) return null;
    var count: ?u32 = null;
    for (line[3..]) |word| {
        if (std.mem.eql(u8, word, "--")) break;
        const text = std.mem.cutPrefix(u8, word, "-j") orelse continue;
        // The Maker refuses any other -j, so a word that is no count is another option's value and
        // leaves the count as it was.
        count = std.fmt.parseUnsigned(u32, text, 10) catch count;
    }
    const found = count orelse return null;
    return if (found == 0 or found >= cpus) null else found;
}

/// `text`, a command line as a system keeps it, each word ended by a NUL, as its words.
pub fn words(a: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if (text.len == 0) return list.items;
    var parts = std.mem.splitScalar(u8, if (text[text.len - 1] == 0) text[0 .. text.len - 1] else text, 0);
    while (parts.next()) |part| try list.append(a, part);
    return list.items;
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
