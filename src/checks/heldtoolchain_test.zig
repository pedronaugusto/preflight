//! The held toolchain end to end, with no network: a release tree in a directory stands for
//! the releases' URL, which `zig fetch` reads as it reads one. The toolchain job's program
//! (`held_fetch.zig`) takes the recorded asset and refuses a tampered one by name; `generate`
//! records the release a tag pins and lets the record go under a commit pin, which builds;
//! the run's pin check refuses a record of another release.
const std = @import("std");
const test_options = @import("test_options");
const seam = @import("input.zig");
const src = @import("source.zig");
const workflow = @import("workflow.zig");
const heldtoolchain = @import("heldtoolchain.zig");
const held = @import("../held/toolchain.zig");

/// A `.tar.gz` of `files` (name, bytes), as the release tier packs a runner's toolchain.
fn tarball(a: std.mem.Allocator, files: []const [2][]const u8) ![]const u8 {
    // Compress writes through its output's buffer, which must hold more than a block header.
    var out: std.Io.Writer.Allocating = try .initCapacity(a, 1 << 16);
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var gzip = try std.compress.flate.Compress.init(&out.writer, window, .gzip, .default);
    var tar: std.tar.Writer = .{ .underlying_writer = &gzip.writer };
    for (files) |file| try tar.writeFileBytes(file[0], file[1], .{ .mode = 0o755 });
    try tar.finishPedantically();
    try gzip.finish();
    return out.written();
}

/// Writes `runner`'s asset of release `tag` under `base` in `dir`.
fn release(dir: std.Io.Dir, a: std.mem.Allocator, tag: []const u8, runner: []const u8, files: []const [2][]const u8) !void {
    try dir.createDirPath(std.testing.io, try std.Io.Dir.path.join(a, &.{ "releases", tag }));
    try dir.writeFile(std.testing.io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ "releases", tag, try held.assetName(a, runner) }), .data = try tarball(a, files) });
}

/// The test's Zig, which `zig fetch` runs as the toolchain job's does.
fn zig(a: std.mem.Allocator) ![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, test_options.zig, a) catch test_options.zig;
}

