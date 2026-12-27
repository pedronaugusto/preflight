//! The held toolchain: a preflight release carries, for each hosted runner, the toolchain its
//! release tier ran (preflight's checks and bay, as `zig build toolchain` installs them under
//! the runner's directory), packed as `toolchain-<runner>-zig-<version>.tar.gz` and attached at the tag from
//! that run, never built again, beside `toolchains.json`, which names each asset's Zig package
//! hash. A package pinned to a release by its tag records those of the runners its jobs take in
//! `ci/preflight.lock.json` (`toolchain`, which `generate` writes when the pin moves), and its
//! runs' toolchain job fetches the asset with `zig fetch` and refuses one
//! whose hash differs (`held_fetch.zig`); a package pinned to a commit builds the toolchain.
//! Std alone: the toolchain job runs `held_fetch.zig` with `zig run` before any of
//! preflight's dependencies is fetched, and `generate` records with the same names here.
const std = @import("std");
const Io = std.Io;
const tar_files = @import("../tar_files.zig");
const input = @import("toolchain/input.zig");
const tries = @import("tries.zig");
const toolchain_name = @import("../toolchain_name.zig");

/// Where a release's assets are downloaded from: `<releases>/<tag>/<asset>`.
pub const releases = "https://github.com/pedronaugusto/preflight/releases/download";

/// The asset that holds `runner`'s toolchain, as the release tier names it.
pub const assetName = toolchain_name.asset;

/// Where `runner`'s toolchain of release `tag` is: under `base`, the releases' URL, or a
/// directory that holds the same tree (a test's).
pub fn location(a: std.mem.Allocator, base: []const u8, tag: []const u8, runner: []const u8) ![]const u8 {
    const name = try assetName(a, runner);
    defer a.free(name);
    return a.print("{s}/{s}/{s}", .{ base, tag, name });
}

/// What `zig fetch` made of an asset: its package hash; `missing`, the release holding no such
/// asset (Zig's 404, or no such file in a release tree in a directory), which no retry changes;
/// or, where it failed otherwise, which try was the last, why, and what Zig said on it, to follow
/// "could not be fetched, and ".
pub const Fetched = union(enum) { hash: []const u8, missing, failed: []const u8 };

/// The wait before each retry of a fetch the network did not refuse; a refused one waits as
/// `tries.Tries` has it.
pub const backoff = [_]Io.Duration{ .fromSeconds(5), .fromSeconds(15) };

/// The longest every try of a job's fetch before its first build takes together, in seconds.
const fetch_seconds = 300;

/// How many seconds the tries of a job's fetch before its first build may take together, its
/// waits among them: `fetch_seconds`, or a quarter of the job's limit where that is less, so a
/// network that is down fails by name with the job's time left. `job_timeout` is the limit in
/// minutes, `PREFLIGHT_JOB_TIMEOUT`, null outside a job.
pub fn fetchSeconds(job_timeout: ?[]const u8) error{InvalidJobTimeout}!u31 {
    const text = job_timeout orelse return fetch_seconds;
    const minutes = std.fmt.parseInt(u16, text, 10) catch return error.InvalidJobTimeout;
    if (minutes == 0) return error.InvalidJobTimeout;
    return @min(fetch_seconds, @as(u31, minutes) * 15);
}

/// How long until half of the job's time is gone, where a fetch ends whatever its tries bring
/// (`tries.Tries.last`), so it fails by name with the job's time left and the host never ends it
/// without a word: from when the job started, `PREFLIGHT_STARTED` in seconds of the real clock, or
/// from now where it does not say. Null outside a job, where the most refusals are the bound.
pub fn jobHalf(io: Io, job_timeout: ?[]const u8, job_started: ?[]const u8) error{ InvalidJobTimeout, InvalidJobStart }!?Io.Duration {
    const minutes = std.fmt.parseInt(u16, job_timeout orelse return null, 10) catch return error.InvalidJobTimeout;
    if (minutes == 0) return error.InvalidJobTimeout;
    const half = @as(i64, minutes) * 30;
    const started = std.fmt.parseInt(i64, job_started orelse return .fromSeconds(half), 10) catch return error.InvalidJobStart;
    const gone = Io.Timestamp.now(io, .real).toSeconds() -| started;
    return .fromSeconds(std.math.clamp(half -| gone, 0, half));
}

