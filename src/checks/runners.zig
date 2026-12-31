//! The run's last job (`runners`): the jobs GitHub never gave a runner, named. GitHub
//! cancels a job it queued and no runner took ("The job was not acquired by Runner of type
//! hosted even after multiple attempts"), and the job ends cancelled, with no runner and no
//! step; its gate result is then `cancelled`, which no later job reads as red, so a release
//! run could end with a platform's tests never run and nothing failing by name
//! (macOS jobs queued 78 to 111
//! minutes). The job reads the run's jobs from the Actions API itself (the token's
//! `actions: read`) and fails on each such job, with the minutes it was queued. The run is
//! never retried: a person dispatches it again, who sees why. A scheduled run, which nobody waits
//! for, names the job and does not fail: it writes no proof, whose job needs every job's success,
//! and ends cancelled. A read of the listing that
//! GitHub answers 5xx is asked again, a bounded number of times: one 502 to a shell
//! `gh api` call turned relic's all-green gate red.
const std = @import("std");
const aegis = @import("aegis");
const almanac = @import("almanac");
const src = @import("source.zig");
const command = @import("command.zig");
const github = @import("github.zig");
const transfer = @import("transfer.zig");
const matrix = @import("matrix.zig");

/// A job GitHub cancelled before any runner took it.
pub const Unserved = struct {
    name: []const u8,
    /// From the job's creation to its cancellation, in whole minutes.
    minutes: i64,
    /// Whether its result is the run's: a job named non-blocking (Zig master's) is not.
    blocking: bool,
};

/// The jobs of `pages` (the Actions API's job listings of one run attempt, as `jobPages` reads
/// them: an array of pages, each with its `jobs`)
/// that ended cancelled with no runner and no step after a minute or more queued.
pub fn unserved(a: std.mem.Allocator, pages: src.Value) ![]const Unserved {
    var found: std.ArrayList(Unserved) = .empty;
    for (try src.items(pages)) |page| for (try src.items(src.get(page, "jobs"))) |job| {
        if (!std.mem.eql(u8, try src.string(src.get(job, "conclusion"), ""), "cancelled")) continue;
        // A runner that took the job is named, and its id is never 0.
        if (try src.number(src.get(job, "runner_id"), 0) != 0) continue;
        if ((try src.items(src.get(job, "steps"))).len != 0) continue;
        const created = try seconds(try src.string(src.get(job, "created_at"), ""));
        const completed = try seconds(try src.string(src.get(job, "completed_at"), ""));
        // One a cancelled run made and cancelled at once (a job waiting on others, as the
        // profile) waited for no runner: a job GitHub never gave one was queued a minute or more.
        if (completed - created < 60) continue;
        const name = try src.string(src.get(job, "name"), "(unnamed)");
        try found.append(a, .{ .name = name, .minutes = @divFloor(completed - created, 60), .blocking = blocking(name) });
    };
    return found.items;
}

/// Whether the run takes a job's result: one whose name ends as a non-blocking job's does (Zig
/// master's, and a declared job marked `advisory`) shows its result and takes none.
fn blocking(name: []const u8) bool {
    return !std.mem.endsWith(u8, name, matrix.advisory_ending);
}

/// The run attempt whose jobs the job reads: the API's base, the repository, the run, its
/// attempt and the job's token.
pub const Run = struct {
    api: []const u8,
    repository: []const u8,
    id: []const u8,
    attempt: []const u8,
    token: []const u8,

    /// The run of the job `env` is the environment of: the variables GitHub sets in every job
    /// (`GITHUB_API_URL` its API, a server's own where it is not github.com) and the token the
    /// caller passes as `GITHUB_TOKEN`. A variable not set is named, and null returned.
    pub fn ofJob(c: *src.Context, env: *const std.process.Environ.Map) ?Run {
        var missing = false;
        var run: Run = undefined;
        inline for (.{ .{ "repository", "GITHUB_REPOSITORY" }, .{ "id", "GITHUB_RUN_ID" }, .{ "attempt", "GITHUB_RUN_ATTEMPT" }, .{ "token", "GITHUB_TOKEN" } }) |each| {
            @field(run, each[0]) = env.get(each[1]) orelse blk: {
                c.fail("runners: {s} is not set: the job reads its run's jobs from the Actions API, with the token's actions: read", .{each[1]});
                missing = true;
                break :blk "";
            };
        }
        run.api = env.get("GITHUB_API_URL") orelse "https://api.github.com";
        return if (missing) null else run;
    }
};