/// The toolchain job's program, given the record and the release tree under `root`.
fn fetchJob(a: std.mem.Allocator, root: []const u8, runner: []const u8, record: []const u8) !seam.Ran {
    const program = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, test_options.held_fetch, a);
    const releases = try std.Io.Dir.path.join(a, &.{ root, "releases" });
    const into = try std.Io.Dir.path.join(a, &.{ root, ".preflight-bin", runner });
    const cache = try std.Io.Dir.path.join(a, &.{ root, "cache" });
    return seam.build(a, std.testing.io, .{ .argv = &.{ program, runner, into, "--record", record, "--zig", try zig(a), "--cache", cache, "--from", releases } });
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
    const recorded = switch (try held.fetch(std.testing.io, a, try zig(a), at, null)) {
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
    const tampered = switch (try held.fetch(std.testing.io, a, try zig(a), at, null)) {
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
    // A runner the record lacks is refused by name, nothing fetched.
    const unrecorded = try fetchJob(a, root, "macos", record);
    try std.testing.expectEqual(@as(u8, 1), unrecorded.term.exited);
    try std.testing.expect(std.mem.find(u8, unrecorded.stderr, "records no toolchain for macos of preflight v9.9.9") != null);
}

/// A package at `dir` pinned to preflight by `url`'s ref, its configuration `config`.
fn package(dir: std.Io.Dir, a: std.mem.Allocator, ref: []const u8, config: []const u8) !src.Context {
    try dir.writeFile(std.testing.io, .{ .sub_path = "build.zig.zon", .data = try a.print(".{{ .minimum_zig_version = \"0.17.0\", .dev_dependencies = .{{ .preflight = .{{ .url = \"git+https://github.com/pedronaugusto/preflight{s}\" }} }} }}", .{ref}) });
    try dir.createDirPath(std.testing.io, "ci");
    try dir.writeFile(std.testing.io, .{ .sub_path = "ci/workflow.json", .data = config });
    return .{ .a = a, .io = std.testing.io, .dir = .of(dir), .zig = try zig(a) };
}

const commit = "9af905ed85cab6dbb19d9431c65ee3f41fbaa74d";

test "generate records the toolchain of the release a tag pins, reads it again offline, and lets it go under a commit pin, whose caller builds" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    var c = try package(tmp.dir, a, "?ref=v9.9.9#" ++ commit, "{}\n");
    const config = try workflow.configuration(c, "ci/workflow.json");
    const runners = try workflow.toolchainRunners(a, config);
    // A package with no jobs of its own takes the hosted runners' toolchains of the ci tier and the nightly.
    for (runners) |runner| try release(tmp.dir, a, "v9.9.9", runner, &.{.{ "preflight", runner }});
    const releases = try std.Io.Dir.path.join(a, &.{ root, "releases" });
    const pin = try workflow.pinned(c, "build.zig.zon");
    try std.testing.expectEqualStrings("v9.9.9", pin.tag.?);
    const value = (try heldtoolchain.sync(&c, "ci/workflow.json", pin.tag, runners, releases)).?;
    const recorded = (try heldtoolchain.parse(a, try c.options("ci/workflow.json"))).?;
    try std.testing.expectEqualStrings("v9.9.9", recorded.tag);
    try std.testing.expectEqual(runners.len, recorded.hashes.len);
    try std.testing.expectEqualStrings("v9.9.9", src.get(value, "tag").string);
    // The caller carries it to the toolchain job, each runner's hash, which a commit pin's lacks.
    const with_record = try src.with(a, config, heldtoolchain.key, value);
    const tagged = try workflow.render(a, with_record, pin, ".", false, "ci.yml", 0);
    try std.testing.expect(std.mem.find(u8, tagged, try a.print("      held-toolchain: '{{\"tag\":\"v9.9.9\",\"hashes\":{{\"{s}\":\"{s}\"", .{ runners[0], recorded.hashes[0].hash })) != null);
    // Recorded for the pin: read again with no release to fetch from.
    _ = try heldtoolchain.sync(&c, "ci/workflow.json", pin.tag, runners, "/nonexistent/preflight-releases");
    // A record that is not the pinned release's is refused where the caller is generated from it.
    try std.testing.expectError(error.StaleHeldToolchain, workflow.render(a, with_record, .{ .commit = commit, .tag = "v9.9.10" }, ".", false, "ci.yml", 0));
    try std.testing.expectError(error.StaleHeldToolchain, workflow.render(a, config, pin, ".", false, "ci.yml", 0));
    // A commit pin: the record goes, and the caller hands the toolchain job nothing to fetch, so it builds.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.zig.zon", .data = ".{ .dev_dependencies = .{ .preflight = .{ .url = \"git+https://github.com/pedronaugusto/preflight#" ++ commit ++ "\" } } }" });
    const by_commit = try workflow.pinned(c, "build.zig.zon");
    try std.testing.expectEqual(@as(?[]const u8, null), by_commit.tag);
    try std.testing.expectEqual(@as(?src.Value, null), try heldtoolchain.sync(&c, "ci/workflow.json", by_commit.tag, runners, "/nonexistent/preflight-releases"));
    try std.testing.expectEqual(@as(?heldtoolchain.Record, null), try heldtoolchain.parse(a, try c.options("ci/workflow.json")));
    const built = try workflow.render(a, config, by_commit, ".", false, "ci.yml", 0);
    try std.testing.expect(std.mem.find(u8, built, "      held-toolchain: ''\n") != null);
    try std.testing.expectError(error.StaleHeldToolchain, workflow.render(a, with_record, by_commit, ".", false, "ci.yml", 0));
}

