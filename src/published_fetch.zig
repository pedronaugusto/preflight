//! `<name> <commit> <into> [--api BASE] [--keep] [--limit SECONDS]`: the toolchain job takes the toolchain preflight's own
//! run built for the pinned commit and runner, kept ninety days as the artifact `name`; with
//! `--keep`, what is published to join a toolchain already in `into` (the Maker preflight's run
//! compiled on the runner's own kind, `zig-maker-<commit>-<runner>`), which a miss leaves as it was. It asks
//! GitHub's API for the newest unexpired artifact of that name (GH_TOKEN) that a run of
//! preflight's own code at `commit` uploaded, downloads its zip,
//! and unpacks the toolchain's tar it holds (`carry.zig`) into `into`, each program
//! executable. What it takes is made beside `into` and moved there once whole, so a try that
//! stops on the way leaves nothing of itself in what the job keeps and packs. It writes `found=true` to the step's outputs (GITHUB_OUTPUT) when it took one,
//! else `found=false`: none published, or none readable, which the job then builds. Zig's client
//! bounds no connection and no read, so each answer has a bound here (`answer_limit`): a server
//! that takes the connection and stops costs that, and not the job. Std
//! alone: run with `zig run` before any of preflight's programs exists.
const std = @import("std");
const carry = @import("carry.zig");

const usage = "published-fetch: usage: <name> <commit> <into> [--api BASE] [--keep] [--limit SECONDS]";
const repository = "pedronaugusto/preflight";
/// The archive an artifact of preflight's run holds: the toolchain's, or a Maker's laid out under
/// the runner's directory as the toolchain is.
pub const archive = "toolchain.tar";
/// The longest an answer may take, its connection and its whole body (`--limit`'s, else). A
/// toolchain is some tens of megabytes, seconds of a hosted runner's network; what a slower one
/// brings is no quicker than what a miss costs, a build of it, or a job's own Maker.
const answer_limit: std.Io.Duration = .fromSeconds(60);

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 4) fail("{s}\n", .{usage});
    const name = args[1];
    const commit = args[2];
    const into = args[3];
    var api: []const u8 = "https://api.github.com";
    var keep = false;
    var limit = answer_limit;
    var index: usize = 4;
    while (index < args.len) : (index += 1) {
        if (std.mem.eql(u8, args[index], "--keep")) {
            keep = true;
        } else if (std.mem.eql(u8, args[index], "--api") and index + 1 < args.len) {
            index += 1;
            api = args[index];
        } else if (std.mem.eql(u8, args[index], "--limit") and index + 1 < args.len) {
            index += 1;
            limit = .fromSeconds(std.fmt.parseInt(u31, args[index], 10) catch fail("{s}\n", .{usage}));
        } else fail("{s}\n", .{usage});
    }
    const output = init.environ_map.get("GITHUB_OUTPUT") orelse fail("published-fetch: the step has no GITHUB_OUTPUT\n", .{});
    const token = init.environ_map.get("GH_TOKEN") orelse fail("published-fetch: GH_TOKEN names no token\n", .{});
    const otherwise = if (keep) "; the jobs compile their own" else "; building it";
    const found = take(io, a, .{ .base = api, .token = token, .limit = limit }, name, commit, into, otherwise) catch |err| blk: {
        std.debug.print("published-fetch: {s} could not be taken ({t}){s}\n", .{ name, err, otherwise });
        break :blk false;
    };
    if (!found and !keep) std.Io.Dir.cwd().deleteTree(io, into) catch |err| fail("published-fetch: {s} could not be cleared: {t}\n", .{ into, err });
    try append(io, output, if (found) "found=true\n" else "found=false\n");
}

const Listing = struct { artifacts: []const Artifact };
const Artifact = struct {
    id: u64,
    expired: bool,
    workflow_run: ?struct { repository_id: ?u64 = null, head_repository_id: ?u64 = null, head_sha: ?[]const u8 = null } = null,

    /// Whether a run of the repository's own code at `commit` uploaded it (checks/github.zig's
    /// `ownRun`, which this program, std alone, cannot import). A run that does not say is refused.
    fn own(artifact: Artifact, commit: []const u8) bool {
        const made = artifact.workflow_run orelse return false;
        const repository_id = made.repository_id orelse return false;
        const head = made.head_repository_id orelse return false;
        return repository_id == head and std.mem.eql(u8, made.head_sha orelse return false, commit);
    }
};

