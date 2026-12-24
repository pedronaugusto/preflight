//! The untrusted-input report: the parsers and decoders a package exports
//! with no fuzz target. Under the family's policy a parser with none fails the
//! check (the family's bar: a fuzz target for every parser); otherwise it is a
//! report.
//!
//! A parser is a public function of the package's own code (not a test,
//! not test support) named as one (`parse…`, `decode…`, `deserialize…`,
//! `unpack…`, `unmarshal…`, `fromBytes…`) that takes bytes or a reader, or
//! any function `ci/preflight.json` names under `fuzz.parsers`, by its name or
//! as `Container.name` (the struct it is declared in, or its file's name), so a
//! project can mean the one `Config.parse` among several `parse`s. A fuzz
//! target is a test whose own body runs a shakedown `check` property or
//! `std.testing.fuzz` (`fuzz/calls.zig`), as a fuzzing build finds one; a parser is fuzzed when such a test reaches it by
//! name, in its body or in a function of the package the body calls, by
//! name, some calls deep: a property that drives a whole pipeline (a scan
//! that hands each file to its parser) reaches the parsers through it. A call
//! qualified by a container's name (`Config.parse(`) reaches that container's
//! function when the package declares one, any function of the name otherwise.
//! `fuzz.trusted` names a parser whose input is the package's own, with the
//! reason, and leaves it out.
const std = @import("std");
const Ast = std.zig.Ast;
const src = @import("source.zig");
const Policy = @import("lint_policy.zig").Policy;
const family = @import("../family.zig");
const fuzz_calls = @import("../fuzz/calls.zig");

pub const Parser = struct { path: []const u8, name: []const u8, line: usize, decl: Decl };

pub const Report = struct {
    parsers: []const Parser,
    unfuzzed: []const Parser,
    /// The entries of `fuzz.parsers` and `fuzz.trusted` that name no function: what one held,
    /// or left out, nothing holds or leaves out any more.
    stale: []const Stale,
};

/// An entry of the list `list` (`fuzz.parsers`, `fuzz.trusted`) that names no function.
pub const Stale = struct { list: []const u8, entry: []const u8 };

const verbs = [_][]const u8{ "parse", "decode", "deserialize", "unpack", "unmarshal", "fromBytes" };

/// How many calls deep from a fuzz target a parser is looked for.
const reach_depth = 8;

/// `tests` are test roots the source checks do not walk (an integration suite under `tests/`):
/// they hold fuzz targets, and their parsers are no package's. `lint` tells test code from the rest.
pub fn report(a: std.mem.Allocator, sources: []const src.Source, tests: []const src.Source, config: src.Value, lint: *const Policy) !Report {
    const fuzz = src.get(config, "fuzz");
    const named = try src.strings(a, src.get(fuzz, "parsers"));
    const trusted_value = src.get(fuzz, "trusted");
    const trusted = try a.alloc([]const u8, if (trusted_value == .object) trusted_value.object.len else 0);
    if (trusted_value == .object) for (trusted, trusted_value.object) |*entry, member| {
        entry.* = member.key;
    };
    var asked: Asked = .{ .parsers = try .of(a, named), .trusted = try .of(a, trusted) };
    var parsers: std.ArrayList(Parser) = .empty;
    var functions: Functions = .empty;
    for (sources) |*s| {
        if (lint.kind(s.path) == .production) try collectParsers(a, s, &asked, &parsers);
        try collectFunctions(a, s, &functions);
    }
    for (tests) |*s| try collectFunctions(a, s, &functions);
    var reached: Reached = .empty;
    for ([_][]const src.Source{ sources, tests }) |set| for (set) |*s| try collectReached(a, s, &functions, &reached);
    var unfuzzed: std.ArrayList(Parser) = .empty;
    for (parsers.items) |p| if (!reached.contains(p.decl)) try unfuzzed.append(a, p);
    var stale: std.ArrayList(Stale) = .empty;
    for ([_][]const u8{ "fuzz.parsers", "fuzz.trusted" }, [_]Entries{ asked.parsers, asked.trusted }) |list, entries| {
        for (entries.names, entries.found) |entry, found| if (!found) try stale.append(a, .{ .list = list, .entry = entry });
    }
    return .{ .parsers = parsers.items, .unfuzzed = unfuzzed.items, .stale = stale.items };
}

