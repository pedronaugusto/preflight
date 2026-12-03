//! The coverage report (`ci-coverage`, the nightly tier's coverage job): the package's tests run
//! in a coverage build, whose runs each record the blocks they ran (`runner/coverage.zig`: Zig's
//! fuzz instrumentation, one counter per block, and the blocks' addresses), and the records are
//! read here against each binary's DWARF, with glint's reader (`glint.Compiled.Dwarf`), into
//! the package's lines and branches, per file.
//!
//! A block runs from its address to the next block's, and not past the end of its function
//! where the DWARF states one; the last block, with no function's end, is its address alone.
//! Its lines are those of the line-table rows its code holds: the row in force at its address
//! and every row after, up to its end. A line counts where a block of the package's holds it, and it ran where any
//! block holding it ran. A branch is a block (LLVM instruments each one an edge enters), named
//! by the file, line and column at its address, and its order among the binary's blocks that
//! share them. Only the package's files count (those under its directory, outside its caches),
//! and only the code the tests compile: a function no test reaches is never compiled, as Zig
//! analyses what is referenced alone.
//!
//! The job writes its report as a summary (`write`, a line per line and per branch), which the
//! package's site publishes (`pages.zig`); summaries merge (`merge`), a line or branch having
//! run where it ran in any.
const std = @import("std");
const aegis = @import("aegis");
const glint = @import("glint");
const src = @import("source.zig");
const seam = @import("input.zig");
const budget = @import("budget.zig");
/// Where the package's site's parts go (`pages.zig`'s `directory`), under its directory.
const pages_directory = ".zig-cache/preflight-pages";
const Dwarf = glint.Compiled.Dwarf;
const abi = std.Build.abi.fuzz;

/// The variable that names the directory the runs record into: `runner/coverage.zig`'s
/// `variable`, which the runner's module holds (a test binary has that file as the runner's
/// module alone).
pub const variable = "PREFLIGHT_COVERAGE";

/// What a branch is named by: the file's line and column at its address, and its order among
/// the binary's blocks that share them, so the same block of the source compiled into two test
/// binaries is one branch.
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

/// One run's record (`<id>.seen`): which blocks ran, and their addresses in the binary.
pub const Record = struct {
    runs: usize,
    /// One bit per block, as `SeenPcsHeader` lays them out.
    seen: []const usize,
    addresses: []const usize,

    pub fn ran(r: Record, index: usize) bool {
        return (r.seen[index / @bitSizeOf(usize)] >> @intCast(index % @bitSizeOf(usize))) & 1 != 0;
    }
};

/// The record in `bytes`, a coverage build's run wrote on this machine: the header, then a bit
/// per block in words, then each block's address. Any other length is no record.
pub fn parseRecord(bytes: []align(@alignOf(usize)) const u8) error{InvalidRecord}!Record {
    const words = std.mem.bytesAsSlice(usize, bytes[0 .. bytes.len - bytes.len % @sizeOf(usize)]);
    const head = @sizeOf(abi.SeenPcsHeader) / @sizeOf(usize);
    if (bytes.len % @sizeOf(usize) != 0 or words.len < head) return error.InvalidRecord;
    const header = std.mem.bytesToValue(abi.SeenPcsHeader, bytes[0..@sizeOf(abi.SeenPcsHeader)]);
    const blocks = header.pcs_len;
    if (blocks > words.len) return error.InvalidRecord;
    const bits = abi.SeenPcsHeader.seenElemsLen(blocks);
    if (bits > words.len - head or words.len - head - bits != blocks) return error.InvalidRecord;
    return .{ .runs = header.n_runs, .seen = words[head..][0..bits], .addresses = words[head + bits ..] };
}