/// The jobs on one page of the listing, the API's most.
const per_page = 100;

/// Every page of `run`'s jobs as the Actions API lists them, in one array, as `unserved` reads
/// them. A page GitHub answers 5xx, or whose transfer fails or receives nothing for `quiet`, is
/// asked again after each of `waits`. Any other status, or the last try's failure, is the job's
/// own failure, named with its page; the result is then null.
pub fn jobPages(c: *src.Context, run: Run, waits: []const std.Io.Duration, quiet: std.Io.Duration) !?src.Value {
    var pages: std.ArrayList(src.Value) = .empty;
    var listed: usize = 0;
    var page: usize = 1;
    while (true) : (page += 1) {
        const url = try c.a.print("{s}/repos/{s}/actions/runs/{s}/attempts/{s}/jobs?per_page={d}&page={d}", .{ run.api, run.repository, run.id, run.attempt, per_page, page });
        const value = (try pageOf(c, run.token, url, waits, quiet)) orelse return null;
        try pages.append(c.a, value);
        const jobs = (try src.items(src.get(value, "jobs"))).len;
        listed += jobs;
        // The last page is the one short of a whole, or the one that reaches the count.
        if (jobs < per_page or listed >= try src.number(src.get(value, "total_count"), 0)) break;
    }
    return .{ .array = pages.items };
}

/// One page of the listing at `url`, asked again after each of `waits` while GitHub answers
/// 5xx or the transfer fails, one that receives nothing for `quiet` among them; null, its
/// failure named, on any other status or the last try.
fn pageOf(c: *src.Context, token: []const u8, url: []const u8, waits: []const std.Io.Duration, quiet: std.Io.Duration) !?src.Value {
    for (0..waits.len + 1) |attempt| {
        if (attempt != 0) try std.Io.sleep(c.io, waits[attempt - 1], .awake);
        const last = attempt == waits.len;
        const answer = github.get(c, token, url, quiet) catch |err| {
            if (last) {
                c.fail("runners: {s}: {t}, {d} times", .{ url, err, attempt + 1 });
                return null;
            }
            c.report("runners: {s}: {t}; try {d}/{d}\n", .{ url, err, attempt + 2, waits.len + 1 });
            continue;
        };
        const status = answer.status;
        if (status == .ok) return try src.parseValue(c.a, answer.body);
        if (status.class() != .server_error) {
            c.fail("runners: {s} answered {d}: {s}", .{ url, @backingInt(status), answer.body });
            return null;
        }
        if (last) {
            c.fail("runners: {s} answered {d}, {d} times", .{ url, @backingInt(status), attempt + 1 });
            return null;
        }
        c.report("runners: {s} answered {d}; try {d}/{d}\n", .{ url, @backingInt(status), attempt + 2, waits.len + 1 });
    }
    unreachable;
}

/// `runners`: fails on each job of its run that GitHub never gave a runner, the run's jobs read
/// from the Actions API, or names it alone in a scheduled run (`judge`). A non-blocking job's own
/// failure is its advisory report's to name, in the summary and a warning.
pub fn check(c: *src.Context, env: *const std.process.Environ.Map) !void {
    const run = Run.ofJob(c, env) orelse return;
    const pages = (try jobPages(c, run, &command.backoff, transfer.quiet_limit)) orelse return;
    judge(c, try unserved(c.a, pages), std.mem.eql(u8, env.get("GITHUB_EVENT_NAME") orelse "", "schedule"));
}