/// Whether the report fails the check: under the family's policy, any parser with no fuzz target.
pub fn fails(policy: family.Policy, r: Report) bool {
    return policy == .family and r.unfuzzed.len != 0;
}

/// Whether `entry`, a name in `fuzz.parsers` or `fuzz.trusted`, names the function `name`
/// declared in `container`: by its bare name, or as `container.name`.
fn names(entry: []const u8, container: []const u8, name: []const u8) bool {
    if (std.mem.eql(u8, entry, name)) return true;
    return entry.len == container.len + 1 + name.len and std.mem.startsWith(u8, entry, container) and
        entry[container.len] == '.' and std.mem.endsWith(u8, entry, name);
}

/// The functions the package's configuration names, and which of them its code has.
const Asked = struct { parsers: Entries, trusted: Entries };

const Entries = struct {
    names: []const []const u8,
    found: []bool,

    fn of(a: std.mem.Allocator, entries: []const []const u8) !Entries {
        const found = try a.alloc(bool, entries.len);
        @memset(found, false);
        return .{ .names = entries, .found = found };
    }

    /// Whether an entry names the function `name` declared in `container`; each that does is found.
    fn holds(entries: Entries, container: []const u8, name: []const u8) bool {
        var any = false;
        for (entries.names, entries.found) |entry, *found| if (names(entry, container, name)) {
            found.* = true;
            any = true;
        };
        return any;
    }
};

fn collectParsers(a: std.mem.Allocator, s: *const src.Source, asked: *Asked, out: *std.ArrayList(Parser)) !void {
    const tree = s.tree;
    const containers = try containersOf(a, s);
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .fn_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, node).?;
        const name_token = proto.name_token orelse continue;
        const name = tree.tokenSlice(name_token);
        const container = containerAt(s, containers, name_token);
        const listed = asked.parsers.holds(container, name);
        if (asked.trusted.holds(container, name)) continue;
        if (!listed) {
            const visible = proto.visib_token != null;
            if (!visible or !verbNamed(name) or !takesInput(tree, proto)) continue;
        }
        try out.append(a, .{ .path = s.path, .name = name, .line = s.line(name_token), .decl = .{ .source = s, .node = node } });
    }
}

/// A container declared in a file: `const Name = struct { ... }` (or enum, union, opaque), by
/// the tokens it spans.
const Container = struct { name: []const u8, first: Ast.TokenIndex, last: Ast.TokenIndex };

fn containersOf(a: std.mem.Allocator, s: *const src.Source) ![]const Container {
    const tree = s.tree;
    var out: std.ArrayList(Container) = .empty;
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        switch (tag) {
            .simple_var_decl, .local_var_decl, .global_var_decl, .aligned_var_decl => {},
            else => continue,
        }
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        const decl = tree.fullVarDecl(node) orelse continue;
        const init = decl.ast.init_node.unwrap() orelse continue;
        var buffer: [2]Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, init) == null) continue;
        try out.append(a, .{ .name = tree.tokenSlice(decl.ast.mut_token + 1), .first = tree.firstToken(init), .last = tree.lastToken(init) });
    }
    return out.items;
}

/// The innermost container that declares the token at `token`, or the file's own (its name
/// without `.zig`).
fn containerAt(s: *const src.Source, containers: []const Container, token: Ast.TokenIndex) []const u8 {
    var found: ?Container = null;
    for (containers) |c| if (c.first <= token and token <= c.last) {
        if (found == null or c.first >= found.?.first) found = c;
    };
    if (found) |c| return c.name;
    const base = std.Io.Dir.path.basename(s.path);
    return if (std.mem.endsWith(u8, base, ".zig")) base[0 .. base.len - ".zig".len] else base;
}

fn verbNamed(name: []const u8) bool {
    for (verbs) |verb| if (std.mem.startsWith(u8, name, verb)) return true;
    return false;
}

/// Whether a parameter is bytes, a reader, or input marked as such (aegis's `Untrusted`, by
/// that name or an alias that holds it), whatever it is a view of.
fn takesInput(tree: Ast, proto: Ast.full.FnProto) bool {
    var it = proto.iterate(&tree);
    while (it.next()) |param| {
        const type_node = param.type_expr orelse continue;
        const text = tree.getNodeSource(type_node);
        for ([_][]const u8{ "[]const u8", "[:0]const u8", "Reader", "Untrusted" }) |shape| {
            if (std.mem.find(u8, text, shape) != null) return true;
        }
    }
    return false;
}