/// The package's file a DWARF path names, by its path under `root` (absolute, resolved); null
/// for any other: outside it, under a cache or the package directory Zig fetches dependencies
/// into, or relative (std's and the compiler's own units name theirs so).
pub fn packagePath(root: []const u8, path: []const u8) ?[]const u8 {
    if (!std.Io.Dir.path.isAbsolute(path)) return null;
    if (path.len <= root.len + 1 or !std.mem.startsWith(u8, path, root) or path[root.len] != std.Io.Dir.path.sep) return null;
    const under = path[root.len + 1 ..];
    for ([_][]const u8{ ".zig-cache", "zig-pkg", "zig-out" }) |skipped| {
        if (std.mem.startsWith(u8, under, skipped) and under.len > skipped.len and under[skipped.len] == std.Io.Dir.path.sep) return null;
    }
    return under;
}

/// A line-table row with its file as the report names it: null for none of the package's.
const Row = struct { address: u64, file: ?u32, line: u32, column: u32 };

/// Adds what `seen` ran of the binary whose DWARF is `dwarf` to `report`, the package at `root`
/// (absolute, resolved): each block's branch and lines, as the file's description says.
pub fn add(gpa: std.mem.Allocator, report: *Report, dwarf: *const Dwarf, root: []const u8, seen: Record) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each package file the binary names, by its index into `names`.
    var names: std.ArrayList([]const u8) = .empty;
    var ids: std.array_hash_map.String(u32) = .empty;
    var rows: std.ArrayList(Row) = .empty;
    for (0..dwarf.units.len) |unit_index| {
        const unit: u32 = @intCast(unit_index); // safe: glint counts units in u32
        const unit_rows = try dwarf.rows(arena, unit);
        // Each of the unit's file indexes once: its package path's id, or none.
        const resolved = try arena.alloc(?u32, dwarf.units[unit].files.len);
        @memset(resolved, null);
        const known = try arena.alloc(bool, resolved.len);
        @memset(known, false);
        for (unit_rows) |row| {
            var id: ?u32 = null;
            if (row.file < resolved.len) {
                if (!known[row.file]) {
                    known[row.file] = true;
                    if (dwarf.path(unit, row.file)) |path| if (packagePath(root, path)) |under| {
                        const entry = try ids.getOrPut(arena, under);
                        if (!entry.found_existing) {
                            entry.value_ptr.* = @intCast(names.items.len); // safe: fewer files than u32 holds
                            try names.append(arena, under);
                        }
                        resolved[row.file] = entry.value_ptr.*;
                    };
                }
                id = resolved[row.file];
            }
            try rows.append(arena, .{ .address = row.address, .file = if (row.line == 0) null else id, .line = row.line, .column = row.column });
        }
    }
    std.mem.sort(Row, rows.items, {}, rowBefore);
    // Each function's code, by address: a block ends with its function.
    var functions: std.ArrayList([2]u64) = .empty;
    for (dwarf.blocks.items(.kind), dwarf.blocks.items(.low), dwarf.blocks.items(.high)) |kind, low, high| {
        if (kind == .function and high > low) try functions.append(arena, .{ low, high });
    }
    std.mem.sort([2]u64, functions.items, {}, functionBefore);
    // The blocks by address, each with whether it ran. LLVM leaves a 1 in the table where it
    // lists no block (Zig's fuzzer skips it too).
    const order = try arena.alloc(u32, seen.addresses.len);
    var listed: usize = 0;
    for (seen.addresses, 0..) |address, index| {
        if (address <= 1) continue;
        order[listed] = @intCast(index); // safe: a record's blocks are counted in u32 by its writer's counters
        listed += 1;
    }
    std.sort.pdq(u32, order[0..listed], seen.addresses, blockBefore);
    var ordinals: std.AutoHashMapUnmanaged(struct { u32, u32, u32 }, u32) = .empty;
    for (order[0..listed], 0..) |index, position| {
        const start = seen.addresses[index];
        const ran = seen.ran(index);
        const next: ?u64 = if (position + 1 < listed) seen.addresses[order[position + 1]] else null;
        const function_end: ?u64 = if (containing(functions.items, start)) |function| function[1] else null;
        const end: u64 = if (next) |at| @min(at, function_end orelse at) else function_end orelse start + 1;
        // The row in force at the block's address, then each row its code holds.
        const in_force = std.sort.upperBound(Row, rows.items, start, rowAfter);
        if (in_force == 0) continue;
        var at = in_force - 1;
        const first = rows.items[at];
        if (first.file) |id| {
            const counted = try ordinals.getOrPut(arena, .{ id, first.line, first.column });
            if (!counted.found_existing) counted.value_ptr.* = 0;
            const file = try report.file(gpa, names.items[id]);
            try file.branch(gpa, .{ .line = first.line, .column = first.column, .ordinal = counted.value_ptr.* }, ran);
            counted.value_ptr.* += 1;
        }
        while (at < rows.items.len and (at == in_force - 1 or rows.items[at].address < end)) : (at += 1) {
            const row = rows.items[at];
            const id = row.file orelse continue;
            try (try report.file(gpa, names.items[id])).mark(gpa, row.line, ran);
        }
    }
}

