//! Every test block of the package's sources ran: looked for among the tests its test binaries
//! ran, by name, never followed through imports. Zig puts a file's tests in a binary only where
//! its analysis reaches the file, so a test can stand in the sources and run nowhere, with every
//! run green.
//!
//! A test's full name says where it stands: its file's path from the directory of the binary's
//! root file, dotted, then each container that holds it, then its own (Zig 0.17.1:
//! `checks.glint.test.a name` for `test "a name"` of `src/checks/glint.zig` in a binary rooted at
//! `src/checks.zig`; `checks.glint.decltest.f` for `test f`; `checks.glint.test_0` for the first
//! of the file with no name, each container counting its own). A container Zig names itself, one a
//! function returns (`Ring(u8,4)`), matches whatever Zig adds to that function's name, and never a
//! test another container of the file holds under a name of its own.
//!
//! The nightly is judged as it ends (`preflight ran`, in the `runners` job), as it
//! alone runs the tests on every system the package names (`matrix.legInTier`), by each job's
//! timings (`times.zig`), a line per test that ended. A block no job ran fails it, and it
//! leaves no proof; a job of the plan whose timings are not there leaves the run without a
//! judgement, which fails too. A test that skipped itself in every job that ran it is named,
//! and fails nothing. At the desk the count of a run's tests (`counts.zig`) says the same of the
//! machine it ran on, as a note: a file another system's build imports has no test here.
const std = @import("std");
const builtin = @import("builtin");
const src = @import("source.zig");
const times = @import("times.zig");
const Ast = std.zig.Ast;

/// A test block of a source.
pub const Block = struct {
    path: []const u8,
    line: usize,
    /// Its containers and its own name, after the file's: `Pair.test.swaps`, `test_0`.
    name: []const u8,
    /// Whether the name is whole. Else Zig names a container above it, and `name` is what
    /// follows that one's.
    whole: bool,
    /// The function whose body writes the container Zig names, whose name Zig's begins with
    /// (`Ring` for `Ring(u8,4)`); null where none does.
    function: ?[]const u8 = null,

    /// Whether `name`, a test's after its file's, may be this block's, whose name is not whole.
    fn matches(block: Block, name: []const u8) bool {
        if (name.len <= block.name.len + 1 or !std.mem.endsWith(u8, name, block.name)) return false;
        const above = name[0 .. name.len - block.name.len - 1];
        if (name[above.len] != '.') return false;
        const function = block.function orelse return true;
        var from: usize = 0;
        while (std.mem.findPos(u8, above, from, function)) |at| : (from = at + 1) {
            const after = at + function.len;
            if (at != 0 and above[at - 1] != '.') continue;
            // An instance's arguments, a type of its body's, or one Zig numbers (`Ring__struct_12`).
            if (after < above.len and (above[after] == '(' or above[after] == '.' or std.mem.startsWith(u8, above[after..], "__"))) return true;
        }
        return false;
    }
};

/// The names of the blocks whose name is whole, each after its file's path and a `:`.
const Whole = std.StringHashMapUnmanaged(void);