/// A function's declaration: its file and its node there.
const Decl = struct { source: *const src.Source, node: Ast.Node.Index };
/// A function of the package: its declaration and the container it is declared in.
const Function = struct { decl: Decl, container: []const u8 };
/// Every function of the package by name; one name may be several functions.
const Functions = std.StringHashMapUnmanaged(std.ArrayList(Function));
/// Every declaration a fuzz target reaches, with the most calls it had left to follow from there.
const Reached = std.AutoHashMapUnmanaged(Decl, u32);

fn collectFunctions(a: std.mem.Allocator, s: *const src.Source, functions: *Functions) !void {
    const tree = s.tree;
    const containers = try containersOf(a, s);
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .fn_decl) continue;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, node).?;
        const name_token = proto.name_token orelse continue;
        const entry = try functions.getOrPut(a, tree.tokenSlice(name_token));
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(a, .{ .decl = .{ .source = s, .node = node }, .container = containerAt(s, containers, name_token) });
    }
}

/// Every declaration a fuzz target of `s` reaches: the functions each test
/// that runs shakedown's `check` or `std.testing.fuzz` names, and those they name in
/// turn, `reach_depth` calls deep.
fn collectReached(a: std.mem.Allocator, s: *const src.Source, functions: *const Functions, reached: *Reached) !void {
    for (try fuzz_calls.targets(a, s.tree)) |node| try reach(a, s, node, functions, reached, reach_depth);
}

/// Marks what the body of `node` names, with `depth` calls left to follow. A declaration met
/// again with more calls left than the first time is followed again: what is reached does not
/// depend on the order the paths are walked in.
fn reach(a: std.mem.Allocator, s: *const src.Source, node: Ast.Node.Index, functions: *const Functions, reached: *Reached, depth: u32) !void {
    const tree = s.tree;
    const tags = tree.tokens.items(.tag);
    var t = tree.firstToken(node);
    const last = tree.lastToken(node);
    // A function's own name is no call of it, nor of the others of its name.
    var buffer: [1]Ast.Node.Index = undefined;
    const own: ?Ast.TokenIndex = if (tree.fullFnProto(&buffer, node)) |proto| proto.name_token else null;
    while (t <= last) : (t += 1) {
        if (tags[t] != .identifier or t == own) continue;
        const callees = functions.get(tree.tokenSlice(t)) orelse continue;
        // `Container.name`: that container's function, when the package declares one.
        const qualifier: ?[]const u8 = if (t >= 2 and tags[t - 1] == .period and tags[t - 2] == .identifier) tree.tokenSlice(t - 2) else null;
        const narrowed = if (qualifier) |q| for (callees.items) |callee| {
            if (std.mem.eql(u8, callee.container, q)) break true;
        } else false else false;
        for (callees.items) |callee| {
            if (narrowed and !std.mem.eql(u8, callee.container, qualifier.?)) continue;
            const entry = try reached.getOrPut(a, callee.decl);
            if (entry.found_existing and entry.value_ptr.* >= depth) continue;
            entry.value_ptr.* = depth;
            if (depth != 0) try reach(a, callee.decl.source, callee.decl.node, functions, reached, depth - 1);
        }
    }
}

/// A call of `std.testing.fuzz` or shakedown's `check` the first pass of a fuzzing build cannot
/// find: outside a test's own body, taken as a value, in a test with no name, or reached through
/// a name another file binds
/// (`fuzz_calls.misplaced`).
pub const Misplaced = struct { path: []const u8, line: usize, call: []const u8, reason: fuzz_calls.Misplaced.Reason };

