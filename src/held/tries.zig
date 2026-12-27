//! How long a failed fetch waits before it is tried again. A network that turns a fetch away (a
//! server's 403, 429 or 5xx, a connection refused) answers at once, so tries a few seconds apart are
//! all turned away within one refusal: clearance's job 157196956939 lost its three to one GitHub
//! refusal, in 16 s. A refused fetch waits 10 to 20 s, then twice that each time, at random within
//! the range so jobs refused together do not come back together, for as long as the tries may take.
//! A fetch that failed any other way (it stalled, its build is wrong) keeps the caller's own short
//! waits: a mistake in a `build.zig` costs seconds. The time the tries may take is for a network
//! that is down, so one that gave a package starts it again (`Tries.brought`): ztreesitter's 300
//! grammars took most of it in the first try, and one grammar cut in the second was never asked for
//! again. Std alone, as `held/toolchain.zig` is.
const std = @import("std");
const Io = std.Io;

/// What a failed try showed.
pub const Failure = union(enum) {
    /// The network turned it away; how long the server asked to be left alone, where it said.
    refused: ?Io.Duration,
    other,
};

/// The shortest wait after a first refusal.
pub const first_refusal: Io.Duration = .fromSeconds(10);
/// The most refusals waited out: 10, 20, 40, 80 and 160 s at the least, past any fetch's time.
const most_refusals = 5;

/// The tries of one fetch.
pub const Tries = struct {
    io: Io,
    /// The waits after failures that are no refusal, one each; none is left once they are used.
    short: []const Io.Duration,
    /// The shortest wait after the first refusal, doubled at each one after.
    first: Io.Duration = first_refusal,
    /// When no refusal is waited out any more: `within` after the first try began, or after the
    /// last one that brought a package ended.
    end: Io.Timestamp,
    within: Io.Duration,
    /// Past which no package moves `end`: half the job's time (`held.jobHalf`); null outside a job.
    last: ?Io.Timestamp = null,
    refusals: usize = 0,
    others: usize = 0,
    /// Why there is no next try, once `next` gave none.
    stopped: Stopped = .tries,
    /// Whether a package moved `end`, and whether it moved it as far as `last`.
    restarted: bool = false,
    at_last: bool = false,

    /// What ends the tries: the most there may be, the time without a package, or the job's half.
    pub const Stopped = enum { tries, time, job };

    pub fn init(io: Io, short: []const Io.Duration, within: Io.Duration) Tries {
        return .{ .io = io, .short = short, .within = within, .end = Io.Timestamp.now(io, .awake).addDuration(within) };
    }

    /// Starts the time again where a try left more packages in the store than were there `before`
    /// it (`stored`): a network that gives packages is not down. The refusals waited out stay
    /// counted, and `last` holds, whatever the tries bring.
    pub fn brought(t: *Tries, before: ?usize, after: ?usize) void {
        if ((after orelse return) <= (before orelse return)) return;
        var end = Io.Timestamp.now(t.io, .awake).addDuration(t.within);
        const at_last = if (t.last) |last| end.nanoseconds >= last.nanoseconds else false;
        if (at_last) end = t.last.?;
        if (end.nanoseconds <= t.end.nanoseconds) return;
        t.end = end;
        t.at_last = at_last;
        t.restarted = true;
    }

    /// How many tries have failed.
    pub fn failed(t: Tries) usize {
        return t.refusals + t.others;
    }

    /// The wait before the next try, the last having failed so; null where none is to be made, and
    /// `stopped` says why.
    pub fn next(t: *Tries, failure: Failure) ?Io.Duration {
        t.stopped = .tries;
        switch (failure) {
            .other => {
                defer t.others += 1;
                return if (t.others < t.short.len) t.short[t.others] else null;
            },
            .refused => |asked| {
                defer t.refusals += 1;
                if (t.refusals >= most_refusals) return null;
                const least = t.first.nanoseconds << @intCast(t.refusals);
                var random: [8]u8 = undefined;
                t.io.random(&random);
                // Whole milliseconds, as the wait is said.
                const spread = @divTrunc(least, std.time.ns_per_ms) + 1;
                const more = @rem(@as(i96, std.mem.readInt(u64, &random, .little)), spread) * std.time.ns_per_ms;
                const wait: Io.Duration = .{ .nanoseconds = @max(least + more, if (asked) |a| a.nanoseconds else 0) };
                // The time left is the next try's too.
                if (wait.nanoseconds < Io.Timestamp.now(t.io, .awake).durationTo(t.end).nanoseconds) return wait;
                t.stopped = if (t.at_last) .job else .time;
                return null;
            },
        }
    }

    /// Why no other try is made, for the line that gives up.
    pub fn writeStopped(t: Tries, w: *Io.Writer) Io.Writer.Error!void {
        switch (t.stopped) {
            .tries => try w.writeAll("the most there may be"),
            .time => try w.print("no time for another in the {d} s they have {s}", .{ t.within.toSeconds(), if (t.restarted) "after the last package that came" else "without a package" }),
            .job => try w.writeAll("no time for another in half the job's limit, where they end whatever they bring"),
        }
    }
};