/// GitHub's API as this run asks it.
const Api = struct {
    base: []const u8,
    token: []const u8,
    /// The longest one answer may take.
    limit: std.Io.Duration,
};

/// Whether the newest unexpired artifact `name` of preflight's own run at `commit` was taken into
/// `into`.
fn take(io: std.Io, a: std.mem.Allocator, api: Api, name: []const u8, commit: []const u8, into: []const u8, otherwise: []const u8) !bool {
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    const authorization = try a.print("Bearer {s}", .{api.token});
    const listing_url = try a.print("{s}/repos/{s}/actions/artifacts?name={s}&per_page=100", .{ api.base, repository, name });
    const body = try get(&client, a, listing_url, authorization, api.limit);
    const listing = try std.json.parseFromSliceLeaky(Listing, a, body, .{ .ignore_unknown_fields = true });
    const id = for (listing.artifacts) |artifact| {
        if (!artifact.expired and artifact.own(commit)) break artifact.id;
    } else {
        std.debug.print("published-fetch: no published {s}{s}\n", .{ name, otherwise });
        return false;
    };
    const zip = try get(&client, a, try a.print("{s}/repos/{s}/actions/artifacts/{d}/zip", .{ api.base, repository, id }), authorization, api.limit);
    const cwd = std.Io.Dir.cwd();
    // Beside `into`, on its file system: what is in it moves there, and the rest goes.
    const partial = try std.Io.Dir.path.join(a, &.{ std.Io.Dir.path.dirname(into) orelse ".", try a.print("{s}.partial", .{std.Io.Dir.path.basename(into)}) });
    try cwd.deleteTree(io, partial);
    defer cwd.deleteTree(io, partial) catch |err| std.debug.print("published-fetch: {s} could not be cleared: {t}\n", .{ partial, err });
    const downloaded = try std.Io.Dir.path.join(a, &.{ partial, "artifact" });
    try extract(io, downloaded, zip);
    const whole = try std.Io.Dir.path.join(a, &.{ partial, "whole" });
    switch (try carry.unpack(io, a, cwd, try std.Io.Dir.path.join(a, &.{ downloaded, archive }), whole)) {
        .written => {},
        .refused => |entry| {
            std.debug.print("published-fetch: {s}'s {s} holds `{s}`, which is no plain file under {s}: refused{s}\n", .{ name, archive, entry, into, otherwise });
            return false;
        },
    }
    try join(io, a, whole, into);
    std.debug.print("published-fetch: took preflight's {s} (artifact {d})\n", .{ name, id });
    return true;
}

/// The artifact `zip`'s files, written under `to`.
fn extract(io: std.Io, to: []const u8, zip: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, to);
    var dir = try cwd.openDir(io, to, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "artifact.zip", .data = zip });
    const file = try dir.openFile(io, "artifact.zip", .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    try std.zip.extract(dir, &reader, .{});
}

/// A file or directory of an artifact and where it goes.
const Move = struct {
    from: []const u8,
    to: []const u8,

    fn before(_: void, l: Move, r: Move) bool {
        return std.mem.lessThan(u8, l.to, r.to);
    }
};

/// Moves the directory `whole` to `into`; where there is an `into`, each file and directory of
/// `whole` it has none of, at the highest such path. A file `into` holds already is refused
/// before anything moves, and a move that fails takes back those made before it: `into` holds
/// all of `whole` beside what it held, or what it held. They move in the order of their names,
/// so a Maker is there before the file that names its machine (`zig-maker`,
/// `zig-maker.machine`), by which the job's steps find one.
fn join(io: std.Io, a: std.mem.Allocator, whole: []const u8, into: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var moves: std.ArrayList(Move) = .empty;
    var open: std.ArrayList(Move) = .empty;
    try open.append(a, .{ .from = whole, .to = into });
    while (open.pop()) |at| {
        cwd.access(io, at.to, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                try moves.append(a, at);
                continue;
            },
            else => return err,
        };
        // Held by both: a directory in each, or no place for the artifact's.
        var dir = cwd.openDir(io, at.from, .{ .iterate = true }) catch |err| return if (err == error.NotDir) error.PathAlreadyExists else err;
        defer dir.close(io);
        var entries = dir.iterate();
        while (try entries.next(io)) |entry| try open.append(a, .{
            .from = try std.Io.Dir.path.join(a, &.{ at.from, entry.name }),
            .to = try std.Io.Dir.path.join(a, &.{ at.to, entry.name }),
        });
    }
    std.mem.sort(Move, moves.items, {}, Move.before);
    var made: usize = 0;
    errdefer for (moves.items[0..made]) |move| cwd.deleteTree(io, move.to) catch |err| std.debug.print("published-fetch: {s} could not be taken back: {t}\n", .{ move.to, err });
    for (moves.items) |move| {
        try std.Io.Dir.rename(cwd, move.from, cwd, move.to, io);
        made += 1;
    }
}

