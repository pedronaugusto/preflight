//! The held toolchain end to end, with no network: a release tree in a directory stands for
//! the releases' URL, which `zig fetch` reads as it reads one. The toolchain job's program
//! (`held_fetch.zig`) takes the recorded asset and refuses a tampered one by name; `generate`
//! records the hashes the release a tag pins names and lets the record go under a commit pin, which builds;
//! the run's pin check refuses a record of another release.
const std = @import("std");
const hold = @import("hold");
const test_options = @import("test_options");
const seam = @import("input.zig");
const src = @import("source.zig");
const caller = @import("caller.zig");
const workflow = @import("workflow.zig");
const heldtoolchain = @import("heldtoolchain.zig");
const lock = @import("lock.zig");
const held = @import("../held/toolchain.zig");

/// What a fetch here may take, its tries and their waits together: the most a job's does.
const fetch_budget: std.Io.Duration = .fromSeconds(300);
const toolchain_name = @import("../toolchain_name.zig");
const maker = @import("maker.zig");
const matrix = @import("matrix.zig");
const LinkedCache = @import("../testing/linked_cache.zig").LinkedCache;

/// A `.tar.gz` of `files` (name, bytes), as the release tier packs a runner's toolchain.
fn tarball(a: std.mem.Allocator, files: []const [2][]const u8) ![]const u8 {
    // Compress writes through its output's buffer, which must hold more than a block header.
    var out: std.Io.Writer.Allocating = try .initCapacity(a, 1 << 16);
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var gzip = try std.compress.flate.Compress.init(&out.writer, window, .gzip, .default);
    var tar: hold.tar.Writer = .init(&gzip.writer, &.{}, .{ .flush = false });
    for (files) |file| try tar.add(.{ .entry = .{ .name = file[0], .mode = 0o755 } }, file[1]);
    try tar.finish();
    try gzip.finish();
    return out.written();
}

/// Writes `runner`'s asset of release `tag` under `base` in `dir`.
fn release(dir: std.Io.Dir, a: std.mem.Allocator, tag: []const u8, runner: []const u8, files: []const [2][]const u8) !void {
    try dir.createDirPath(std.testing.io, try std.Io.Dir.path.join(a, &.{ "releases", tag }));
    try dir.writeFile(std.testing.io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ "releases", tag, try held.assetName(a, runner) }), .data = try tarball(a, files) });
}

/// Names the hashes of `runners`' assets of release `tag` in the release, as its run does.
fn nameHashes(c: *src.Context, dir: std.Io.Dir, root: []const u8, tag: []const u8, runners: []const []const u8) !void {
    const at = try std.Io.Dir.path.join(c.a, &.{ "releases", tag });
    const text = try heldtoolchain.hashesOf(c, try std.Io.Dir.path.join(c.a, &.{ root, at }), runners);
    try dir.writeFile(std.testing.io, .{ .sub_path = try std.Io.Dir.path.join(c.a, &.{ at, heldtoolchain.hashes_name }), .data = text });
}

/// The test's Zig, which `zig fetch` runs as the toolchain job's does.
fn zig(a: std.mem.Allocator) ![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, test_options.zig, a) catch test_options.zig;
}

/// The toolchain job's program, given the record and the release tree under `root`.
fn fetchJob(a: std.mem.Allocator, root: []const u8, runner: []const u8, record: []const u8) !seam.Ran {
    const program = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, test_options.held_fetch, a);
    const releases = try std.Io.Dir.path.join(a, &.{ root, "releases" });
    const bin = try std.Io.Dir.path.join(a, &.{ root, ".preflight-bin" });
    var parent = try std.Io.Dir.openDirAbsolute(std.testing.io, root, .{});
    defer parent.close(std.testing.io);
    var cache = try LinkedCache.init(a, std.testing.io, parent, "cache", test_options.zig_global_cache);
    defer cache.deinit(std.testing.io);
    return seam.build(a, std.testing.io, .{ .argv = &.{ program, runner, bin, "--record", record, "--zig", try zig(a), "--cache", cache.path, "--from", releases } });
}

test "the toolchain job takes the asset whose hash is recorded, and refuses a tampered one naming the asset, the release and both hashes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    try release(tmp.dir, a, "v9.9.9", "linux", &.{ .{ "preflight", "the checks" }, .{ "bay", "bay" } });
    const at = try held.location(a, try std.Io.Dir.path.join(a, &.{ root, "releases" }), "v9.9.9", "linux");
    const recorded = switch (try held.fetch(std.testing.io, a, try zig(a), at, tmp.dir, null, fetch_budget, null)) {
        .hash => |hash| hash,
        .missing => {
            std.debug.print("zig fetch {s}: no such asset\n", .{at});
            return error.TestUnexpectedResult;
        },
        .failed => |said| {
            std.debug.print("zig fetch {s}: {s}\n", .{ at, said });
            return error.TestUnexpectedResult;
        },
    };
    const record = try a.print("{{\"tag\":\"v9.9.9\",\"hashes\":{{\"linux\":\"{s}\"}}}}", .{recorded});
    const taken = try fetchJob(a, root, "linux", record);
    try std.testing.expectEqual(@as(u8, 0), taken.term.exited);
    try std.testing.expectEqualStrings("the checks", try tmp.dir.readFileAlloc(std.testing.io, ".preflight-bin/linux/preflight", a, .limited(64)));
    try std.testing.expectEqualStrings("bay", try tmp.dir.readFileAlloc(std.testing.io, ".preflight-bin/linux/bay", a, .limited(64)));
    // The same release with one program changed: another package hash, which the job refuses.
    try release(tmp.dir, a, "v9.9.9", "linux", &.{ .{ "preflight", "the checks" }, .{ "bay", "not bay" } });
    const tampered = switch (try held.fetch(std.testing.io, a, try zig(a), at, tmp.dir, null, fetch_budget, null)) {
        .hash => |hash| hash,
        .missing, .failed => return error.TestUnexpectedResult,
    };
    try std.testing.expect(!std.mem.eql(u8, tampered, recorded));
    const refused = try fetchJob(a, root, "linux", record);
    try std.testing.expectEqual(@as(u8, 1), refused.term.exited);
    for ([_][]const u8{ "toolchain-linux.tar.gz", "preflight v9.9.9", tampered, recorded, "refused" }) |named|
        if (std.mem.find(u8, refused.stderr, named) == null) {
            std.debug.print("expected `{s}` in: {s}\n", .{ named, refused.stderr });
            return error.TestExpectedNamed;
        };
    // An asset that holds anything but the runner's programs is refused by name, and nothing of
    // it is written: not the stray, nor the program before it.
    try release(tmp.dir, a, "v9.9.8", "linux", &.{ .{ "preflight", "the checks" }, .{ "notes.txt", "notes" } });
    const stray_at = try held.location(a, try std.Io.Dir.path.join(a, &.{ root, "releases" }), "v9.9.8", "linux");
    const stray = switch (try held.fetch(std.testing.io, a, try zig(a), stray_at, tmp.dir, null, fetch_budget, null)) {
        .hash => |hash| hash,
        .missing, .failed => return error.TestUnexpectedResult,
    };
    try tmp.dir.deleteTree(std.testing.io, ".preflight-bin");
    const strayed = try fetchJob(a, root, "linux", try a.print("{{\"tag\":\"v9.9.8\",\"hashes\":{{\"linux\":\"{s}\"}}}}", .{stray}));
    try std.testing.expectEqual(@as(u8, 1), strayed.term.exited);
    try std.testing.expect(std.mem.find(u8, strayed.stderr, "holds `notes.txt`, which is none of linux's programs (bay, preflight, preflight-vm, preflight-vm-init-riscv64-linux, preflight-vm-init-x86_64-freebsd): refused") != null);
    for ([_][]const u8{ ".preflight-bin/linux/notes.txt", ".preflight-bin/linux/preflight" }) |written| try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, written, .{}));
    // A runner the record lacks is refused by name, nothing fetched.
    const unrecorded = try fetchJob(a, root, "macos", record);
    try std.testing.expectEqual(@as(u8, 1), unrecorded.term.exited);
    try std.testing.expect(std.mem.find(u8, unrecorded.stderr, "records no toolchain for macos of preflight v9.9.9") != null);
}