/// How many packages the store of Zig's global cache `cache` holds (each an entry of its `p`), none
/// where it has no store yet and null where it cannot be read. Another build that fills the same
/// store meanwhile counts as the try's own: that costs time alone, which the most refusals and the
/// job's half still bound.
pub fn stored(io: Io, cache: []const u8) ?usize {
    var global = Io.Dir.cwd().openDir(io, cache, .{}) catch |err| return if (err == error.FileNotFound) 0 else null;
    defer global.close(io);
    var store = global.openDir(io, "p", .{ .iterate = true }) catch |err| return if (err == error.FileNotFound) 0 else null;
    defer store.close(io);
    var count: usize = 0;
    var entries = store.iterate();
    while (entries.next(io) catch return null) |_| count += 1;
    return count;
}

/// What Zig 0.17 says of a package the network did not give it (`lib/compiler/Maker/Fetch.zig`),
/// as it reaches what ran it through `zig build`, `zig fetch` or bay. A server's 404 is none.
pub const zig_words = [_][]const u8{
    "server connection failed: ",
    "HTTP request failed: ",
    "HTTP response read failure: ",
    "invalid HTTP response: ",
    "unable to discover remote git server capabilities: ",
    "unable to list refs: ",
    "unable to iterate refs: ",
    "unable to create fetch stream: ",
};
/// What it says of a package it was unpacking as the connection was cut, and the errors it names
/// after it then. Any other there is the package's or the machine's own: a full disk, a bad archive.
const zig_unpacking = [_][]const u8{
    "unable to unpack git files: ",
    "unable to unpack tarball to temporary directory: ",
    "unable to decompress tarball: ",
    "failed reading resource: ",
};
const zig_cut = [_][]const u8{ "ReadFailed", "EndOfStream", "UnexpectedEndOfStream" };
/// What it says of any other status than 200, the status after it.
pub const zig_status = "bad HTTP response code: '";

/// What git says of a server that refused it or could not be reached, a status after the first.
const git_status = "The requested URL returned error: ";
const git_words = [_][]const u8{ "Failed to connect to ", "Could not resolve host: ", "Connection reset by peer" };

/// What a try's output shows of its failure: refused, where Zig or git says so.
pub fn read(output: []const u8) Failure {
    for (zig_words ++ git_words) |words| if (std.mem.find(u8, output, words) != null) return .{ .refused = null };
    for (zig_unpacking) |words| {
        var rest = output;
        while (std.mem.find(u8, rest, words)) |at| {
            rest = rest[at + words.len ..];
            for (zig_cut) |cut| if (std.mem.startsWith(u8, rest, cut)) return .{ .refused = null };
        }
    }
    for ([_][]const u8{ zig_status, git_status }) |words| {
        var rest = output;
        while (std.mem.find(u8, rest, words)) |at| {
            rest = rest[at + words.len ..];
            if (statusRefuses(rest)) return .{ .refused = null };
        }
    }
    return .other;
}

/// Whether `text` starts with a status that says to come back later (`refuses`).
fn statusRefuses(text: []const u8) bool {
    return refuses(std.fmt.parseInt(u10, text[0..@min(text.len, 3)], 10) catch return false);
}

/// Whether an HTTP status says to come back later: too many requests, the server's own failure, or
/// a 403, which GitHub answers in passing for a release's asset that is there (strand-schema's run
/// 52072933531: three in 20 s, and the file a minute later). One that stays costs the tries' time.
pub fn refuses(status: u10) bool {
    return status == 403 or status == 429 or (status >= 500 and status < 600);
}

/// What a `Retry-After` header asks for, given in seconds; null for a date, which the waits here
/// stand in for.
pub fn retryAfter(value: []const u8) ?Io.Duration {
    return .fromSeconds(std.fmt.parseInt(u31, std.mem.trim(u8, value, " \t"), 10) catch return null);
}

test "a refusal is waited out longer each time, at random within its range, until the fetch's time is up; another failure keeps the short waits" {
    const io = std.testing.io;
    const short = [_]Io.Duration{ .fromSeconds(5), .fromSeconds(15) };
    var tries: Tries = .init(io, &short, .fromSeconds(3600));
    for ([_]i64{ 10, 20, 40, 80, 160 }) |least| {
        const wait = tries.next(.{ .refused = null }).?;
        try std.testing.expect(wait.toSeconds() >= least and wait.toMilliseconds() <= 2 * least * 1000);
    }
    try std.testing.expectEqual(null, tries.next(.{ .refused = null }));
    // The refusals used none of the short waits.
    for (short) |wait| try std.testing.expectEqual(wait.nanoseconds, tries.next(.other).?.nanoseconds);
    try std.testing.expectEqual(null, tries.next(.other));
    try std.testing.expectEqual(@as(usize, 9), tries.failed());
    // No try is left the time to be made once a longer wait is over.
    var brief: Tries = .init(io, &short, .fromSeconds(9));
    try std.testing.expectEqual(null, brief.next(.{ .refused = null }));
    // Two jobs refused together do not come back together.
    var one: Tries = .init(io, &.{}, .fromSeconds(3600));
    var two: Tries = .init(io, &.{}, .fromSeconds(3600));
    var apart = false;
    for (0..3) |_| apart = apart or one.next(.{ .refused = null }).?.nanoseconds != two.next(.{ .refused = null }).?.nanoseconds;
    try std.testing.expect(apart);
}

