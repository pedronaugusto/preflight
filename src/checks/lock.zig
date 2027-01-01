//! `ci/preflight.lock.json`, beside `ci/workflow.json`: what preflight writes down of the package
//! and no person does. `generate` records the held toolchain of the release the package pins
//! (heldtoolchain.zig) and lists the option values its build declares; `measured` writes what its
//! jobs took (measured.zig). The planner reads it with the configuration (`matrix.Inputs`), and
//! nothing else writes it:
//!
//!     {
//!       "schema_version": 1,
//!       "toolchain": {"tag": "v0.25.0", "hashes": {"linux-zig-0.17.1": "N-V-..."}},
//!       "measured": {
//!         "setup_seconds": 96,
//!         "legs_seconds": {"ReleaseSafe": 199, "hardened": 288},
//!         "steps_seconds": {"source checks": 212, "link x86_64-linux-musl": 180},
//!         "options_seconds": {"feature=true": 41, "feature=false": null},
//!         "shards": {"linux": 2, "windows": {"Debug": 3}}
//!       }
//!     }
//!
//! `toolchain` is left out where nothing is recorded, as each member of `measured` is, and a
//! package with neither needs no file.
const std = @import("std");
const src = @import("source.zig");
const heldtoolchain = @import("heldtoolchain.zig");

/// The one form of the file this preflight reads and writes.
pub const schema_version = 1;

/// What `measured` holds.
pub const sizes = [_][]const u8{ "setup_seconds", "legs_seconds", "steps_seconds", "options_seconds", "shards", "shards_seed" };

pub const Lock = struct {
    /// The held toolchain of the preflight release the manifest pins by its tag.
    toolchain: ?heldtoolchain.Record = null,
    /// What the package's jobs took, by `sizes`; the planner refuses a size it cannot plan by
    /// (`matrix.plan`).
    measured: src.Value = .{ .object = &.{} },

    /// The size `name`, null where none is measured.
    pub fn size(lock: Lock, name: []const u8) src.Value {
        return src.get(lock.measured, name);
    }

    /// `lock` with the size `name` as `value`, or without it where that is null.
    pub fn with(lock: Lock, a: std.mem.Allocator, name: []const u8, value: src.Value) error{OutOfMemory}!Lock {
        var changed = lock;
        changed.measured = if (value == .null_value) try src.without(a, lock.measured, name) else try src.with(a, lock.measured, name, value);
        return changed;
    }

    /// `lock` with each of `values` (`name=value`) in `options_seconds`, in their order: its
    /// seconds where it was measured, null where it was not, and no value the build no longer
    /// declares. The planner reads which values there are from here, and builds nothing.
    pub fn listing(lock: Lock, a: std.mem.Allocator, values: []const []const u8) error{OutOfMemory}!Lock {
        const measured = lock.size("options_seconds");
        const members = try a.alloc(src.Member, values.len);
        for (values, members) |value, *member| member.* = .{ .key = value, .value = src.get(measured, value) };
        return lock.with(a, "options_seconds", if (members.len == 0) .null_value else .{ .object = members });
    }
};

/// Why a file was refused, set when `parse` fails.
pub threadlocal var problem: []const u8 = "";

fn refuse(why: []const u8) error{InvalidLock} {
    problem = why;
    return error.InvalidLock;
}

/// How a toolchain record that is no record is read: refused, or as none by a `generate` that
/// records it again (`remade`), so that a merge that broke it is mended by the command that wrote it.
pub const Reading = enum { whole, remade };

/// The lock beside the configuration at `config_path`.
pub fn path(a: std.mem.Allocator, config_path: []const u8) error{OutOfMemory}![]const u8 {
    return std.Io.Dir.path.join(a, &.{ std.Io.Dir.path.dirname(config_path) orelse ".", "preflight.lock.json" });
}

/// The lock beside the configuration at `config_path`; an empty one where there is no file. One
/// that is refused is named, with why.
pub fn read(c: src.Context, config_path: []const u8, reading: Reading) !Lock {
    const at = try path(c.a, config_path);
    if (!try c.exists(at)) return .{};
    return parse(c.a, try c.read(at), reading) catch |err| {
        if (err == error.InvalidLock) c.report("{s}: {s}; `generate` and `measured` write it, and a file taken away is written again\n", .{ at, problem });
        return err;
    };
}

/// The lock `text` holds.
pub fn parse(a: std.mem.Allocator, text: []const u8, reading: Reading) error{ InvalidLock, OutOfMemory }!Lock {
    const file = src.parseValue(a, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(try a.print("not JSON ({t})", .{err})),
    };
    if (file != .object) return refuse("not an object");
    const version = src.integer(src.get(file, "schema_version")) orelse return refuse("no schema_version, a whole number");
    if (version != schema_version) return refuse(try a.print("schema_version {d}, where this preflight reads {d}", .{ version, schema_version }));
    for (file.object) |member| {
        for ([_][]const u8{ "schema_version", "toolchain", "measured" }) |known| {
            if (std.mem.eql(u8, member.key, known)) break;
        } else return refuse(try a.print("`{s}` is not a member of this file", .{member.key}));
    }
    var lock: Lock = .{};
    lock.toolchain = heldtoolchain.parse(a, src.get(file, "toolchain")) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidHeldToolchain => if (reading == .remade) null else return refuse(heldtoolchain.problem),
    };
    const measured = src.get(file, "measured");
    if (measured == .null_value) return lock;
    if (measured != .object) return refuse("measured is an object of the sizes `measured` writes");
    for (measured.object) |member| {
        for (sizes) |known| {
            if (std.mem.eql(u8, member.key, known)) break;
        } else return refuse(try a.print("measured: `{s}` is no size `measured` writes", .{member.key}));
    }
    lock.measured = measured;
    return lock;
}