/// The lock beside a package's ci/workflow.json.
const lock_path = "ci/preflight.lock.json";

/// A package at `dir` pinned to preflight by `url`'s ref, its lock's `toolchain` `record`, or no
/// lock where that is null.
fn package(dir: std.Io.Dir, a: std.mem.Allocator, ref: []const u8, record: ?[]const u8) !src.Context {
    try dir.writeFile(std.testing.io, .{ .sub_path = "build.zig.zon", .data = try a.print(".{{ .minimum_zig_version = \"0.17.0\", .dev_dependencies = .{{ .preflight = .{{ .url = \"git+https://github.com/pedronaugusto/preflight{s}\" }} }} }}", .{ref}) });
    try dir.createDirPath(std.testing.io, "ci");
    try dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = "{}\n" });
    if (record) |held_record| {
        try dir.writeFile(std.testing.io, .{ .sub_path = lock_path, .data = try a.print("{{\"schema_version\":1,\"toolchain\":{s}}}\n", .{held_record}) });
    } else dir.deleteFile(std.testing.io, lock_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    return .{ .a = a, .io = std.testing.io, .dir = .of(dir), .zig = try zig(a) };
}

const commit = "9af905ed85cab6dbb19d9431c65ee3f41fbaa74d";

/// `.github/<path>` of this checkout.
fn hosted(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.Io.Dir.path.join(a, &.{ test_options.root, ".github", path }), a, .limited(1024 * 1024));
}

/// The step of a workflow or action `text` that holds `needle`, its lines up to the next step.
fn stepWith(text: []const u8, needle: []const u8) ![]const u8 {
    const at = std.mem.find(u8, text, needle) orelse {
        std.debug.print("no step holds: {s}\n", .{needle});
        return error.TestExpectedStep;
    };
    var start = at;
    while (start > 0) : (start -= 1) if (std.mem.startsWith(u8, text[start..], "    - ") or std.mem.startsWith(u8, text[start..], "      - ")) break;
    const next = std.mem.findPos(u8, text, at, "\n      - ") orelse std.mem.findPos(u8, text, at, "\n    - ") orelse return text[start..];
    return text[start .. next + 1];
}

/// What `key: ` gives in a step, the runner's label in place of `${{ matrix.runner }}` and
/// `temp` of `${{ runner.temp }}`.
fn given(a: std.mem.Allocator, step: []const u8, key: []const u8, label: []const u8, temp: []const u8) ![]const u8 {
    const at = std.mem.find(u8, step, key) orelse return error.TestExpectedKey;
    const line = step[at + key.len .. std.mem.findScalarPos(u8, step, at, '\n') orelse step.len];
    return std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, line, "${{ matrix.runner }}", label), "${{ runner.temp }}", temp);
}

/// The step that runs preflight's `program` with `words`, run as the job runs it: the built
/// program for `zig run`, in `cwd`, each of its words with the step's environment read into it.
fn runStep(a: std.mem.Allocator, text: []const u8, words: []const u8, program: []const u8, more: []const []const u8, cwd: []const u8, env: *std.process.Environ.Map) !seam.Ran {
    const step = try stepWith(text, words);
    const at = std.mem.find(u8, step, words).?;
    const line = step[at + (std.mem.find(u8, words, " -- ") orelse return error.TestExpectedProgram) + 4 .. std.mem.findScalarPos(u8, step, at, '\n') orelse step.len];
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, program, a));
    var each = std.mem.tokenizeScalar(u8, line, ' ');
    while (each.next()) |word| {
        var value: []const u8 = try std.mem.replaceOwned(u8, a, word, "\"", "");
        // The longer name first: `$RUNNER` begins `$RUNNER_TEMP`.
        for ([_][]const u8{ "RUNNER_TEMP", "RUNNER", "HELD" }) |name| if (env.get(name)) |set| {
            value = try std.mem.replaceOwned(u8, a, value, try a.print("${s}", .{name}), set);
        };
        try argv.append(a, value);
    }
    try argv.appendSlice(a, more);
    const ran = try seam.build(a, std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = cwd }, .environ_map = env });
    if (ran.term != .exited or ran.term.exited != 0) {
        std.debug.print("{s}\n{s}", .{ line, ran.stderr });
        return error.TestUnexpectedResult;
    }
    return ran;
}

test "the toolchain job's program writes after what the file its output goes to holds, a try made again and its result alike" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try release(tmp.dir, a, "v9.9.9", "linux", &.{ .{ "preflight", "the checks" }, .{ "bay", "bay" } });
    const releases = try std.Io.Dir.path.join(a, &.{ root, "releases" });
    const at = try held.location(a, releases, "v9.9.9", "linux");
    const hash = switch (try held.fetch(io, a, try zig(a), at, tmp.dir, null, fetch_budget, null)) {
        .hash => |hash| hash,
        .missing, .failed => return error.TestUnexpectedResult,
    };
    var cache = try LinkedCache.init(a, io, tmp.dir, "cache", test_options.zig_global_cache);
    defer cache.deinit(io);
    // A Zig whose first fetch fails, so the program says on its error output that it tries again.
    const again = @import("builtin").target.os.tag != .windows;
    if (again) try tmp.dir.writeFile(io, .{ .sub_path = "zig", .data = try a.print(
        \\#!/bin/sh
        \\[ -e "$0.tried" ] || {{ : > "$0.tried"; echo "error: the first try" >&2; exit 1; }}
        \\exec '{s}' "$@"
        \\
    , .{try zig(a)}), .flags = .{ .permissions = .executable_file } });
    const fetches = if (again) try std.Io.Dir.path.join(a, &.{ root, "zig" }) else try zig(a);
    const bin = try std.Io.Dir.path.join(a, &.{ root, ".preflight-bin" });
    const record = try a.print("{{\"tag\":\"v9.9.9\",\"hashes\":{{\"linux\":\"{s}\"}}}}", .{hash});
    const program = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.held_fetch, a);
    // Both outputs are one open file, which stands after the line it holds.
    if (again) {
        const log = try tmp.dir.createFile(io, "log", .{});
        defer log.close(io);
        try log.writeStreamingAll(io, "a line before\n");
        var child = try std.process.spawn(io, .{ .argv = &.{ program, "linux", bin, "--record", record, "--zig", fetches, "--cache", cache.path, "--from", releases }, .stdin = .ignore, .stdout = .{ .file = log }, .stderr = .{ .file = log } });
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    } else {
        // On Windows a spawn opens the file it is given anew, at its first byte, so cmd.exe hands its own on.
        try tmp.dir.writeFile(io, .{ .sub_path = "log", .data = "a line before\n" });
        const quoted = try std.mem.replaceOwned(u8, a, record, "\"", "\\\"");
        try tmp.dir.writeFile(io, .{ .sub_path = "appended.cmd", .data = try a.print("@\"{s}\" linux \"{s}\" --record \"{s}\" --zig \"{s}\" --cache \"{s}\" --from \"{s}\" >> log 2>&1\r\n", .{ program, bin, quoted, fetches, cache.path, releases }) });
        const ran = try seam.build(a, io, .{ .argv = &.{ "cmd.exe", "/d", "/c", ".\\appended.cmd" }, .cwd = .{ .dir = .of(tmp.dir) } });
        errdefer std.debug.print("{s}{s}", .{ ran.stdout, ran.stderr });
        try std.testing.expectEqual(@as(u8, 0), ran.term.exited);
    }
    const retried = if (again) try a.print("held-fetch: {s}: error: the first try\nheld-fetch: try 2 in 5s\n", .{at}) else "";
    const expected = try a.print("a line before\n{s}held-fetch: toolchain-linux.tar.gz of preflight v9.9.9, {s}, in {s}\n", .{ retried, hash, try std.Io.Dir.path.join(a, &.{ bin, "linux" }) });
    try std.testing.expectEqualStrings(expected, try tmp.dir.readFileAlloc(io, "log", a, .limited(1 << 16)));
}

