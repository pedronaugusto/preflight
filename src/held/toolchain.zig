//! The held toolchain: a preflight release carries, for each hosted runner, the toolchain its
//! release tier ran (preflight's checks and bay, as `zig build toolchain` installs them under
//! the runner's directory), packed as `toolchain-<runner>-zig-<version>.tar.gz` and attached at the tag from
//! that run, never built again. A package pinned to a release by its tag records each asset's
//! Zig package hash in `ci/workflow.json` (`toolchain`, which `generate` writes when the pin
//! moves), and its runs' toolchain job fetches the asset with `zig fetch` and refuses one
//! whose hash differs (`held_fetch.zig`); a package pinned to a commit builds the toolchain.
//! Std alone: the toolchain job runs `held_fetch.zig` with `zig run` before any of
//! preflight's dependencies is fetched, and `generate` records with the same names here.
const std = @import("std");
const Io = std.Io;
const input = @import("toolchain/input.zig");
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
/// or what Zig said where it failed otherwise.
pub const Fetched = union(enum) { hash: []const u8, missing, failed: []const u8 };

/// How many times a fetch is tried, the network failing it.
pub const attempts = 3;
/// The wait before each retry.
pub const backoff = [_]Io.Duration{ .fromSeconds(5), .fromSeconds(15) };

comptime {
    std.debug.assert(backoff.len == attempts - 1);
}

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

test "a job's fetch takes a quarter of the job's limit at the most, and never more than its own" {
    for ([_]struct { ?[]const u8, u31 }{ .{ null, 300 }, .{ "20", 300 }, .{ "107", 300 }, .{ "10", 150 }, .{ "1", 15 } }) |each| {
        try std.testing.expectEqual(each[1], try fetchSeconds(each[0]));
    }
    for ([_][]const u8{ "", "0", "-5", "soon", "70000" }) |text| try std.testing.expectError(error.InvalidJobTimeout, fetchSeconds(text));
}

/// `at` fetched by `zig` (`zig fetch`, which hashes what it fetched as a package) with
/// `environ` (this process's where null; its `ZIG_GLOBAL_CACHE_DIR` names the cache Zig keeps
/// it in): its package hash, or what Zig said on the last of `attempts` tries. A hash is Zig's
/// answer about the bytes, and never asked again. The tries and their waits take `within` at
/// the most (`fetchSeconds`), each two thirds of it at the most, as packages-fetch's: Zig's
/// fetch bounds no connection and no read, and a try that waited on one held the job.
/// Each retry is said to `retries`, where given, naming `at`.
pub fn fetch(io: Io, a: std.mem.Allocator, zig: []const u8, at: []const u8, environ: ?*const std.process.Environ.Map, within: Io.Duration, retries: ?*Io.Writer) !Fetched {
    // A release tree's file is looked for here: `zig fetch` takes a path that is not there for a
    // URL, and says what it makes of that one (`D:\...` has the scheme `D`).
    if (std.mem.find(u8, at, "://") == null) Io.Dir.cwd().access(io, at, .{}) catch |err| if (err == error.FileNotFound) return .missing;
    var said: []const u8 = "";
    const one: Io.Duration = .{ .nanoseconds = @divTrunc(within.nanoseconds * 2, 3) };
    const end = Io.Timestamp.now(io, .awake).addDuration(within);
    for (0..attempts) |attempt| {
        if (attempt != 0) {
            // No try is left the time to be made once its wait is over.
            if (Io.Timestamp.now(io, .awake).durationTo(end).nanoseconds <= backoff[attempt - 1].nanoseconds) break;
            if (retries) |w| {
                try w.print("held-fetch: {s}: {s}\nheld-fetch: try {d}/{d}\n", .{ at, said, attempt + 1, attempts });
                try w.flush();
            }
            try Io.sleep(io, backoff[attempt - 1], .awake);
        }
        const left = Io.Timestamp.now(io, .awake).durationTo(end);
        const limit: Io.Duration = if (left.nanoseconds < one.nanoseconds) left else one;
        const ran = input.run(a, io, &.{ zig, "fetch", at }, environ, .fetch, .{ .duration = .{ .raw = limit, .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {
                said = try a.print("no answer in {d} s", .{limit.toSeconds()});
                continue;
            },
            else => |e| return e,
        };
        const hash = std.mem.trim(u8, ran.stdout, " \t\r\n");
        if (ran.term == .exited and ran.term.exited == 0 and isHash(hash)) return .{ .hash = hash };
        said = std.mem.trim(u8, ran.stderr, " \t\r\n");
        if (absent(said)) return .missing;
        if (said.len == 0) said = try a.print("zig fetch ended {any} and printed no package hash", .{ran.term});
    }
    return .{ .failed = said };
}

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
    return a.print("{s} of preflight {s} ({s}) has the package hash {s}, and ci/workflow.json records {s}: refused, it is not the toolchain the package recorded when it pinned {s}", .{ name, tag, at, got, recorded, tag });
}

/// What `unpack` made of Zig's copy of an asset: the runner's programs, or an entry that is
/// none of them, by name, refused.
pub const Unpacked = union(enum) { programs, stray: []const u8 };

/// Zig 0.17 keeps a fetched package as `p/<hash>.tar.gz` in its global cache, one directory
/// named by the hash at its top: that tree, the one the hash is of, unpacked into `into`, each of
/// `runner`'s programs executable. Zig writes its copy with no file's mode (each 0664, where the
/// asset holds each program 0755), so a program taken from it ran as no program at all
/// (parallax's pinned job 155708443687: `.preflight-bin/linux/preflight: Permission denied`);
/// the mode is given here, and only to the runner's programs (`toolchain_name.Runner.programs`),
/// the asset's whole content (`carry release`): an entry that is none of them is refused,
/// `.stray`, and gains nothing.
pub fn unpack(io: Io, a: std.mem.Allocator, cache: []const u8, hash: []const u8, into: []const u8, runner: toolchain_name.Runner) !Unpacked {
    const kept = try std.Io.Dir.path.join(a, &.{ cache, "p", try a.print("{s}.tar.gz", .{hash}) });
    const file = try Io.Dir.cwd().openFile(io, kept, .{});
    defer file.close(io);
    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var gzip: std.compress.flate.Decompress = .init(&reader.interface, .gzip, window);
    try Io.Dir.cwd().createDirPath(io, into);
    var dir = try Io.Dir.cwd().openDir(io, into, .{ .iterate = true });
    defer dir.close(io);
    try std.tar.extract(io, dir, &gzip.reader, .{ .strip_components = 1 });
    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !runner.holds(entry.name)) return .{ .stray = try a.dupe(u8, entry.name) };
        try names.append(a, try a.dupe(u8, entry.name));
    }
    if (comptime Io.File.Permissions.has_executable_bit) for (names.items) |name| try dir.setFilePermissions(io, name, .executable_file, .{});
    return .programs;
}

test "an asset is named by its runner and found under its release's tag" {
    const a = std.testing.allocator;
    const at = try location(a, releases, "v0.20.0", "windows-arm");
    defer a.free(at);
    try std.testing.expectEqualStrings("https://github.com/pedronaugusto/preflight/releases/download/v0.20.0/toolchain-windows-arm.tar.gz", at);
    try std.testing.expect(isHash("N-V-__8AAAIAAAARMnAS_OIztCYO9IgCSYh4Q6UddU4uojyq"));
    for ([_][]const u8{ "", "a b", "a\"b", "a'b" }) |bad| try std.testing.expect(!isHash(bad));
}
