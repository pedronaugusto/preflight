//! The held toolchain a package pinned to a preflight release by its tag records in
//! `ci/workflow.json`, `"toolchain": {"tag": "v0.20.1", "hashes": {"linux-zig-0.17.1": ..., ...}}`:
//! the release, and the package hash of the asset that holds each toolchain, a runner's for a
//! Zig, for every one the package's jobs take theirs from (`held/toolchain.zig` names the
//! assets). The record follows the pin: `generate` reads the hashes from the release, which
//! carries them in `toolchains.json` beside the assets, and records them whenever the release
//! the manifest pins is not the one recorded, or a runner the jobs take is missing, and lets it
//! go under a commit pin, which builds the toolchain; elsewhere it is read, never fetched. The
//! caller carries it to the toolchain job (`held-toolchain`), which fetches each asset and
//! refuses one whose hash differs; a record that does not follow the pin is refused by name.
const std = @import("std");
const src = @import("source.zig");
const command = @import("command.zig");
const seam = @import("input.zig");
const transfer = @import("transfer.zig");
const held = @import("../held/toolchain.zig");
const tries = @import("../held/tries.zig");

/// The record's key in `ci/workflow.json`.
pub const key = "toolchain";

/// A runner's asset and its package hash.
pub const Hash = struct { runner: []const u8, hash: []const u8 };

/// What the configuration records: the release by its tag, and each runner's hash.
pub const Record = struct {
    tag: []const u8,
    hashes: []const Hash,

    fn of(recorded: Record, runner: []const u8) ?[]const u8 {
        for (recorded.hashes) |one| if (std.mem.eql(u8, one.runner, runner)) return one.hash;
        return null;
    }
};

/// Why the record was refused, set when a function here fails.
pub threadlocal var problem: []const u8 = "";

const shape = "toolchain is {\"tag\": <the release preflight is pinned at>, \"hashes\": {<runner>-zig-<version>: <its asset's package hash>}}; `generate` writes it";

/// The record `config` (all of `ci/workflow.json`) holds; null where it holds none.
pub fn parse(a: std.mem.Allocator, config: src.Value) error{ InvalidHeldToolchain, OutOfMemory }!?Record {
    const value = src.get(config, key);
    if (value == .null_value) return null;
    if (value != .object) return refuse(shape);
    for (value.object) |member| if (!std.mem.eql(u8, member.key, "tag") and !std.mem.eql(u8, member.key, "hashes")) return refuse(shape);
    const tag = src.get(value, "tag");
    if (tag != .string or !isTag(tag.string)) return refuse("toolchain.tag is the release preflight is pinned at, as v0.20.0");
    const hashes = src.get(value, "hashes");
    if (hashes != .object or hashes.object.len == 0) return refuse(shape);
    const list = try a.alloc(Hash, hashes.object.len);
    for (hashes.object, list) |member, *one| {
        if (member.value != .string or !held.isHash(member.value.string)) return refuse("toolchain.hashes holds each runner's package hash, as `zig fetch` prints it");
        one.* = .{ .runner = member.key, .hash = member.value.string };
    }
    return .{ .tag = tag.string, .hashes = list };
}

fn refuse(why: []const u8) error{InvalidHeldToolchain} {
    problem = why;
    return error.InvalidHeldToolchain;
}

/// Whether `text` is a release's tag: `v` and three dot-separated numbers.
fn isTag(text: []const u8) bool {
    const version = std.mem.cutPrefix(u8, text, "v") orelse return false;
    var parts = std.mem.splitScalar(u8, version, '.');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        if (part.len == 0) return false;
        for (part) |byte| if (!std.ascii.isDigit(byte)) return false;
    }
    return count == 3;
}

