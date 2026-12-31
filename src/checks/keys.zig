//! The keys `ci/preflight.json` and `ci/workflow.json` hold. Any other key is refused by name,
//! with the file and the nearest known key: a misplaced or misspelt setting would otherwise
//! change nothing, silently (`"hardened"` in ci/preflight.json, where only ci/workflow.json
//! reads it).
const std = @import("std");
const src = @import("source.zig");
const Least = @import("coverage_least.zig").Least;

/// The source checks' configuration, `ci/preflight.json`.
pub const preflight = [_][]const u8{
    "policy", "site",   "docs",    "layout_exceptions", "test_dependencies",
    "fuzz",   "binary", "shipped", "checks",            "coverage",
};

/// The options a package writes in `ci/workflow.json`.
pub const workflow = [_][]const u8{
    "jobs",                    "targets",        "build_args",     "shards",
    "hardened",                "compile_step",   "setup_step",     "before_tests_step",
    "git",                     "fuzz_minutes",   "configurations", "suite_args",
    "compile_timeout_minutes", "nightly_suites", "compile_jobs",   "links_in_one_job",
    "macos_image",             "pages",          "systems",        "at_most",
    "option_values",
};

/// What `ci/preflight.lock.json` holds, of which only `shards` is a choice of the package's too.
const recorded = [_][]const u8{ "toolchain", "setup_seconds", "legs_seconds", "steps_seconds", "options_seconds" };

/// What a package writes in glint.json that `ci/preflight.json`'s checks ask too: what the
/// package's sources and its test code are, and how a finding of the lint weighs.
const lint = [_][]const u8{
    "profile",             "rules",    "sources", "paths",               "test_support", "max_function_lines",
    "function_exceptions", "vendored", "seams",   "strict_suppressions", "disallowed",
};

/// What preflight reads for itself, each with where: no file sets it.
const facts = [_]struct { key: []const u8, from: []const u8 }{
    .{ .key = "sdk_targets", .from = "the package's build" },
    .{ .key = "fuzzed", .from = "build.zig.zon, which declares shakedown or not" },
    .{ .key = "test_roots", .from = "the package's build, whose tests step runs them" },
    .{ .key = "zig", .from = "build.zig.zon's `.zig_version`, else its `.minimum_zig_version`" },
};

pub const File = enum { preflight, workflow };

/// What to say of `key`, unknown to `file`: where preflight reads it, the file it belongs in, or
/// the nearest key of this one, or nothing.
pub fn hint(a: std.mem.Allocator, file: File, key: []const u8) ![]const u8 {
    const other: []const []const u8 = switch (file) {
        .preflight => &workflow,
        .workflow => &preflight,
    };
    const other_name = switch (file) {
        .preflight => "ci/workflow.json",
        .workflow => "ci/preflight.json",
    };
    for (recorded) |name| if (std.mem.eql(u8, name, key)) return a.print(": preflight writes it in ci/preflight.lock.json", .{});
    for (facts) |fact| if (std.mem.eql(u8, fact.key, key)) return a.print(": preflight reads it from {s}", .{fact.from});
    for (other) |name| if (std.mem.eql(u8, name, key)) return a.print(": `{s}` belongs in {s}", .{ key, other_name });
    for (lint) |name| if (std.mem.eql(u8, name, key)) return a.print(": `{s}` belongs in glint.json", .{key});
    const own: []const []const u8 = switch (file) {
        .preflight => &preflight,
        .workflow => &workflow,
    };
    if (nearest(key, own)) |near| return a.print("; the nearest key is `{s}`", .{near});
    return "";
}

/// Refuses each key of the configuration at `path` (`file`'s) that the file does not hold,
/// by name. `config` is the file as written.
pub fn refuseUnknown(c: *src.Context, path: []const u8, config: src.Value, file: File) !void {
    if (config != .object) return;
    for (config.object) |member| {
        const key = member.key;
        if (known(file, key)) {
            if (file == .preflight and std.mem.eql(u8, key, "fuzz")) try refuseUnknownFuzz(c, path, member.value);
            if (file == .preflight and std.mem.eql(u8, key, Least.key)) _ = Least.parse(member.value) catch c.fail("{s}: `{s}` " ++ Least.wanted, .{ path, key });
            continue;
        }
        c.fail("{s}: `{s}` is not a key of this file{s}", .{ path, key, try hint(c.a, file, key) });
    }
}

/// The members of ci/preflight.json's `fuzz`.
const fuzz_keys = [_][]const u8{ "parsers", "trusted" };

/// Refuses a `fuzz` that is not what the fuzz report reads (`fuzz.zig`), which would find
/// nothing in it and hold no parser it names.
fn refuseUnknownFuzz(c: *src.Context, path: []const u8, value: src.Value) !void {
    if (value != .object) return c.fail("{s}: `fuzz` is an object of `parsers` and `trusted`", .{path});
    for (value.object) |member| {
        if (std.mem.eql(u8, member.key, "parsers")) {
            const strings = member.value == .array and for (member.value.array) |each| {
                if (each != .string) break false;
            } else true;
            if (!strings) c.fail("{s}: `fuzz.parsers` is a list of functions' names", .{path});
        } else if (std.mem.eql(u8, member.key, "trusted")) {
            if (member.value != .object) {
                c.fail("{s}: `fuzz.trusted` is an object of functions' names, each with the reason its input is the package's own", .{path});
            } else for (member.value.object) |each| {
                if (each.value != .string or std.mem.trim(u8, each.value.string, " ").len == 0) c.fail("{s}: `fuzz.trusted`: `{s}` says no reason its input is the package's own", .{ path, each.key });
            }
        } else c.fail("{s}: `fuzz.{s}` is not a key of this file{s}", .{ path, member.key, if (nearest(member.key, &fuzz_keys)) |near| try c.a.print("; the nearest key is `fuzz.{s}`", .{near}) else "" });
    }
}