test "a job's fetch ends at half the job's limit, from the job's start where it says when that was" {
    const io = std.testing.io;
    try std.testing.expectEqual(null, try jobHalf(io, null, null));
    try std.testing.expectEqual(@as(i64, 300), (try jobHalf(io, "10", null)).?.toSeconds());
    var text: [32]u8 = undefined;
    const now = Io.Timestamp.now(io, .real).toSeconds();
    const left = (try jobHalf(io, "10", try std.mem.print(&text, "{d}", .{now - 100}))).?.toSeconds();
    try std.testing.expect(left <= 200 and left > 140);
    try std.testing.expectEqual(@as(i64, 0), (try jobHalf(io, "10", try std.mem.print(&text, "{d}", .{now - 400}))).?.toSeconds());
    // A start still to come, by a clock set back since, gives no more than the half.
    try std.testing.expectEqual(@as(i64, 300), (try jobHalf(io, "10", try std.mem.print(&text, "{d}", .{now + 5000}))).?.toSeconds());
    try std.testing.expectError(error.InvalidJobTimeout, jobHalf(io, "0", null));
    try std.testing.expectError(error.InvalidJobStart, jobHalf(io, "10", "soon"));
}

test "a job's fetch takes a quarter of the job's limit at the most, and never more than its own" {
    for ([_]struct { ?[]const u8, u31 }{ .{ null, 300 }, .{ "20", 300 }, .{ "107", 300 }, .{ "10", 150 }, .{ "1", 15 } }) |each| {
        try std.testing.expectEqual(each[1], try fetchSeconds(each[0]));
    }
    for ([_][]const u8{ "", "0", "-5", "soon", "70000" }) |text| try std.testing.expectError(error.InvalidJobTimeout, fetchSeconds(text));
}