fn rowBefore(_: void, a: Row, b: Row) bool {
    return a.address < b.address;
}

fn rowAfter(address: u64, row: Row) std.math.Order {
    return std.math.order(address, row.address);
}

fn functionBefore(_: void, a: [2]u64, b: [2]u64) bool {
    return a[0] < b[0];
}

fn blockBefore(addresses: []const usize, a: u32, b: u32) bool {
    return addresses[a] < addresses[b];
}

/// The function whose code holds `address`, of `functions` sorted by their starts.
fn containing(functions: []const [2]u64, address: u64) ?[2]u64 {
    const after = std.sort.upperBound([2]u64, functions, address, struct {
        fn order(at: u64, function: [2]u64) std.math.Order {
            return std.math.order(at, function[0]);
        }
    }.order);
    if (after == 0) return null;
    const function = functions[after - 1];
    return if (address < function[1]) function else null;
}

/// The records in `directory` (`<id>.exe` naming each run's binary, `<id>.seen` its record),
/// added to `report`: the runs of one binary merged first, a block having run where any run
/// ran it, then each binary read once. How many runs were read.
pub fn collect(c: *src.Context, report: *Report, directory: []const u8, root: []const u8) !usize {
    const gpa = c.a;
    var dir = std.Io.Dir.cwd().openDir(c.io, directory, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => |e| return e,
    };
    defer dir.close(c.io);
    // Each binary's merged record: its block addresses and the bits any of its runs set.
    const Merged = struct { addresses: []const usize, seen: []usize, runs: usize };
    var binaries: std.array_hash_map.String(Merged) = .empty;
    var entries = dir.iterate();
    var runs: usize = 0;
    while (try entries.next(c.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".exe")) continue;
        const stem = entry.name[0 .. entry.name.len - ".exe".len];
        const exe = try seam.file(c.io, dir, entry.name, gpa, .record);
        const bytes = seam.file(c.io, dir, try std.mem.concat(gpa, u8, &.{ stem, ".seen" }), gpa, .coverage) catch |err| switch (err) {
            // A run that ended before its record was written whole (a crash) wrote its
            // binary's name alone: the test's failure is the build's to report.
            error.FileNotFound => continue,
            else => |e| return e,
        };
        const aligned = try gpa.alignedAlloc(u8, .of(usize), bytes.len);
        @memcpy(aligned, bytes);
        const record = parseRecord(aligned) catch {
            c.fail("ci-coverage: {s}.seen is no coverage record a run of {s} wrote", .{ stem, exe });
            continue;
        };
        runs += 1;
        const merged = try binaries.getOrPut(gpa, exe);
        if (!merged.found_existing) {
            merged.value_ptr.* = .{ .addresses = record.addresses, .seen = try gpa.dupe(usize, record.seen), .runs = record.runs };
            continue;
        }
        if (!std.mem.eql(usize, merged.value_ptr.addresses, record.addresses)) {
            c.fail("ci-coverage: two runs of {s} recorded different blocks: the binary changed between them", .{exe});
            continue;
        }
        for (merged.value_ptr.seen, record.seen) |*into, bits| into.* |= bits;
        merged.value_ptr.runs += record.runs;
    }
    for (binaries.keys(), binaries.values()) |exe, merged| {
        const bytes = try seam.file(c.io, std.Io.Dir.cwd(), exe, gpa, .test_binary);
        var dwarf = aegis.input.Untrusted([]const u8).init(bytes).parse(gpa, Dwarf.parse) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                c.fail("ci-coverage: {s}: no DWARF glint reads ({t}); the coverage job's binaries are Linux's ELF", .{ exe, err });
                continue;
            },
        };
        defer dwarf.deinit(gpa);
        try add(gpa, report, &dwarf, root, .{ .runs = merged.runs, .seen = merged.seen, .addresses = merged.addresses });
    }
    return runs;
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
/// `PREFLIGHT_COVERAGE` naming a directory of this run's own under `cache`; then the records it
/// leaves, read against `package` (the package's directory) into the report, printed and written
/// as the summary the package's site publishes (`pages.zig`: `.zig-cache/preflight-pages/
/// coverage.txt` in the package). The records go once read. Tests that fail still report what
/// they ran, and fail the job.
pub fn run(c: *src.Context, package: []const u8, cache: []const u8, build: []const []const u8) !void {
    const gpa = c.a;
    const root = try std.Io.Dir.cwd().realPathFileAlloc(c.io, package, gpa);
    var id: [8]u8 = undefined;
    c.io.random(&id);
    const base = try std.Io.Dir.path.join(gpa, &.{ cache, "preflight-coverage" });
    const records = try std.Io.Dir.path.join(gpa, &.{ base, "runs", try gpa.print("{x}", .{&id}) });
    var environ: std.process.Environ.Map = if (c.environ_map) |given| try given.clone(gpa) else .init(gpa);
    try environ.put(variable, records);
    const passed = try c.runChild(.{ .name = "ci-coverage", .argv = build, .cwd = c.childCwd(), .environ_map = &environ });
    var report: Report = .{};
    const runs = try collect(c, &report, records, root);
    std.Io.Dir.cwd().deleteTree(c.io, records) catch |err| c.report("preflight: coverage: {s} was not removed ({t})\n", .{ records, err });
    if (runs == 0) {
        c.fail("ci-coverage: no test run recorded coverage in {s}: the coverage build's runner writes a record as each run's tests end", .{records});
        return;
    }
    var text: std.Io.Writer.Allocating = .init(gpa);
    try write(&text.writer, report);
    const site = try std.Io.Dir.path.join(gpa, &.{ root, pages_directory });
    try std.Io.Dir.cwd().createDirPath(c.io, site);
    const out = try std.Io.Dir.path.join(gpa, &.{ site, "coverage.txt" });
    try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = out, .data = text.written() });
    try print(c, std.Io.Dir.path.basename(root), &report);
    c.report("coverage: {d} runs read; the site's summary is {s}\n", .{ runs, out });
    if (!passed) c.fail("ci-coverage: the tests failed; the report above counts what they ran", .{});
}