/// The tests a run ran, each by its root file's directory, `/` and its name
/// (`src/checks.glint.test_0`; the name alone for a root at the top), and whether any run of it
/// did more than skip.
pub const Tests = struct {
    names: std.array_hash_map.String(bool) = .empty,

    pub fn put(t: *Tests, a: std.mem.Allocator, root: []const u8, name: []const u8, skipped: bool) !void {
        const file = try a.dupe(u8, root);
        std.mem.replaceScalar(u8, file, '\\', '/');
        const entry = try t.names.getOrPut(a, if (std.Io.Dir.path.dirnamePosix(file)) |directory| try a.print("{s}/{s}", .{ directory, name }) else try a.dupe(u8, name));
        if (!entry.found_existing) entry.value_ptr.* = false;
        entry.value_ptr.* = entry.value_ptr.* or !skipped;
    }

    /// Whether `block` ran, or only ever skipped itself; null where no run held it. A test that is
    /// one of `whole` is that block's, and no other's.
    fn of(t: *const Tests, a: std.mem.Allocator, block: Block, whole: *const Whole) !?bool {
        const file = block.path[0 .. block.path.len - ".zig".len];
        var ran: ?bool = null;
        // The root may be in any directory above the file: the rest of the path is the name's.
        var from: usize = 0;
        while (true) {
            const dotted = try a.dupe(u8, file);
            std.mem.replaceScalar(u8, dotted[from..], '/', '.');
            if (block.whole) {
                if (t.names.get(try a.print("{s}.{s}", .{ dotted, block.name }))) |did| ran = did or (ran orelse false);
            } else for (t.names.keys(), t.names.values()) |name, did| {
                if (!std.mem.startsWith(u8, name, dotted) or name.len == dotted.len or name[dotted.len] != '.') continue;
                const own = name[dotted.len + 1 ..];
                if (!block.matches(own) or whole.contains(try a.print("{s}:{s}", .{ block.path, own }))) continue;
                ran = did or (ran orelse false);
            }
            from = 1 + (std.mem.findScalarPos(u8, file, from, '/') orelse return ran);
        }
    }
};

/// Every test block of `source`, in containers at any depth.
pub fn blocks(a: std.mem.Allocator, source: src.Source, out: *std.ArrayList(Block)) !void {
    const tree = &source.tree;
    if (tree.errors.len != 0 or !source.hasTests()) return;
    // The constant each container is the value of, by the container's node.
    var named: std.AutoHashMapUnmanaged(Ast.Node.Index, []const u8) = .empty;
    try member(a, source, tree.rootDecls(), .{ .text = "", .whole = true }, &named, out);
    // An outer container's node may stand after an inner one's: read by where each starts.
    var containers: std.ArrayList(Container) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (node == .root) continue;
        var buffer: [2]Ast.Node.Index = undefined;
        const declared = tree.fullContainerDecl(&buffer, node) orelse continue;
        try containers.append(a, .{ .node = node, .first = tree.firstToken(node), .last = tree.lastToken(node), .members = try a.dupe(Ast.Node.Index, declared.ast.members) });
    }
    std.mem.sort(Container, containers.items, {}, Container.before);
    for (containers.items, 0..) |*each, i| {
        var above: Place = .{ .text = "", .whole = true };
        var back = i;
        while (back > 0) {
            back -= 1;
            if (containers.items[back].last < each.last) continue;
            above = containers.items[back].place;
            break;
        }
        // One no container's own constant is given: Zig names it.
        each.place = if (named.get(each.node)) |name| .{ .text = try a.print("{s}{s}.", .{ above.text, name }), .whole = above.whole, .function = above.function } else .{ .text = "", .whole = false, .function = try functionAround(a, tree, each.*) };
        try member(a, source, each.members, each.place, &named, out);
    }
}

/// What stands before the name of a container's test: `Pair.`, or nothing for the file's own.
const Place = struct { text: []const u8, whole: bool, function: ?[]const u8 = null };

/// The name of the innermost function whose body holds `container`; null where none does.
fn functionAround(a: std.mem.Allocator, tree: *const Ast, container: Container) !?[]const u8 {
    var name: ?Ast.TokenIndex = null;
    var innermost: Ast.TokenIndex = 0;
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .fn_decl) continue;
        const first = tree.firstToken(node);
        if (first < innermost or first > container.first or tree.lastToken(node) < container.last) continue;
        var buffer: [1]Ast.Node.Index = undefined;
        name = (tree.fullFnProto(&buffer, node) orelse continue).name_token orelse continue;
        innermost = first;
    }
    return if (name) |token| try spelled(a, tree.tokenSlice(token)) else null;
}

const Container = struct {
    node: Ast.Node.Index,
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,
    members: []const Ast.Node.Index,
    place: Place = .{ .text = "", .whole = false },

    fn before(_: void, x: Container, y: Container) bool {
        return if (x.first == y.first) x.last > y.last else x.first < y.first;
    }
};