/// Each misplaced call, under any policy: in the package's test code (`Policy.kind`: its test
/// files and the `test_support` its glint.json names, and `tests`, the test roots the source checks do not
/// walk), and in a test block anywhere. A fuzzing build runs only the tests whose own body makes
/// one (`fuzz.scanned`), so a property called from anywhere else would go unfuzzed, and none
/// does unseen, one called through another file's name for shakedown or std among them. A
/// library's or a program's function is no test's (shakedown's own `check`).
pub fn misplaced(a: std.mem.Allocator, sources: []const src.Source, tests: []const src.Source, lint: *const Policy) ![]const Misplaced {
    // What the files name for each other, a name given on by a further file too.
    var exported: fuzz_calls.Names = .empty;
    var grew = true;
    while (grew) {
        grew = false;
        for ([_][]const src.Source{ sources, tests }) |set| for (set) |*s| {
            if (try fuzz_calls.exports(a, s.tree, &exported)) grew = true;
        };
    }
    var out: std.ArrayList(Misplaced) = .empty;
    for ([_][]const src.Source{ sources, tests }, [_]bool{ false, true }) |set, roots| for (set) |*s| {
        const test_code = roots or lint.kind(s.path) != .production;
        for (try fuzz_calls.misplaced(a, s.tree, &exported)) |m| if (test_code or m.in_test) try out.append(a, .{
            .path = s.path,
            .line = s.tree.tokenLocation(0, m.token).line + 1,
            .call = if (std.mem.eql(u8, s.tree.tokenSlice(m.token), "fuzz")) "std.testing.fuzz" else "shakedown.check",
            .reason = m.reason,
        });
    };
    return out.items;
}

/// Prints the report, and adds it to the job summary when there is one; fails on each misplaced
/// fuzz call (`misplaced`) and on each name in the configuration's `fuzz` that is no function's
/// (`Report.stale`), under any policy.
pub fn summary(c: *src.Context, sources: []const src.Source, tests: []const src.Source, config: src.Value, lint: *const Policy, output: ?[]const u8) !void {
    for (try misplaced(c.a, sources, tests, lint)) |m| c.fail("fuzz: {s}:{d}: {s} {s}", .{ m.path, m.line, m.call, m.reason.text() });
    const r = try report(c.a, sources, tests, config, lint);
    for (r.stale) |each| c.fail("fuzz: `{s}` names `{s}`, and no function of the package's own code has that name: remove it, or name the function it became", .{ each.list, each.entry });
    const failing = fails(src.policy(config), r);
    c.report("preflight: fuzz: {d} parsers of untrusted input, {d} with no fuzz target\n", .{ r.parsers.len, r.unfuzzed.len });
    for (r.unfuzzed) |p| {
        if (failing) c.fail("fuzz: {s}:{d}: {s} parses untrusted input and no fuzz target reaches it", .{ p.path, p.line, p.name }) else c.report("preflight: fuzz:   {s}:{d}: {s}\n", .{ p.path, p.line, p.name });
    }
    const path = output orelse return;
    var text: std.Io.Writer.Allocating = .init(c.a);
    try text.writer.print("\nUntrusted input with no fuzz target ({s})\n\n| Parser | Where |\n|---|---|\n", .{if (failing) "fails under the family's policy" else "report only"});
    for (r.unfuzzed) |p| try text.writer.print("| `{s}` | `{s}:{d}` |\n", .{ p.name, p.path, p.line });
    try text.writer.print("\n{d} parsers, {d} with no fuzz target.\n", .{ r.parsers.len, r.unfuzzed.len });
    const file = try c.directory().createFile(c.io, path, .{ .truncate = false, .read = true });
    defer file.close(c.io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(c.io, &buffer);
    writer.pos = (try file.stat(c.io)).size;
    try writer.interface.writeAll(text.written());
    try writer.interface.flush();
}

test "a parser of bytes is reported until a check property reaches it, a trusted one never" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_]src.Source{
        try .parse(a, "src/codec.zig",
            \\pub fn parseHeader(bytes: []const u8) !u32 { return bytes.len; }
            \\pub fn decodeFrame(r: *std.Io.Reader) !void { _ = r; }
            \\pub fn parseOwnCache(bytes: []const u8) !void { _ = bytes; }
            \\pub fn parseCount(n: u32) u32 { return n; }
            \\fn parseInternal(bytes: []const u8) void { _ = bytes; }
            \\pub fn read(bytes: []const u8) void { _ = bytes; }
        ),
        try .parse(a, "src/codec_test.zig",
            \\const shakedown = @import("shakedown");
            \\fn property(source: anytype) !void { _ = try codec.parseHeader(source.bytes()); }
            \\test "header" { try shakedown.check(property, .{}); }
            \\test "frame, by hand" { try codec.decodeFrame(undefined); }
        ),
    };
    const config = try src.parseValue(a,
        \\{"fuzz":{"parsers":["read"],"trusted":{"parseOwnCache":"the package's own cache file"}}}
    );
    const r = try report(a, &sources, &.{}, config, &try Policy.read(a, null, null, .{}));
    try std.testing.expectEqual(@as(usize, 3), r.parsers.len);
    try std.testing.expectEqual(@as(usize, 2), r.unfuzzed.len);
    try std.testing.expectEqualStrings("decodeFrame", r.unfuzzed[0].name);
    try std.testing.expectEqualStrings("read", r.unfuzzed[1].name);
}