// The nightly tier's toolchain jobs on 6035884 built `.preflight-bin/windows` and packed
// `.preflight-bin/windows-zig-0.17.1`: the label had gained its Zig, and a shell
// made a path of it. Each step here is the workflow's own line, run.
test "a planned nightly's toolchains agree from step to step: each is packed for the release from where it is built, as the asset its upload names, and fetched back to where its jobs take it" {
    const host = toolchain_name.Runner.host orelse return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const run = try hosted(a, "workflows/zig.yml");
    const action = try hosted(a, "actions/toolchain/action.yml");
    const prebuilt = try hosted(a, "actions/prebuilt/action.yml");
    const config = try src.parseValue(a, try std.Io.Dir.cwd().readFileAlloc(io, try std.Io.Dir.path.join(a, &.{ test_options.root, "sample/ci/workflow.json" }), a, .limited(1024 * 1024)));
    // What `generate` reads beside it: the sample's manifest and build.
    const inputs: matrix.Inputs = .{ .config = config, .facts = .{ .policy = .strict, .zig = "0.17.1", .fuzzed = true, .sdk_targets = &.{} } };
    var shared = std.testing.tmpDir(.{});
    defer shared.cleanup();
    var cache = try LinkedCache.init(a, io, shared.dir, "cache", test_options.zig_global_cache);
    defer cache.deinit(io);
    var on_path = false;
    for ([_]matrix.Tier{ .nightly, .release }) |tier| {
        const labels = try matrix.toolchainRunnerNames(a, try matrix.plan(a, inputs, tier), "0.17.1", if (tier == .release) .every else .taken);
        try std.testing.expect(labels.len > 1);
        for (labels) |label| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(io, ".", a);
            const temp = try std.Io.Dir.path.join(a, &.{ root, "temp" });
            for ([_][]const u8{ "temp", "built", "fetched", "job" }) |dir| try tmp.dir.createDirPath(io, dir);
            // As `zig build toolchain` installs it under `-p .preflight-bin`.
            const directory = (try toolchain_name.parse(label)).runner.directory();
            const installed = try std.Io.Dir.path.join(a, &.{ "built", ".preflight-bin", directory });
            try tmp.dir.createDirPath(io, installed);
            // Each program a script that says its label, run where this machine's lands; and a
            // Maker the toolchain job joined beside them, which the asset leaves out.
            const runner = (try toolchain_name.parse(label)).runner;
            const said = try a.print("#!/bin/sh\necho {s}\n", .{label});
            for (runner.programs()) |program| try tmp.dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ installed, program }), .data = said, .flags = .{ .permissions = .executable_file } });
            try tmp.dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ installed, "zig-maker.machine" }), .data = "a machine" });
            var env: std.process.Environ.Map = .init(a);
            try env.put("RUNNER", label);
            try env.put("RUNNER_TEMP", temp);
            const built = try std.Io.Dir.path.join(a, &.{ root, "built" });
            // Packed for the release where the upload after it takes it, as the asset the release
            // is asked for.
            _ = try runStep(a, run, "zig run .preflight/src/carry.zig -- release ", test_options.carry, &.{}, built, &env);
            const upload = try stepWith(run, "          name: release-toolchain-");
            const packed_at = try given(a, upload, "          path: ", label, temp);
            const asset = try held.assetName(a, label);
            try std.testing.expectEqualStrings(try a.print("release-{s}", .{asset}), try given(a, upload, "          name: ", label, temp));
            try std.testing.expectEqualStrings(asset, std.Io.Dir.path.basename(packed_at));
            const release_dir = try std.Io.Dir.path.join(a, &.{ root, "releases", "v9.9.9" });
            try std.Io.Dir.cwd().createDirPath(io, release_dir);
            const attached = try std.Io.Dir.path.join(a, &.{ release_dir, asset });
            try std.Io.Dir.cwd().copyFile(packed_at, std.Io.Dir.cwd(), attached, io, .{});
            // Fetched by a package pinned to that release, into the directory a build fills.
            const releases = try std.Io.Dir.path.join(a, &.{ root, "releases" });
            const hash = switch (try held.fetch(io, a, try zig(a), try held.location(a, releases, "v9.9.9", label), tmp.dir, null, fetch_budget, null)) {
                .hash => |hash| hash,
                .missing, .failed => return error.TestUnexpectedResult,
            };
            try env.put("HELD", try a.print("{{\"tag\":\"v9.9.9\",\"hashes\":{{\"{s}\":\"{s}\"}}}}", .{ label, hash }));
            const fetched = try std.Io.Dir.path.join(a, &.{ root, "fetched" });
            _ = try runStep(a, action, "zig run .preflight/src/held_fetch.zig -- ", test_options.held_fetch, &.{ "--zig", try zig(a), "--from", releases, "--cache", cache.path }, fetched, &env);
            // Zig's copy of the asset keeps no mode: each program is executable again, and the
            // Maker beside them never travelled.
            for (runner.programs()) |program| {
                const at = try std.Io.Dir.path.join(a, &.{ "fetched", ".preflight-bin", directory, program });
                try std.testing.expectEqualStrings(said, try tmp.dir.readFileAlloc(io, at, a, .limited(64)));
                if (comptime std.Io.File.Permissions.has_executable_bit) try std.testing.expect((try tmp.dir.statFile(io, at, .{})).permissions.toMode() & 0o111 == 0o111);
            }
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, try std.Io.Dir.path.join(a, &.{ "fetched", ".preflight-bin", directory, "zig-maker.machine" }), .{}));
            // This machine's: carried to a job, whose path holds its programs, built or fetched.
            if (!std.mem.eql(u8, directory, host.directory())) continue;
            on_path = true;
            for ([_][]const u8{ built, fetched }) |from| {
                _ = try runStep(a, action, "zig run .preflight/src/carry.zig -- pack ", test_options.carry, &.{}, from, &env);
                const github_path = try std.Io.Dir.path.join(a, &.{ from, "github_path" });
                try env.put("GITHUB_PATH", github_path);
                const into = try std.Io.Dir.path.join(a, &.{ from, "job" });
                try std.Io.Dir.cwd().createDirPath(io, into);
                _ = try runStep(a, prebuilt, "zig run .preflight/src/carry.zig -- unpack ", test_options.carry, &.{}, into, &env);
                const programs = std.mem.trim(u8, try std.Io.Dir.cwd().readFileAlloc(io, github_path, a, .limited(4096)), "\r\n");
                const preflight = try std.Io.Dir.path.join(a, &.{ programs, runner.programs()[1] });
                try std.testing.expectEqualStrings(said, try std.Io.Dir.cwd().readFileAlloc(io, preflight, a, .limited(64)));
                // The job runs it: where a file has an executable bit, the program has it, built
                // or taken from the release.
                if (comptime !std.Io.File.Permissions.has_executable_bit) continue;
                const ran = try seam.build(a, io, .{ .argv = &.{preflight} });
                try std.testing.expect(ran.term == .exited and ran.term.exited == 0);
                try std.testing.expectEqualStrings(try a.print("{s}\n", .{label}), ran.stdout);
            }
        }
    }
    try std.testing.expect(on_path);
}

test "no hosted step makes a path of a runner's label: the programs read its directory from the label" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_][]const u8{ "workflows/zig.yml", "actions/toolchain/action.yml", "actions/prebuilt/action.yml", "actions/setup/action.yml", "actions/maker/action.yml", "actions/save/action.yml", "actions/keep-maker/action.yml" };
    for (files) |path| {
        const text = try hosted(a, path);
        for ([_][]const u8{ ".preflight-bin/$", ".preflight-bin\"/$" }) |made| if (std.mem.find(u8, text, made) != null) {
            std.debug.print("{s} makes a toolchain's directory itself: {s}\n", .{ path, made });
            return error.TestExpectedLabel;
        };
        // A job that checks out only the program that unpacks checks out every file it imports.
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (!std.mem.eql(u8, std.mem.trim(u8, line, " "), "src/carry.zig")) continue;
            var listed: std.ArrayList([]const u8) = .empty;
            while (lines.next()) |next| {
                const name = std.mem.trim(u8, next, " ");
                if (!std.mem.startsWith(u8, name, "src/")) break;
                try listed.append(a, name);
            }
            for ((try importsOf(a, "src/carry.zig"))[1..]) |imported| {
                for (listed.items) |name| {
                    if (std.mem.eql(u8, name, imported)) break;
                } else {
                    std.debug.print("{s} checks out src/carry.zig without {s}, which it imports\n", .{ path, imported });
                    return error.TestExpectedImport;
                }
            }
        }
    }
}