/// Names each job of `listed` and fails on a blocking one, but in a `scheduled` run.
fn judge(c: *src.Context, listed: []const Unserved, scheduled: bool) void {
    for (listed) |job| if (job.blocking and scheduled) {
        c.report("runners: {s}: queued {d} min and cancelled before any runner took it; its tests never ran. A scheduled run does not fail for it, and proves nothing of this commit\n", .{ job.name, job.minutes });
    } else if (job.blocking) {
        c.fail("runners: {s}: queued {d} min and cancelled before any runner took it; its tests never ran. Dispatch the run again", .{ job.name, job.minutes });
    } else c.report("runners: {s}: queued {d} min and cancelled before any runner took it; it blocks nothing\n", .{ job.name, job.minutes });
    if (listed.len == 0) c.report("runners: every job of the run that was queued had a runner\n", .{});
}

/// Seconds since the epoch of a timestamp as the API writes one, `2026-11-16T15:25:14Z`: exactly
/// RFC 3339's date-time (almanac's `text.strict`), read by almanac's calendar, so a day the month
/// does not have (February 31) is refused, never carried into the next month.
pub fn seconds(text: []const u8) error{InvalidTimestamp}!i64 {
    if (!almanac.text.strict.isDateTime(text)) return error.InvalidTimestamp;
    const at = almanac.text.parseTimestamp(text, .{}) catch return error.InvalidTimestamp;
    const whole = almanac.instant.convert(aegis.units.Instant(.real, .second, i64), at, .floor) catch return error.InvalidTimestamp;
    return whole.raw();
}

test "a timestamp the API writes reads as seconds since the epoch" {
    try std.testing.expectEqual(@as(i64, 0), try seconds("1970-01-01T00:00:00Z"));
    try std.testing.expectEqual(@as(i64, 951782400), try seconds("2000-02-29T00:00:00Z"));
    try std.testing.expectEqual(@as(i64, 1794842714), try seconds("2026-11-16T15:25:14Z"));
    // An offset names the same instant; RFC 3339 writes either.
    try std.testing.expectEqual(@as(i64, 1794842714), try seconds("2026-11-16T16:25:14+01:00"));
    for ([_][]const u8{ "", "2026-11-16 15:25:14Z", "2026-13-01T00:00:00Z", "2026-02-31T00:00:00Z", "2025-02-29T00:00:00Z", "2026-11-16T15:25:14", "2026-1x-16T15:25:14Z" }) |bad| {
        try std.testing.expectError(error.InvalidTimestamp, seconds(bad));
    }
}