test "a name in fuzz.parsers or fuzz.trusted that no function has fails the check, under any policy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_]src.Source{
        try .parse(a, "src/header.zig",
            \\pub fn load(bytes: []const u8) void { _ = bytes; }
            \\pub fn parseCache(bytes: []const u8) void { _ = bytes; }
        ),
        // Test code is no parser of the package's: a name only it has is as gone.
        try .parse(a, "src/header_test.zig", "fn helper(bytes: []const u8) void { _ = bytes; }"),
    };
    const lint = try Policy.read(a, null, null, .{});
    const whole = try report(a, &sources, &.{}, try src.parseValue(a,
        \\{"fuzz":{"parsers":["header.load"],"trusted":{"parseCache":"the package's own cache"}}}
    ), &lint);
    try std.testing.expectEqual(@as(usize, 0), whole.stale.len);
    var held: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = std.testing.io, .held = &held };
    try summary(&c, &sources, &.{}, try src.parseValue(a,
        \\{"fuzz":{"parsers":["laod","load","helper"],"trusted":{"Header.parseCache":"the package's own cache"}}}
    ), &lint, null);
    try std.testing.expectEqual(@as(usize, 3), c.errors);
    for ([_][]const u8{ "`fuzz.parsers` names `laod`", "`fuzz.parsers` names `helper`", "`fuzz.trusted` names `Header.parseCache`" }) |said| {
        try std.testing.expect(std.mem.find(u8, held.written(), said) != null);
    }
}

test "a parser of input marked untrusted is reported, whatever the input is a view of" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_]src.Source{try .parse(a, "src/scene.zig",
        \\pub fn parse(input: aegis.input.Untrusted(View)) void { _ = input; }
        \\pub fn decodeMesh(input: UntrustedMesh) void { _ = input; }
    )};
    const r = try report(a, &sources, &.{}, .null_value, &try Policy.read(a, null, null, .{}));
    try std.testing.expectEqual(@as(usize, 2), r.unfuzzed.len);
}

test "a test that calls a function of its own named check, or another's fuzz, is no fuzz target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_]src.Source{
        try .parse(a, "src/codec.zig",
            \\pub fn parseHeader(bytes: []const u8) !void { _ = bytes; }
        ),
        try .parse(a, "src/codec_test.zig",
            \\fn check(in: []const u8) !void { try codec.parseHeader(in); }
            \\test "header" { try check("a: b"); }
            \\test "another's" { try corpus.fuzz(codec.parseHeader); }
        ),
    };
    const r = try report(a, &sources, &.{}, .null_value, &try Policy.read(a, null, null, .{}));
    try std.testing.expectEqual(@as(usize, 1), r.parsers.len);
    try std.testing.expectEqual(@as(usize, 1), r.unfuzzed.len);
}

test "a parser a property reaches through the package's pipeline, file to file, is fuzzed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_]src.Source{
        try .parse(a, "src/manifest.zig",
            \\pub fn parseManifest(bytes: []const u8) !void { _ = bytes; }
            \\pub fn parseLockfile(bytes: []const u8) !void { _ = bytes; }
        ),
        try .parse(a, "src/scan.zig",
            \\pub fn scan(bytes: []const u8) !void { try each(bytes); }
            \\fn each(bytes: []const u8) !void { try manifest.parseManifest(bytes); }
        ),
        try .parse(a, "src/scan_test.zig",
            \\const shakedown = @import("shakedown");
            \\fn property(source: anytype) !void { try scan.scan(source.bytes()); }
            \\test "scan" { try shakedown.check(property, .{}); }
        ),
    };
    const r = try report(a, &sources, &.{}, .null_value, &try Policy.read(a, null, null, .{}));
    try std.testing.expectEqual(@as(usize, 2), r.parsers.len);
    try std.testing.expectEqual(@as(usize, 1), r.unfuzzed.len);
    try std.testing.expectEqualStrings("parseLockfile", r.unfuzzed[0].name);
}