/// `lock` as the file holds it.
pub fn render(a: std.mem.Allocator, lock: Lock) ![]const u8 {
    var file: src.Value = .{ .object = &.{} };
    file = try src.with(a, file, "schema_version", .{ .number = std.fmt.comptimePrint("{d}", .{schema_version}) });
    if (lock.toolchain) |record| file = try src.with(a, file, "toolchain", try heldtoolchain.value(a, record));
    // Each size in `sizes`' order, whatever wrote it first: a size measured again moves no line.
    var measured: src.Value = .{ .object = &.{} };
    for (sizes) |name| if (lock.size(name) != .null_value) {
        measured = try src.with(a, measured, name, lock.size(name));
    };
    if (measured.object.len != 0) file = try src.with(a, file, "measured", measured);
    return std.mem.concat(a, u8, &.{ try src.writeJson(a, file, .{ .whitespace = .indent_2 }), "\n" });
}

/// Writes `lock` beside the configuration at `config_path` where the file does not hold it
/// already, and says whether it wrote: an empty lock needs no file, and makes none. The
/// configuration's folder is made where a package has none yet, as one that configures nothing.
pub fn write(c: src.Context, config_path: []const u8, lock: Lock) !bool {
    const at = try path(c.a, config_path);
    const there = try c.exists(at);
    if (!there and lock.toolchain == null and (lock.measured != .object or lock.measured.object.len == 0)) return false;
    const text = try render(c.a, lock);
    if (there and std.mem.eql(u8, try c.read(at), text)) return false;
    if (std.Io.Dir.path.dirname(at)) |folder| try c.directory().createDirPath(c.io, folder);
    try c.directory().writeFile(c.io, .{ .sub_path = at, .data = text });
    return true;
}

test "a lock is written as it is read, holds only what preflight writes, and one of another form is refused by its number" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\{
        \\  "schema_version": 1,
        \\  "toolchain": {
        \\    "tag": "v0.20.0",
        \\    "hashes": {
        \\      "linux": "N-V-x"
        \\    }
        \\  },
        \\  "measured": {
        \\    "setup_seconds": 96
        \\  }
        \\}
        \\
    ;
    const lock = try parse(a, text, .whole);
    try std.testing.expectEqualStrings("v0.20.0", lock.toolchain.?.tag);
    try std.testing.expectEqual(96, src.integer(lock.size("setup_seconds")).?);
    try std.testing.expectEqualStrings(text, try render(a, lock));
    for ([_][2][]const u8{
        .{ "{", "not JSON" },
        .{ "[]", "not an object" },
        .{ "{}", "no schema_version" },
        .{ "{\"schema_version\":2}", "schema_version 2, where this preflight reads 1" },
        .{ "{\"schema_version\":1,\"targets\":[]}", "`targets` is not a member of this file" },
        .{ "{\"schema_version\":1,\"measured\":[]}", "measured is an object" },
        .{ "{\"schema_version\":1,\"measured\":{\"fuzz_minutes\":3}}", "measured: `fuzz_minutes` is no size" },
        .{ "{\"schema_version\":1,\"toolchain\":{\"tag\":\"v0.20.0\"}}", "toolchain is {" },
    }) |case| {
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], problem });
        problem = "";
        try std.testing.expectError(error.InvalidLock, parse(a, case[0], .whole));
        try std.testing.expect(std.mem.startsWith(u8, problem, case[1]));
    }
    // A record a merge broke is none to the `generate` that makes it again.
    try std.testing.expectEqual(null, (try parse(a, "{\"schema_version\":1,\"toolchain\":{\"tag\":\"v0.20.0\"}}", .remade)).toolchain);
}

test "a lock is written beside its configuration only where it changes, and none is made for a package with nothing to record" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sample/ci");
    const c: src.Context = .{ .a = a, .io = std.testing.io, .dir = .of(tmp.dir) };
    const config = "sample/ci/workflow.json";
    try std.testing.expect(!try write(c, config, .{}));
    try std.testing.expect(!try c.exists("sample/ci/preflight.lock.json"));
    const sized = try (Lock{}).with(a, "setup_seconds", .{ .number = "96" });
    try std.testing.expect(try write(c, config, sized));
    try std.testing.expect(!try write(c, config, sized));
    try std.testing.expectEqual(96, src.integer((try read(c, config, .whole)).size("setup_seconds")).?);
    try std.testing.expectEqualStrings("{\n  \"schema_version\": 1\n}\n", try render(a, try sized.with(a, "setup_seconds", .null_value)));
}

test "a lock is written where the package has no folder for its configuration yet" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c: src.Context = .{ .a = a, .io = std.testing.io, .dir = .of(tmp.dir) };
    // An empty one makes no file, and no folder for it.
    try std.testing.expect(!try write(c, "ci/workflow.json", .{}));
    try std.testing.expect(!try c.exists("ci"));
    try std.testing.expect(try write(c, "ci/workflow.json", try (Lock{}).with(a, "setup_seconds", .{ .number = "96" })));
    try std.testing.expectEqual(96, src.integer((try read(c, "ci/workflow.json", .whole)).size("setup_seconds")).?);
}

test "the option values listed are the build's: one measured keeps its seconds, a new one is unmeasured, and one gone goes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try parse(a, "{\"schema_version\":1,\"measured\":{\"options_seconds\":{\"gone=true\":4,\"kept=true\":41}}}", .whole);
    const listed = try before.listing(a, &.{ "kept=true", "kept=false" });
    try std.testing.expectEqualStrings("{\"kept=true\":41,\"kept=false\":null}", try src.writeJson(a, listed.size("options_seconds"), .{}));
    try std.testing.expectEqual(.null_value, std.meta.activeTag((try before.listing(a, &.{})).size("options_seconds")));
}
