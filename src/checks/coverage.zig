//! The coverage report (`ci-coverage`, the nightly tier's coverage job): the package's tests run
//! in a coverage build, whose modules are the package's sources instrumented with counters
//! (`instrument.zig`), and each run's tests' process dumps the counters it set (`runner.zig`),
//! with the map they are numbered by. The dumps are read here against the map into the
//! package's lines and arms, per file: a line ran where any counter on it ran, as gcov counts
//! lines, and an arm (a branch's way: an `if`'s or `else`'s, a prong, a loop's body, the right
//! of `catch` or `orelse`) where its counter did. Every line of a function's body is counted,
//! whether a test compiled it or not, as `go test -cover` counts a package's statements.
//!
//! The job writes its report as a summary (`write`, a line per line and per arm), which the
//! package's site publishes (`pages.zig`); summaries merge (`merge`), a line or arm having run
//! where it ran in any.
const std = @import("std");
const aegis = @import("aegis");
const strand = @import("strand");
const almanac = @import("almanac");
const src = @import("source.zig");
const seam = @import("input.zig");
const budget = @import("budget.zig");
const instrument = @import("instrument.zig");
const matrix = @import("matrix.zig");
const jobs_given = @import("../jobs.zig");
const release_data = @import("release/data.zig");
/// Where the package's site's parts go (`pages.zig`'s `directory`), under its directory.
const pages_directory = ".zig-cache/preflight-pages";

/// The variable that names the directory the runs dump into: the runner's `Coverage.variable`
/// (the runner links std alone).
pub const variable = "PREFLIGHT_COVERAGE";

/// What an arm is named by: where it starts, and its order among the file's arms that start
/// there.
pub const Branch = struct { line: u32, column: u32, ordinal: u32 };

/// One file's lines and branches: each one's, whether it ran.
pub const File = struct {
    lines: std.array_hash_map.Auto(u32, bool) = .empty,
    branches: std.array_hash_map.Auto(Branch, bool) = .empty,

    fn mark(file: *File, gpa: std.mem.Allocator, line: u32, ran: bool) !void {
        const entry = try file.lines.getOrPut(gpa, line);
        entry.value_ptr.* = (entry.found_existing and entry.value_ptr.*) or ran;
    }

    fn branch(file: *File, gpa: std.mem.Allocator, key: Branch, ran: bool) !void {
        const entry = try file.branches.getOrPut(gpa, key);
        entry.value_ptr.* = (entry.found_existing and entry.value_ptr.*) or ran;
    }
};

/// The package's coverage: its files, by their paths under its directory.
pub const Report = struct {
    files: std.array_hash_map.String(File) = .empty,

    pub fn file(r: *Report, gpa: std.mem.Allocator, path: []const u8) !*File {
        const entry = try r.files.getOrPut(gpa, path);
        if (!entry.found_existing) {
            entry.key_ptr.* = try gpa.dupe(u8, path);
            entry.value_ptr.* = .{};
        }
        return entry.value_ptr;
    }
};

/// A count and how many of it ran.
pub const Tally = struct {
    ran: usize = 0,
    of: usize = 0,

    pub fn percent(t: Tally) f64 {
        if (t.of == 0) return 100;
        return @as(f64, @floatFromInt(t.ran)) * 100 / @as(f64, @floatFromInt(t.of));
    }
};

pub fn lines(f: File) Tally {
    var t: Tally = .{ .of = f.lines.count() };
    for (f.lines.values()) |ran| t.ran += @intFromBool(ran);
    return t;
}

pub fn branches(f: File) Tally {
    var t: Tally = .{ .of = f.branches.count() };
    for (f.branches.values()) |ran| t.ran += @intFromBool(ran);
    return t;
}

/// The package's lines and branches, every file's together.
pub fn totals(report: Report) struct { lines: Tally, branches: Tally } {
    var l: Tally = .{};
    var b: Tally = .{};
    for (report.files.values()) |f| {
        const fl = lines(f);
        const fb = branches(f);
        l.ran += fl.ran;
        l.of += fl.of;
        b.ran += fb.ran;
        b.of += fb.of;
    }
    return .{ .lines = l, .branches = b };
}