/// `root` and every source it imports, at once or through another, each by its path in the
/// package: `@import` of a `.zig` file alone, std's and modules' left out.
fn importsOf(a: std.mem.Allocator, root: []const u8) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    try found.append(a, root);
    var next: usize = 0;
    while (next < found.items.len) : (next += 1) {
        const from = found.items[next];
        const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.Io.Dir.path.join(a, &.{ test_options.root, from }), a, .limited(1024 * 1024));
        var rest = text;
        while (std.mem.find(u8, rest, "@import(\"")) |at| {
            rest = rest[at + "@import(\"".len ..];
            const end = std.mem.findScalar(u8, rest, '"') orelse break;
            const target = rest[0..end];
            if (!std.mem.endsWith(u8, target, ".zig")) continue;
            const path = try std.Io.Dir.path.resolveAllocPosix(a, &.{ std.Io.Dir.path.dirnamePosix(from) orelse ".", target });
            for (found.items) |known| {
                if (std.mem.eql(u8, known, path)) break;
            } else try found.append(a, path);
        }
    }
    return found.items;
}

test "a job takes its toolchain from the entry the toolchain job keeps, by the artifact's name, the one with the Maker first, and never under a tag pin" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = try hosted(a, "workflows/zig.yml");
    const action = try hosted(a, "actions/toolchain/action.yml");
    const prebuilt = try hosted(a, "actions/prebuilt/action.yml");
    const setup = try hosted(a, "actions/setup/action.yml");
    // The toolchain job keeps each runner's under the name it uploads it by, after `preflight-`:
    // its artifact's name, which each job asks for, is the key it restores.
    const uploaded = try given(a, try stepWith(run, "          name: toolchain-"), "          name: ", "${{ matrix.runner }}", "");
    try std.testing.expectEqualStrings("toolchain-${{ inputs.preflight-ref }}-${{ matrix.runner }}", uploaded);
    try std.testing.expect(std.mem.find(u8, try stepWith(run, "      - uses: ./.preflight/.github/actions/toolchain\n"), "          runner: ${{ matrix.runner }}\n") != null);
    // Restored and kept under both keys by the toolchain job, restored by each job; the entry
    // with the Maker in it asked for first, and under a tag pin neither.
    const keys = [_][2][]const u8{
        .{ action, "        key: preflight-toolchain-${{ inputs.preflight-ref }}-${{ inputs.runner }}" },
        .{ prebuilt, "        key: preflight-${{ inputs.toolchain }}" },
    };
    for (keys, [_]usize{ 2, 1 }) |pair, times| {
        const text, const key = pair;
        const plain = try a.print("{s}\n", .{key});
        const with_maker = try a.print("{s}+maker\n", .{key});
        try std.testing.expectEqual(times, std.mem.count(u8, text, plain));
        try std.testing.expectEqual(times, std.mem.count(u8, text, with_maker));
        try std.testing.expect(std.mem.find(u8, text, with_maker).? < std.mem.find(u8, text, plain).?);
        try std.testing.expect(std.mem.find(u8, try stepWith(text, with_maker), "      if: inputs.held == ''\n") != null);
        try std.testing.expect(std.mem.find(u8, try stepWith(text, plain), "      if: inputs.held == ''") != null);
    }
    // Each job that takes a toolchain says whether the caller holds a release's, as the setup
    // action passes on: under a tag pin the release's comes from the artifact alone.
    // The gate's jobs, and pages.yml's, which a caller that publishes a site runs after it.
    const workflows = try std.mem.concat(a, u8, &.{ run, try hosted(a, "workflows/pages.yml") });
    var uses: usize = 0;
    var at: usize = 0;
    while (std.mem.findPos(u8, workflows, at, "uses: ./.preflight/.github/actions/")) |found| : (at = found + 1) {
        const step = try stepWith(workflows[found..], "uses: ");
        // The save action names the toolchain for its keys alone, and takes none.
        const takes = std.mem.startsWith(u8, step, "uses: ./.preflight/.github/actions/prebuilt\n") or std.mem.startsWith(u8, step, "uses: ./.preflight/.github/actions/setup\n");
        if (!takes or std.mem.find(u8, step, "          toolchain: toolchain-") == null) continue;
        uses += 1;
        // The step ends before the next one's newline: its last line has none.
        if (std.mem.find(u8, step, "\n          held: ${{ inputs.held-toolchain }}") == null) {
            std.debug.print("a step takes a toolchain and does not say whether the caller holds a release's:\n{s}\n", .{step});
            return error.TestExpectedHeld;
        }
    }
    try std.testing.expect(uses >= 6);
    try std.testing.expect(std.mem.find(u8, try stepWith(setup, "    - uses: ./.preflight/.github/actions/prebuilt\n"), "        held: ${{ inputs.held }}\n") != null);
}

/// The lines of the `run: |` block of a step, as the shell reads them.
fn script(a: std.mem.Allocator, step: []const u8) ![]const u8 {
    const at = (std.mem.find(u8, step, "      run: |\n") orelse return error.TestExpectedScript) + "      run: |\n".len;
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, step[at..], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "        ")) break;
        try out.appendSlice(a, line["        ".len..]);
        try out.append(a, '\n');
    }
    return out.items;
}

test "a job puts on its path the one directory the toolchain's cache entry holds, and refuses an entry of two" {
    // Its shell is bash, which preflight's Windows suite has no promise of; the hosted run is
    // where Windows' form of the path (cygpath) is proven.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const lines = try script(a, try stepWith(try hosted(a, "actions/prebuilt/action.yml"), "Put the restored checks and bay on the path"));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = (toolchain_name.Runner.host orelse return error.SkipZigTest).directory();
    try tmp.dir.createDirPath(io, try std.Io.Dir.path.join(a, &.{ ".preflight-bin", directory }));
    try tmp.dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ ".preflight-bin", directory, "preflight" }), .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("GITHUB_PATH", try std.Io.Dir.path.join(a, &.{ root, "github_path" }));
    try env.put("RUNNER_OS", "macOS");
    const one = try seam.build(a, io, .{ .argv = &.{ "bash", "-c", lines }, .cwd = .{ .path = root }, .environ_map = &env });
    if (one.term != .exited or one.term.exited != 0) std.debug.print("{s}", .{one.stderr});
    try std.testing.expect(one.term == .exited and one.term.exited == 0);
    const programs = std.mem.trim(u8, try tmp.dir.readFileAlloc(io, "github_path", a, .limited(4096)), "\n");
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(a, &.{ root, ".preflight-bin", directory }), try std.Io.Dir.cwd().realPathFileAlloc(io, programs, a));
    // Two runners' toolchains in one entry: no directory is taken as the job's.
    try tmp.dir.createDirPath(io, ".preflight-bin/elsewhere");
    try tmp.dir.deleteFile(io, "github_path");
    const two = try seam.build(a, io, .{ .argv = &.{ "bash", "-c", lines }, .cwd = .{ .path = root }, .environ_map = &env });
    try std.testing.expect(two.term == .exited and two.term.exited != 0);
    try std.testing.expect(std.mem.find(u8, two.stderr, "holds 2 directories") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "github_path", .{}));
}