fn known(file: File, key: []const u8) bool {
    const lists: []const []const []const u8 = switch (file) {
        .preflight => &.{&preflight},
        .workflow => &.{&workflow},
    };
    for (lists) |list| for (list) |name| if (std.mem.eql(u8, name, key)) return true;
    return false;
}

/// The key of `list` fewest single-character edits from `key`, when it is close enough to be
/// a misspelling (at most a third of the longer, and at least two edits allowed).
fn nearest(key: []const u8, list: []const []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_distance: usize = std.math.maxInt(usize);
    for (list) |name| {
        const d = distance(key, name);
        if (d < best_distance) {
            best = name;
            best_distance = d;
        }
    }
    const longer = if (best) |name| @max(name.len, key.len) else return null;
    return if (best_distance <= @max(2, longer / 3)) best else null;
}

/// Levenshtein distance of two short keys; a key past 64 bytes is no misspelling of one.
fn distance(a: []const u8, b: []const u8) usize {
    if (a.len > 64 or b.len > 64) return std.math.maxInt(usize);
    var row: [65]usize = undefined;
    for (0..b.len + 1) |j| row[j] = j;
    for (a, 1..) |ca, i| {
        var diagonal = row[0];
        row[0] = i;
        for (b, 1..) |cb, j| {
            const above = row[j];
            row[j] = @min(@min(row[j] + 1, row[j - 1] + 1), diagonal + @intFromBool(ca != cb));
            diagonal = above;
        }
    }
    return row[b.len];
}

test "a fuzz of another shape than the report reads is refused by name: a misspelt member, a list, a parser that is no name, a trust with no reason" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { config: []const u8, said: ?[]const u8 }{
        .{ .config = "{\"fuzz\":{\"parsers\":[\"load\"],\"trusted\":{\"parseCache\":\"its own cache\"}}}", .said = null },
        .{ .config = "{\"fuzz\":{\"parser\":[]}}", .said = "ci/preflight.json: `fuzz.parser` is not a key of this file; the nearest key is `fuzz.parsers`" },
        .{ .config = "{\"fuzz\":[\"load\"]}", .said = "ci/preflight.json: `fuzz` is an object of `parsers` and `trusted`" },
        .{ .config = "{\"fuzz\":{\"parsers\":[1]}}", .said = "ci/preflight.json: `fuzz.parsers` is a list of functions' names" },
        .{ .config = "{\"fuzz\":{\"trusted\":{\"parseCache\":\" \"}}}", .said = "ci/preflight.json: `fuzz.trusted`: `parseCache` says no reason its input is the package's own" },
    };
    for (cases) |case| {
        var held: std.Io.Writer.Allocating = .init(a);
        var c: src.Context = .{ .a = a, .io = std.testing.io, .held = &held };
        try refuseUnknown(&c, "ci/preflight.json", try src.parseValue(a, case.config), .preflight);
        try std.testing.expectEqual(@as(usize, if (case.said == null) 0 else 1), c.errors);
        if (case.said) |said| try std.testing.expect(std.mem.find(u8, held.written(), said) != null);
    }
}

test "a key of the other file is told where it belongs; a misspelt one its nearest key; any other only that it is unknown" {
    const a = std.testing.allocator;
    const cases = [_]struct { file: File, key: []const u8, said: []const u8 }{
        .{ .file = .preflight, .key = "hardened", .said = ": `hardened` belongs in ci/workflow.json" },
        .{ .file = .workflow, .key = "test_dependencies", .said = ": `test_dependencies` belongs in ci/preflight.json" },
        .{ .file = .preflight, .key = "test_dependency", .said = "; the nearest key is `test_dependencies`" },
        .{ .file = .preflight, .key = "sources", .said = ": `sources` belongs in glint.json" },
        .{ .file = .preflight, .key = "test_support", .said = ": `test_support` belongs in glint.json" },
        .{ .file = .preflight, .key = "test_roots", .said = ": preflight reads it from the package's build, whose tests step runs them" },
        .{ .file = .preflight, .key = "vendored", .said = ": `vendored` belongs in glint.json" },
        .{ .file = .workflow, .key = "targetz", .said = "; the nearest key is `targets`" },
        .{ .file = .preflight, .key = "zzzzzzzz", .said = "" },
        .{ .file = .workflow, .key = "policy", .said = ": `policy` belongs in ci/preflight.json" },
        .{ .file = .workflow, .key = "options_seconds", .said = ": preflight writes it in ci/preflight.lock.json" },
        .{ .file = .workflow, .key = "fuzzed", .said = ": preflight reads it from build.zig.zon, which declares shakedown or not" },
        .{ .file = .preflight, .key = "zig", .said = ": preflight reads it from build.zig.zon's `.zig_version`, else its `.minimum_zig_version`" },
    };
    for (cases) |case| {
        const said = try hint(a, case.file, case.key);
        defer if (said.len != 0) a.free(said);
        try std.testing.expectEqualStrings(case.said, said);
    }
    for (preflight) |key| try std.testing.expect(known(.preflight, key));
    for (workflow) |key| try std.testing.expect(known(.workflow, key));
    try std.testing.expect(!known(.preflight, "hardened"));
    try std.testing.expectEqual(@as(usize, 3), distance("kitten", "sitting"));
}