/// A map (`instrument.writeMap`): the package's counters, and each file's lines and arms.
pub const Map = struct {
    counters: u32,
    files: []const MapFile,

    pub const MapFile = struct { path: []const u8, lines: []const instrument.Line, arms: []const instrument.Arm };
};

/// The map `text` says, or `InvalidMap` where it says no map `instrument.writeMap` writes: a
/// counter past its count among them.
pub fn parseMap(a: std.mem.Allocator, text: []const u8) error{ OutOfMemory, InvalidMap }!Map {
    if (!std.mem.startsWith(u8, text, instrument.map_header)) return error.InvalidMap;
    var it = std.mem.splitScalar(u8, text[instrument.map_header.len..], '\n');
    const total = total: {
        const first = it.next() orelse return error.InvalidMap;
        const count = std.mem.cutPrefix(u8, first, "counters ") orelse return error.InvalidMap;
        break :total std.fmt.parseUnsigned(u32, count, 10) catch return error.InvalidMap;
    };
    var files: std.ArrayList(Map.MapFile) = .empty;
    var lines_of: std.ArrayList(instrument.Line) = .empty;
    var arms_of: std.ArrayList(instrument.Arm) = .empty;
    var path: ?[]const u8 = null;
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line.len < 2 or line[1] != ' ') return error.InvalidMap;
        var fields = std.mem.splitScalar(u8, line[2..], ' ');
        switch (line[0]) {
            'F' => {
                if (path) |p| try files.append(a, .{ .path = p, .lines = try lines_of.toOwnedSlice(a), .arms = try arms_of.toOwnedSlice(a) });
                path = try a.dupe(u8, line[2..]);
            },
            'L' => {
                if (path == null) return error.InvalidMap;
                const number = fieldOf(u32, &fields) catch return error.InvalidMap;
                var counters: std.ArrayList(u32) = .empty;
                while (fields.next()) |field_text| {
                    const counter = std.fmt.parseUnsigned(u32, field_text, 10) catch return error.InvalidMap;
                    if (counter >= total) return error.InvalidMap;
                    try counters.append(a, counter);
                }
                if (counters.items.len == 0) return error.InvalidMap;
                try lines_of.append(a, .{ .line = number, .counters = counters.items });
            },
            'A' => {
                if (path == null) return error.InvalidMap;
                const arm: instrument.Arm = .{
                    .line = fieldOf(u32, &fields) catch return error.InvalidMap,
                    .column = fieldOf(u32, &fields) catch return error.InvalidMap,
                    .counter = fieldOf(u32, &fields) catch return error.InvalidMap,
                };
                if (fields.next() != null or arm.counter >= total) return error.InvalidMap;
                try arms_of.append(a, arm);
            },
            else => return error.InvalidMap,
        }
    }
    if (path) |p| try files.append(a, .{ .path = p, .lines = try lines_of.toOwnedSlice(a), .arms = try arms_of.toOwnedSlice(a) });
    return .{ .counters = total, .files = files.items };
}

fn fieldOf(comptime T: type, fields: *std.mem.SplitIterator(u8, .scalar)) error{Invalid}!T {
    return std.fmt.parseUnsigned(T, fields.next() orelse return error.Invalid, 10) catch error.Invalid;
}

/// The runner's dump's first line (`runner.zig`'s `Coverage.header`).
const dump_header = "preflight coverage counts 1\n";

/// A dump (`<random>.counts`): the map's id it is numbered by, and a byte per counter, set
/// where it ran.
pub const Dump = struct { id: []const u8, counts: []const u8 };

pub fn parseDump(bytes: []const u8) error{InvalidDump}!Dump {
    const rest = std.mem.cutPrefix(u8, bytes, dump_header) orelse return error.InvalidDump;
    const id, const counts = std.mem.cut(u8, rest, "\n") orelse return error.InvalidDump;
    if (id.len == 0 or std.mem.findNone(u8, id, "0123456789abcdef") != null) return error.InvalidDump;
    return .{ .id = id, .counts = counts };
}