test "every job of a system restores and saves the fetched packages at one path, a suite compiled apart or not" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    // GitHub finds a cache entry by its path as well as its key. Each step of the workflows and
    // the actions that names the packages' key names the packages of the one global cache, and
    // one step alone says where that is.
    var tree = try std.Io.Dir.cwd().openDir(io, try std.Io.Dir.path.join(a, &.{ test_options.root, ".github" }), .{ .iterate = true });
    defer tree.close(io);
    var files = try tree.walk(a);
    defer files.deinit();
    var cached: usize = 0;
    var placed: usize = 0;
    while (try files.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".yml")) continue;
        const text = try tree.readFileAlloc(io, entry.path, a, .limited(1024 * 1024));
        placed += std.mem.count(u8, text, "echo \"ZIG_GLOBAL_CACHE_DIR=");
        for ([_][]const u8{ " key: zig-packages-", " key: ${{ inputs.packages-key }}" }) |key| {
            var at: usize = 0;
            while (std.mem.findPos(u8, text, at, key)) |found| : (at = found + key.len) {
                const start = std.mem.findLast(u8, text[0..found], "uses: ") orelse return error.TestExpectedStep;
                try std.testing.expect(std.mem.startsWith(u8, text[start..], "uses: actions/cache/"));
                try std.testing.expectEqualStrings("${{ env.ZIG_GLOBAL_CACHE_DIR }}/p", try given(a, text[start..found], "        path: ", "", ""));
                cached += 1;
            }
        }
    }
    // The setup's restore and the save action's save.
    try std.testing.expectEqual(2, cached);
    try std.testing.expectEqual(1, placed);
    // Its shell is bash, which preflight's Windows suite has no promise of.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const step = try stepWith(try hosted(a, "actions/setup/action.yml"), "Keep Zig's own cache apart from the package's");
    // It makes no directory here: the paths are a runner's.
    const lines = try a.print("mkdir() {{ :; }}\n{s}", .{try script(a, step)});
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    for ([_][2][]const u8{
        .{ "Linux", "/tmp/preflight-zig" },
        .{ "macOS", "/tmp/preflight-zig" },
        .{ "Windows", "D:\\a\\_temp\\preflight-zig" },
    }) |system| for ([_][]const u8{ "", "true" }) |apart| {
        var env = try std.testing.environ.createMap(a);
        defer env.deinit();
        try env.put("RUNNER_OS", system[0]);
        try env.put("RUNNER_TEMP", if (std.mem.eql(u8, system[0], "Windows")) "D:\\a\\_temp" else "/home/runner/work/_temp");
        try env.put("ZIG_LOCAL_CACHE_DIR", "/work/.zig-cache");
        try env.put("APART", apart);
        try env.put("GITHUB_ENV", try std.Io.Dir.path.join(a, &.{ root, "env" }));
        try env.put("GITHUB_OUTPUT", try std.Io.Dir.path.join(a, &.{ root, "output" }));
        try tmp.dir.writeFile(io, .{ .sub_path = "env", .data = "" });
        const ran = try seam.build(a, io, .{ .argv = &.{ "bash", "-c", lines }, .cwd = .{ .path = root }, .environ_map = &env });
        if (ran.term != .exited or ran.term.exited != 0) std.debug.print("{s}", .{ran.stderr});
        try std.testing.expect(ran.term == .exited and ran.term.exited == 0);
        const set = try a.print("\n{s}", .{try tmp.dir.readFileAlloc(io, "env", a, .limited(64 * 1024))});
        try std.testing.expect(std.mem.find(u8, set, try a.print("\nZIG_GLOBAL_CACHE_DIR={s}/global\n", .{system[1]})) != null);
        // The package's cache moves with a suite compiled apart alone, under the root it packs.
        const moved = std.mem.find(u8, set, try a.print("\nPREFLIGHT_CACHE_ROOT={s}\nZIG_LOCAL_CACHE_DIR={s}/local\n", .{ system[1], system[1] })) != null;
        try std.testing.expectEqual(apart.len != 0, moved);
        try std.testing.expectEqual(apart.len != 0, std.mem.find(u8, set, "\nZIG_LOCAL_CACHE_DIR=") != null);
    };
}

test "a job on the machine a published Maker was compiled on takes it from its machine's key, where the toolchain job keeps it" {
    // Its shell is bash, which preflight's Windows suite has no promise of; the toolchain job
    // that runs it is a Linux one.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const keep = try hosted(a, "actions/keep-maker/action.yml");
    const action = try hosted(a, "actions/maker/action.yml");
    const restore = try stepWith(action, "Restore Zig's Maker for this machine");
    const saved = try stepWith(action, "Keep Zig's Maker for this machine");
    // Kept under the key, and at the path, a job's maker action restores for its machine: its
    // OS, its Zig and the machine `preflight maker machine` names, as the kept Maker's file
    // names it.
    const kept = try stepWith(keep, "Keep it for the jobs on its machine");
    const looked = try stepWith(keep, "Look for this machine's Maker in the cache");
    const as_kept = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, try given(a, kept, "        key: ", "", ""), "${{ inputs.os }}", "OS"), "${{ steps.lay.outputs.zig }}", "ZIG"), "${{ steps.lay.outputs.native }}", "NATIVE");
    for ([_][]const u8{ restore, saved }) |step| {
        const as_restored = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, try given(a, step, "        key: ", "", ""), "${{ runner.os }}", "OS"), "${{ inputs.zig-version }}", "ZIG"), "${{ steps.native.outputs.native }}", "NATIVE");
        try std.testing.expectEqualStrings(as_restored, as_kept);
    }
    try std.testing.expectEqualStrings(try given(a, kept, "        key: ", "", ""), try given(a, looked, "        key: ", "", ""));
    // The toolchain job asks for its own by the same key, named by a program of std alone.
    const building = try stepWith(try hosted(a, "actions/toolchain/action.yml"), "Restore Zig's Maker kept for that machine");
    const as_asked = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, try given(a, building, "        key: ", "", ""), "${{ runner.os }}", "OS"), "${{ steps.machine.outputs.zig }}", "ZIG"), "${{ steps.machine.outputs.native }}", "${{ steps.native.outputs.native }}");
    const as_any = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, try given(a, restore, "        key: ", "", ""), "${{ runner.os }}", "OS"), "${{ inputs.zig-version }}", "ZIG");
    try std.testing.expectEqualStrings(as_any, as_asked);
    // A cache entry is its OS's alone but where its path is written alike and both say so. The
    // path lies in the workspace, no part of it `.` or `..`, which the cache refuses with a
    // warning alone, the step green: under `../../_temp` every Windows job compiled its own
    // Maker, 84 to 103 s, and kept none.
    const path = try given(a, kept, "        path: ", "", "");
    try std.testing.expect(!std.Io.Dir.path.isAbsolute(path) and std.mem.findAny(u8, path, "$~\\") == null);
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| for ([_][]const u8{ "", ".", ".." }) |refused| try std.testing.expect(!std.mem.eql(u8, part, refused));
    for ([_][]const u8{ kept, looked, restore, saved, building }) |step| {
        try std.testing.expectEqualStrings(path, try given(a, step, "        path: ", "", ""));
        try std.testing.expect(std.mem.find(u8, step, "        enableCrossOsArchive: true\n") != null);
    }
    // Where the job takes or compiles one is where it keeps it, and where the setup places it from.
    for ([_][]const u8{ "take", "compile" }) |verb| try std.testing.expect(std.mem.find(u8, action, try a.print("      run: preflight maker {s} --dir {s}\n", .{ verb, path })) != null);
    try std.testing.expect(std.mem.find(u8, try hosted(a, "actions/setup/action.yml"), try a.print("      run: preflight maker place --dir {s} --into ", .{path})) != null);
    // A Maker carried from this machine, as preflight's run publishes it and the toolchain job
    // unpacks it: laid where the job's restore puts it, each file with its mode, and named by
    // the key this machine's job asks for.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const self = try maker.machine(a, io);
    const runner = (toolchain_name.Runner.host orelse return error.SkipZigTest).directory();
    const made = try std.Io.Dir.path.join(a, &.{ "from", runner, maker.carried, "o", "92b5f5c7" });
    try tmp.dir.createDirPath(io, made);
    try tmp.dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ made, "maker" }), .data = "program" });
    try tmp.dir.setFilePermissions(io, try std.Io.Dir.path.join(a, &.{ made, "maker" }), .fromMode(0o755), .{});
    try tmp.dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ "from", runner, maker.carried_machine }), .data = try maker.machineFile(a, self) });
    const lay = try script(a, try stepWith(keep, "Lay the Maker where a job on its machine looks"));
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("GITHUB_OUTPUT", try std.Io.Dir.path.join(a, &.{ root, "output" }));
    try env.put("FROM", try std.Io.Dir.path.join(a, &.{ root, "from" }));
    try tmp.dir.createDirPath(io, "workspace");
    const workspace = try std.Io.Dir.path.join(a, &.{ root, "workspace" });
    // What an earlier copy left there is no part of the next.
    try tmp.dir.createDirPath(io, try a.print("workspace/{s}/o/earlier", .{path}));
    const laid = try seam.build(a, io, .{ .argv = &.{ "bash", "-c", lay }, .cwd = .{ .path = workspace }, .environ_map = &env });
    if (laid.term != .exited or laid.term.exited != 0) std.debug.print("{s}", .{laid.stderr});
    try std.testing.expect(laid.term == .exited and laid.term.exited == 0);
    const outputs = try tmp.dir.readFileAlloc(io, "output", a, .limited(4096));
    try std.testing.expect(std.mem.find(u8, outputs, try a.print("native={s}\n", .{self.key})) != null);
    try std.testing.expect(std.mem.find(u8, outputs, try a.print("zig={s}\n", .{@import("builtin").zig_version_string})) != null);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), (try tmp.dir.statFile(io, try a.print("workspace/{s}/o/92b5f5c7/maker", .{path}), .{})).permissions.toMode() & 0o777);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, try a.print("workspace/{s}/o/earlier", .{path}), .{}));
    // A directory none was published into keeps nothing: no key, so neither cache step runs.
    tmp.dir.deleteFile(io, "output") catch {};
    try env.put("FROM", try std.Io.Dir.path.join(a, &.{ root, "none" }));
    const none = try seam.build(a, io, .{ .argv = &.{ "bash", "-c", lay }, .cwd = .{ .path = workspace }, .environ_map = &env });
    try std.testing.expect(none.term == .exited and none.term.exited == 0);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "output", .{}));
    for ([_][]const u8{ kept, looked }) |step| try std.testing.expect(std.mem.find(u8, step, "      if: steps.lay.outputs.native != ''") != null);
}