test "a parser reached by a long path and then a short one is fuzzed, whichever is walked first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `f1` leads to `middle` at the depth limit, before the property's own call of `middle`,
    // two calls from the parser, is walked.
    const sources = [_]src.Source{
        try .parse(a, "src/chain.zig",
            \\pub fn parseRecord(bytes: []const u8) !void { _ = bytes; }
            \\fn middle(bytes: []const u8) !void { try parseRecord(bytes); }
            \\fn f1(b: []const u8) !void { try f2(b); }
            \\fn f2(b: []const u8) !void { try f3(b); }
            \\fn f3(b: []const u8) !void { try f4(b); }
            \\fn f4(b: []const u8) !void { try f5(b); }
            \\fn f5(b: []const u8) !void { try f6(b); }
            \\fn f6(b: []const u8) !void { try f7(b); }
            \\fn f7(b: []const u8) !void { try f8(b); }
            \\fn f8(b: []const u8) !void { try middle(b); }
        ),
        try .parse(a, "src/chain_test.zig",
            \\const shakedown = @import("shakedown");
            \\fn property(source: anytype) !void { try chain.f1(source.bytes()); try chain.middle(source.bytes()); }
            \\test "chain" { try shakedown.check(property, .{}); }
        ),
    };
    const r = try report(a, &sources, &.{}, .null_value, &try Policy.read(a, null, null, .{}));
    try std.testing.expectEqual(@as(usize, 1), r.parsers.len);
    try std.testing.expectEqual(@as(usize, 0), r.unfuzzed.len);
}

test "parsers of one name are told apart by their container, in the configuration and at the call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_]src.Source{
        try .parse(a, "src/config.zig",
            \\pub fn parse(bytes: []const u8) !void { _ = bytes; }
        ),
        try .parse(a, "src/wire.zig",
            \\pub const Header = struct {
            \\    pub fn parse(bytes: []const u8) !void { _ = bytes; }
            \\};
            \\pub const Trailer = struct {
            \\    pub fn parse(bytes: []const u8) !void { _ = bytes; }
            \\};
        ),
        try .parse(a, "src/wire_test.zig",
            \\const shakedown = @import("shakedown");
            \\fn property(source: anytype) !void { try Header.parse(source.bytes()); }
            \\test "header" { try shakedown.check(property, .{}); }
        ),
    };
    // `config.parse` is named by its container; `Trailer.parse` is the package's own input.
    const config = try src.parseValue(a,
        \\{"fuzz":{"parsers":["config.parse"],"trusted":{"Trailer.parse":"the package's own trailer"}}}
    );
    const r = try report(a, &sources, &.{}, config, &try Policy.read(a, null, null, .{}));
    try std.testing.expectEqual(@as(usize, 2), r.parsers.len);
    // The property's `Header.parse` reaches Header's alone: config's stays unfuzzed.
    try std.testing.expectEqual(@as(usize, 1), r.unfuzzed.len);
    try std.testing.expectEqualStrings("src/config.zig", r.unfuzzed[0].path);
}

test "a parser in what glint.json names as test support is none of the package's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_]src.Source{
        try .parse(a, "src/wire.zig", "pub fn parseHeader(bytes: []const u8) !void { _ = bytes; }\n"),
        try .parse(a, "src/fakes/wire.zig", "pub fn parseReply(bytes: []const u8) !void { _ = bytes; }\n"),
    };
    for ([_]struct { ?[]const u8, usize }{ .{ null, 2 }, .{ "{\"test_support\":[\"src/fakes/**\"]}", 1 } }) |case| {
        const document, const parsers = case;
        const lint = try Policy.read(a, document, null, .{});
        try std.testing.expectEqual(parsers, (try report(a, &sources, &.{}, .null_value, &lint)).parsers.len);
    }
}