/// Adds what `ran` (one byte per counter, set where any run set it) says of `map` to `report`:
/// each line, run where any of its counters ran, and each arm.
pub fn add(gpa: std.mem.Allocator, report: *Report, map: Map, ran: []const u8) !void {
    aegis.assert.invariant(ran.len == map.counters, "a dump holds one byte per counter of its map");
    for (map.files) |mapped| {
        const file = try report.file(gpa, mapped.path);
        for (mapped.lines) |line| {
            const any = for (line.counters) |counter| {
                if (ran[counter] != 0) break true;
            } else false;
            try file.mark(gpa, line.line, any);
        }
        // Arms that start at one place, by their order there.
        for (mapped.arms, 0..) |arm, index| {
            var ordinal: u32 = 0;
            for (mapped.arms[0..index]) |before| {
                if (before.line == arm.line and before.column == arm.column) ordinal += 1;
            }
            try file.branch(gpa, .{ .line = arm.line, .column = arm.column, .ordinal = ordinal }, ran[arm.counter] != 0);
        }
    }
}

/// The dumps in `directory` (each `<random>.counts`, and `<id>.map` for each map they name),
/// added to `report`: the dumps of one map merged first, a counter having run where any run set
/// it, then each map read once. How many dumps were read.
pub fn collect(c: *src.Context, report: *Report, directory: []const u8) !usize {
    const gpa = c.a;
    var dir = std.Io.Dir.cwd().openDir(c.io, directory, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => |e| return e,
    };
    defer dir.close(c.io);
    var merged: std.array_hash_map.String([]u8) = .empty;
    var entries = dir.iterate();
    var dumps: usize = 0;
    while (try entries.next(c.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".counts")) continue;
        const bytes = try seam.file(c.io, dir, entry.name, gpa, .coverage);
        const dump = parseDump(bytes) catch {
            c.fail("ci-coverage: {s} is no coverage dump the runner wrote", .{entry.name});
            continue;
        };
        dumps += 1;
        const slot = try merged.getOrPut(gpa, dump.id);
        if (!slot.found_existing) {
            slot.value_ptr.* = try gpa.dupe(u8, dump.counts);
            continue;
        }
        if (slot.value_ptr.len != dump.counts.len) {
            c.fail("ci-coverage: two dumps by map {s} hold {d} and {d} counters", .{ dump.id, slot.value_ptr.len, dump.counts.len });
            continue;
        }
        for (slot.value_ptr.*, dump.counts) |*into, counter| into.* |= counter;
    }
    for (merged.keys(), merged.values()) |id, ran| {
        const text = seam.file(c.io, dir, try std.mem.concat(gpa, u8, &.{ id, ".map" }), gpa, .coverage) catch |err| switch (err) {
            error.FileNotFound => {
                c.fail("ci-coverage: the dumps name map {s}, which no run left", .{id});
                continue;
            },
            else => |e| return e,
        };
        const map = parseMap(gpa, text) catch {
            c.fail("ci-coverage: {s}.map is no coverage map preflight instrument wrote", .{id});
            continue;
        };
        if (map.counters != ran.len) {
            c.fail("ci-coverage: map {s} numbers {d} counters, its dumps hold {d}", .{ id, map.counters, ran.len });
            continue;
        }
        try add(gpa, report, map, ran);
    }
    return dumps;
}

/// The summary a job writes of its share, for `coverage-report` to merge: a header line, then
/// for each file `F <path>`, a line per line (`L <line> <ran>`) and per branch
/// (`B <line> <column> <ordinal> <ran>`), `ran` 1 or 0.
pub fn write(writer: *std.Io.Writer, report: Report) !void {
    try writer.writeAll(summary_header);
    for (report.files.keys(), report.files.values()) |path, f| {
        try writer.print("F {s}\n", .{path});
        for (f.lines.keys(), f.lines.values()) |line, ran| try writer.print("L {d} {d}\n", .{ line, @intFromBool(ran) });
        for (f.branches.keys(), f.branches.values()) |key, ran| try writer.print("B {d} {d} {d} {d}\n", .{ key.line, key.column, key.ordinal, @intFromBool(ran) });
    }
}