test "the jobs GitHub never gave a runner are named with their minutes queued, and no other" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // hull's run, attempt 1, as the API listed it, in two pages; a job a runner
    // took and then cancelled, a skipped job and a green one beside them.
    const listing =
        \\[{"total_count":7,"jobs":[
        \\ {"name":"gate / test (macos-latest, Debug)","conclusion":"cancelled","runner_id":0,"runner_name":"","steps":[],"created_at":"2026-11-16T15:25:14Z","completed_at":"2026-11-16T16:43:56Z"},
        \\ {"name":"gate / test (ubuntu-latest, Debug)","conclusion":"success","runner_id":1000123,"runner_name":"GitHub Actions 1000123","steps":[{"name":"Set up job"}],"created_at":"2026-11-16T15:25:14Z","completed_at":"2026-11-16T15:40:02Z"},
        \\ {"name":"gate / test (windows-latest, Debug)","conclusion":"cancelled","runner_id":1000456,"runner_name":"GitHub Actions 1000456","steps":[{"name":"Set up job"}],"created_at":"2026-11-16T15:25:14Z","completed_at":"2026-11-16T15:50:00Z"}
        \\]},{"total_count":7,"jobs":[
        \\ {"name":"gate / compile (macos-latest, ReleaseSmall)","conclusion":"cancelled","runner_id":null,"runner_name":null,"steps":[],"created_at":"2026-11-16T15:25:15Z","completed_at":"2026-11-16T16:45:37Z"},
        \\ {"name":"gate / Zig master (Linux Debug, non-blocking)","conclusion":"cancelled","runner_id":0,"runner_name":"","steps":[],"created_at":"2026-11-16T15:25:15Z","completed_at":"2026-11-16T15:31:15Z"},
        \\ {"name":"gate / profile","conclusion":"cancelled","runner_id":null,"runner_name":null,"steps":[],"created_at":"2026-11-17T19:43:09Z","completed_at":"2026-11-17T19:43:09Z"},
        \\ {"name":"gate / execute","conclusion":"skipped","runner_id":0,"runner_name":"","steps":[],"created_at":"2026-11-16T16:45:38Z","completed_at":"2026-11-16T16:45:38Z"}
        \\]}]
    ;
    const pages = try src.parseValue(a, listing);
    const found = try unserved(a, pages);
    try std.testing.expectEqual(@as(usize, 3), found.len);
    try std.testing.expectEqualStrings("gate / test (macos-latest, Debug)", found[0].name);
    try std.testing.expectEqual(@as(i64, 78), found[0].minutes);
    try std.testing.expectEqualStrings("gate / compile (macos-latest, ReleaseSmall)", found[1].name);
    try std.testing.expectEqual(@as(i64, 80), found[1].minutes);
    try std.testing.expect(found[0].blocking and found[1].blocking);
    try std.testing.expectEqualStrings("gate / Zig master (Linux Debug, non-blocking)", found[2].name);
    try std.testing.expectEqual(@as(i64, 6), found[2].minutes);
    try std.testing.expect(!found[2].blocking);
    try std.testing.expectEqual(@as(usize, 0), (try unserved(a, try src.parseValue(a, "[{\"jobs\":[]}]"))).len);
}

test "a job no runner took fails the run a person or a push started, and is named alone in a scheduled one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const listed = [_]Unserved{ .{ .name = "gate / test (macos-latest, Debug)", .minutes = 78, .blocking = true }, .{ .name = "gate / Zig master (Linux Debug, non-blocking)", .minutes = 6, .blocking = false } };
    for ([_]bool{ false, true }, [_]usize{ 1, 0 }, [_][]const u8{ "Dispatch the run again", "A scheduled run does not fail for it, and proves nothing of this commit" }) |scheduled, errors, said| {
        var held: std.Io.Writer.Allocating = .init(arena.allocator());
        var c: src.Context = .{ .a = arena.allocator(), .io = std.testing.io, .held = &held };
        judge(&c, &listed, scheduled);
        try std.testing.expectEqual(errors, c.errors);
        try std.testing.expect(std.mem.find(u8, held.written(), "gate / test (macos-latest, Debug): queued 78 min and cancelled before any runner took it; its tests never ran. ") != null);
        try std.testing.expect(std.mem.find(u8, held.written(), said) != null);
        try std.testing.expect(std.mem.find(u8, held.written(), "queued 6 min and cancelled before any runner took it; it blocks nothing") != null);
    }
}

test "a job's result is the run's whatever its name says before its end, and an advisory job's is not" {
    for ([_][]const u8{ "gate / non-blocking sockets", "gate / test (non-blocking) shard 1/2", "gate / test (macos-latest, Debug)" }) |name| {
        try std.testing.expect(blocking(name));
    }
    for ([_][]const u8{ "gate / Zig master (Linux Debug, non-blocking)", "gate / git master shard 1/2 (non-blocking)" }) |name| {
        try std.testing.expect(!blocking(name));
    }
}