test "a record is its header, a bit per block and each block's address, and any other length is none" {
    const gpa = std.testing.allocator;
    const head = @sizeOf(abi.SeenPcsHeader) / @sizeOf(usize);
    // Three blocks: one word of bits, the second set, then their addresses.
    const words = try gpa.alloc(usize, head + 1 + 3);
    defer gpa.free(words);
    const header: *abi.SeenPcsHeader = @ptrCast(words.ptr);
    header.* = .{ .n_runs = 2, .unique_runs = 0, .pcs_len = 3 };
    words[head] = 0b010;
    @memcpy(words[head + 1 ..], &[_]usize{ 0x1000, 0x1010, 0x1020 });
    const record = try parseRecord(std.mem.sliceAsBytes(words));
    try std.testing.expectEqual(@as(usize, 2), record.runs);
    try std.testing.expectEqualSlices(usize, &.{ 0x1000, 0x1010, 0x1020 }, record.addresses);
    try std.testing.expect(!record.ran(0) and record.ran(1) and !record.ran(2));
    // A block short, or a byte past a word.
    try std.testing.expectError(error.InvalidRecord, parseRecord(std.mem.sliceAsBytes(words[0 .. words.len - 1])));
    header.pcs_len = 4;
    try std.testing.expectError(error.InvalidRecord, parseRecord(std.mem.sliceAsBytes(words)));
    header.pcs_len = std.math.maxInt(usize);
    try std.testing.expectError(error.InvalidRecord, parseRecord(std.mem.sliceAsBytes(words)));
    try std.testing.expectError(error.InvalidRecord, parseRecord(std.mem.sliceAsBytes(words[0..1])));
}