const summary_header = "preflight coverage 1\n";

/// Merges the summary `text` (`write`'s) into `report`.
pub fn merge(gpa: std.mem.Allocator, report: *Report, text: []const u8) error{ OutOfMemory, InvalidSummary }!void {
    if (!std.mem.startsWith(u8, text, summary_header)) return error.InvalidSummary;
    var current: ?*File = null;
    var it = std.mem.splitScalar(u8, text[summary_header.len..], '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line.len < 2 or line[1] != ' ') return error.InvalidSummary;
        const rest = line[2..];
        switch (line[0]) {
            'F' => current = try report.file(gpa, rest),
            'L' => {
                const f = current orelse return error.InvalidSummary;
                var fields = std.mem.splitScalar(u8, rest, ' ');
                const number = try field(u32, &fields);
                const ran = try field(u1, &fields);
                if (fields.next() != null) return error.InvalidSummary;
                try f.mark(gpa, number, ran == 1);
            },
            'B' => {
                const f = current orelse return error.InvalidSummary;
                var fields = std.mem.splitScalar(u8, rest, ' ');
                const key: Branch = .{ .line = try field(u32, &fields), .column = try field(u32, &fields), .ordinal = try field(u32, &fields) };
                const ran = try field(u1, &fields);
                if (fields.next() != null) return error.InvalidSummary;
                try f.branch(gpa, key, ran == 1);
            },
            else => return error.InvalidSummary,
        }
    }
}

fn field(comptime T: type, fields: *std.mem.SplitIterator(u8, .scalar)) error{InvalidSummary}!T {
    return std.fmt.parseUnsigned(T, fields.next() orelse return error.InvalidSummary, 10) catch error.InvalidSummary;
}

/// The report: the package's lines and branches, then each file's, by path; and the same as a
/// table in the job's summary, where there is one.
pub fn print(c: *src.Context, name: []const u8, report: *Report) !void {
    const Sort = struct {
        keys: []const []const u8,
        pub fn lessThan(s: @This(), a: usize, b: usize) bool {
            return std.mem.lessThan(u8, s.keys[a], s.keys[b]);
        }
    };
    report.files.sort(Sort{ .keys = report.files.keys() });
    const all = totals(report.*);
    const total_lines = all.lines;
    const total_branches = all.branches;
    var widest: usize = "file".len;
    for (report.files.keys()) |path| widest = @max(widest, path.len);
    var text: std.Io.Writer.Allocating = .init(c.a);
    const w = &text.writer;
    try w.print("coverage: {s}: lines {d}/{d} ({d:.1}%), branches {d}/{d} ({d:.1}%), {d} files\n", .{ name, total_lines.ran, total_lines.of, total_lines.percent(), total_branches.ran, total_branches.of, total_branches.percent(), report.files.count() });
    for (report.files.keys(), report.files.values()) |path, f| {
        const l = lines(f);
        const b = branches(f);
        try w.print("  {s}", .{path});
        try w.splatByteAll(' ', widest - path.len);
        try w.print("  lines {d:>6}/{d:<6} {d:>5.1}%  branches {d:>6}/{d:<6} {d:>5.1}%\n", .{ l.ran, l.of, l.percent(), b.ran, b.of, b.percent() });
    }
    c.report("{s}", .{text.written()});
    const summary = c.summary_path orelse return;
    var table: std.Io.Writer.Allocating = .init(c.a);
    const t = &table.writer;
    try t.print("### Coverage: {s}\n\nLines {d}/{d} ({d:.1}%), branches {d}/{d} ({d:.1}%)\n\n<details><summary>per file</summary>\n\n| file | lines | % | branches | % |\n|---|---:|---:|---:|---:|\n", .{ name, total_lines.ran, total_lines.of, total_lines.percent(), total_branches.ran, total_branches.of, total_branches.percent() });
    for (report.files.keys(), report.files.values()) |path, f| {
        const l = lines(f);
        const b = branches(f);
        try t.print("| `{s}` | {d}/{d} | {d:.1} | {d}/{d} | {d:.1} |\n", .{ path, l.ran, l.of, l.percent(), b.ran, b.of, b.percent() });
    }
    try t.writeAll("\n</details>\n");
    budget.append(c.*, summary, table.written()) catch |err| c.report("preflight: coverage: the job's summary {s} was not written ({t})\n", .{ summary, err });
}