/// What `read` makes of `url`, or `error.Timeout` where it is not whole within `limit`.
fn get(client: *std.http.Client, a: std.mem.Allocator, url: []const u8, authorization: []const u8, limit: std.Io.Duration) anyerror![]const u8 {
    const Raced = union(enum) { read: anyerror![]const u8, late: std.Io.Cancelable!void };
    var results: [2]Raced = undefined;
    var race: std.Io.Select(Raced) = .init(client.io, &results);
    defer race.cancelDiscard();
    race.concurrent(.late, std.Io.sleep, .{ client.io, limit, .awake }) catch |err| switch (err) {
        // A run with no unit of concurrency to spare reads unwatched.
        error.ConcurrencyUnavailable => return read(client, a, url, authorization),
    };
    race.concurrent(.read, read, .{ client, a, url, authorization }) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return read(client, a, url, authorization),
    };
    return switch (try race.await()) {
        .read => |body| body,
        .late => error.Timeout,
    };
}

/// The body of a GET of `url`, the token sent to GitHub's API alone. An artifact's zip is a
/// redirect to its storage, another host, followed here with no token: std's own redirect
/// keeps `headers.authorization` on every host, and Zig 0.17.0 writes no `privileged_headers`
/// at all (`Request.sendHead`).
fn read(client: *std.http.Client, a: std.mem.Allocator, url: []const u8, authorization: []const u8) anyerror![]const u8 {
    return switch (try send(client, a, try std.Uri.parse(url), authorization)) {
        .body => |body| body,
        .moved => |storage| switch (try send(client, a, storage, null)) {
            .body => |body| body,
            .moved => error.RedirectedTwice,
        },
    };
}

/// What one GET answered: its body, or where it moved.
const Reply = union(enum) { body: []const u8, moved: std.Uri };

fn send(client: *std.http.Client, a: std.mem.Allocator, uri: std.Uri, authorization: ?[]const u8) !Reply {
    var request = try client.request(.GET, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{ .authorization = if (authorization) |value| .{ .override = value } else .omit },
        .extra_headers = &.{.{ .name = "accept", .value = "application/vnd.github+json" }},
    });
    defer request.deinit();
    try request.sendBodiless();
    var response = try request.receiveHead(&.{});
    switch (response.head.status) {
        .ok => {},
        .found, .moved_permanently, .see_other, .temporary_redirect, .permanent_redirect => {
            // The location resolved against this request's, in room of its own that outlives
            // the response.
            const location = response.head.location orelse return error.RedirectWithoutLocation;
            var room = try a.alloc(u8, location.len + 8 * 1024);
            @memcpy(room[0..location.len], location);
            return .{ .moved = try uri.resolveInPlace(location.len, &room) };
        },
        else => return error.UnexpectedStatus,
    }
    // GitHub's API answers in gzip, which std's client asks for.
    var transfer: [64]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var body: std.Io.Writer.Allocating = .init(a);
    _ = response.readerDecompressing(&transfer, &decompress, window).streamRemaining(&body.writer) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.UnreadableBody,
        else => |e| return e,
    };
    return .{ .body = body.written() };
}

fn append(io: std.Io, path: []const u8, text: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true });
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    writer.pos = (try file.stat(io)).size;
    try writer.interface.writeAll(text);
    try writer.interface.flush();
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format, args);
    std.process.exit(1);
}