/// Adds the test blocks among a container's `members` to `out`, and the constants there to `named`.
fn member(a: std.mem.Allocator, source: src.Source, members: []const Ast.Node.Index, place: Place, named: *std.AutoHashMapUnmanaged(Ast.Node.Index, []const u8), out: *std.ArrayList(Block)) !void {
    const tree = &source.tree;
    var unnamed: usize = 0;
    for (members) |node| {
        if (tree.fullVarDecl(node)) |declared| {
            const value = declared.ast.init_node.unwrap() orelse continue;
            try named.put(a, value, try spelled(a, tree.tokenSlice(declared.ast.mut_token + 1)));
            continue;
        }
        if (tree.nodeTag(node) != .test_decl) continue;
        const name = if (tree.nodeData(node).opt_token_and_node[0].unwrap()) |token| switch (tree.tokenTag(token)) {
            .string_literal => try a.print("test.{s}", .{try std.zig.string_literal.parseAlloc(a, tree.tokenSlice(token))}),
            else => try a.print("decltest.{s}", .{try spelled(a, tree.tokenSlice(token))}),
        } else unnamed_test: {
            defer unnamed += 1;
            break :unnamed_test try a.print("test_{d}", .{unnamed});
        };
        try out.append(a, .{ .path = source.path, .line = source.line(tree.firstToken(node)), .name = try a.print("{s}{s}", .{ place.text, name }), .whole = place.whole, .function = place.function });
    }
}

/// An identifier's own text, out of its `@"..."`.
fn spelled(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    return if (std.mem.startsWith(u8, name, "@\"")) std.zig.string_literal.parseAlloc(a, name[1..]) else name;
}

/// The blocks of `sources` no run in `tests` held, and those each run only skipped.
pub const Unrun = struct { never: []const Block, skipped: []const Block, count: usize };

pub fn unrun(a: std.mem.Allocator, sources: []const src.Source, tests: *const Tests) !Unrun {
    var all: std.ArrayList(Block) = .empty;
    for (sources) |source| try blocks(a, source, &all);
    var whole: Whole = .empty;
    for (all.items) |block| if (block.whole) try whole.put(a, try a.print("{s}:{s}", .{ block.path, block.name }), {});
    var never: std.ArrayList(Block) = .empty;
    var skipped: std.ArrayList(Block) = .empty;
    for (all.items) |block| {
        const ran = try tests.of(a, block, &whole) orelse {
            try never.append(a, block);
            continue;
        };
        if (!ran) try skipped.append(a, block);
    }
    return .{ .never = never.items, .skipped = skipped.items, .count = all.items.len };
}

/// A job of the run's plan, as its matrix gives it (`nightly-matrix`, `nightly-compile-matrix`,
/// `nightly-compiled-matrix`).
pub const Planned = struct { name: []const u8, cache_key: []const u8, operation: []const u8 = "execute", advisory: bool = false };

/// A job's timings, by its key.
pub const Timings = struct { key: []const u8, steps: usize, tests: []const times.Line };