test "the jobs read asks a page GitHub answers 5xx again, reads every page with the job's token, and fails named where no retry mends it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The fake Actions API, test code: one connection per answer, in order, each request's
    // line and bearer kept for the test to read.
    const Fake = struct {
        const Answer = struct { status: u16, body: []const u8 };

        fn serve(server: *std.Io.net.Server, answers: []const Answer, seen: *std.ArrayList([]const u8), gpa: std.mem.Allocator) !void {
            const io = std.testing.io;
            for (answers) |answer| {
                const stream = try server.accept(io);
                defer stream.close(io);
                var in: [4096]u8 = undefined;
                var reader = stream.reader(io, &in);
                // The request is read whole before the answer: a connection closed with it
                // unread resets under the response.
                var line: ?[]const u8 = null;
                var bearer: []const u8 = "";
                while (true) {
                    const header = std.mem.trimEnd(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n");
                    if (header.len == 0) break;
                    if (line == null) line = try gpa.dupe(u8, header) else if (std.ascii.startsWithIgnoreCase(header, "authorization: ")) bearer = try gpa.dupe(u8, header["authorization: ".len..]);
                }
                try seen.append(gpa, try gpa.print("{s} {s}", .{ line.?, bearer }));
                var out: [256]u8 = undefined;
                var writer = stream.writer(io, &out);
                try writer.interface.print("HTTP/1.1 {d} X\r\ncontent-length: {d}\r\ncontent-type: application/json\r\nconnection: close\r\n\r\n{s}", .{ answer.status, answer.body.len, answer.body });
                try writer.interface.flush();
                try stream.shutdown(io, .send);
            }
        }

        /// `answers` served to `jobPages` of run 7 attempt 2 of o/r with token t, no wait
        /// between tries: the listing, the requests the API saw and the context's errors.
        fn read(gpa: std.mem.Allocator, answers: []const Answer) !struct { ?src.Value, []const []const u8, usize } {
            const io = std.testing.io;
            const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
            var server = try address.listen(io, .{});
            defer server.deinit(io);
            var seen: std.ArrayList([]const u8) = .empty;
            const serving = try std.Thread.spawn(.{}, serve, .{ &server, answers, &seen, gpa });
            var c: src.Context = .{ .a = gpa, .io = io };
            const run: Run = .{ .api = try gpa.print("http://127.0.0.1:{d}", .{server.socket.address.getPort()}), .repository = "o/r", .id = "7", .attempt = "2", .token = "t" };
            const pages = try jobPages(&c, run, &.{ .zero, .zero }, .fromSeconds(30));
            serving.join();
            return .{ pages, seen.items, c.errors };
        }
    };
    // A 502, then a whole first page (100 jobs, one unserved) and a second with the 101st.
    {
        var first: std.Io.Writer.Allocating = .init(a);
        try first.writer.writeAll("{\"total_count\":101,\"jobs\":[");
        for (0..per_page) |i| try first.writer.print("{s}{{\"name\":\"job {d}\",\"conclusion\":\"{s}\",\"runner_id\":{d},\"steps\":[],\"created_at\":\"2026-12-01T10:00:00Z\",\"completed_at\":\"2026-12-01T11:00:00Z\"}}", .{ if (i == 0) "" else ",", i, if (i == 42) "cancelled" else "success", @as(u32, if (i == 42) 0 else 9) });
        try first.writer.writeAll("]}");
        const second = "{\"total_count\":101,\"jobs\":[{\"name\":\"job 100\",\"conclusion\":\"success\",\"runner_id\":9,\"steps\":[{\"name\":\"Set up job\"}],\"created_at\":\"2026-12-01T10:00:00Z\",\"completed_at\":\"2026-12-01T10:05:00Z\"}]}";
        const pages, const seen, const errors = try Fake.read(a, &.{
            .{ .status = 502, .body = "{\"message\":\"Server Error\"}" },
            .{ .status = 200, .body = first.written() },
            .{ .status = 200, .body = second },
        });
        try std.testing.expectEqual(@as(usize, 0), errors);
        try std.testing.expectEqual(@as(usize, 3), seen.len);
        const one = "GET /repos/o/r/actions/runs/7/attempts/2/jobs?per_page=100&page=1 HTTP/1.1 Bearer t";
        try std.testing.expectEqualStrings(one, seen[0]);
        try std.testing.expectEqualStrings(one, seen[1]);
        try std.testing.expectEqualStrings("GET /repos/o/r/actions/runs/7/attempts/2/jobs?per_page=100&page=2 HTTP/1.1 Bearer t", seen[2]);
        try std.testing.expectEqual(@as(usize, 2), (try src.items(pages.?)).len);
        const found = try unserved(a, pages.?);
        try std.testing.expectEqual(@as(usize, 1), found.len);
        try std.testing.expectEqualStrings("job 42", found[0].name);
        try std.testing.expectEqual(@as(i64, 60), found[0].minutes);
    }
    // A 404 is the listing's answer: asked once.
    {
        const pages, const seen, const errors = try Fake.read(a, &.{.{ .status = 404, .body = "{\"message\":\"Not Found\"}" }});
        try std.testing.expect(pages == null);
        try std.testing.expectEqual(@as(usize, 1), seen.len);
        try std.testing.expectEqual(@as(usize, 1), errors);
    }
    // 5xx on every try: three asks, then the failure.
    {
        const pages, const seen, const errors = try Fake.read(a, &.{ .{ .status = 502, .body = "" }, .{ .status = 503, .body = "" }, .{ .status = 500, .body = "" } });
        try std.testing.expect(pages == null);
        try std.testing.expectEqual(@as(usize, 3), seen.len);
        try std.testing.expectEqual(@as(usize, 1), errors);
    }
}

