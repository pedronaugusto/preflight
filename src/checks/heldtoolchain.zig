//! The held toolchain a package pinned to a preflight release by its tag records in
//! `ci/workflow.json`, `"toolchain": {"tag": "v0.20.1", "hashes": {"linux-zig-0.17.1": ..., ...}}`:
//! the release, and the package hash of the asset that holds each toolchain, a runner's for a
//! Zig, for every one the package's jobs take theirs from (`held/toolchain.zig` names the
//! assets). The record follows the pin: `generate` fetches and records it whenever the release
//! the manifest pins is not the one recorded, or a runner the jobs take is missing, and lets it
//! go under a commit pin, which builds the toolchain; elsewhere it is read, never fetched. The
//! caller carries it to the toolchain job (`held-toolchain`), which fetches each asset and
//! refuses one whose hash differs; a record that does not follow the pin is refused by name.
const std = @import("std");
const aegis = @import("aegis");
const src = @import("source.zig");
const held = @import("../held/toolchain.zig");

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

/// The configuration at `path` made to follow the pin, written where it changed: under a
/// release's `tag`, each of `runners`' assets fetched from `releases` with `c.zig` and
/// recorded; under a commit pin, the record let go. Returns the record as it now is, null for
/// none, for the configuration the caller is generated from. A fetch that fails stops it,
/// naming the asset and what Zig said.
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
    var hashes: std.ArrayList(src.Member) = .empty;
    for (runners) |runner| {
        const at = try held.location(c.a, releases, pinned, runner);
        c.report("generate: {s}\n", .{at});
        const hash = switch (try held.fetch(c.io, c.a, c.zig, at, c.directory(), c.environ_map, aegis.units.Duration(.second, u32).fromRaw(try held.fetchSeconds(null)).toIoDuration(), null)) {
            .hash => |hash| hash,
            // The release holds none by this name: a release before toolchains were named by
            // their Zig (`<runner>-zig-<version>`), pinned while a newer
            // preflight generates (a workspace's), or one whose toolchains are still to publish.
            .missing => {
                c.fail("generate: preflight {s}'s release holds no {s} ({s}): re-pin preflight to a release that carries it, or, where {s} is this preflight's own release, publish its toolchains with `bay release` at {s} in preflight", .{ pinned, try held.assetName(c.a, runner), at, pinned, pinned });
                return error.CheckFailed;
            },
            .failed => |said| {
                c.fail("generate: {s} could not be fetched, {d} tries: {s}. A package pinned to preflight {s} runs the toolchain that release carries, so its GitHub Release must hold {s}: publish it with `bay release` at {s} in preflight, which attaches each runner's toolchain its proving runs offer, then generate again", .{ at, held.attempts, said, pinned, try held.assetName(c.a, runner), pinned });
                return error.CheckFailed;
            },
        };
        try hashes.append(c.a, .{ .key = runner, .value = .{ .string = hash } });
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