test "the toolchain job's program names its machine as the checks do, and places the Maker kept for it in Zig's global cache" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const program = if (std.Io.Dir.path.isAbsolute(test_options.kept_maker)) test_options.kept_maker else try std.Io.Dir.path.join(a, &.{ test_options.root, test_options.kept_maker });
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("GITHUB_OUTPUT", try std.Io.Dir.path.join(a, &.{ root, "output" }));
    // What an earlier write of the step left stays.
    try tmp.dir.writeFile(io, .{ .sub_path = "output", .data = "earlier=1\n" });
    try tmp.dir.createDirPath(io, "kept/o/92b5f5c7");
    try tmp.dir.writeFile(io, .{ .sub_path = "kept/o/92b5f5c7/maker", .data = "program" });
    for ([_]struct { words: []const []const u8, ends: u8 }{
        .{ .words = &.{"machine"}, .ends = 0 },
        .{ .words = &.{ "place", "kept", "global" }, .ends = 0 },
        // None kept for the machine: nothing placed, and the build compiles its own.
        .{ .words = &.{ "place", "none", "global" }, .ends = 0 },
        // A job whose Zig names no cache of its own says so.
        .{ .words = &.{ "place", "kept", "" }, .ends = 1 },
        .{ .words = &.{"kept"}, .ends = 1 },
    }) |case| {
        const ran = try seam.build(a, io, .{ .argv = try std.mem.concat(a, []const u8, &.{ &.{program}, case.words }), .cwd = .{ .path = root }, .environ_map = &env });
        errdefer std.debug.print("{s}\n", .{ran.stderr});
        try std.testing.expect(ran.term == .exited);
        try std.testing.expectEqual(case.ends, ran.term.exited);
    }
    const self = try maker.machine(a, io);
    try std.testing.expectEqualStrings(
        try a.print("earlier=1\nnative={s}\nmachine={s}\nzig={s}\n", .{ self.key, self.name, @import("builtin").zig_version_string }),
        try tmp.dir.readFileAlloc(io, "output", a, .limited(4096)),
    );
    try std.testing.expectEqualStrings("program", try tmp.dir.readFileAlloc(io, "global/o/92b5f5c7/maker", a, .limited(64)));
}

test "the x86_64 Linux and x64 Windows Makers preflight's run publishes are the ones a member's toolchain job keeps, six of each" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const run = try hosted(a, "workflows/zig.yml");
    const action = try hosted(a, "actions/toolchain/action.yml");
    // Published: the first under the runner kind's name, five more under `-copy-<n>`, each its
    // own job, on the x86_64 Linux and x64 Windows runner kinds alone.
    const makers = run[std.mem.find(u8, run, "\n  makers:\n").?..][0..std.mem.find(u8, run[std.mem.find(u8, run, "\n  makers:\n").? + 1 ..], "\n  pinned:\n").?];
    try std.testing.expect(std.mem.find(u8, makers, "        copy: [1]\n") != null);
    for ([_][]const u8{ "linux", "windows" }) |kind| for (2..7) |copy| try std.testing.expect(std.mem.find(u8, makers, try a.print("          - runner: {s}-zig-${{{{ inputs.zig }}}}\n            copy: {d}\n", .{ kind, copy })) != null);
    try std.testing.expectEqual(@as(usize, 10), std.mem.count(u8, makers, "          - runner: "));
    try std.testing.expect(std.mem.find(u8, makers, "          name: zig-maker-${{ inputs.preflight-ref }}-${{ matrix.runner }}${{ matrix.copy != 1 && format('-copy-{0}', matrix.copy) || '' }}\n") != null);
    // Taken: the toolchain's own Maker is the first, the five copies fetched by those names, each
    // kept for the OS its jobs run on, on those two runner kinds alone (not Windows on ARM).
    const kinds = "      if: inputs.runner == 'linux' || startsWith(inputs.runner, 'linux-zig-') || inputs.runner == 'windows' || startsWith(inputs.runner, 'windows-zig-')\n";
    try std.testing.expect(std.mem.find(u8, action, try a.print("{s}      shell: bash\n      env:\n        GH_TOKEN: ${{{{ github.token }}}}\n        NAME: zig-maker-${{{{ inputs.preflight-ref }}}}-${{{{ inputs.runner }}}}\n        COMMIT: ${{{{ inputs.preflight-ref }}}}\n      run: for copy in 2 3 4 5 6; do zig run .preflight/src/published_fetch.zig -- \"$NAME-copy-$copy\" \"$COMMIT\" \"$RUNNER_TEMP/preflight-makers/$copy\" --keep; done\n", .{kinds})) != null);
    try std.testing.expectEqual(@as(usize, 6), std.mem.count(u8, action, try a.print("    - uses: ./.preflight/.github/actions/keep-maker\n{s}      with:\n        os: ${{{{ startsWith(inputs.runner, 'windows') && 'Windows' || 'Linux' }}}}\n", .{kinds})));
    try std.testing.expect(std.mem.find(u8, action, "        from: .preflight-bin\n") != null);
    for (2..7) |copy| try std.testing.expect(std.mem.find(u8, action, try a.print("        from: ${{{{ runner.temp }}}}/preflight-makers/{d}\n", .{copy})) != null);
}