test "the package's files are those under its directory, outside its caches and fetched packages" {
    const root = if (@import("builtin").target.os.tag == .windows) "C:\\pkg" else "/pkg";
    const sep = std.Io.Dir.path.sep_str;
    try std.testing.expectEqualStrings("src" ++ sep ++ "a.zig", packagePath(root, root ++ sep ++ "src" ++ sep ++ "a.zig").?);
    try std.testing.expect(packagePath(root, root ++ "x" ++ sep ++ "a.zig") == null);
    try std.testing.expect(packagePath(root, root ++ sep ++ ".zig-cache" ++ sep ++ "o" ++ sep ++ "b.zig") == null);
    try std.testing.expect(packagePath(root, root ++ sep ++ "zig-pkg" ++ sep ++ "dep" ++ sep ++ "c.zig") == null);
    try std.testing.expect(packagePath(root, "std" ++ sep ++ "lang.zig") == null);
    try std.testing.expectEqualStrings("zig-pkgs.zig", packagePath(root, root ++ sep ++ "zig-pkgs.zig").?);
}

test "a block's lines are the rows its code holds up to the next block, and a line ran where any block holding it ran" {
    // glint's sample, in /pkg: rows at 0x1000 (src/s.zig 5:5), 0x1010 and 0x1018 (6:9), and
    // 0x1014 (other.zig 2:1, an inlined call's); its function states no end.
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try Dwarf.sampleForTests(gpa);
    defer gpa.free(bytes);
    var dwarf = try Dwarf.parse(gpa, bytes);
    defer dwarf.deinit(gpa);
    // Three blocks: the entry, which never ran; the one at 0x1010, which did, holding the
    // inlined call's row at 0x1014; and the last at 0x1018, which did not, its own row alone.
    // The table's placeholder (1) lists no block.
    var report: Report = .{};
    try add(a, &report, &dwarf, "/pkg", .{ .runs = 1, .seen = &.{0b0010}, .addresses = &.{ 0x1000, 0x1010, 0x1018, 1 } });
    const s = report.files.get("src/s.zig").?;
    // Line 5 is the entry's alone; line 6 ran in the block at 0x1010, though not in the last.
    try std.testing.expectEqual(@as(?bool, false), s.lines.get(5));
    try std.testing.expectEqual(@as(?bool, true), s.lines.get(6));
    try std.testing.expectEqual(@as(usize, 2), s.lines.count());
    try std.testing.expectEqual(@as(?bool, true), report.files.get("other.zig").?.lines.get(2));
    try std.testing.expectEqual(@as(usize, 2), report.files.count());
    // The two blocks at 6:9 are two branches, by their order.
    try std.testing.expectEqual(@as(?bool, false), s.branches.get(.{ .line = 5, .column = 5, .ordinal = 0 }));
    try std.testing.expectEqual(@as(?bool, true), s.branches.get(.{ .line = 6, .column = 9, .ordinal = 0 }));
    try std.testing.expectEqual(@as(?bool, false), s.branches.get(.{ .line = 6, .column = 9, .ordinal = 1 }));
    try std.testing.expectEqual(Tally{ .ran = 1, .of = 3 }, branches(s));
    try std.testing.expectEqual(Tally{ .ran = 1, .of = 2 }, lines(s));
    // Outside the package, nothing counts.
    var outside: Report = .{};
    try add(a, &outside, &dwarf, "/elsewhere", .{ .runs = 1, .seen = &.{0b11}, .addresses = &.{ 0x1000, 0x1010 } });
    try std.testing.expectEqual(@as(usize, 0), outside.files.count());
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