/// The coverage job (`preflight coverage`): `build`, the tests' run in a coverage build, with
/// `PREFLIGHT_COVERAGE` naming a directory of this run's own under `cache`; then the dumps it
/// leaves, read into the report, printed and written as the summary the package's site
/// publishes (`pages.zig`: `.zig-cache/preflight-pages/coverage.txt` in `package`, the
/// package's directory). The dumps go once read. Tests that fail still report what they ran,
/// and fail the job.
pub fn run(c: *src.Context, package: []const u8, cache: []const u8, build: []const []const u8) !void {
    const gpa = c.a;
    const dumps = try dumpsUnder(c, cache);
    var environ: std.process.Environ.Map = if (c.environ_map) |given| try given.clone(gpa) else .init(gpa);
    try environ.put(variable, dumps);
    const passed = try c.runChild(.{ .name = "ci-coverage", .argv = try jobs_given.held(gpa, build, c.jobs), .cwd = c.childCwd(), .environ_map = &environ });
    // A compile apart (`-Dci-compile-only`, matrix.zig's compiledApart): the tests built, none
    // run, so no counters and no report; the job that takes the compile reports, from the runs it
    // replays (`reportDumps`).
    if (compiledOnly(build)) {
        if (!passed) c.fail("ci-coverage: the coverage build's compile failed", .{});
        return;
    }
    try reportDumps(c, package, dumps, passed);
}

/// A directory of this run's own for its tests' dumps, under `cache`.
pub fn dumpsUnder(c: *src.Context, cache: []const u8) ![]const u8 {
    var id: [8]u8 = undefined;
    c.io.random(&id);
    return std.Io.Dir.path.join(c.a, &.{ cache, "preflight-coverage", "runs", try c.a.print("{x}", .{&id}) });
}

/// The report of the dumps the coverage build's runs left in `dumps`, of the package in
/// `package`: read, printed and written as the site's summary; the dumps go once read. `passed`:
/// whether the runs did, which fail the job when not, with the report of what they ran. The
/// coverage job's own build's (`run`), and a compile apart's job's, whose runs it replayed.
pub fn reportDumps(c: *src.Context, package: []const u8, dumps: []const u8, passed: bool) !void {
    const gpa = c.a;
    const root = try std.Io.Dir.cwd().realPathFileAlloc(c.io, package, gpa);
    var whole: Report = .{};
    const runs = try collect(c, &whole, dumps);
    std.Io.Dir.cwd().deleteTree(c.io, dumps) catch |err| c.report("preflight: coverage: {s} was not removed ({t})\n", .{ dumps, err });
    if (runs == 0) {
        c.fail("ci-coverage: no test run dumped its counters in {s}: the coverage build's runner dumps them as each run's tests end", .{dumps});
        return;
    }
    var text: std.Io.Writer.Allocating = .init(gpa);
    try write(&text.writer, whole);
    const site = try std.Io.Dir.path.join(gpa, &.{ root, pages_directory });
    try std.Io.Dir.cwd().createDirPath(c.io, site);
    const out = try std.Io.Dir.path.join(gpa, &.{ site, "coverage.txt" });
    try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = out, .data = text.written() });
    // What a release offers its readers of the coverage, beside the site's summary.
    try writeDataFile(c, site, whole);
    try print(c, std.Io.Dir.path.basename(root), &whole);
    c.report("coverage: {d} runs read; the site's summary is {s}\n", .{ runs, out });
    if (!passed) c.fail("ci-coverage: the tests failed; the report above counts what they ran", .{});
}