/// `at` fetched by `zig` (`zig fetch`, which hashes what it fetched as a package) with
/// `environ` (this process's where null; its `ZIG_GLOBAL_CACHE_DIR` names the cache Zig keeps
/// its archive in): its package hash, or how the tries ended (`Fetched`). A hash is
/// Zig's answer about the bytes, and never asked again. The tries and their waits take `within` at
/// the most (`fetchSeconds`), each two thirds of it at the most, as packages-fetch's: Zig's
/// fetch bounds no connection and no read, and a try that waited on one held the job.
/// Each retry is said to `retries`, where given, naming `at`.
///
/// Each try fetches as a project of its own does (`Project`), made under `under` and gone with
/// the try, whatever came of it: Zig unpacks what it fetches for a project into the project's
/// packages, and what it fetches for none into its global cache's `tmp`, where it leaves it. A
/// directory there says nothing of whose it is, so none can be cleared from outside while
/// another fetch may be unpacking into it.
pub fn fetch(io: Io, a: std.mem.Allocator, zig: []const u8, at: []const u8, under: Io.Dir, environ: ?*const std.process.Environ.Map, within: Io.Duration, retries: ?*Io.Writer) !Fetched {
    // A release tree's file is looked for here: `zig fetch` takes a path that is not there for a
    // URL, and says what it makes of that one (`D:\...` has the scheme `D`).
    const local = std.mem.find(u8, at, "://") == null;
    if (local) Io.Dir.cwd().access(io, at, .{}) catch |err| if (err == error.FileNotFound) return .missing;
    // The project is another directory than this one, which a relative path starts from.
    const from = if (local) Io.Dir.cwd().realPathFileAlloc(io, at, a) catch at else at;
    const program = if (Io.Dir.path.dirname(zig) != null) try fromHere(io, a, zig) else zig;
    var moved: ?std.process.Environ.Map = null;
    if (environ) |map| for ([_][]const u8{ "ZIG_GLOBAL_CACHE_DIR", "ZIG_LIB_DIR" }) |name| {
        const path = map.get(name) orelse continue;
        if (path.len == 0 or Io.Dir.path.isAbsolute(path)) continue;
        if (moved == null) moved = try map.clone(a);
        try moved.?.put(name, try fromHere(io, a, path));
    };
    var said: []const u8 = "";
    const one: Io.Duration = .{ .nanoseconds = @divTrunc(within.nanoseconds * 2, 3) };
    const end = Io.Timestamp.now(io, .awake).addDuration(within);
    var waits: tries.Tries = .init(io, &backoff, within);
    var failure: ?tries.Failure = null;
    while (true) {
        if (failure) |last| {
            const wait = waits.next(last) orelse break;
            // No try is left the time to be made once its wait is over.
            if (Io.Timestamp.now(io, .awake).durationTo(end).nanoseconds <= wait.nanoseconds) {
                waits.stopped = .time;
                break;
            }
            if (retries) |w| {
                try w.print("held-fetch: {s}: {s}\nheld-fetch: try {d} in {f}\n", .{ at, said, waits.failed() + 1, wait });
                try w.flush();
            }
            try Io.sleep(io, wait, .awake);
        }
        failure = .other;
        const left = Io.Timestamp.now(io, .awake).durationTo(end);
        const limit: Io.Duration = if (left.nanoseconds < one.nanoseconds) left else one;
        var project: Project = try .make(io, under);
        defer project.clear(io, under);
        const ran = input.run(a, io, &.{ program, "fetch", "--save=" ++ Project.dependency, "--cache-dir", ".zig-cache", "--pkg-dir", Project.packages, from }, .{ .dir = project.dir }, if (moved) |*map| map else environ, .fetch, .{ .duration = .{ .raw = limit, .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {
                said = try a.print("no answer in {d} s", .{limit.toSeconds()});
                continue;
            },
            else => |e| return e,
        };
        if (ran.term == .exited and ran.term.exited == 0) if (try project.fetched(io, a)) |hash| return .{ .hash = hash };
        said = std.mem.trim(u8, ran.stderr, " \t\r\n");
        if (absent(said)) return .missing;
        // No network refuses a file of this machine: one Zig cannot unpack is damaged, not cut short.
        failure = if (local) .other else tries.read(said);
        if (said.len == 0) said = try a.print("zig fetch ended {any} and left no package", .{ran.term});
    }
    return .{ .failed = try a.print("try {d} was its last: {f}: {s}", .{ waits.failed(), std.fmt.alt(waits, .writeStopped), said }) };
}

/// `path` as this process reads it, for a program that runs in another directory.
fn fromHere(io: Io, a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return Io.Dir.path.resolveAlloc(a, &.{ try std.process.currentPathAlloc(io, a), path });
}

/// An empty project a fetch runs in, in a directory of its own.
const Project = struct {
    name: [prefix.len + 16]u8,
    dir: Io.Dir,

    /// Zig names the project by its directory, and refuses a name past 32 bytes.
    const prefix = ".zig-cache/fetch-";
    /// What the project calls the package: Zig takes a name where the package has no manifest.
    const dependency = "fetched";
    const packages = "zig-pkg";

    fn make(io: Io, under: Io.Dir) !Project {
        var random: [8]u8 = undefined;
        io.random(&random);
        const name = (prefix ++ std.fmt.hex(std.mem.readInt(u64, &random, .little))).*;
        try under.createDirPath(io, &name);
        // glint-ignore: Z026 -- the error that ended it is the one to say
        errdefer under.deleteTree(io, &name) catch {};
        const dir = try under.openDir(io, &name, .{});
        errdefer dir.close(io);
        // Zig knows a project by its build file, and writes the manifest it saves the package in.
        try dir.writeFile(io, .{ .sub_path = "build.zig", .data = "" });
        return .{ .name = name, .dir = dir };
    }

    /// The hash of the package Zig unpacked into the project, which names its directory; null
    /// where it holds none.
    fn fetched(project: Project, io: Io, a: std.mem.Allocator) !?[]const u8 {
        var dir = project.dir.openDir(io, packages, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer dir.close(io);
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| if (entry.kind == .directory and entry.name[0] != '.' and isHash(entry.name)) return try a.dupe(u8, entry.name);
        return null;
    }

    fn clear(project: *Project, io: Io, under: Io.Dir) void {
        project.dir.close(io);
        under.deleteTree(io, &project.name) catch |err| std.log.warn("{s}: left behind ({t})", .{ project.name, err });
        project.* = undefined;
    }
};

/// Whether Zig's `said` is that the release's server answered 404 (Zig 0.17's `zig fetch` words,
/// std's `Fetch.zig`).
fn absent(said: []const u8) bool {
    return std.mem.find(u8, said, "bad HTTP response code: '404") != null;
}

/// Whether `text` reads as a Zig package hash: printable, with no space or quote, as the
/// configuration and the caller hold one between quotes.
pub fn isHash(text: []const u8) bool {
    if (text.len == 0 or text.len > 128) return false;
    for (text) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.' => {},
        else => return false,
    };
    return true;
}

/// What a fetched asset whose hash is not the recorded one is refused with: the asset, the
/// release, where it came from, and both hashes.
pub fn refusal(a: std.mem.Allocator, runner: []const u8, tag: []const u8, at: []const u8, got: []const u8, recorded: []const u8) ![]const u8 {
    const name = try assetName(a, runner);
    defer a.free(name);
    return a.print("{s} of preflight {s} ({s}) has the package hash {s}, and ci/preflight.lock.json records {s}: refused, it is not the toolchain the package recorded when it pinned {s}", .{ name, tag, at, got, recorded, tag });
}

/// What `unpack` made of Zig's copy of an asset: the runner's programs, or an entry that is
/// none of them, by name, refused.
pub const Unpacked = union(enum) { programs, stray: []const u8 };

/// Zig 0.17 keeps a fetched package as `p/<hash>.tar.gz` in its global cache, one directory
/// named by the hash at its top: that tree, the one the hash is of, unpacked into `into`, each of
/// `runner`'s programs executable. Zig writes its copy with no file's mode (each 0664, where the
/// asset holds each program 0755), so a program taken from it ran as no program at all
/// (`.preflight-bin/linux/preflight: Permission denied`);
/// the mode is given here, and only to the runner's programs (`toolchain_name.Runner.programs`),
/// the asset's whole content (`carry release`). Each entry is checked before any is written
/// (`tar_files.files`): one that is none of them, a link or a directory among them, is refused,
/// `.stray`, and nothing of the asset is written.
pub fn unpack(io: Io, a: std.mem.Allocator, cache: []const u8, hash: []const u8, into: []const u8, runner: toolchain_name.Runner) !Unpacked {
    const kept = try std.Io.Dir.path.join(a, &.{ cache, "p", try a.print("{s}.tar.gz", .{hash}) });
    try Io.Dir.cwd().createDirPath(io, into);
    var dir = try Io.Dir.cwd().openDir(io, into, .{});
    defer dir.close(io);
    return switch (try tar_files.files(io, a, Io.Dir.cwd(), kept, dir, .{ .gzip = true, .top = hash, .programs_of = runner })) {
        .written => .programs,
        .refused => |name| .{ .stray = name },
    };
}

test "an asset is named by its runner and found under its release's tag" {
    const a = std.testing.allocator;
    const at = try location(a, releases, "v0.20.0", "windows-arm");
    defer a.free(at);
    try std.testing.expectEqualStrings("https://github.com/pedronaugusto/preflight/releases/download/v0.20.0/toolchain-windows-arm.tar.gz", at);
    try std.testing.expect(isHash("N-V-__8AAAIAAAARMnAS_OIztCYO9IgCSYh4Q6UddU4uojyq"));
    for ([_][]const u8{ "", "a b", "a\"b", "a'b" }) |bad| try std.testing.expect(!isHash(bad));
}