test "a parser with no fuzz target fails the check under the family's policy, and is a report without it" {
    const unfuzzed = [_]Parser{.{ .path = "src/x.zig", .name = "parseX", .line = 1, .decl = undefined }};
    const r: Report = .{ .parsers = &unfuzzed, .unfuzzed = &unfuzzed, .stale = &.{} };
    try std.testing.expect(fails(.family, r));
    try std.testing.expect(!fails(.adapt, r));
    try std.testing.expect(!fails(.family, .{ .parsers = &unfuzzed, .unfuzzed = &.{}, .stale = &.{} }));
}

test "a fuzz target in a test root the source checks do not walk reaches the package's parser, and a parser there is none of the package's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_]src.Source{
        try .parse(a, "src/parser.zig",
            \\pub const Parser = struct {
            \\    pub fn parseSlice(p: *Parser, text: []const u8) !void { _ = p; _ = text; }
            \\};
        ),
    };
    // ztreesitter's integration suite, under tests/, against the module a consumer gets.
    const tests = [_]src.Source{
        try .parse(a, "tests/tests.zig",
            \\const shakedown = @import("shakedown");
            \\fn parsesAnyBytes(g: u8, case: anytype) !void { var parser: ts.Parser = .init(); _ = g; try parser.parseSlice(case.bytes()); }
            \\pub fn parseFixture(bytes: []const u8) !void { _ = bytes; }
            \\test "fuzz: any bytes parse" { try shakedown.check(gpa, 0, parsesAnyBytes, .{}); }
        ),
    };
    try std.testing.expectEqual(@as(usize, 1), (try report(a, &sources, &.{}, .null_value, &try Policy.read(a, null, null, .{}))).unfuzzed.len);
    const r = try report(a, &sources, &tests, .null_value, &try Policy.read(a, null, null, .{}));
    try std.testing.expectEqual(@as(usize, 1), r.parsers.len);
    try std.testing.expectEqual(@as(usize, 0), r.unfuzzed.len);
}

test "a property called in a helper is refused by file and line in test code, one in its test's own body passes, and a library's own call is no test's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // visor's roundtrip_test.zig `checked`: the tests that call it would not be fuzzed.
    const sources = [_]src.Source{
        try .parse(a, "src/roundtrip_test.zig",
            \\const shakedown = @import("shakedown");
            \\fn checked(property: anytype) !void {
            \\    try shakedown.check(gpa, {}, property, .{});
            \\}
            \\test "roundtrip" { try checked(any); }
            \\test "own body" { try shakedown.check(gpa, {}, any, .{}); }
        ),
        // shakedown's own check.zig: the call that makes a property fuzz is the library's.
        try .parse(a, "src/check.zig",
            \\const std = @import("std");
            \\pub fn check(ctx: anytype) !void { try std.testing.fuzz(ctx, one, .{}); }
        ),
        // A test in a library's file that calls the fuzzer through a function it declares.
        try .parse(a, "src/codec.zig",
            \\const std = @import("std");
            \\test "inner" { const S = struct { fn go() !void { try std.testing.fuzz({}, one, .{}); } }; try S.go(); }
        ),
        // A property called through the name another file gives shakedown.
        try .parse(a, "src/support_test.zig",
            \\const support = @import("testing/support.zig");
            \\test "through support" { try support.shake.check(gpa, {}, any, .{}); }
        ),
        try .parse(a, "src/testing/support.zig", "pub const shake = @import(\"shakedown\");"),
    };
    const found = try misplaced(a, &sources, &.{}, &try Policy.read(a, null, null, .{}));
    try std.testing.expectEqual(@as(usize, 3), found.len);
    try std.testing.expectEqualStrings("src/support_test.zig", found[2].path);
    try std.testing.expectEqual(fuzz_calls.Misplaced.Reason.elsewhere, found[2].reason);
    try std.testing.expectEqualStrings("src/codec.zig", found[1].path);
    try std.testing.expectEqualStrings("std.testing.fuzz", found[1].call);
    try std.testing.expectEqualStrings("src/roundtrip_test.zig", found[0].path);
    try std.testing.expectEqual(@as(usize, 3), found[0].line);
    try std.testing.expectEqualStrings("shakedown.check", found[0].call);
    try std.testing.expectEqual(fuzz_calls.Misplaced.Reason.outside, found[0].reason);
}