/// Whether `build` compiles its tests and runs none (`-Dci-compile-only`, given or forwarded).
fn compiledOnly(build: []const []const u8) bool {
    for (build) |arg| if (std.mem.eql(u8, arg, matrix.compile_only_flag ++ "=true")) return true;
    return false;
}

/// The package's `coverage.json`: `report`'s files and totals, measured at `commit` on `date`.
pub fn dataOf(a: std.mem.Allocator, report: Report, commit: []const u8, date: []const u8) !release_data.Coverage {
    const paths = try a.dupe([]const u8, report.files.keys());
    std.mem.sort([]const u8, paths, {}, pathBefore);
    const files = try a.alloc(release_data.Coverage.File, paths.len);
    for (paths, files) |path, *row| {
        const measured = report.files.get(path).?;
        row.* = .{ .path = path, .lines = dataCount(lines(measured)), .branches = dataCount(branches(measured)) };
    }
    const whole = totals(report);
    return .{
        .schema_version = release_data.schema_version,
        .commit = commit,
        .date = date,
        .totals = .{ .lines = dataCount(whole.lines), .branches = dataCount(whole.branches) },
        .files = files,
    };
}

fn dataCount(tally: Tally) release_data.Coverage.Count {
    return .{ .covered = tally.ran, .total = tally.of };
}

fn pathBefore(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// `coverage.json` in `directory`, of `report`, from the run's environment (`GITHUB_SHA`) and
/// today's date: a run elsewhere has no commit to name, and writes none, saying so.
pub fn writeDataFile(c: *src.Context, directory: []const u8, report: Report) !void {
    const commit = if (c.environ_map) |env| env.get("GITHUB_SHA") orelse "" else "";
    if (commit.len == 0) {
        c.report("coverage: {s} not written: GITHUB_SHA names the commit, which a run on GitHub sets\n", .{release_data.coverage_file});
        return;
    }
    const made = try dataOf(c.a, report, commit, try release_data.day(c.a, almanac.now(c.io)));
    try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = try std.Io.Dir.path.join(c.a, &.{ directory, release_data.coverage_file }), .data = try release_data.writeCoverage(c.a, made) });
}

test "a coverage build that compiles apart reports nothing, and one that runs reports" {
    try std.testing.expect(compiledOnly(&.{ "zig", "build", "ci-test", "-Dci-coverage=true", "-Dci-compile-only=true" }));
    try std.testing.expect(!compiledOnly(&.{ "zig", "build", "ci-test", "-Dci-coverage=true" }));
    try std.testing.expect(!compiledOnly(&.{ "zig", "build", "ci-test", "-Dci-compile-only=false" }));
}

test "a dump is its header, its map's id and a byte per counter, and anything else is none" {
    const dump = try parseDump(dump_header ++ "0f3a\n\x01\x00\x01");
    try std.testing.expectEqualStrings("0f3a", dump.id);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 1 }, dump.counts);
    // An empty dump is a build with no counters.
    try std.testing.expectEqual(@as(usize, 0), (try parseDump(dump_header ++ "ab\n")).counts.len);
    for ([_][]const u8{ "", "preflight coverage counts 2\nab\n", dump_header ++ "ab", dump_header ++ "\n\x01", dump_header ++ "AB\n\x01", dump_header ++ "a/b\n" }) |bad| {
        try std.testing.expectError(error.InvalidDump, parseDump(bad));
    }
}

