//! The `-j` of the build this process is a run of. Zig keeps it in the program that runs a build's
//! steps, its Maker, and tells neither the build script nor a run: it is read from the Maker's
//! command line, which the system keeps. The two programs a run of preflight's starts with ask
//! here, `bound.zig` and `main.zig`, and hand it on as `PREFLIGHT_JOBS` (`jobs.zig`). Std alone,
//! as the test runner.
const std = @import("std");
const builtin = @import("builtin");
const jobs = @import("jobs.zig");
const parent = @import("runner/parent.zig");

/// The jobs a build this process starts, or anything it runs starts, runs at once: the fewer of
/// what `environ` names (`PREFLIGHT_JOBS`) and the `-j` of the build that runs this process. Null
/// is Zig's own default. `a` is an arena.
pub fn given(io: std.Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map) error{ InvalidJobs, OutOfMemory }!?u32 {
    const named = try jobs.from(environ);
    const cpus = std.Thread.getCpuCount() catch std.math.maxInt(u32);
    return jobs.fewer(named, jobs.ofBuild(try starter(io, a), cpus));
}

/// The words the process that started this one was started with; none where the system does not
/// say (`parent.commandLine`).
fn starter(io: std.Io, a: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
    const line = try parent.commandLine(io, a) orelse return &.{};
    if (builtin.target.os.tag != .windows) return jobs.words(a, line);
    var iterator: std.process.Args.Iterator.Windows = try .init(a, line);
    var list: std.ArrayList([]const u8) = .empty;
    while (iterator.next()) |word| try list.append(a, word);
    return list.items;
}
