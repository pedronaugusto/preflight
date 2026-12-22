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

test "a run ends with the bound program, whatever signal ends that" {
    // Windows ends the run's job as the bound program's handle to it closes.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.bound, a);
    // The run says its process, and is that process to its end: gone within ten seconds of the
    // bound program, or ended here and the test failed.
    const script =
        \\"$1" 0 "the run" -- /bin/sh -c 'echo $$ > pid; exec sleep 60' &
        \\bound=$!
        \\while [ ! -s pid ]; do sleep 0.05; done
        \\kill -"$2" $bound
        \\run=$(cat pid)
        \\tries=0
        \\while kill -0 $run 2>/dev/null; do
        \\    tries=$((tries + 1))
        \\    if [ $tries -gt 200 ]; then kill -KILL $run; echo "the run outlived it"; exit 1; fi
        \\    sleep 0.05
        \\done
    ;
    // KILL leaves the bound program no moment to act in; any other signal's end is as final.
    for ([_][]const u8{ "TERM", "KILL" }) |signal| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const result = try seam.build(a, io, .{ .argv = &.{ "/bin/sh", "-c", script, "sh", program, signal }, .cwd = .{ .dir = tmp.dir } });
        errdefer std.debug.print("{s}: {s}{s}", .{ signal, result.stdout, result.stderr });
        try std.testing.expectEqual(conduit.Term{ .exited = 0 }, result.term);
    }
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

test "a build a check starts takes the jobs PREFLIGHT_JOBS names, and a value that is no count is refused" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ci");
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/preflight.json", .data = "{\"extra_checks\":[[\"zig\",\"build\",\"check-run\",\"--\",\"--seed\"]]}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{\n    .name = .pkg,\n    .version = \"0.1.0\",\n    .minimum_zig_version = \"0.17.0\",\n    .paths = .{\"\"},\n    .dev_dependencies = .{},\n}\n" });
    // A stand-in for bay, which writes down what it is asked.
    try tmp.dir.writeFile(io, .{ .sub_path = "bay", .flags = .{ .permissions = .fromMode(0o755) }, .data = "#!/bin/sh\necho \"$*\" >> asked\n" });
    const inherited = try std.testing.environ.createMap(a);
    var environ: std.process.Environ.Map = .init(a);
    if (inherited.get("PATH")) |path| try environ.put("PATH", path);
    try environ.put("BAY", try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "bay" }));
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.preflight, a);
    for ([_]struct { jobs: ?[]const u8, exit: u8 = 0 }{ .{ .jobs = null }, .{ .jobs = "2" }, .{ .jobs = "all", .exit = 1 } }) |case| {
        if (case.jobs) |jobs| try environ.put("PREFLIGHT_JOBS", jobs);
        const result = try seam.build(a, io, .{ .argv = &.{ program, "extra-checks" }, .cwd = .{ .dir = tmp.dir }, .environ_map = &environ });
        errdefer std.debug.print("{s}", .{result.stderr});
        try std.testing.expectEqual(conduit.Term{ .exited = case.exit }, result.term);
        if (case.exit != 0) try std.testing.expect(std.mem.find(u8, result.stderr, "PREFLIGHT_JOBS is a count of jobs, at least 1, not all\n") != null);
    }
    try std.testing.expectEqualStrings("dev check-run -- --seed\ndev check-run -j2 -- --seed\n", try tmp.dir.readFileAlloc(io, "asked", a, .limited(4096)));
}

/// `preflight fetch` in a package developed with bay, whose bay is `script`, naming a quiet
/// run as `quiet` says (`PREFLIGHT_QUIET`, `<first>,<every>` in milliseconds): its stderr.
fn quietFetch(a: std.mem.Allocator, quiet: []const u8, script: []const u8) !seam.Ran {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{\n    .name = .pkg,\n    .version = \"0.1.0\",\n    .minimum_zig_version = \"0.17.0\",\n    .paths = .{\"\"},\n    .dev_dependencies = .{},\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bay", .flags = .{ .permissions = .fromMode(0o755) }, .data = try a.print("#!/bin/sh\n{s}\n", .{script}) });
    const inherited = try std.testing.environ.createMap(a);
    var environ: std.process.Environ.Map = .init(a);
    if (inherited.get("PATH")) |path| try environ.put("PATH", path);
    const package = try tmp.dir.realPathFileAlloc(io, ".", a);
    try environ.put("BAY", try std.Io.Dir.path.join(a, &.{ package, "bay" }));
    try environ.put("PREFLIGHT_QUIET", quiet);
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.preflight, a);
    const result = try seam.build(a, io, .{ .argv = &.{ program, "fetch" }, .cwd = .{ .dir = tmp.dir }, .environ_map = &environ });
    errdefer std.debug.print("{s}", .{result.stderr});
    try std.testing.expectEqual(conduit.Term{ .exited = 0 }, result.term);
    return result;
}

test "a fetch that prints nothing is named while it waits, and again each interval after, by the command lines of its live processes" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // A bay waiting on a sleep it started, printing nothing: a fetch whose connection trickles
    // (relic's ci 50379205725: 305 s, and the log never said in what).
    const result = try quietFetch(arena.allocator(), "300,500", "sleep 1.6");
    errdefer std.debug.print("{s}", .{result.stderr});
    const named = "preflight: `fetch` has printed nothing for ";
    // At 0.3 s, 0.8 s and 1.3 s: two at least, however slow the machine.
    try std.testing.expect(std.mem.count(u8, result.stderr, named) >= 2);
    try std.testing.expect(std.mem.find(u8, result.stderr, " of CPU time since the last line; running: /bin/sh ") != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "/bay dev --list-steps; sleep 1.6\n") != null);
}

test "a fetch that keeps printing is never named, and once it stops it is" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // A line every 100 ms for a second, then nothing for 0.7 s: named once, 0.3 s into the
    // quiet, the next line two seconds after.
    const result = try quietFetch(arena.allocator(), "300,2000", "i=0; while [ $i -lt 10 ]; do echo working >&2; sleep 0.1; i=$((i+1)); done; sleep 0.7");
    errdefer std.debug.print("{s}", .{result.stderr});
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.stderr, "preflight: `fetch` has printed nothing for "));
    try std.testing.expectEqual(@as(usize, 10), std.mem.count(u8, result.stderr, "working\n"));
}