test "generate records the toolchain of the release a tag pins, reads it again offline, and lets it go under a commit pin, whose caller builds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    var c = try package(tmp.dir, a, "?ref=v9.9.9#" ++ commit, null);
    const inputs = try workflow.inputs(c, "ci/workflow.json", .whole);
    const runners = try workflow.toolchainRunners(a, inputs);
    // A package with no jobs of its own takes the hosted runners' toolchains of the ci tier and the nightly.
    for (runners) |runner| try release(tmp.dir, a, "v9.9.9", runner, &.{.{ "preflight", runner }});
    try nameHashes(&c, tmp.dir, root, "v9.9.9", runners);
    const releases = try std.Io.Dir.path.join(a, &.{ root, "releases" });
    const pin = try workflow.pinned(c, "build.zig.zon");
    try std.testing.expectEqualStrings("v9.9.9", pin.tag.?);
    // The hashes are read, and no asset: none is there any more.
    for (runners) |runner| try tmp.dir.deleteFile(std.testing.io, try std.Io.Dir.path.join(a, &.{ "releases", "v9.9.9", try held.assetName(a, runner) }));
    const recorded = (try heldtoolchain.sync(&c, null, pin.tag, runners, releases)).?;
    try std.testing.expectEqualStrings("v9.9.9", recorded.tag);
    try std.testing.expectEqual(runners.len, recorded.hashes.len);
    // As the lock holds it, it is read again the same.
    try std.testing.expectEqualDeep(@as(?heldtoolchain.Record, recorded), try heldtoolchain.parse(a, try heldtoolchain.value(a, recorded)));
    // The caller carries it to the toolchain job, each runner's hash, which a commit pin's lacks.
    var with_record = inputs;
    with_record.lock.toolchain = recorded;
    const tagged = try workflow.render(a, with_record, pin, .{ .gate = "." }, false, "ci.yml", 0);
    try std.testing.expect(std.mem.find(u8, tagged, try a.print("      held-toolchain: '{{\"tag\":\"v9.9.9\",\"hashes\":{{\"{s}\":\"{s}\"", .{ runners[0], recorded.hashes[0].hash })) != null);
    // Recorded for the pin: read again with no release to fetch from.
    _ = try heldtoolchain.sync(&c, recorded, pin.tag, runners, "/nonexistent/preflight-releases");
    // A record that is not the pinned release's is refused where the caller is generated from it.
    try std.testing.expectError(error.StaleHeldToolchain, workflow.render(a, with_record, .{ .commit = commit, .tag = "v9.9.10" }, .{ .gate = "." }, false, "ci.yml", 0));
    try std.testing.expectError(error.StaleHeldToolchain, workflow.render(a, inputs, pin, .{ .gate = "." }, false, "ci.yml", 0));
    // A commit pin: the record goes, and the caller hands the toolchain job nothing to fetch, so it builds.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.zig.zon", .data = ".{ .dev_dependencies = .{ .preflight = .{ .url = \"git+https://github.com/pedronaugusto/preflight#" ++ commit ++ "\" } } }" });
    const by_commit = try workflow.pinned(c, "build.zig.zon");
    try std.testing.expectEqual(@as(?[]const u8, null), by_commit.tag);
    try std.testing.expectEqual(@as(?heldtoolchain.Record, null), try heldtoolchain.sync(&c, recorded, by_commit.tag, runners, "/nonexistent/preflight-releases"));
    const built = try workflow.render(a, inputs, by_commit, .{ .gate = "." }, false, "ci.yml", 0);
    try std.testing.expect(std.mem.find(u8, built, "      held-toolchain: ''\n") != null);
    try std.testing.expectError(error.StaleHeldToolchain, workflow.render(a, with_record, by_commit, .{ .gate = "." }, false, "ci.yml", 0));
}

test "generate makes a damaged toolchain record again under a release's tag, and lets it go under a commit pin" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    // As a merge leaves it: the release's tag, and no hashes.
    const damaged = "{\"tag\": \"v9.9.9\"}";
    var c = try package(tmp.dir, a, "?ref=v9.9.9#" ++ commit, damaged);
    var env = try std.testing.environ.createMap(a);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    c.environ_map = &env;
    const repository = try seam.build(a, std.testing.io, .{ .argv = &.{ "git", "init", "-q" }, .cwd = .{ .dir = .of(tmp.dir) }, .environ_map = &env });
    try std.testing.expect(repository.term == .exited and repository.term.exited == 0);
    // Every other command refuses it.
    try std.testing.expectError(error.InvalidLock, workflow.inputs(c, "ci/workflow.json", .whole));
    const runners = try workflow.toolchainRunners(a, try workflow.inputs(c, "ci/workflow.json", .remade));
    for (runners) |runner| try release(tmp.dir, a, "v9.9.9", runner, &.{.{ "preflight", runner }});
    try nameHashes(&c, tmp.dir, root, "v9.9.9", runners);
    const releases = try std.Io.Dir.path.join(a, &.{ root, "releases" });
    const path = try caller.generate(&c, .{ .releases = releases }, null);
    const recorded = (try lock.read(c, "ci/workflow.json", .whole)).toolchain.?;
    try std.testing.expectEqualStrings("v9.9.9", recorded.tag);
    try std.testing.expectEqual(runners.len, recorded.hashes.len);
    try std.testing.expect(std.mem.find(u8, try c.read(path), recorded.hashes[0].hash) != null);
    // Under a commit pin no record is left, damaged or not.
    c = try package(tmp.dir, a, "#" ++ commit, damaged);
    c.environ_map = &env;
    _ = try caller.generate(&c, .{ .releases = "/nonexistent/preflight-releases" }, null);
    try std.testing.expectEqual(null, (try lock.read(c, "ci/workflow.json", .whole)).toolchain);
}

test "generate stops in one line where the release names no hashes, or none for a runner the jobs take, and records nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const hash = "N-V-__8AAAIAAAARMnAS_OIztCYO9IgCSYh4Q6UddU4uojyq";
    try tmp.dir.createDirPath(std.testing.io, "releases/v9.9.9");
    for ([_]struct { file: ?[]const u8, said: []const u8 }{
        .{ .file = null, .said = "preflight v9.9.9's release holds no toolchains.json" },
        .{ .file = "{\"linux-zig-0.17.0\": \"" ++ hash ++ "\"}", .said = "preflight v9.9.9's release holds no toolchain for windows-zig-0.17.0 (toolchains.json names none): re-pin preflight to a release that carries it" },
        .{ .file = "{\"linux-zig-0.17.0\": \"" ++ hash ++ "\", \"windows-zig-0.17.0\": \"a b\"}", .said = "toolchains.json of preflight v9.9.9's release gives windows-zig-0.17.0 no package hash" },
        .{ .file = "<html>", .said = "toolchains.json is no object of runners and package hashes" },
    }) |case| {
        if (case.file) |text| try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "releases/v9.9.9/toolchains.json", .data = text });
        var c = try package(tmp.dir, a, "?ref=v9.9.9#" ++ commit, null);
        var said: std.Io.Writer.Allocating = .init(a);
        c.held = &said;
        try std.testing.expectError(error.CheckFailed, heldtoolchain.sync(&c, null, "v9.9.9", &.{ "linux-zig-0.17.0", "windows-zig-0.17.0" }, try std.Io.Dir.path.join(a, &.{ root, "releases" })));
        try std.testing.expectEqual(@as(usize, 1), c.errors);
        if (std.mem.find(u8, said.written(), case.said) == null) {
            std.debug.print("expected {s} in:\n{s}\n", .{ case.said, said.written() });
            return error.TestUnexpectedResult;
        }
        try std.testing.expect(!try c.exists(lock_path));
    }
}

test "the hashes a release names are its archives' own, and an archive that is missing or that Zig cannot read is refused by name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const labels = [_][]const u8{ "linux-zig-0.17.0", "macos-zig-0.17.1" };
    for (labels) |label| try release(tmp.dir, a, "v9.9.9", label, &.{.{ "preflight", label }});
    var c = try package(tmp.dir, a, "?ref=v9.9.9#" ++ commit, null);
    const directory = try std.Io.Dir.path.join(a, &.{ root, "releases", "v9.9.9" });
    const named = try src.parseValue(a, try heldtoolchain.hashesOf(&c, directory, &labels));
    for (labels) |label| {
        const at = try held.location(a, try std.Io.Dir.path.join(a, &.{ root, "releases" }), "v9.9.9", label);
        try std.testing.expectEqualStrings((try held.fetch(std.testing.io, a, try zig(a), at, tmp.dir, null, fetch_budget, null)).hash, src.get(named, label).string);
    }
    try std.testing.expect(!std.mem.eql(u8, src.get(named, labels[0]).string, src.get(named, labels[1]).string));
    var said: std.Io.Writer.Allocating = .init(a);
    c.held = &said;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "releases/v9.9.9/toolchain-macos-zig-0.17.1.tar.gz", .data = "not an archive" });
    try std.testing.expectError(error.CheckFailed, heldtoolchain.hashesOf(&c, directory, &.{ "windows-zig-0.17.1", "macos-zig-0.17.1" }));
    try std.testing.expectEqual(@as(usize, 2), c.errors);
    for ([_][]const u8{ "toolchain-windows-zig-0.17.1.tar.gz is not there", "toolchain-macos-zig-0.17.1.tar.gz has no package hash, and try 3 was its last: " }) |part| try std.testing.expect(std.mem.find(u8, said.written(), part) != null);
    try std.testing.expectError(error.CheckFailed, heldtoolchain.hashesOf(&c, directory, &.{}));
    // A Windows path that is not there is missing too, which `zig fetch` reads as a URL of the scheme `D`.
    try std.testing.expectEqual(.missing, std.meta.activeTag(try held.fetch(std.testing.io, a, try zig(a), "D:\\releases\\v0.20.0\\gone.tar.gz", std.Io.Dir.cwd(), null, fetch_budget, null)));
}