/// Whether `recorded` follows the manifest's pin: none under a commit pin (`tag` null), and
/// under a release's tag that release, and where `runners` is given (the runners the package's
/// jobs take their toolchain on) a hash for each of them, and for no other.
pub fn follows(a: std.mem.Allocator, recorded: ?Record, tag: ?[]const u8, given: ?[]const []const u8) !void {
    const pinned = tag orelse {
        const held_record = recorded orelse return;
        problem = try a.print("toolchain is recorded for preflight {s}, and the manifest pins preflight by commit, whose runs build the toolchain: `generate` lets the record go", .{held_record.tag});
        return error.StaleHeldToolchain;
    };
    const held_record = recorded orelse {
        problem = try a.print("the manifest pins preflight {s}, whose runs fetch the toolchain its release carries, and ci/workflow.json records none: `generate` records it", .{pinned});
        return error.StaleHeldToolchain;
    };
    if (!std.mem.eql(u8, held_record.tag, pinned)) {
        problem = try a.print("toolchain is recorded for preflight {s}, and the manifest pins {s}: `generate` records it for {s}", .{ held_record.tag, pinned, pinned });
        return error.StaleHeldToolchain;
    }
    const runners = given orelse return;
    for (runners) |runner| if (held_record.of(runner) == null) {
        problem = try a.print("toolchain records no hash for {s}, where the package's jobs take a toolchain: `generate` records it", .{runner});
        return error.StaleHeldToolchain;
    };
    for (held_record.hashes) |one| {
        for (runners) |runner| {
            if (std.mem.eql(u8, runner, one.runner)) break;
        } else {
            problem = try a.print("toolchain records {s}, where none of the package's jobs takes a toolchain: `generate` lets it go", .{one.runner});
            return error.StaleHeldToolchain;
        }
    }
}

/// The caller's `held-toolchain`: `''` under a commit pin, which builds the toolchain, else
/// the record as JSON, its hashes in `runners`' order, quoted for the workflow's YAML. The
/// record must follow the pin (`follows`).
pub fn caller(a: std.mem.Allocator, recorded: ?Record, tag: ?[]const u8, runners: []const []const u8) ![]const u8 {
    try follows(a, recorded, tag, runners);
    const held_record = recorded orelse return "''";
    var text: std.Io.Writer.Allocating = .init(a);
    try text.writer.print("'{{\"tag\":\"{s}\",\"hashes\":{{", .{held_record.tag});
    for (runners, 0..) |runner, index| try text.writer.print("{s}\"{s}\":\"{s}\"", .{ if (index == 0) "" else ",", runner, held_record.of(runner).? });
    try text.writer.writeAll("}}'");
    return text.written();
}

/// The file of a preflight release that names each toolchain's package hash by its runner's
/// label, `{"linux-zig-0.17.1": "N-V-...", ...}`, one entry for each toolchain the release holds.
/// preflight's release run makes it of the very archives it offers (`hashesOf`).
pub const hashes_name = "toolchains.json";

/// The most bytes `hashes_name` is read to: a label and a hash are under 200.
const hashes_most = 64 * 1024;

/// The text of `hashes_name` for the archives in `directory`, one for each of `labels`: the
/// package hash `zig fetch` gives each, as the toolchain job asks it of the release's. A label
/// with no archive there, or whose archive Zig cannot read, is refused by name.
pub fn hashesOf(c: *src.Context, directory: []const u8, labels: []const []const u8) ![]const u8 {
    if (labels.len == 0) {
        c.fail("toolchains: no toolchain is named, and a release carries at least one", .{});
        return error.CheckFailed;
    }
    const before = c.errors;
    var hashes: std.ArrayList(src.Member) = .empty;
    for (labels) |label| {
        const at = try std.Io.Dir.path.join(c.a, &.{ directory, try held.assetName(c.a, label) });
        switch (try held.fetch(c.io, c.a, c.zig, at, c.directory(), c.environ_map, try command.refusalsWithin(c.*), null)) {
            .hash => |hash| try hashes.append(c.a, .{ .key = label, .value = .{ .string = hash } }),
            .missing => c.fail("toolchains: {s} is not there: the run offers every toolchain it names", .{at}),
            .failed => |said| c.fail("toolchains: {s} has no package hash: {s}", .{ at, said }),
        }
    }
    if (c.errors != before) return error.CheckFailed;
    return std.mem.concat(c.a, u8, &.{ try src.writeJson(c.a, src.Value{ .object = hashes.items }, .{ .whitespace = .indent_2 }), "\n" });
}