test "a release that holds no asset by the toolchain's name stops generate in one line: re-pin preflight to a release that carries it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    // v0.20.0's release carries its toolchains by runner alone (`toolchain-linux.tar.gz`); a
    // newer preflight generating for a package still pinned to it (a workspace's) asks for the
    // name its Zig is in.
    try release(tmp.dir, a, "v0.20.0", "linux", &.{.{ "preflight", "linux" }});
    var c = try package(tmp.dir, a, "?ref=v0.20.0#" ++ commit, "{}\n");
    var said: std.Io.Writer.Allocating = .init(a);
    c.held = &said;
    try std.testing.expectError(error.CheckFailed, heldtoolchain.sync(&c, "ci/workflow.json", "v0.20.0", &.{"linux-zig-0.17.0"}, try std.Io.Dir.path.join(a, &.{ root, "releases" })));
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    // The refusal is one line, saying both what is wrong and what to do, and none of Zig's own
    // words: the lines before it are generate's, naming the asset it asked for.
    var refusals: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, said.written(), '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "holds no") == null) continue;
        refusals += 1;
        for ([_][]const u8{ "preflight v0.20.0's release holds no toolchain-linux-zig-0.17.0.tar.gz", "re-pin preflight to a release that carries it" }) |part| {
            if (std.mem.find(u8, line, part) == null) std.debug.print("expected {s} in:\n{s}\n", .{ part, line });
            try std.testing.expect(std.mem.find(u8, line, part) != null);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), refusals);
    for ([_][]const u8{ "FileNotFound", "could not be fetched", "tries" }) |zig_said| try std.testing.expect(std.mem.find(u8, said.written(), zig_said) == null);
    // Nothing recorded from a fetch that failed.
    try std.testing.expectEqualStrings("{}\n", try tmp.dir.readFileAlloc(std.testing.io, "ci/workflow.json", a, .limited(64)));
}

test "a release asset generate cannot fetch stops it, naming the asset, what Zig said and how to publish the release" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    // The asset is there, and is no archive Zig can unpack.
    try tmp.dir.createDirPath(std.testing.io, "releases/v9.9.9");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "releases/v9.9.9/toolchain-linux-zig-0.17.0.tar.gz", .data = "not an archive" });
    var c = try package(tmp.dir, a, "?ref=v9.9.9#" ++ commit, "{}\n");
    var said: std.Io.Writer.Allocating = .init(a);
    c.held = &said;
    try std.testing.expectError(error.CheckFailed, heldtoolchain.sync(&c, "ci/workflow.json", "v9.9.9", &.{"linux-zig-0.17.0"}, try std.Io.Dir.path.join(a, &.{ root, "releases" })));
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    for ([_][]const u8{ "/releases/v9.9.9/toolchain-linux-zig-0.17.0.tar.gz could not be fetched", "its GitHub Release must hold toolchain-linux-zig-0.17.0.tar.gz", "publish it with `bay release` at v9.9.9 in preflight" }) |part| {
        if (std.mem.find(u8, said.written(), part) == null) std.debug.print("expected {s} in:\n{s}\n", .{ part, said.written() });
        try std.testing.expect(std.mem.find(u8, said.written(), part) != null);
    }
    try std.testing.expectEqualStrings("{}\n", try tmp.dir.readFileAlloc(std.testing.io, "ci/workflow.json", a, .limited(64)));
}

test "the run's pin check refuses a toolchain recorded for another release than the manifest pins, and one under a commit pin" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const record = "{\"toolchain\": {\"tag\": \"v0.20.0\", \"hashes\": {\"linux\": \"N-V-__8AAAIAAAARMnAS_OIztCYO9IgCSYh4Q6UddU4uojyq\"}}}\n";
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
    c = try package(tmp.dir, a, "?ref=v0.20.0#" ++ commit, "{}\n");
    try std.testing.expectError(error.StaleCaller, workflow.checkPin(&c, "build.zig.zon", "ci/workflow.json", commit));
}

test "a toolchain record is a release's tag and each runner's package hash, else refused by name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(?heldtoolchain.Record, null), try heldtoolchain.parse(a, try src.parseValue(a, "{}")));
    const good = (try heldtoolchain.parse(a, try src.parseValue(a, "{\"toolchain\": {\"tag\": \"v0.20.0\", \"hashes\": {\"linux\": \"N-V-x\", \"macos\": \"N-V-y\"}}}"))).?;
    try std.testing.expectEqualStrings("macos", good.hashes[1].runner);
    for ([_][]const u8{
        "{\"toolchain\": \"v0.20.0\"}",
        "{\"toolchain\": {\"tag\": \"0.20.0\", \"hashes\": {\"linux\": \"N-V-x\"}}}",
        "{\"toolchain\": {\"tag\": \"v0.20.0\", \"hashes\": {}}}",
        "{\"toolchain\": {\"tag\": \"v0.20.0\", \"hashes\": {\"linux\": \"a b\"}}}",
        "{\"toolchain\": {\"tag\": \"v0.20.0\", \"hashes\": {\"linux\": \"N-V-x\"}, \"sha\": \"x\"}}",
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