test "the run's pin check refuses a toolchain recorded for another release than the manifest pins, and one under a commit pin" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = "{\"tag\": \"v0.20.0\", \"hashes\": {\"linux\": \"N-V-__8AAAIAAAARMnAS_OIztCYO9IgCSYh4Q6UddU4uojyq\"}}";
    var c = try package(tmp.dir, a, "?ref=v0.20.0#" ++ commit, record);
    try workflow.checkPin(&c, "build.zig.zon", "ci/workflow.json", commit);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    // Re-pinned to another release, its record not made again.
    c = try package(tmp.dir, a, "?ref=v0.21.0#" ++ commit, record);
    try std.testing.expectError(error.StaleCaller, workflow.checkPin(&c, "build.zig.zon", "ci/workflow.json", commit));
    // Pinned by commit, a record left from a release.
    c = try package(tmp.dir, a, "#" ++ commit, record);
    try std.testing.expectError(error.StaleCaller, workflow.checkPin(&c, "build.zig.zon", "ci/workflow.json", commit));
    // Pinned by tag with nothing recorded.
    c = try package(tmp.dir, a, "?ref=v0.20.0#" ++ commit, null);
    try std.testing.expectError(error.StaleCaller, workflow.checkPin(&c, "build.zig.zon", "ci/workflow.json", commit));
}

test "a toolchain record is a release's tag and each runner's package hash, else refused by name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(?heldtoolchain.Record, null), try heldtoolchain.parse(a, .null_value));
    const good = (try heldtoolchain.parse(a, try src.parseValue(a, "{\"tag\": \"v0.20.0\", \"hashes\": {\"linux\": \"N-V-x\", \"macos\": \"N-V-y\"}}"))).?;
    try std.testing.expectEqualStrings("macos", good.hashes[1].runner);
    for ([_][]const u8{
        "\"v0.20.0\"",
        "{\"tag\": \"0.20.0\", \"hashes\": {\"linux\": \"N-V-x\"}}",
        "{\"tag\": \"v0.20.0\", \"hashes\": {}}",
        "{\"tag\": \"v0.20.0\", \"hashes\": {\"linux\": \"a b\"}}",
        "{\"tag\": \"v0.20.0\", \"hashes\": {\"linux\": \"N-V-x\"}, \"sha\": \"x\"}",
    }) |text| {
        try std.testing.expectError(error.InvalidHeldToolchain, heldtoolchain.parse(a, try src.parseValue(a, text)));
        try std.testing.expect(heldtoolchain.problem.len != 0);
    }
    // Following the pin: every runner the jobs take, and no other.
    try heldtoolchain.follows(a, good, "v0.20.0", &.{ "linux", "macos" });
    try std.testing.expectError(error.StaleHeldToolchain, heldtoolchain.follows(a, good, "v0.20.0", &.{ "linux", "macos", "windows" }));
    try std.testing.expect(std.mem.find(u8, heldtoolchain.problem, "windows") != null);
    try std.testing.expectError(error.StaleHeldToolchain, heldtoolchain.follows(a, good, "v0.20.0", &.{"linux"}));
    try std.testing.expect(std.mem.find(u8, heldtoolchain.problem, "macos") != null);
}

test "a toolchain fetch that never answers or is turned away ends within its budget, each try bounded, and says which try was its last and why" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A Zig whose fetch waits on a connection that never answers: unbounded, every try waited.
    try tmp.dir.writeFile(io, .{ .sub_path = "zig", .data = "#!/bin/sh\nexec sleep 10\n", .flags = .{ .permissions = .executable_file } });
    const waiting = try tmp.dir.realPathFileAlloc(io, "zig", a);
    const started: std.Io.Clock.Timestamp = .now(io, .awake);
    const fetched = try held.fetch(io, a, waiting, "https://example.invalid/toolchain.tar.gz", tmp.dir, null, .fromMilliseconds(900), null);
    try std.testing.expect(started.durationTo(.now(io, .awake)).raw.nanoseconds < 4 * std.time.ns_per_s);
    try std.testing.expect(std.mem.startsWith(u8, fetched.failed, "try 1 was its last: no time for another in "));
    try std.testing.expect(std.mem.find(u8, fetched.failed, ": no answer in ") != null);
    try std.testing.expectEqual(@as(usize, 0), try entriesOf(io, tmp.dir, ".zig-cache"));
    // A server that turns it away is waited out as the network's refusal is, a 403 too: the first
    // wait is the refusal's, longer than the time here, where another failure's 5 s would fit.
    try tmp.dir.writeFile(io, .{ .sub_path = "zig", .data = "#!/bin/sh\necho \"error: bad HTTP response code: '403 Forbidden'\" >&2\nexit 1\n", .flags = .{ .permissions = .executable_file } });
    const refused = try held.fetch(io, a, waiting, "https://example.invalid/toolchain.tar.gz", tmp.dir, null, .fromSeconds(9), null);
    try std.testing.expectEqualStrings("try 1 was its last: no time for another in the 9 s they have without a package: error: bad HTTP response code: '403 Forbidden'", refused.failed);
}

test "a toolchain fetch leaves its archive in Zig's cache and nothing it unpacked, there or where it ran, a package already held included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try release(tmp.dir, a, "v9.9.9", "linux", &.{ .{ "preflight", root }, .{ "bay", "bay" } });
    const at = try held.location(a, try std.Io.Dir.path.join(a, &.{ root, "releases" }), "v9.9.9", "linux");
    var cache = try LinkedCache.init(a, io, tmp.dir, "cache", test_options.zig_global_cache);
    defer cache.deinit(io);
    var env = try std.testing.environ.createMap(a);
    // The cache named from this directory too, where the fetch runs in another.
    const here = try std.process.currentPathAlloc(io, a);
    var first: []const u8 = "";
    for ([_][]const u8{ cache.path, try std.Io.Dir.path.relativeAlloc(a, here, null, here, cache.path) }) |named| {
        try env.put("ZIG_GLOBAL_CACHE_DIR", named);
        if (first.len != 0) try cache.dir.deleteFile(io, try a.print("p/{s}.tar.gz", .{first}));
        const fetched = try held.fetch(io, a, try zig(a), at, tmp.dir, &env, fetch_budget, null);
        errdefer std.debug.print("{any}\n", .{fetched});
        try std.testing.expect(fetched == .hash);
        if (first.len != 0) try std.testing.expectEqualStrings(first, fetched.hash);
        first = fetched.hash;
        try cache.dir.access(io, try a.print("p/{s}.tar.gz", .{first}), .{});
        try std.testing.expectEqual(@as(usize, 0), try entriesOf(io, cache.dir, "tmp"));
        try std.testing.expectEqual(@as(usize, 0), try entriesOf(io, tmp.dir, ".zig-cache"));
    }
}

/// How many entries the directory `path` holds, none where it is not there.
fn entriesOf(io: std.Io, parent: std.Io.Dir, path: []const u8) !usize {
    var dir = parent.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer dir.close(io);
    var count: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(io)) |_| count += 1;
    return count;
}