test "a listing GitHub accepts the read of and never answers is asked again, each try bounded, and fails named" {
    const heldpins = @import("heldpins.zig");
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var silent: heldpins.Silent = .{ .server = .init(try address.listen(io, .{})) };
    defer silent.server.deinit(io);
    var group: std.Io.Group = .init;
    try group.concurrent(io, heldpins.Silent.hold, .{ &silent, io });
    // The test's own deadline: unbounded, a try waits on the server for ever.
    try group.concurrent(io, heldpins.Silent.cut, .{ &silent, io, .fromSeconds(8) });
    defer {
        group.cancel(io);
        silent.closeHeld(io);
    }
    var said: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .held = &said };
    const run: Run = .{ .api = try a.print("http://127.0.0.1:{d}", .{silent.server.borrow().socket.address.getPort()}), .repository = "o/r", .id = "7", .attempt = "2", .token = "t" };
    const started: std.Io.Clock.Timestamp = .now(io, .awake);
    try std.testing.expect(try jobPages(&c, run, &.{.zero}, .fromMilliseconds(300)) == null);
    try std.testing.expect(started.durationTo(.now(io, .awake)).raw.nanoseconds < 6 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, said.written(), "per_page=100&page=1: Timeout; try 2/2\n") != null);
    try std.testing.expect(std.mem.find(u8, said.written(), "per_page=100&page=1: Timeout, 2 times\n") != null);
}

test "the job's run is read from the variables GitHub sets, and each one missing is named" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    var c: src.Context = .{ .a = a, .io = std.testing.io };
    try env.put("GITHUB_REPOSITORY", "o/r");
    try env.put("GITHUB_RUN_ID", "7");
    try std.testing.expect(Run.ofJob(&c, &env) == null);
    try std.testing.expectEqual(@as(usize, 2), c.errors);
    try env.put("GITHUB_RUN_ATTEMPT", "2");
    try env.put("GITHUB_TOKEN", "t");
    c.errors = 0;
    const run = Run.ofJob(&c, &env).?;
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try std.testing.expectEqualStrings("https://api.github.com", run.api);
    try std.testing.expectEqualStrings("2", run.attempt);
}