/// Judges a nightly: `jobs` its plan's, `timings` what they uploaded, `directory` the package's
/// from the repository's root.
pub fn judge(c: *src.Context, directory: []const u8, sources: []const src.Source, jobs: []const Planned, timings: []const Timings) !void {
    var tests: Tests = .{};
    for (jobs) |job| {
        // A compile apart runs no test, and an advisory job's outcome is never the run's.
        if (std.mem.eql(u8, job.operation, "compile") or job.advisory) continue;
        const steps = for (timings) |each| {
            if (std.mem.eql(u8, each.key, job.cache_key)) break each.steps;
        } else 0;
        if (steps == 0) c.fail("{s}: its timings (timings-nightly-{s}) are not among the run's artifacts, so which tests it ran is not known; run the nightly again", .{ job.name, job.cache_key });
    }
    if (c.errors != 0) return;
    var dealt_by: ?[]const u8 = null;
    for (timings) |each| for (each.tests) |line| {
        // A test of preflight's kind builds packages of its own, and runs their tests, in directories
        // of its own; a job's `directory` is another package's.
        const place = try c.a.dupe(u8, line.directory);
        std.mem.replaceScalar(u8, place, '\\', '/');
        if (!src.samePath(place, directory)) continue;
        // One plan deals every shard of a run by one seed. By two, a test can be on no shard, and
        // another system's job that ran it would hide that.
        if (line.shard.len != 0) {
            const seed = if (std.mem.findScalar(u8, line.shard, '@')) |at| line.shard[at + 1 ..] else "none";
            const first = dealt_by orelse seed;
            dealt_by = first;
            if (!std.mem.eql(u8, first, seed)) {
                c.fail("the run's shards were dealt by two seeds ({s} and {s}), so a test may have run on none of them: every job of a run takes its shard from one plan; run the nightly again", .{ first, seed });
                return;
            }
        }
        try tests.put(c.a, line.root, line.test_name, std.mem.eql(u8, line.status, "skip"));
    };
    const found = try unrun(c.a, sources, &tests);
    for (found.never) |block| c.fail("{s}:{d}: `{s}` ran in no job of the nightly: no test binary holds it; name its file, or the container it is in, in a test block that runs (`_ = @import(...)`)", .{ block.path, block.line, block.name });
    for (found.skipped) |block| c.report("preflight: {s}:{d}: `{s}` skipped itself in every job that ran it\n", .{ block.path, block.line, block.name });
    c.report("preflight: {d} test blocks: {d} ran in no job, {d} skipped themselves in every job\n", .{ found.count, found.never.len, found.skipped.len });
}

/// What a run of the tests at the desk says of the blocks it did not hold: a note, as this
/// machine's builds are not every system's.
pub fn note(a: std.mem.Allocator, sources: []const src.Source, tests: *const Tests, out: *std.Io.Writer) !void {
    const found = try unrun(a, sources, tests);
    if (found.never.len == 0) return;
    try out.print("preflight: {d} of {d} test blocks did not run on {t}-{t}; the nightly fails on one no system runs:\n", .{ found.never.len, found.count, builtin.target.cpu.arch, builtin.target.os.tag });
    const named = found.never[0..@min(found.never.len, most_noted)];
    for (named) |block| try out.print("preflight:   {s}:{d}: {s}\n", .{ block.path, block.line, block.name });
    if (named.len != found.never.len) try out.print("preflight:   and {d} more\n", .{found.never.len - named.len});
}

/// The most blocks the note names: a run of a package's quick suite holds few of its tests.
const most_noted = 20;

fn parsed(a: std.mem.Allocator, path: []const u8, text: []const u8) !src.Source {
    return src.Source.parse(a, path, text);
}

test "a test block is named as Zig names its test: by its file, each container that holds it, and its own name or place" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(Block) = .empty;
    try blocks(a, try parsed(a, "src/names.zig",
        \\const S = struct {
        \\    test {}
        \\    test "in" {}
        \\    const Inner = struct { test {} };
        \\};
        \\fn f() void {}
        \\test {}
        \\test "a.b \"c\"" {}
        \\test f {}
        \\test S { _ = S; }
        \\test {}
        \\fn Box(comptime T: type) type { return struct { item: T, test "holds" {} const Deep = struct { test {} }; }; }
        \\test "outer" { const Local = struct { test "local" {} }; _ = Local; }
    ), &out);
    const Named = struct { usize, []const u8, bool };
    var found: std.ArrayList(Named) = .empty;
    for (out.items) |block| try found.append(a, .{ block.line, block.name, block.whole });
    std.mem.sort(Named, found.items, {}, struct {
        fn before(_: void, x: Named, y: Named) bool {
            return if (x[0] == y[0]) std.mem.lessThan(u8, x[1], y[1]) else x[0] < y[0];
        }
    }.before);
    try std.testing.expectEqualDeep(@as([]const Named, &.{
        .{ 2, "S.test_0", true },
        .{ 3, "S.test.in", true },
        .{ 4, "S.Inner.test_0", true },
        .{ 7, "test_0", true },
        .{ 8, "test.a.b \"c\"", true },
        .{ 9, "decltest.f", true },
        .{ 10, "decltest.S", true },
        .{ 11, "test_1", true },
        .{ 12, "Deep.test_0", false },
        .{ 12, "test.holds", false },
        .{ 13, "test.local", false },
        .{ 13, "test.outer", true },
    }), found.items);
}