test "a map's lines run where any of their counters ran, its arms where theirs did, and a counter past the count is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const map = try parseMap(a, instrument.map_header ++ "counters 4\nF src/a.zig\nL 3 0\nL 4 0 1\nL 6 2\nA 4 9 1\nA 6 5 2\nA 6 5 3\nF src/b.zig\nL 1 3\n");
    try std.testing.expectEqual(@as(u32, 4), map.counters);
    try std.testing.expectEqual(@as(usize, 2), map.files.len);
    var report: Report = .{};
    // Counter 0 ran, 1 did not: line 4 ran by 0. Of the two arms at 6:5, the second ran.
    try add(a, &report, map, &.{ 1, 0, 0, 1 });
    const f = report.files.get("src/a.zig").?;
    try std.testing.expectEqual(@as(?bool, true), f.lines.get(3));
    try std.testing.expectEqual(@as(?bool, true), f.lines.get(4));
    try std.testing.expectEqual(@as(?bool, false), f.lines.get(6));
    try std.testing.expectEqual(@as(?bool, false), f.branches.get(.{ .line = 4, .column = 9, .ordinal = 0 }));
    try std.testing.expectEqual(@as(?bool, false), f.branches.get(.{ .line = 6, .column = 5, .ordinal = 0 }));
    try std.testing.expectEqual(@as(?bool, true), f.branches.get(.{ .line = 6, .column = 5, .ordinal = 1 }));
    try std.testing.expectEqual(@as(?bool, true), report.files.get("src/b.zig").?.lines.get(1));
    for ([_][]const u8{ "", "counters 1\n", instrument.map_header ++ "counters x\n", instrument.map_header ++ "counters 1\nL 1 0\n", instrument.map_header ++ "counters 1\nF a\nL 1 1\n", instrument.map_header ++ "counters 1\nF a\nL 1\n", instrument.map_header ++ "counters 1\nF a\nA 1 1 0 0\n", instrument.map_header ++ "counters 1\nF a\nQ 1\n" }) |bad| {
        try std.testing.expectError(error.InvalidMap, parseMap(a, bad));
    }
}

test "summaries merge as one: a line or branch ran where it ran in any, and a summary not written so is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var first: Report = .{};
    const f = try first.file(a, "src/a.zig");
    try f.mark(a, 3, true);
    try f.mark(a, 4, false);
    try f.branch(a, .{ .line = 4, .column = 9, .ordinal = 0 }, false);
    var text: std.Io.Writer.Allocating = .init(a);
    try write(&text.writer, first);
    var merged: Report = .{};
    try merge(a, &merged, text.written());
    try merge(a, &merged, summary_header ++ "F src/a.zig\nL 4 1\nB 4 9 0 1\nF src/b.zig\nL 1 0\n");
    const got = merged.files.get("src/a.zig").?;
    try std.testing.expectEqual(Tally{ .ran = 2, .of = 2 }, lines(got));
    try std.testing.expectEqual(Tally{ .ran = 1, .of = 1 }, branches(got));
    try std.testing.expectEqual(Tally{ .ran = 0, .of = 1 }, lines(merged.files.get("src/b.zig").?));
    for ([_][]const u8{ "", "preflight coverage 2\n", summary_header ++ "L 1 1\n", summary_header ++ "F x\nL 1 2\n", summary_header ++ "F x\nB 1 2\n", summary_header ++ "F x\nQ 1\n" }) |bad| {
        try std.testing.expectError(error.InvalidSummary, merge(a, &merged, bad));
    }
}

test "coverage.json holds the totals and each file's lines and branches, in order, and reads back as written" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var report: Report = .{};
    try merge(a, &report, "preflight coverage 1\nF src/b.zig\nL 1 1\nL 2 0\nB 3 5 0 1\nB 3 9 1 0\nF src/a.zig\nL 7 1\n");
    const made = try dataOf(a, report, "0123abcd", "2026-12-19");
    try std.testing.expectEqual(@as(usize, 2), made.files.len);
    try std.testing.expectEqualStrings("src/a.zig", made.files[0].path);
    try std.testing.expectEqual(release_data.Coverage.Count{ .covered = 2, .total = 3 }, made.totals.lines);
    try std.testing.expectEqual(release_data.Coverage.Count{ .covered = 1, .total = 2 }, made.totals.branches);
    try std.testing.expectEqual(release_data.Coverage.Count{ .covered = 1, .total = 2 }, made.files[1].lines);
    const text = try release_data.writeCoverage(a, made);
    try std.testing.expectEqualDeep(made, try release_data.parseCoverage(a, text));
    try std.testing.expectEqualDeep(made, try strand.json.parseLeaky(release_data.Coverage, a, text, .{}));
}