/// What `hashes_name` of release `tag` under `releases` says, a URL or a directory that holds the
/// same tree (a test's).
fn released(c: *src.Context, releases: []const u8, tag: []const u8) !src.Value {
    const at = try c.a.print("{s}/{s}/{s}", .{ releases, tag, hashes_name });
    c.report("generate: {s}\n", .{at});
    var waits: tries.Tries = .init(c.io, &command.backoff, try command.refusalsWithin(c.*));
    const got: transfer.Body = if (std.mem.find(u8, at, "://") != null)
        try transfer.fetchBody(c, "generate", at, hashes_most, &waits)
    else if (seam.file(c.io, std.Io.Dir.cwd(), at, c.a, .record)) |text|
        .{ .body = text }
    else |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        error.FileNotFound => .missing,
        else => .{ .failed = @errorName(err) },
    };
    switch (got) {
        .body => |text| {
            const value = src.parseValue(c.a, text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => .null_value,
            };
            if (value == .object) return value;
            c.fail("generate: {s} is no object of runners and package hashes", .{at});
        },
        .missing => c.fail("generate: preflight {s}'s release holds no {s} ({s}), which names its toolchains' hashes: re-pin preflight to a release that carries it, or, where {s} is this preflight's own release, publish it with `bay release` at {s} in preflight", .{ tag, hashes_name, at, tag, tag }),
        .failed => |said| c.fail("generate: {s} could not be fetched: {s}", .{ at, said }),
    }
    return error.CheckFailed;
}

/// The configuration at `path` made to follow the pin, written where it changed: under a
/// release's `tag`, the hash of each of `runners`' assets, as the release under `releases` names
/// it, recorded; under a commit pin, the record let go. Returns the record as it now is, null for
/// none, for the configuration the caller is generated from. No asset is fetched: a run's
/// toolchain job proves the one it takes against the hash recorded.
pub fn sync(c: *src.Context, path: []const u8, tag: ?[]const u8, runners: []const []const u8, releases: []const u8) !?src.Value {
    const config = try c.options(path);
    // A record that cannot be read is made again, or let go, as a stale one is.
    if (parse(c.a, config)) |recorded| {
        if (follows(c.a, recorded, tag, runners)) |_| {
            return if (recorded == null) null else src.get(config, key);
        } else |err| switch (err) {
            error.StaleHeldToolchain => {},
            else => |e| return e,
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidHeldToolchain => {},
    }
    const pinned = tag orelse {
        try write(c, path, try src.without(c.a, config, key));
        c.report("generate: {s} lets its toolchain record go: preflight is pinned by commit, and its runs build the toolchain\n", .{path});
        return null;
    };
    const names = try released(c, releases, pinned);
    var hashes: std.ArrayList(src.Member) = .empty;
    for (runners) |runner| {
        const hash = src.get(names, runner);
        if (hash == .null_value) {
            c.fail("generate: preflight {s}'s release holds no toolchain for {s} ({s} names none): re-pin preflight to a release that carries it", .{ pinned, runner, hashes_name });
            return error.CheckFailed;
        }
        if (hash != .string or !held.isHash(hash.string)) {
            c.fail("generate: {s} of preflight {s}'s release gives {s} no package hash", .{ hashes_name, pinned, runner });
            return error.CheckFailed;
        }
        try hashes.append(c.a, .{ .key = runner, .value = hash });
    }
    const value: src.Value = .{ .object = try c.a.dupe(src.Member, &.{ .{ .key = "tag", .value = .{ .string = pinned } }, .{ .key = "hashes", .value = .{ .object = hashes.items } } }) };
    try write(c, path, try src.with(c.a, config, key, value));
    c.report("generate: {s} records the toolchain of preflight {s} for {s}\n", .{ path, pinned, try std.mem.join(c.a, ", ", runners) });
    return value;
}

fn write(c: *src.Context, path: []const u8, config: src.Value) !void {
    const text = try src.writeJson(c.a, config, .{ .whitespace = .indent_2 });
    try c.directory().writeFile(c.io, .{ .sub_path = path, .data = try std.mem.concat(c.a, u8, &.{ text, "\n" }) });
}
