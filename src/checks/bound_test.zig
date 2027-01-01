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
        const result = try seam.build(a, io, .{ .argv = &.{ "/bin/sh", "-c", script, "sh", program, signal }, .cwd = .{ .dir = .of(tmp.dir) } });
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
    // A stand-in for bay, whose build asks for no package. The cross job's Debug check ends at once and leaves a process that
    // holds its output for four seconds, twice what preflight waits for it, once that process
    // has left the group; its worker then has no build left, and frees what it held. The
    // ReleaseSmall check runs on past the holder's end, so preflight is there as it writes.
    try tmp.dir.writeFile(io, .{ .sub_path = "bay", .flags = .{ .permissions = .fromMode(0o755) }, .data = try a.print(
        \\#!/bin/sh
        \\case "$*" in
        \\*--list-steps*) ;;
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
    const result = try seam.build(a, io, .{ .argv = &.{ program, "run" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &environ });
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
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/preflight.json", .data = "{\"checks\":[\"check-run\"]}\n" });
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
        const result = try seam.build(a, io, .{ .argv = &.{ program, "extra-checks" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &environ });
        errdefer std.debug.print("{s}", .{result.stderr});
        try std.testing.expectEqual(conduit.Term{ .exited = case.exit }, result.term);
        if (case.exit != 0) try std.testing.expect(std.mem.find(u8, result.stderr, "PREFLIGHT_JOBS is a count of jobs, at least 1, not all\n") != null);
    }
    try std.testing.expectEqualStrings("dev check-run\ndev check-run -j2\n", try tmp.dir.readFileAlloc(io, "asked", a, .limited(4096)));
}

/// A package's directory for the tests of a build's jobs: a build of its own, which declares
/// nothing of preflight's, with the environment of a build in it and no more.
fn jobsPackage(a: std.mem.Allocator, dir: std.Io.Dir, build: []const u8) !std.process.Environ.Map {
    const io = std.testing.io;
    try dir.createDirPath(io, "ci");
    try dir.writeFile(io, .{ .sub_path = "build.zig", .data = build });
    try dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{\n    .name = .pkg,\n    .version = \"0.1.0\",\n    .minimum_zig_version = \"0.17.0\",\n    .fingerprint = 0xfe6ff7d500000001,\n    .paths = .{\"\"},\n}\n" });
    const inherited = try std.testing.environ.createMap(a);
    var environ: std.process.Environ.Map = .init(a);
    if (inherited.get("PATH")) |path| try environ.put("PATH", path);
    try environ.put("ZIG_GLOBAL_CACHE_DIR", try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.zig_global_cache, a));
    return environ;
}