test "a block ran where a binary rooted in any directory above its file ran a test of its name, and in no other file's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tests: Tests = .{};
    try tests.put(a, "src/tests.zig", "http.parser.test.reads", false);
    try tests.put(a, "src\\http\\tests.zig", "client.test_0", true);
    try tests.put(a, "root.zig", "root.test_0", false);
    try tests.put(a, "src/tests.zig", "ring.Ring(u8,4).test.wraps", false);
    try tests.put(a, "src/tests.zig", "ring.test.fills", false);
    for ([_]struct { []const u8, []const u8, bool, ?bool }{
        .{ "src/http/parser.zig", "test.reads", true, true },
        .{ "src/http/client.zig", "test_0", true, false },
        .{ "root.zig", "test_0", true, true },
        .{ "src/http/parser.zig", "test.writes", true, null },
        .{ "src/parser.zig", "test.reads", true, null },
        .{ "lib/http/parser.zig", "test.reads", true, null },
        .{ "src/ring.zig", "test.wraps", false, true },
        // The file's own test of the name is not one in a container Zig names.
        .{ "src/ring.zig", "test.fills", false, null },
        .{ "src/ring.zig", "test.wraps", true, null },
    }) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case[0], case[1] });
        try std.testing.expectEqual(case[3], try tests.of(a, .{ .path = case[0], .line = 1, .name = case[1], .whole = case[2] }, &.empty));
    }
}

test "a block in a type function no test instantiates is no other container's of its name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try parsed(a, "src/a.zig",
        \\const S = struct { test {} test "push" {} };
        \\pub fn Box(comptime T: type) type { return struct { item: T, test {} test "push" {} }; }
        \\pub fn BigBox(comptime T: type) type { return struct { item: T, test {} }; }
    );
    var tests: Tests = .{};
    for ([_][]const u8{ "a.S.test_0", "a.S.test.push", "a.BigBox(u8).test_0" }) |name| try tests.put(a, "src/a.zig", name, false);
    const missing = (try unrun(a, &.{source}, &tests)).never;
    try std.testing.expectEqual(@as(usize, 2), missing.len);
    for (missing) |block| try std.testing.expectEqual(2, block.line);
    // Each instance's, and that of a type its body names, is the block's.
    for ([_][]const u8{ "a.Box(a.S).test_0", "a.Box(u8).test.push" }) |name| try tests.put(a, "src/a.zig", name, false);
    try std.testing.expectEqual(@as(usize, 0), (try unrun(a, &.{source}, &tests)).never.len);
}

/// A line of a job's timings, for the package at `directory`.
fn ended(directory: []const u8, name: []const u8, status: []const u8) times.Line {
    return .{ .step = "ci-test", .directory = directory, .test_name = name, .seconds = 0, .ended = 0, .compiled = null, .status = status, .root = "src/tests.zig", .artifact = "tests", .shard = "", .part = "" };
}

