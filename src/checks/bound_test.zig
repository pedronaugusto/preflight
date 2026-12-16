//! The bound program (`bound.zig`) as the build puts it before a run: it ends as its program
//! ended, by the program's own signal, and a program its bound ends is named as the bound's.
const std = @import("std");
const seam = @import("input.zig");
const conduit = @import("conduit");
const builtin = @import("builtin");
const test_options = @import("test_options");

/// `preflight-bound` run on `sh -c script` under `limit_ns` (0: the job's deadline alone), with no
/// job deadline in its environment.
fn bound(a: std.mem.Allocator, limit_ns: []const u8, script: []const u8) !seam.Ran {
    const inherited = try std.testing.environ.createMap(a);
    var environ: std.process.Environ.Map = .init(a);
    if (inherited.get("PATH")) |path| try environ.put("PATH", path);
    const program = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, test_options.bound, a);
    return seam.build(a, std.testing.io, .{ .argv = &.{ program, limit_ns, "the run", "--", "/bin/sh", "-c", script }, .environ_map = &environ });
}

test "a program killed by KILL ends the bound by KILL, as its own ending" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try bound(arena.allocator(), "0", "kill -KILL $$");
    try std.testing.expectEqual(conduit.Term{ .signal = .KILL }, result.term);
}

test "a program stopped, then killed at its bound, ends as the bound's kill, named" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const result = try bound(arena.allocator(), "300000000", "kill -STOP $$");
    try std.testing.expectEqual(conduit.Term{ .exited = 1 }, result.term);
    try std.testing.expect(std.mem.find(u8, result.stderr, "preflight: watchdog: `the run` made no progress for 300ms: its processes used under 50ms of CPU time in it; it runs /bin/sh -c kill -STOP $$; it printed nothing") != null);
}

test "a build run beside others that leaves a process holding its output ends, and what comes later is still written" {
    // Windows ends the build's whole job, so nothing it left holds its output there.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ci");
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"targets\":[\"x86_64-windows-gnu\"]}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{\n    .name = .pkg,\n    .version = \"0.1.0\",\n    .minimum_zig_version = \"0.17.0\",\n    .paths = .{\"\"},\n    .dev_dependencies = .{},\n}\n" });
    // What takes the holder out of the build's group, so the tree's end leaves it: a session of
    // its own, or job control's group on macOS, which has no command for a session.
    const leave = switch (builtin.target.os.tag) {
        .macos => "set -m; ",
        .freebsd => "daemon ",
        else => "setsid ",
    };
    // A stand-in for bay. The cross job's Debug check ends at once and leaves a process that
    // holds its output for four seconds, twice what preflight waits for it, once that process
    // has left the group; its worker then has no build left, and frees what it held. The
    // ReleaseSmall check runs on past the holder's end, so preflight is there as it writes.
    try tmp.dir.writeFile(io, .{ .sub_path = "bay", .flags = .{ .permissions = .fromMode(0o755) }, .data = try a.print(
        \\#!/bin/sh
        \\case "$*" in
        \\*-Doptimize=debug*) {s}/bin/sh -c ': > left; sleep 4; echo written late >&2' &
        \\    while [ ! -e left ]; do sleep 0.05; done ;;
        \\*) sleep 7 ;;
        \\esac
        \\
    , .{leave}) });
    const inherited = try std.testing.environ.createMap(a);
    var environ: std.process.Environ.Map = .init(a);
    if (inherited.get("PATH")) |path| try environ.put("PATH", path);
    const package = try tmp.dir.realPathFileAlloc(io, ".", a);
    try environ.put("BAY", try std.Io.Dir.path.join(a, &.{ package, "bay" }));
    try environ.put("STEP", "preflight-cross-release");
    try environ.put("PREFLIGHT_TARGETS", "x86_64-windows-gnu");
    try environ.put("PREFLIGHT_JOBS", "2");
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.preflight, a);
    const result = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = tmp.dir }, .environ_map = &environ });
    errdefer std.debug.print("{s}", .{result.stderr});
    try std.testing.expectEqual(conduit.Term{ .exited = 0 }, result.term);
    try std.testing.expect(std.mem.find(u8, result.stderr, "written late") != null);
}