test "a run is told the jobs of the build it is in, the fewer of its -j and PREFLIGHT_JOBS, under the bound and without it, and a build that is a run takes them" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Each run says what it was told: one under the bound, a build under it, and the fuzz step's
    // fuzzer, which no bound is put before.
    var environ = try jobsPackage(a, tmp.dir,
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const bound = b.option([]const u8, "bound", "the bound program").?;
        \\    const preflight = b.option([]const u8, "preflight", "preflight's program").?;
        \\    const run = b.addSystemCommand(&.{ bound, "0", "a run", "--", "/bin/sh", "-c", "echo \"run ${PREFLIGHT_JOBS-none}\" >> told" });
        \\    const nested = b.addSystemCommand(&.{ bound, "0", "a build", "--", "./bay", "dev", "ci-test" });
        \\    nested.step.dependOn(&run.step);
        \\    const beside = b.addSystemCommand(&.{ bound, "0", "a build", "--among=4", "--", "./bay", "dev", "ci-check" });
        \\    beside.step.dependOn(&nested.step);
        \\    const fuzz = b.addSystemCommand(&.{ preflight, "fuzz-budget", "--once", "--", "./bay", "fuzz" });
        \\    fuzz.step.dependOn(&beside.step);
        \\    b.step("tell", "each run's jobs").dependOn(&fuzz.step);
        \\}
        \\
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "bay", .flags = .{ .permissions = .fromMode(0o755) }, .data = "#!/bin/sh\necho \"$*\" >> told\n" });
    const cwd = std.Io.Dir.cwd();
    const given = [_][]const u8{
        test_options.zig,                                                                    "build",                                                                                     "tell",
        try a.print("-Dbound={s}", .{try cwd.realPathFileAlloc(io, test_options.bound, a)}), try a.print("-Dpreflight={s}", .{try cwd.realPathFileAlloc(io, test_options.preflight, a)}),
    };
    // One of four builds side by side has its share, of the machine's CPUs where no count is given.
    const share = try a.print("dev ci-check -j{d}\n", .{@max(1, (std.Thread.getCpuCount() catch 1) / 4)});
    const alone = try a.print("run none\ndev ci-test\n{s}fuzz\n", .{share});
    const one = "run 1\ndev ci-test -j1\ndev ci-check -j1\nfuzz --build-arg -j1\n";
    for ([_]struct { args: []const []const u8 = &.{}, named: ?[]const u8 = null, told: []const u8 }{
        .{ .told = alone },
        .{ .args = &.{"-j1"}, .told = one },
        .{ .named = "1", .told = one },
        .{ .args = &.{"-j1"}, .named = "2", .told = one },
        // No build's: the arguments of the step's own runs.
        .{ .args = &.{ "--", "-j1" }, .told = alone },
    }) |case| {
        if (case.named) |jobs| try environ.put("PREFLIGHT_JOBS", jobs) else _ = environ.swapRemove("PREFLIGHT_JOBS");
        const result = try seam.build(a, io, .{ .argv = try std.mem.concat(a, []const u8, &.{ &given, case.args }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &environ });
        errdefer std.debug.print("given {s}, PREFLIGHT_JOBS {s}:\n{s}", .{ if (case.args.len == 0) "nothing" else case.args[case.args.len - 1], case.named orelse "unset", result.stderr });
        try std.testing.expectEqual(conduit.Term{ .exited = 0 }, result.term);
        try std.testing.expectEqualStrings(case.told, try tmp.dir.readFileAlloc(io, "told", a, .limited(4096)));
        try tmp.dir.deleteFile(io, "told");
    }
}