test "a hosted run fails on a block no job ran and on one in a container nobody names; one skipped everywhere is named alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_]src.Source{
        try parsed(a, "src/tests.zig", "test { _ = @import(\"a.zig\"); }\n"),
        try parsed(a, "src/a.zig", "test \"runs\" {}\ntest \"skips\" {}\nconst Hidden = struct { test \"held\" {} };\n"),
        try parsed(a, "src/lost.zig", "\ntest \"alone\" {}\n"),
        try parsed(a, "src/windows.zig", "test \"there\" {}\n"),
    };
    const jobs = [_]Planned{
        .{ .name = "test (ubuntu-latest, Debug)", .cache_key = "k1" },
        .{ .name = "test (windows-latest, Debug)", .cache_key = "k2" },
        .{ .name = "compile", .cache_key = "k3", .operation = "compile" },
        .{ .name = "a trial", .cache_key = "k4", .advisory = true },
    };
    const timings = [_]Timings{
        .{ .key = "k1", .steps = 1, .tests = &.{ ended(".", "tests.test_0", "pass"), ended(".", "a.test.runs", "pass"), ended(".", "a.test.skips", "skip"), ended(".zig-cache/tmp/x", "lost.test.alone", "pass") } },
        .{ .key = "k2", .steps = 1, .tests = &.{ ended(".", "a.test.skips", "skip"), ended(".", "windows.test.there", "pass") } },
    };
    var said: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = std.testing.io, .held = &said };
    try judge(&c, ".", &sources, &jobs, &timings);
    try std.testing.expectEqual(@as(usize, 2), c.errors);
    for ([_][]const u8{
        "src/a.zig:3: `Hidden.test.held` ran in no job of the nightly",
        "src/lost.zig:2: `test.alone` ran in no job of the nightly",
        "src/a.zig:2: `test.skips` skipped itself in every job that ran it",
        "6 test blocks: 2 ran in no job, 1 skipped themselves in every job",
    }) |text| {
        errdefer std.debug.print("{s}\n", .{said.written()});
        try std.testing.expect(std.mem.find(u8, said.written(), text) != null);
    }
    // Shards dealt by two seeds leave it unjudged too: a test can be on none of them.
    for ([_][]const u8{ "2/2@17", "2/2", "2/2@18" }) |shard| {
        said.clearRetainingCapacity();
        c.errors = 0;
        var first = [_]times.Line{ ended(".", "a.test.runs", "pass"), ended(".zig-cache/tmp/x", "lost.test.alone", "pass") };
        var second = [_]times.Line{ended(".", "a.test.skips", "skip")};
        first[0].shard = "1/2@17";
        // Another package's, which one of the tests builds: its own deal.
        first[1].shard = "1/2";
        second[0].shard = shard;
        try judge(&c, ".", &sources, &jobs, &.{ .{ .key = "k1", .steps = 1, .tests = &first }, .{ .key = "k2", .steps = 1, .tests = &second } });
        errdefer std.debug.print("{s}: {s}\n", .{ shard, said.written() });
        const refused = std.mem.find(u8, said.written(), "the run's shards were dealt by two seeds (17 and ") != null;
        try std.testing.expectEqual(!std.mem.eql(u8, shard, "2/2@17"), refused);
        if (refused) try std.testing.expectEqual(@as(usize, 1), c.errors);
    }
    // A job whose timings are gone leaves the run unjudged, which is no pass.
    said.clearRetainingCapacity();
    c.errors = 0;
    try judge(&c, ".", &sources, &jobs, timings[0..1]);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, said.written(), "test (windows-latest, Debug): its timings (timings-nightly-k2) are not among the run's artifacts") != null);
    try std.testing.expect(std.mem.find(u8, said.written(), "ran in no job") == null);
}

test "at the desk the blocks this machine did not run are a note, and none is said of a run that held them all" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_]src.Source{try parsed(a, "src/a.zig", "test \"runs\" {}\ntest \"elsewhere\" {}\n")};
    var tests: Tests = .{};
    try tests.put(a, "src/a.zig", "a.test.runs", false);
    var out: std.Io.Writer.Allocating = .init(a);
    try note(a, &sources, &tests, &out.writer);
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "preflight: 1 of 2 test blocks did not run on "));
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "\npreflight:   src/a.zig:2: test.elsewhere\n"));
    try tests.put(a, "src/a.zig", "a.test.elsewhere", false);
    out.clearRetainingCapacity();
    try note(a, &sources, &tests, &out.writer);
    try std.testing.expectEqualStrings("", out.written());
    var text: std.Io.Writer.Allocating = .init(a);
    for (0..most_noted + 3) |_| try text.writer.writeAll("test {}\n");
    const many = [_]src.Source{try parsed(a, "src/b.zig", text.written())};
    try note(a, &many, &tests, &out.writer);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "\npreflight:   src/b.zig:20: test_19\npreflight:   and 3 more\n"));
}