test "a package starts the tries' time again and never their number, no further than the last they have" {
    const io = std.testing.io;
    const hour: Io.Duration = .fromSeconds(3600);
    var tries: Tries = .init(io, &.{}, hour);
    for (0..most_refusals) |k| {
        const end = tries.end;
        tries.brought(k, k + 1);
        try std.testing.expect(tries.end.nanoseconds >= end.nanoseconds and tries.restarted);
        try std.testing.expect(tries.next(.{ .refused = null }) != null);
    }
    tries.brought(5, 6);
    try std.testing.expectEqual(null, tries.next(.{ .refused = null }));
    try std.testing.expectEqual(.tries, tries.stopped);
    // No package more, fewer, or a store that could not be read: the time is as it was.
    var none: Tries = .init(io, &.{}, .fromSeconds(9));
    const was = none.end;
    for ([_][2]?usize{ .{ 3, 3 }, .{ 3, 2 }, .{ null, 3 }, .{ 3, null } }) |counts| none.brought(counts[0], counts[1]);
    try std.testing.expectEqual(was.nanoseconds, none.end.nanoseconds);
    try std.testing.expectEqual(null, none.next(.{ .refused = null }));
    try std.testing.expectEqual(.time, none.stopped);
    // The last they have holds, and a time that is past it already stays.
    var job: Tries = .init(io, &.{}, .fromSeconds(5));
    job.last = job.end.addDuration(.fromSeconds(1));
    try std.Io.sleep(io, .fromMilliseconds(1500), .awake);
    job.brought(0, 1);
    try std.testing.expectEqual(job.last.?.nanoseconds, job.end.nanoseconds);
    try std.testing.expectEqual(null, job.next(.{ .refused = null }));
    try std.testing.expectEqual(.job, job.stopped);
    var late: Tries = .init(io, &.{}, hour);
    late.last = Io.Timestamp.now(io, .awake);
    const first = late.end;
    late.brought(0, 1);
    try std.testing.expectEqual(first.nanoseconds, late.end.nanoseconds);
}

test "a store's packages are counted, none where there is no store yet" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const cache = buffer[0..try tmp.dir.realPathFile(io, ".", &buffer)];
    try std.testing.expectEqual(@as(?usize, 0), stored(io, cache));
    try tmp.dir.createDirPath(io, "p");
    for ([_][]const u8{ "p/one.tar.gz", "p/two.tar.gz" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
    try std.testing.expectEqual(@as(?usize, 2), stored(io, cache));
}

test "a server that says how long to stay away is left alone that long, or given up where the fetch has not the time" {
    var tries: Tries = .init(std.testing.io, &.{}, .fromSeconds(300));
    try std.testing.expectEqual(@as(i64, 90), tries.next(.{ .refused = retryAfter(" 90 ") }).?.toSeconds());
    try std.testing.expect(tries.next(.{ .refused = retryAfter("1") }).?.toSeconds() >= 20);
    try std.testing.expectEqual(null, tries.next(.{ .refused = retryAfter("3600") }));
    try std.testing.expectEqual(null, retryAfter("Wed, 23 Dec 2026 07:28:00 GMT"));
}

test "Zig's and git's words for a network that refused are read, and a missing package or a broken build is none" {
    for ([_][]const u8{
        "/w/build.zig.zon:9:20: error: unable to discover remote git server capabilities: ProtocolError\n            .url = \"git+https://github.com/o/r#abc\",\nbay: could not fetch r as it is pinned\n",
        "error: bad HTTP response code: '503 Service Unavailable'\n",
        "error: bad HTTP response code: '403 Forbidden'\n",
        // The connection cut as the package came in.
        "error: unable to unpack git files: ReadFailed\n",
        "error: unable to unpack tarball to temporary directory: UnexpectedEndOfStream\n",
        "error: bad HTTP response code: '404 Not Found'\nerror: bad HTTP response code: '429 Too Many Requests'\n",
        "fatal: unable to access 'https://github.com/o/r/': The requested URL returned error: 502\n",
        "fatal: unable to access 'https://github.com/o/r/': Could not resolve host: github.com\n",
    }) |said| try std.testing.expectEqual(.refused, std.meta.activeTag(read(said)));
    for ([_][]const u8{
        "",
        "build.zig:3:5: error: expected ';' after statement\n",
        "error: bad HTTP response code: '404 Not Found'\n",
        "error: ref not found: v9.9.9\n",
        "error: unable to unpack git files: NoSpaceLeft\n",
        "fatal: unable to access 'http://127.0.0.1:1/r/': Operation too slow. Less than 1024 bytes/sec transferred the last 30 seconds\n",
    }) |said| try std.testing.expectEqual(.other, std.meta.activeTag(read(said)));
}