test "every build a command of preflight's starts is held to the jobs it is given" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var environ = try jobsPackage(a, tmp.dir,
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.option(bool, "ci-lint", "every gate's own");
        \\    _ = b.option(bool, "feature", "an option whose values are compiled");
        \\    for ([_][]const u8{ "ci-test", "ci-check", "check-run" }) |name| _ = b.step(name, name);
        \\}
        \\
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"targets\":[\"x86_64-linux-gnu\"]}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/preflight.json", .data = "{\"checks\":[\"check-run\"],\"docs\":{\"zig build docs -- table\":{\"command\":[\"zig\",\"build\",\"docs\",\"--\",\"table\"]}}}\n" });
    // A Zig that writes down what it is asked and configures as the real one, building nothing.
    try tmp.dir.createDirPath(io, "bin");
    const here = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/zig", .flags = .{ .permissions = .fromMode(0o755) }, .data = try a.print(
        \\#!/bin/sh
        \\echo "$*" >> '{s}/asked'
        \\case "$*" in build*--listen=-*) ;; build*) exit 0 ;; esac
        \\exec '{s}' "$@"
        \\
    , .{ here, test_options.zig }) });
    try environ.put("PATH", try a.print("{s}/bin:{s}", .{ here, environ.get("PATH") orelse "/usr/bin:/bin" }));
    try environ.put("PREFLIGHT_JOBS", "1");
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.preflight, a);
    const Case = struct { args: []const []const u8, step: ?[]const u8 = null, asked: []const []const u8 };
    // Each command, and what tells apart the builds it starts. Those a stand-in's silence then
    // fails (the campaign finds no run) are held all the same.
    for ([_]Case{
        .{ .args = &.{"targets"}, .asked = &.{"build ci-check "} },
        .{ .args = &.{"options"}, .asked = &.{ "--listen=-", "build ci-check " } },
        .{ .args = &.{"extra-checks"}, .asked = &.{"build check-run "} },
        .{ .args = &.{ "docs", "table" }, .asked = &.{"build docs "} },
        .{ .args = &.{"fetch"}, .asked = &.{"--list-steps"} },
        .{ .args = &.{"run"}, .step = "ci-test", .asked = &.{ "--listen=-", "build ci-test " } },
        .{ .args = &.{"run"}, .step = "preflight-cross-release", .asked = &.{"build ci-check "} },
        .{ .args = &.{ "coverage", "--package", ".", "--cache", ".zig-cache", "--", "zig", "build", "ci-test", "-Dci-compile-only=true" }, .asked = &.{"build ci-test "} },
        .{ .args = &.{ "fuzz-campaign", "--step", "unit", "--cache", ".zig-cache", "--cwd", ".", "--", "zig", "build", "unit", "--fuzz=10" }, .asked = &.{"build unit "} },
        .{ .args = &.{ "fuzz-budget", "--compile-only", "--", "shakedown-fuzz", "--package", ".", "--zig", "zig", "--step", "unit" }, .asked = &.{ "build unit ", "-Dci-fuzz-instrumented=true" } },
    }) |case| {
        try tmp.dir.createDirPath(io, ".zig-cache");
        if (case.step) |step| try environ.put("STEP", step);
        try environ.put("PREFLIGHT_TARGETS", "x86_64-linux-gnu");
        const result = try seam.build(a, io, .{ .argv = try std.mem.concat(a, []const u8, &.{ &.{program}, case.args }), .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &environ });
        errdefer std.debug.print("{s} {s}:\n{s}", .{ case.args[0], case.step orelse "", result.stderr });
        const asked = try tmp.dir.readFileAlloc(io, "asked", a, .limited(1 << 20));
        try tmp.dir.deleteFile(io, "asked");
        errdefer std.debug.print("asked:\n{s}", .{asked});
        for (case.asked) |wanted| try std.testing.expect(std.mem.find(u8, asked, wanted) != null);
        var lines = std.mem.tokenizeScalar(u8, asked, '\n');
        while (lines.next()) |line| if (std.mem.startsWith(u8, line, "build ")) {
            const words = line[0 .. std.mem.find(u8, line, " -- ") orelse line.len];
            try std.testing.expect(std.mem.endsWith(u8, words, " -j1") or std.mem.find(u8, words, " -j1 ") != null);
        };
    }
}

/// `preflight fetch` in a package developed with bay, whose bay is `script`, naming a quiet
/// run as `quiet` says (`PREFLIGHT_QUIET`, `<first>,<every>` in milliseconds): its stderr. The
/// script runs for the fetch alone: it holds no build to read after it, which ends the command.
fn quietFetch(a: std.mem.Allocator, quiet: []const u8, script: []const u8) !seam.Ran {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{\n    .name = .pkg,\n    .version = \"0.1.0\",\n    .minimum_zig_version = \"0.17.0\",\n    .paths = .{\"\"},\n    .dev_dependencies = .{},\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bay", .flags = .{ .permissions = .fromMode(0o755) }, .data = try a.print("#!/bin/sh\ncase \"$*\" in *--list-steps*) ;; *) echo no build here >&2; exit 1 ;; esac\n{s}\n", .{script}) });
    const inherited = try std.testing.environ.createMap(a);
    var environ: std.process.Environ.Map = .init(a);
    if (inherited.get("PATH")) |path| try environ.put("PATH", path);
    const package = try tmp.dir.realPathFileAlloc(io, ".", a);
    try environ.put("BAY", try std.Io.Dir.path.join(a, &.{ package, "bay" }));
    try environ.put("PREFLIGHT_QUIET", quiet);
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.preflight, a);
    const result = try seam.build(a, io, .{ .argv = &.{ program, "fetch" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &environ });
    errdefer std.debug.print("{s}", .{result.stderr});
    try std.testing.expect(std.mem.find(u8, result.stderr, "no build here") != null);
    return result;
}

test "a fetch that prints nothing is named while it waits, and again each interval after, by the command lines of its live processes" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // A bay waiting on a sleep it started, printing nothing: a fetch whose connection trickles
    // (305 s, and the log never said in what).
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
