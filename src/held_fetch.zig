//! `<runner> <bin> --record <json> [--zig ZIG] [--cache DIR] [--from BASE]`: the toolchain
//! job of a package pinned to a preflight release by its tag. It fetches the release's
//! toolchain for `runner` with `zig fetch` (from BASE, the releases' URL unless a test gives a
//! directory), refuses it unless its package hash is the one the caller records (`--record`,
//! the caller's `held-toolchain`, as `generate` wrote it from ci/preflight.lock.json), naming the
//! asset, the release and both hashes, and unpacks it into the runner's directory under `bin`,
//! where a build of it installs its programs (`toolchain_name.zig`), each executable, and
//! refuses an entry that is none of them. `held/toolchain.zig` holds
//! the names. Std alone: run with `zig run` before any of preflight's dependencies is fetched.
const std = @import("std");
const held = @import("held/toolchain.zig");
const toolchain_name = @import("toolchain_name.zig");

const usage = "held-fetch: usage: <runner> <bin> --record <json> [--zig ZIG] [--cache DIR] [--from BASE]";

/// What the caller records: the release by its tag, and each runner's asset's package hash.
pub const Record = struct { tag: []const u8, hashes: std.json.ArrayHashMap([]const u8) };

const Given = struct {
    runner: []const u8,
    bin: []const u8,
    record: []const u8,
    zig: []const u8 = "zig",
    cache: ?[]const u8 = null,
    from: []const u8 = held.releases,
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    const given = parse(args) catch |err| fail("{s} ({t})\n", .{ usage, err });
    const record = std.json.parseFromSliceLeaky(Record, a, given.record, .{}) catch |err|
        fail("held-fetch: the caller's held-toolchain is no {{\"tag\": ..., \"hashes\": {{<runner>: <hash>}}}} ({t}); `generate` writes it\n", .{err});
    const recorded = record.hashes.map.get(given.runner) orelse
        fail("held-fetch: the caller records no toolchain for {s} of preflight {s}; `generate` records each runner the package's jobs take\n", .{ given.runner, record.tag });
    const label = toolchain_name.parse(given.runner) catch |err| fail("held-fetch: `{s}` names no runner's toolchain ({t})\n", .{ given.runner, err });
    const into = try std.Io.Dir.path.join(a, &.{ given.bin, label.runner.directory() });
    const cache = given.cache orelse try std.Io.Dir.path.join(a, &.{ given.bin, ".held-fetch" });
    const at = try held.location(a, given.from, record.tag, given.runner);
    try init.environ_map.put("ZIG_GLOBAL_CACHE_DIR", cache);
    const within_seconds = held.fetchSeconds(init.environ_map.get("PREFLIGHT_JOB_TIMEOUT")) catch fail("held-fetch: PREFLIGHT_JOB_TIMEOUT is no whole number of minutes\n", .{});
    var retry_buffer: [256]u8 = undefined;
    // Both outputs stream: a positional writer starts at a file's first byte, over what it holds.
    var retry_out = std.Io.File.stderr().writerStreaming(io, &retry_buffer);
    const fetched = try held.fetch(io, a, given.zig, at, std.Io.Dir.cwd(), init.environ_map, .fromSeconds(within_seconds), &retry_out.interface);
    const hash = switch (fetched) {
        .hash => |hash| hash,
        .missing => fail("held-fetch: {s}: the release holds no such asset\n", .{at}),
        .failed => |ended| fail("held-fetch: {s} could not be fetched, and {s}\n", .{ at, ended }),
    };
    if (!std.mem.eql(u8, hash, recorded)) fail("held-fetch: {s}\n", .{try held.refusal(a, given.runner, record.tag, at, hash, recorded)});
    switch (held.unpack(io, a, cache, hash, into, label.runner) catch |err|
        fail("held-fetch: {s} is fetched, and Zig's copy in {s} could not be unpacked into {s}: {t}\n", .{ at, cache, into, err })) {
        .programs => {},
        .stray => |name| fail("held-fetch: {s} holds `{s}`, which is none of {s}'s programs ({s}): refused, a release's asset holds its runner's programs alone\n", .{ at, name, given.runner, try std.mem.join(a, ", ", label.runner.programs()) }),
    }
    var buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.print("held-fetch: {s} of preflight {s}, {s}, in {s}\n", .{ try held.assetName(a, given.runner), record.tag, hash, into });
    try stdout.interface.flush();
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    var buffer: [256]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    // A stderr that takes none of it leaves the status alone to say the fetch failed.
    stderr.file_writer.interface.print(format, args) catch std.process.exit(1);
    stderr.file_writer.interface.flush() catch std.process.exit(1);
    std.debug.unlockStderr();
    std.process.exit(1);
}

fn parse(args: []const [:0]const u8) !Given {
    if (args.len < 3) return error.TooFewArguments;
    var given: Given = .{ .runner = args[1], .bin = args[2], .record = "" };
    var index: usize = 3;
    while (index < args.len) : (index += 2) {
        if (index + 1 >= args.len) return error.MissingValue;
        const value = args[index + 1];
        const name = args[index];
        if (std.mem.eql(u8, name, "--record")) {
            given.record = value;
        } else if (std.mem.eql(u8, name, "--zig")) {
            given.zig = value;
        } else if (std.mem.eql(u8, name, "--cache")) {
            given.cache = value;
        } else if (std.mem.eql(u8, name, "--from")) {
            given.from = value;
        } else return error.UnknownOption;
    }
    if (given.record.len == 0) return error.MissingRecord;
    return given;
}
