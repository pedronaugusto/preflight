//! Coverage instrumentation, as `go test -cover` instruments a package: each file the package's
//! modules reach is rewritten with counters where its code runs, and the coverage build compiles
//! the tests from the rewritten tree (`coverage.zig`'s `instrument`). The files are read with
//! glint's parser (a `glint.Project` of them) and rewritten with glint's edits (`glint.Fix.edit`).
//!
//! What a counter marks, in a function's body:
//! - a run of statements, from one up to the next that may transfer control (one holding a
//!   `return`, `break`, `continue`, `try`, `unreachable` or a branch), set before the first;
//! - each arm a branch takes: an `if`'s and its `else`'s, a loop's body and its `else`, each
//!   switch prong, the right of `catch` and `orelse`, a `defer`'s or `errdefer`'s expression.
//!   An arm that is a block is counted by its first run; any other is wrapped in a block that
//!   sets its counter first: `{ hit; arm; }` where the arm is a statement or never returns,
//!   `label: { hit; break :label arm; }` where its value is used.
//! A counter is a byte the code sets to 1 (`@atomicStore`, as two threads may set it at once)
//! where it runs, and nothing in an evaluation at compile time: `if (!@inComptime())` before the
//! store, both written in the code itself. No call is made, as Zig counts each call it evaluates
//! or inlines against the evaluation's branch quota: a counter that was a call had a loop that
//! fits the default 1000 in the package's source exceed it (aegis's nightly 49637906720:
//! src/parts.zig:220, src/state/machine.zig:29).
//! Zig refuses `@inComptime` where it evaluates at compile time by syntax ("redundant
//! '@inComptime' in comptime scope"): a `comptime` block, a declaration's type, an
//! assembly template, `@call`'s modifier (shuttle's nightly 49518400517, reactor's 49536347696). Zig says where that
//! is, not a list here: each file instrumented is lowered by std's AstGen, and the block or branch
//! of a counter it refuses holds none (`refused`). Nor does code no run reaches: `@TypeOf`'s
//! operand, a switch prong's items, a naked function's body, the body of a function that returns a `type` or a comptime
//! number, and a test's body, which is the code under test's caller (as Go leaves out
//! `_test.go` files).
//!
//! The map (`writeMap`) says, per file, each line's counters (a token's counter is the innermost
//! whose code holds it, and a line ran where any of its counters ran, as gcov counts lines) and
//! each arm's counter, where it starts; the report (`coverage.zig` in checks) reads it with the
//! counters the runs dump.
const std = @import("std");
const gantry = @import("gantry");
const glint = @import("glint");
const surface = @import("surface.zig");
const src = @import("source.zig");
const seam = @import("input.zig");
const Ast = std.zig.Ast;
const Edit = glint.Report.Edit;

/// The module every instrumented file imports for its counters, and the runner for its dump.
pub const module = "preflight_coverage";
/// Under the tree, the counters module's directory: its root and the map it embeds.
pub const counters_directory = ".preflight-coverage";
pub const counters_root = counters_directory ++ "/counters.zig";
pub const map_name = "coverage.map";
/// The map's first line, which names its form.
pub const map_header = "preflight coverage map 1\n";

/// glint's parsed file, as a project holds it.
pub const File = @typeInfo(@FieldType(glint.Project.Source, "file")).pointer.child;

/// A line's counters, by their numbers across the package.
pub const Line = struct { line: u32, counters: []const u32 };
/// An arm: where it starts, and its counter.
pub const Arm = struct { line: u32, column: u32, counter: u32 };

/// A file instrumented: its bytes, how many counters it holds (numbered from the `first` it was
/// given), its lines and its arms, each line and column 1-based.
pub const Instrumented = struct { bytes: []const u8, counters: u32, lines: []const Line, arms: []const Arm };

const Kind = enum { body, excluded, container };
const Region = struct { start: u32, end: u32, kind: Kind };
/// Text put in at `at`; at one offset, by `order`. `closes`: the arm it closes the block of, a
/// statement there, whose `;` it writes where Zig's grammar takes one (`takesSemicolon`).
/// `semicolon`: the source's own `;` is at `at` and goes inside the block.
const Insert = struct { at: u32, order: i64, text: []const u8, semicolon: bool = false, closes: ?Ast.Node.Index = null };
/// `owner`: the block or branch the counter is of, which holds none where Zig refuses this one.
const Counter = struct { owner: Ast.Node.Index, spans: std.ArrayList([2]u32) = .empty, arm: ?u32 = null };

/// A counter's text from what AstGen may refuse up to its number, which `refused` reads back.
const sets = "@inComptime()) @atomicStore(u8, &@import(\"" ++ module ++ "\").counts[";

const Walk = struct {
    a: std.mem.Allocator,
    file: *const File,
    tree: *const Ast,
    first: u32,
    regions: std.ArrayList(Region) = .empty,
    /// Nodes in a statement's place: a block's statements, and arms of those that are.
    statements: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty,
    /// The statements among those that the source's next token may end: a block's, and an arm
    /// one of them ends with. A loop that is a value has a body that is a statement, and the `;`
    /// after it is not the body's (`var s = while (true) break x;`, shakedown's nightly
    /// 49703180333).
    ended: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty,
    /// The branches whose arms are counted: each arm a block, as it was or wrapped.
    branches: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty,
    /// Every node but the root by where it starts, the wider first.
    by_position: []const Ast.Node.Index = &.{},
    /// Blocks that are an arm, by the branch each is an arm of: their first run's counter is the
    /// arm's.
    arm_blocks: std.AutoHashMapUnmanaged(Ast.Node.Index, Ast.Node.Index) = .empty,
    inserts: std.ArrayList(Insert) = .empty,
    counters: std.ArrayList(Counter) = .empty,
    labels: u32 = 0,

    fn start(w: *const Walk, n: Ast.Node.Index) u32 {
        return w.tree.tokenStart(w.tree.firstToken(n));
    }

    fn end(w: *const Walk, n: Ast.Node.Index) u32 {
        const last = w.tree.lastToken(n);
        return w.tree.tokenStart(last) + @as(u32, @intCast(w.tree.tokenSlice(last).len)); // safe: a token ends within the file, whose length glint holds in u32
    }

    /// Where text goes in after `n`: its end, or past the line of a multiline string it ends
    /// with, which would take the text into the string.
    fn after(w: *const Walk, n: Ast.Node.Index) u32 {
        const at = w.end(n);
        if (w.tree.tokenTag(w.tree.lastToken(n)) != .multiline_string_literal_line) return at;
        const line_end = std.mem.findScalarPos(u8, w.tree.source, at, '\n') orelse return at;
        return @intCast(line_end + 1); // safe: within the file, whose length glint holds in u32
    }

    fn hit(w: *Walk, counter: usize) ![]const u8 {
        return w.a.print("if (!" ++ sets ++ "{d}], 1, .monotonic); ", .{w.first + counter});
    }

    fn newCounter(w: *Walk, owner: Ast.Node.Index) !usize {
        try w.counters.append(w.a, .{ .owner = owner });
        return w.counters.items.len - 1;
    }

    /// An arm of `branch`: a block is counted by its first run (`blocks`); any other expression
    /// is wrapped.
    fn arm(w: *Walk, branch: Ast.Node.Index, n: Ast.Node.Index, statement: bool) !void {
        const tree = w.tree;
        const tag = tree.nodeTag(n);
        if (isBlock(tag)) return w.arm_blocks.put(w.a, n, branch);
        const c = try w.newCounter(branch);
        const s = w.start(n);
        const e = w.end(n);
        try w.counters.items[c].spans.append(w.a, .{ s, e });
        w.counters.items[c].arm = s;
        // Openers at one offset go outer first, closers inner first.
        const width: i64 = e - s;
        const open = try w.a.print("{{ {s}", .{try w.hit(c)});
        if (statement) {
            try w.statements.put(w.a, n, {});
            try w.inserts.append(w.a, .{ .at = s, .order = -width, .text = open });
            try w.leadingInParentheses(n);
            // The statement's own `;`, where it ends with the arm, goes inside the arm's block.
            const last = tree.lastToken(n);
            const next = last + 1;
            if (w.ended.contains(branch) and last == tree.lastToken(branch)) try w.ended.put(w.a, n, {});
            const own = w.ended.contains(n) and next < tree.tokens.len and tree.tokenTag(next) == .semicolon;
            try w.inserts.append(w.a, .{ .at = if (own) tree.tokenStart(next) else w.after(n), .order = width, .text = " }", .semicolon = own, .closes = n });
        } else if (noreturnish(tree, n) or assignment(tag)) {
            // `x catch return e;`: the statement's `;` stays the statement's.
            try w.inserts.append(w.a, .{ .at = s, .order = -width, .text = open });
            try w.leadingInParentheses(n);
            try w.inserts.append(w.a, .{ .at = w.after(n), .order = width, .text = "; }" });
        } else {
            w.labels += 1;
            try w.inserts.append(w.a, .{ .at = s, .order = -width, .text = try w.a.print("pfcov_{d}: {{ {s}break :pfcov_{d} ", .{ w.labels, try w.hit(c), w.labels }) });
            try w.inserts.append(w.a, .{ .at = w.after(n), .order = width, .text = "; }" });
        }
    }

    /// An arm that starts with a branch or a block and goes on (`switch (x) { ... } catch {}`) is
    /// an expression where it was, and as a block's statement would end where that does: what it
    /// starts with goes in parentheses.
    fn leadingInParentheses(w: *Walk, n: Ast.Node.Index) !void {
        const tree = w.tree;
        switch (tree.nodeTag(n)) {
            .@"comptime", .@"nosuspend", .@"suspend" => return w.leadingInParentheses(tree.nodeData(n).node),
            else => {},
        }
        if (startsStatement(tree, n)) return;
        const s = w.start(n);
        var k = std.sort.lowerBound(Ast.Node.Index, w.by_position, Place{ .walk = w, .start = s }, Place.order);
        while (k < w.by_position.len and w.start(w.by_position[k]) == s) : (k += 1) {
            const leading = w.by_position[k];
            if (!startsStatement(tree, leading)) continue;
            const width: i64 = w.end(leading) - s;
            try w.inserts.append(w.a, .{ .at = s, .order = -width, .text = "(" });
            return w.inserts.append(w.a, .{ .at = w.end(leading), .order = width, .text = ")" });
        }
    }

    /// Whether `n`, a block's statement once instrumented, ends with a `;`, as std's parser has
    /// it (`Parse.expectStatement`): what ends with a block that is the statement's does not.
    fn takesSemicolon(w: *const Walk, n: Ast.Node.Index) bool {
        const tree = w.tree;
        if (isBlock(tree.nodeTag(n)) or tree.fullSwitch(n) != null) return false;
        const then, const otherwise = if (tree.fullIf(n)) |full|
            .{ full.ast.then_expr, full.ast.else_expr }
        else if (tree.fullWhile(n)) |full|
            .{ full.ast.then_expr, full.ast.else_expr }
        else if (tree.fullFor(n)) |full|
            .{ full.ast.then_expr, full.ast.else_expr }
        else switch (tree.nodeTag(n)) {
            .@"comptime", .@"nosuspend", .@"suspend" => return !isBlock(tree.nodeTag(tree.nodeData(n).node)),
            else => return true,
        };
        const counted = w.branches.contains(n);
        // An `else if` is a statement of its own, counted by its own arms.
        if (otherwise.unwrap()) |e| return (!counted or (tree.fullIf(n) != null and tree.fullIf(e) != null)) and w.takesSemicolon(e);
        return !counted and !isBlock(tree.nodeTag(then));
    }

    /// A block's runs of statements, each counted from its first; an empty block counts
    /// itself.
    fn block(w: *Walk, n: Ast.Node.Index) !void {
        const tree = w.tree;
        var buffer: [2]Ast.Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, n).?;
        const is_arm = w.arm_blocks.contains(n);
        const owner = w.arm_blocks.get(n) orelse n;
        if (statements.len == 0) {
            const c = try w.newCounter(owner);
            if (is_arm) w.counters.items[c].arm = w.start(n);
            try w.inserts.append(w.a, .{ .at = tree.tokenStart(tree.nodeMainToken(n)) + 1, .order = std.math.minInt(i64), .text = try w.hit(c) });
            return;
        }
        var k: usize = 0;
        while (k < statements.len) {
            const c = try w.newCounter(owner);
            if (k == 0 and is_arm) w.counters.items[c].arm = w.start(n);
            const run_start = w.start(statements[k]);
            var at = run_start;
            // `@branchHint` stays its block's first statement: the counter goes after it.
            if (k == 0 and std.mem.eql(u8, tree.tokenSlice(tree.firstToken(statements[0])), "@branchHint")) {
                at = tree.tokenStart(tree.lastToken(statements[0]) + 1) + 1;
            }
            var j = k;
            while (j + 1 < statements.len and !w.transfers(statements[j])) j += 1;
            try w.counters.items[c].spans.append(w.a, .{ run_start, w.end(statements[j]) });
            try w.inserts.append(w.a, .{ .at = at, .order = std.math.minInt(i64) + 1, .text = try w.hit(c) });
            k = j + 1;
        }
    }

    /// Whether a statement may end its run: one holding a jump or a branch.
    fn transfers(w: *const Walk, n: Ast.Node.Index) bool {
        var t = w.tree.firstToken(n);
        const last = w.tree.lastToken(n);
        while (t <= last) : (t += 1) switch (w.tree.tokenTag(t)) {
            .keyword_return, .keyword_break, .keyword_continue, .keyword_try, .keyword_unreachable, .keyword_if, .keyword_while, .keyword_for, .keyword_switch, .keyword_catch, .keyword_orelse => return true,
            else => {},
        };
        return false;
    }

    /// The regions no counter goes in, and the containers between them and a function's body.
    fn findRegions(w: *Walk) !void {
        const tree = w.tree;
        for (0..tree.nodes.len) |i| {
            const n: Ast.Node.Index = @fromBackingInt(@intCast(i));
            switch (tree.nodeTag(n)) {
                .fn_decl => {
                    const proto, const body = tree.nodeData(n).node_and_node;
                    try w.regions.append(w.a, .{ .start = w.start(body), .end = w.end(body), .kind = if (w.runs(proto)) .body else .excluded });
                },
                .test_decl => {
                    _, const body = tree.nodeData(n).opt_token_and_node;
                    try w.regions.append(w.a, .{ .start = w.start(body), .end = w.end(body), .kind = .excluded });
                },
                .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
                    const name = tree.tokenSlice(tree.nodeMainToken(n));
                    if (std.mem.eql(u8, name, "@TypeOf"))
                        try w.regions.append(w.a, .{ .start = w.start(n), .end = w.end(n), .kind = .excluded });
                },
                // A prong's items, which Zig evaluates at compile time alone, and takes a counter in.
                .switch_case, .switch_case_inline, .switch_case_one, .switch_case_inline_one => for (tree.fullSwitchCase(n).?.ast.values) |item| { // safe: a node of a prong's tag is a full prong
                    try w.regions.append(w.a, .{ .start = w.start(item), .end = w.end(item), .kind = .excluded });
                },
                .container_decl, .container_decl_trailing, .container_decl_two, .container_decl_two_trailing, .container_decl_arg, .container_decl_arg_trailing, .tagged_union, .tagged_union_trailing, .tagged_union_two, .tagged_union_two_trailing, .tagged_union_enum_tag, .tagged_union_enum_tag_trailing => try w.regions.append(w.a, .{ .start = w.start(n), .end = w.end(n), .kind = .container }),
                else => {},
            }
        }
        std.mem.sort(Region, w.regions.items, {}, outerFirst);
    }

    /// Whether a function's body runs when the program does: not a naked function's, whose
    /// body is the assembly alone, nor one's that returns a `type` or a comptime number, which
    /// only an evaluation at compile time calls.
    fn runs(w: *const Walk, proto: Ast.Node.Index) bool {
        const tree = w.tree;
        var buffer: [1]Ast.Node.Index = undefined;
        const full = tree.fullFnProto(&buffer, proto) orelse return true;
        if (full.ast.callconv_expr.unwrap()) |convention| {
            var t = tree.firstToken(convention);
            while (t <= tree.lastToken(convention)) : (t += 1) {
                if (tree.tokenTag(t) == .identifier and std.mem.eql(u8, tree.tokenSlice(t), "naked")) return false;
            }
        }
        if (full.ast.return_type.unwrap()) |returned| if (tree.nodeTag(returned) == .identifier) {
            const name = tree.tokenSlice(tree.nodeMainToken(returned));
            for ([_][]const u8{ "type", "comptime_int", "comptime_float" }) |only| if (std.mem.eql(u8, name, only)) return false;
        };
        return true;
    }

    /// The file instrumented, with no counter in a block or branch of `without`.
    fn instrumented(w: *Walk, without: []const Region) !Instrumented {
        const a = w.a;
        const file = w.file;
        const tree = w.tree;
        try w.regions.appendSlice(a, without);
        try w.findRegions();
        // Statement places: each block's statements.
        var buffer: [2]Ast.Node.Index = undefined;
        for (0..tree.nodes.len) |i| {
            const n: Ast.Node.Index = @fromBackingInt(@intCast(i));
            if (tree.blockStatements(&buffer, n)) |statements| for (statements) |s| {
                try w.statements.put(a, s, {});
                try w.ended.put(a, s, {});
            };
        }
        // An arm's statement place comes from the branch it belongs to, which is met first.
        const by_position = try a.alloc(Ast.Node.Index, tree.nodes.len - 1);
        for (by_position, 1..) |*n, i| n.* = @fromBackingInt(@intCast(i));
        std.mem.sort(Ast.Node.Index, by_position, w, struct {
            fn before(walk: *const Walk, x: Ast.Node.Index, y: Ast.Node.Index) bool {
                const xs = walk.start(x);
                const ys = walk.start(y);
                if (xs != ys) return xs < ys;
                return walk.end(x) > walk.end(y);
            }
        }.before);
        w.by_position = by_position;
        var arms: Sweep = .{ .regions = w.regions.items };
        for (by_position) |n| {
            if (try arms.kind(a, w.start(n)) != .body) continue;
            const statement = w.statements.contains(n);
            if (tree.fullIf(n) != null or tree.fullWhile(n) != null or tree.fullFor(n) != null) try w.branches.put(a, n, {});
            if (tree.fullIf(n)) |full| {
                try w.arm(n, full.ast.then_expr, statement);
                if (full.ast.else_expr.unwrap()) |e| {
                    // An `else if` is no arm of its own: its arms are.
                    if (tree.fullIf(e) == null) {
                        try w.arm(n, e, statement);
                    } else if (statement) {
                        try w.statements.put(a, e, {});
                        if (w.ended.contains(n)) try w.ended.put(a, e, {});
                    }
                }
            } else if (tree.fullWhile(n)) |full| {
                try w.arm(n, full.ast.then_expr, true);
                if (full.ast.else_expr.unwrap()) |e| try w.arm(n, e, statement);
            } else if (tree.fullFor(n)) |full| {
                try w.arm(n, full.ast.then_expr, true);
                if (full.ast.else_expr.unwrap()) |e| try w.arm(n, e, statement);
            } else if (tree.fullSwitch(n)) |full| {
                for (full.ast.cases) |case| try w.arm(n, tree.fullSwitchCase(case).?.ast.target_expr, statement);
            } else switch (tree.nodeTag(n)) {
                .@"catch", .@"orelse" => {
                    _, const rhs = tree.nodeData(n).node_and_node;
                    try w.arm(n, rhs, false);
                },
                .@"defer", .@"errdefer" => try w.arm(n, tree.nodeData(n).node, true),
                else => {},
            }
        }
        var blocks: Sweep = .{ .regions = w.regions.items };
        for (by_position) |n| {
            if (!isBlock(tree.nodeTag(n))) continue;
            if (try blocks.kind(a, w.start(n)) != .body) continue;
            try w.block(n);
        }
        // The edits: the inserts in order, the first closer at a `;` taking it, any other there
        // closing after it.
        std.mem.sort(Insert, w.inserts.items, {}, struct {
            fn before(_: void, x: Insert, y: Insert) bool {
                return x.at < y.at or (x.at == y.at and x.order < y.order);
            }
        }.before);
        const edits = try a.alloc(Edit, w.inserts.items.len);
        var taken: ?u32 = null;
        for (w.inserts.items, edits) |insert, *edit| {
            const first_there = insert.semicolon and taken != insert.at;
            const semicolon = if (insert.closes) |n| w.takesSemicolon(n) else false;
            edit.* = .{
                .start = if (insert.semicolon and !first_there) insert.at + 1 else insert.at,
                .end = if (insert.semicolon) insert.at + 1 else insert.at,
                .text = if (semicolon and (first_there or !insert.semicolon)) "; }" else insert.text,
                .nests = true,
            };
            if (insert.semicolon) taken = insert.at;
        }
        const edited = try glint.Fix.edit(a, file.source, edits);
        return .{ .bytes = edited.bytes, .counters = @intCast(w.counters.items.len), .lines = try lines(a, w), .arms = try armsOf(a, w) };
    }
};

/// Where nodes that start at `start` stand in `Walk.by_position`.
const Place = struct {
    walk: *const Walk,
    start: u32,

    fn order(p: Place, n: Ast.Node.Index) std.math.Order {
        return std.math.order(p.start, p.walk.start(n));
    }
};

fn outerFirst(_: void, x: Region, y: Region) bool {
    return x.start < y.start or (x.start == y.start and x.end > y.end);
}

/// The innermost region at each offset, asked in order: regions nest as the syntax does.
const Sweep = struct {
    regions: []const Region,
    next: usize = 0,
    open: std.ArrayList(Region) = .empty,

    fn kind(s: *Sweep, a: std.mem.Allocator, offset: u32) !?Kind {
        while (s.next < s.regions.len and s.regions[s.next].start <= offset) : (s.next += 1) {
            const r = s.regions[s.next];
            while (s.open.items.len != 0 and s.open.items[s.open.items.len - 1].end <= r.start) _ = s.open.pop();
            try s.open.append(a, r);
        }
        while (s.open.items.len != 0 and s.open.items[s.open.items.len - 1].end <= offset) _ = s.open.pop();
        return if (s.open.items.len == 0) null else s.open.items[s.open.items.len - 1].kind;
    }
};

fn isBlock(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .block, .block_two, .block_semicolon, .block_two_semicolon => true,
        else => false,
    };
}

/// A block or a branch, which a block's statement that starts with it ends with.
fn startsStatement(tree: *const Ast, n: Ast.Node.Index) bool {
    return isBlock(tree.nodeTag(n)) or tree.fullSwitch(n) != null or tree.fullIf(n) != null or tree.fullWhile(n) != null or tree.fullFor(n) != null;
}

/// An expression that never gives a value: `return`, `break`, `continue`, `unreachable`,
/// `@panic`, `@trap`, `@compileError`, one of them in parentheses or after `nosuspend` too.
fn noreturnish(tree: *const Ast, n: Ast.Node.Index) bool {
    return switch (tree.nodeTag(n)) {
        .grouped_expression => noreturnish(tree, tree.nodeData(n).node_and_token[0]),
        .@"nosuspend" => noreturnish(tree, tree.nodeData(n).node),
        .@"return", .@"break", .@"continue", .unreachable_literal => true,
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
            const name = tree.tokenSlice(tree.nodeMainToken(n));
            for ([_][]const u8{ "@compileError", "@panic", "@trap" }) |never| if (std.mem.eql(u8, name, never)) return true;
            return false;
        },
        else => false,
    };
}

fn assignment(tag: Ast.Node.Tag) bool {
    return switch (tag) {
        .assign, .assign_mul, .assign_div, .assign_mod, .assign_add, .assign_sub, .assign_shl, .assign_shl_sat, .assign_shr, .assign_bit_and, .assign_bit_xor, .assign_bit_or, .assign_mul_wrap, .assign_add_wrap, .assign_sub_wrap, .assign_mul_sat, .assign_add_sat, .assign_sub_sat, .assign_destructure => true,
        else => false,
    };
}

/// `file` instrumented, its counters numbered from `first`. A file glint cannot parse is left as
/// it is, with none: its build reports it.
pub fn instrument(a: std.mem.Allocator, file: *const File, first: u32) !Instrumented {
    if (file.status == .invalid_syntax or file.tree.errors.len != 0) return .{ .bytes = file.source, .counters = 0, .lines = &.{}, .arms = &.{} };
    // AstGen names the first refusal of each declaration, so a file is instrumented again
    // without what it refused until it refuses no counter: each time holds fewer.
    var without: std.ArrayList(Region) = .empty;
    while (true) {
        var w: Walk = .{ .a = a, .file = file, .tree = &file.tree, .first = first };
        const instrumented = try w.instrumented(without.items);
        const before = without.items.len;
        try refused(&w, instrumented.bytes, &without);
        if (without.items.len == before) return instrumented;
    }
}

/// Adds to `without` the block or branch of each counter of `w` that AstGen refuses in `bytes`,
/// the file instrumented. Any other error is the source's own, which its build reports.
fn refused(w: *const Walk, bytes: []const u8, without: *std.ArrayList(Region)) !void {
    // The counters nest a file deeper than it is, and lengthen its expressions.
    const limits: File.Limits = .{};
    var lowered = try File.init(w.a, bytes, .{ .bytes = std.math.maxInt(u32), .nodes = std.math.maxInt(u32), .instructions = std.math.maxInt(u32), .nesting = 4 * limits.nesting, .expression_tokens = 4 * limits.expression_tokens });
    defer lowered.deinit();
    const zir = lowered.zir orelse return;
    if (!zir.hasCompileErrors()) return;
    const header = zir.extraData(std.zig.Zir.Inst.CompileErrors, zir.extra[@backingInt(std.zig.Zir.ExtraIndex.compile_errors)]);
    var next = header.end;
    for (0..header.data.items_len) |_| {
        const item = zir.extraData(std.zig.Zir.Inst.CompileErrors.Item, next);
        next = item.end;
        const node = item.data.node.unwrap() orelse continue;
        const at = lowered.tree.tokenStart(lowered.tree.nodeMainToken(node));
        const rest = std.mem.cutPrefix(u8, lowered.source[at..], sets) orelse continue;
        const number, _ = std.mem.cut(u8, rest, "]") orelse continue;
        const counter = try std.fmt.parseInt(u32, number, 10);
        const owner = w.counters.items[counter - w.first].owner;
        try without.append(w.a, .{ .start = w.start(owner), .end = w.end(owner), .kind = .excluded });
    }
}

/// Each line's counters: each token's is the innermost counter whose code holds it.
fn lines(a: std.mem.Allocator, w: *const Walk) ![]const Line {
    const tree = w.tree;
    const Span = struct { start: u32, end: u32, counter: u32 };
    var spans: std.ArrayList(Span) = .empty;
    for (w.counters.items, 0..) |c, i| for (c.spans.items) |span| try spans.append(a, .{ .start = span[0], .end = span[1], .counter = @intCast(i) });
    std.mem.sort(Span, spans.items, {}, struct {
        fn before(_: void, x: Span, y: Span) bool {
            return x.start < y.start or (x.start == y.start and x.end > y.end);
        }
    }.before);
    var by_line: std.array_hash_map.Auto(u32, std.ArrayList(u32)) = .empty;
    var open: std.ArrayList(Span) = .empty;
    var next: usize = 0;
    for (0..tree.tokens.len) |t| {
        const token: Ast.TokenIndex = @intCast(t);
        const at = tree.tokenStart(token);
        while (next < spans.items.len and spans.items[next].start <= at) : (next += 1) {
            const span = spans.items[next];
            while (open.items.len != 0 and open.items[open.items.len - 1].end <= span.start) _ = open.pop();
            try open.append(a, span);
        }
        while (open.items.len != 0 and open.items[open.items.len - 1].end <= at) _ = open.pop();
        if (open.items.len == 0) continue;
        switch (tree.tokenTag(token)) {
            .l_brace, .r_brace, .semicolon, .comma, .r_paren, .doc_comment, .container_doc_comment, .eof => continue,
            else => {},
        }
        const counter = w.first + open.items[open.items.len - 1].counter;
        const entry = try by_line.getOrPut(a, w.file.line(at) + 1);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        if (std.mem.findScalar(u32, entry.value_ptr.items, counter) == null) try entry.value_ptr.append(a, counter);
    }
    const out = try a.alloc(Line, by_line.count());
    for (out, by_line.keys(), by_line.values()) |*line, number, counters| line.* = .{ .line = number, .counters = counters.items };
    return out;
}

fn armsOf(a: std.mem.Allocator, w: *const Walk) ![]const Arm {
    var out: std.ArrayList(Arm) = .empty;
    for (w.counters.items, 0..) |c, i| if (c.arm) |at| try out.append(a, .{ .line = w.file.line(at) + 1, .column = w.file.column(at), .counter = w.first + @as(u32, @intCast(i)) });
    std.mem.sort(Arm, out.items, {}, struct {
        fn before(_: void, x: Arm, y: Arm) bool {
            return x.line < y.line or (x.line == y.line and x.column < y.column);
        }
    }.before);
    return out.items;
}

/// One instrumented file of the map: its path under the package, and what `instrument` gave.
pub const Mapped = struct { path: []const u8, instrumented: Instrumented };

/// The map: its header, the package's counters, then each file (`F <path>`), its lines
/// (`L <line> <counter>...`) and arms (`A <line> <column> <counter>`).
pub fn writeMap(w: *std.Io.Writer, total: u32, files: []const Mapped) !void {
    try w.writeAll(map_header);
    try w.print("counters {d}\n", .{total});
    for (files) |f| {
        try w.print("F {s}\n", .{f.path});
        for (f.instrumented.lines) |line| {
            try w.print("L {d}", .{line.line});
            for (line.counters) |c| try w.print(" {d}", .{c});
            try w.writeByte('\n');
        }
        for (f.instrumented.arms) |arm_| try w.print("A {d} {d} {d}\n", .{ arm_.line, arm_.column, arm_.counter });
    }
}

/// The counters module's root: the map's id (its bytes' hash, which each dump names), the map
/// itself, and the counters.
pub fn countersModule(a: std.mem.Allocator, id: []const u8, total: u32) ![]const u8 {
    return a.print(
        \\//! preflight's coverage counters, made by `preflight instrument` for this build alone.
        \\pub const id = "{s}";
        \\pub const map = @embedFile("{s}");
        \\/// Each counter's byte, which the instrumented code sets where it runs.
        \\pub var counts: [{d}]u8 = @splat(0);
        \\
    , .{ id, map_name, total });
}

/// A map's id: the first 16 bytes of its SHA-256, in hex.
pub fn mapId(map: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(map, &digest, .{});
    return std.fmt.bytesToHex(digest[0..16].*, .lower);
}

/// Directories under a module root's that hold no source of its: caches and fetched packages.
const skipped = [_][]const u8{ ".zig-cache", "zig-out", "zig-pkg", ".git" };

/// `preflight instrument`: the package at `package`, its module roots `roots` (paths under it),
/// copied into `out` with each Zig file the roots reach by a relative import instrumented, and the
/// counters module and its map under `out/.preflight-coverage`. A file only embedded keeps its
/// bytes. `cache`, the build's, which `out` is in, is no source of the package's, whatever
/// directory of it a build names for it.
pub fn writeTree(c: *src.Context, package: []const u8, cache: []const u8, out: []const u8, roots: []const []const u8) !void {
    const a = c.a;
    const cwd = std.Io.Dir.cwd();
    var from = try cwd.openDir(c.io, package, .{ .iterate = true });
    defer from.close(c.io);
    try cwd.deleteTree(c.io, out);
    var into = try cwd.createDirPathOpen(c.io, out, .{});
    defer into.close(c.io);
    // A link to a directory that holds the copy leads back into what it writes.
    const written = try into.realPathFileAlloc(c.io, ".", a);
    const cached = try cwd.realPathFileAlloc(c.io, cache, a);
    // The roots' directories, each copied once: one under another is in it.
    var directories: std.ArrayList([]const u8) = .empty;
    for (roots) |root| try directories.append(a, std.Io.Dir.path.dirname(try surface.normalize(a, "", root)) orelse "");
    std.mem.sort([]const u8, directories.items, {}, shorterFirst);
    var copied: std.ArrayList([]const u8) = .empty;
    for (directories.items) |directory| {
        const inside = for (copied.items) |done| {
            if (done.len == 0 or std.mem.eql(u8, done, directory) or (std.mem.startsWith(u8, directory, done) and directory[done.len] == '/')) break true;
        } else false;
        if (inside) continue;
        try copied.append(a, directory);
        try copyTree(c, from, into, directory, cached, &.{written});
    }
    // The files the roots reach, by relative imports.
    var paths: std.ArrayList([]const u8) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    var index: std.StringHashMapUnmanaged(void) = .empty;
    for (roots) |root| {
        const path = try surface.normalize(a, "", root);
        if ((try index.getOrPut(a, path)).found_existing) continue;
        try paths.append(a, path);
    }
    var next: usize = 0;
    while (next < paths.items.len) : (next += 1) {
        const bytes = seam.packageFile(c.io, from, paths.items[next], a) catch |err| switch (err) {
            // An import of no file is the build's to report.
            error.FileNotFound => {
                try texts.append(a, "");
                continue;
            },
            else => |e| return e,
        };
        try texts.append(a, bytes);
        var found = gantry.imports(a, bytes, .{ .language = .zig }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A file Zig's tokenizer refuses is the build's to report: its imports reach nothing.
            error.InvalidEscape, error.InvalidLiteral, error.SourceTooLarge => continue,
        };
        defer found.deinit();
        for (found.items()) |import| {
            if (!std.mem.endsWith(u8, import.name, ".zig")) continue;
            const target = surface.normalize(a, std.Io.Dir.path.dirname(paths.items[next]) orelse "", import.name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if ((try index.getOrPut(a, target)).found_existing) continue;
            try paths.append(a, target);
        }
    }
    const inputs = try a.alloc(glint.Project.Input, paths.items.len);
    for (inputs, paths.items, texts.items) |*input, path, text| input.* = .{ .name = path, .bytes = text };
    var project = try glint.Project.init(c.a, inputs, &.{}, .{ .lowering = false, .io = c.io });
    defer project.deinit();
    var mapped: std.ArrayList(Mapped) = .empty;
    var total: u32 = 0;
    for (paths.items, texts.items, 0..) |path, text, position| {
        if (text.len == 0) continue;
        const file = project.at(try project.fileAt(position)).file;
        const instrumented = try instrument(a, file, total);
        total += instrumented.counters;
        try mapped.append(a, .{ .path = path, .instrumented = instrumented });
        if (std.Io.Dir.path.dirname(path)) |parent| try into.createDirPath(c.io, parent);
        try into.writeFile(c.io, .{ .sub_path = path, .data = instrumented.bytes });
    }
    var map: std.Io.Writer.Allocating = .init(a);
    try writeMap(&map.writer, total, mapped.items);
    const id = mapId(map.written());
    try into.createDirPath(c.io, counters_directory);
    try into.writeFile(c.io, .{ .sub_path = counters_directory ++ "/" ++ map_name, .data = map.written() });
    try into.writeFile(c.io, .{ .sub_path = counters_root, .data = try countersModule(a, &id, total) });
    c.report("instrument: {d} files, {d} counters\n", .{ mapped.items.len, total });
}

fn shorterFirst(_: void, x: []const u8, y: []const u8) bool {
    return x.len < y.len or (x.len == y.len and std.mem.lessThan(u8, x, y));
}

/// `under` (a directory under the package, "" for its own) copied from `from` into `to`, the
/// caches and fetched packages at any depth left out, and the build's own `cache` (its real path). A link is copied as what it leads to, a file
/// or a directory, since a link that leads out of the tree would lead nowhere from its copy.
/// `through`: the copy itself, and the directories holding the links that led to `under`, by their
/// real paths. A link to a directory that holds it, or one of those, has no end to copy, and is left
/// out by name.
fn copyTree(c: *src.Context, from: std.Io.Dir, to: std.Io.Dir, under: []const u8, cache: []const u8, through: []const []const u8) !void {
    var source = try from.openDir(c.io, if (under.len == 0) "." else under, .{ .iterate = true });
    defer source.close(c.io);
    if (under.len != 0) try to.createDirPath(c.io, under);
    var walker = try source.walkSelectively(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| {
        const path = if (under.len == 0) try c.a.dupe(u8, entry.path) else try std.Io.Dir.path.join(c.a, &.{ under, entry.path });
        // What a link leads to, or an entry whose directory does not say its kind.
        const kind = switch (entry.kind) {
            .sym_link, .unknown => if (entry.dir.statFile(c.io, entry.basename, .{})) |stat| stat.kind else |err| switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => {
                    c.report("instrument: {s} is left out: it is a link that leads to no file\n", .{path});
                    continue;
                },
                else => |e| return e,
            },
            else => |known| known,
        };
        switch (kind) {
            .directory => {
                const skip = for (skipped) |name| {
                    if (std.mem.eql(u8, entry.basename, name)) break true;
                } else false;
                if (skip) continue;
                const target = try entry.dir.realPathFileAlloc(c.io, entry.basename, c.a);
                if (entry.kind == .directory) {
                    if (std.mem.eql(u8, target, cache)) continue;
                    try to.createDirPath(c.io, path);
                    try walker.enter(c.io, entry);
                    continue;
                }
                const place = try entry.dir.realPathFileAlloc(c.io, ".", c.a);
                const places = try std.mem.concat(c.a, []const u8, &.{ through, &.{place} });
                const endless = for (places) |held| {
                    if (holds(target, held)) break true;
                } else false;
                if (endless) {
                    c.report("instrument: {s} is left out: it is a link to a directory that holds it, or holds this copy\n", .{path});
                    continue;
                }
                try copyTree(c, from, to, path, cache, places);
            },
            .file => try entry.dir.copyFile(entry.basename, to, path, c.io, .{}),
            else => {},
        }
    }
}

/// Whether the directory `outer` is `inner` or holds it, both real paths.
fn holds(outer: []const u8, inner: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, inner, outer) orelse return false;
    // The root directory's path ends with the separator any other's is followed by.
    return rest.len == 0 or std.Io.Dir.path.isSep(rest[0]) or std.Io.Dir.path.isSep(outer[outer.len - 1]);
}

test "a link to the cache the copy is made in is left out by name, and the copy never holds itself" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "src", ".zig-cache/tmp" }) |sub| try tmp.dir.createDirPath(io, sub);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/root.zig", .data = "pub fn one() u8 {\n    return 1;\n}\n" });
    try tmp.dir.symLink(io, "../.zig-cache", "src/cache", .{ .is_directory = true });
    const package = try tmp.dir.realPathFileAlloc(io, ".", a);
    var held: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .held = &held };
    try writeTree(&c, package, try a.print("{s}/.zig-cache", .{package}), try a.print("{s}/.zig-cache/tmp/tree", .{package}), &.{"src/root.zig"});
    try std.testing.expect(std.mem.find(u8, held.written(), "instrument: src/cache is left out: ") != null);
    try tmp.dir.access(io, ".zig-cache/tmp/tree/src/root.zig", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".zig-cache/tmp/tree/src/cache", .{}));
}

test "the build's cache is no source of the package, in a directory of it by any name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A root at the package's top, whose whole directory is copied, and the cache another build
    // names in it (`--cache-dir`).
    for ([_][]const u8{ "parts", "cache-linux/tmp" }) |sub| try tmp.dir.createDirPath(io, sub);
    try tmp.dir.writeFile(io, .{ .sub_path = "root.zig", .data = "pub const part = @import(\"parts/one.zig\");\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "parts/one.zig", .data = "pub fn one() u8 {\n    return 1;\n}\n" });
    const package = try tmp.dir.realPathFileAlloc(io, ".", a);
    var held: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .held = &held };
    try writeTree(&c, package, try std.Io.Dir.path.join(a, &.{ package, "cache-linux" }), try std.Io.Dir.path.join(a, &.{ package, "cache-linux", "tmp", "tree" }), &.{"root.zig"});
    try tmp.dir.access(io, "cache-linux/tmp/tree/parts/one.zig", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "cache-linux/tmp/tree/cache-linux", .{}));
}

/// `source` instrumented as the one file of a project, its counters from 0.
fn instrumentedForTests(a: std.mem.Allocator, source: []const u8) !Instrumented {
    var project = try glint.Project.init(a, &.{.{ .name = "probe.zig", .bytes = source }}, &.{}, .{ .lowering = false, .io = std.testing.io });
    const instrumented = try instrument(a, project.at(try project.fileAt(0)).file, 0);
    // The project's file is the edits' source: the bytes made of it outlive it.
    const bytes = try a.dupe(u8, instrumented.bytes);
    project.deinit();
    const tree = try Ast.parse(a, try a.dupeSentinel(u8, bytes, 0), .{});
    if (tree.errors.len != 0) {
        std.log.err("instrumented, it does not parse:\n{s}", .{bytes});
        return error.TestUnexpectedResult;
    }
    return .{ .bytes = bytes, .counters = instrumented.counters, .lines = instrumented.lines, .arms = instrumented.arms };
}

const probe =
    \\const std = @import("std");
    \\fn probe(x: u32, o: ?u32, e: anyerror!u32) !u32 {
    \\    var n: u32 = 0;
    \\    if (x > 10) {
    \\        n += 1;
    \\    } else n += 2;
    \\    switch (x) {
    \\        0 => n += 3,
    \\        else => {},
    \\    }
    \\    while (n < 3) n += 1;
    \\    for (0..x) |_| {
    \\        n += 1;
    \\    }
    \\    n += o orelse 7;
    \\    n += e catch 9;
    \\    const k = if (x == 1) @as(u32, 4) else 5;
    \\    errdefer n = 0;
    \\    return n + k;
    \\}
    \\fn Wrapper(comptime T: type) type {
    \\    return struct { t: T };
    \\}
    \\test "probe" {
    \\    _ = try probe(1, null, 2);
    \\}
    \\
;

test "a link under a root's directory is copied as what it leads to, a file or a directory, and one with no end is left out by name" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "package/src/data", "package/assets/more" }) |sub| try tmp.dir.createDirPath(io, sub);
    try tmp.dir.writeFile(io, .{ .sub_path = "package/src/root.zig", .data =
        \\pub const table = @embedFile("data/table.bin");
        \\pub const word = @embedFile("data/assets/more/word.txt");
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "package/assets/table.bin", .data = "table" });
    try tmp.dir.writeFile(io, .{ .sub_path = "package/assets/more/word.txt", .data = "word" });
    try tmp.dir.symLink(io, "../../assets/table.bin", "package/src/data/table.bin", .{});
    try tmp.dir.symLink(io, "../../assets", "package/src/data/assets", .{ .is_directory = true });
    // One to a directory that holds it, one back to where a followed link was, one to nothing.
    try tmp.dir.symLink(io, "..", "package/src/data/up", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../src/data", "package/assets/back", .{ .is_directory = true });
    try tmp.dir.symLink(io, "gone.bin", "package/src/data/nothing", .{});
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var said: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .held = &said };
    const out = try std.Io.Dir.path.join(a, &.{ root, "out" });
    try writeTree(&c, try std.Io.Dir.path.join(a, &.{ root, "package" }), root, out, &.{"src/root.zig"});
    try std.testing.expectEqualStrings("table", try tmp.dir.readFileAlloc(io, "out/src/data/table.bin", a, .unlimited));
    try std.testing.expectEqualStrings("word", try tmp.dir.readFileAlloc(io, "out/src/data/assets/more/word.txt", a, .unlimited));
    for ([_][]const u8{ "src/data/up", "src/data/assets/back", "src/data/nothing" }) |left| {
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, try std.Io.Dir.path.join(a, &.{ "out", left }), .{}));
        const named = try a.print("instrument: {s} is left out: ", .{left});
        try std.testing.expect(std.mem.find(u8, said.written(), named) != null);
    }
}

test "each arm is counted where it starts, a body's lines by their runs, and no test's or type function's" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = try instrumentedForTests(arena.allocator(), probe);
    // if's then (a block) and else; two prongs; the while's body; the for's; orelse's and
    // catch's right; the value if's two arms; errdefer's expression.
    const want = [_][2]u32{ .{ 4, 17 }, .{ 6, 12 }, .{ 8, 14 }, .{ 9, 17 }, .{ 11, 19 }, .{ 12, 20 }, .{ 15, 19 }, .{ 16, 18 }, .{ 17, 27 }, .{ 17, 44 }, .{ 18, 14 } };
    var arms: [want.len][2]u32 = undefined;
    try std.testing.expectEqual(want.len, got.arms.len);
    for (got.arms, &arms) |arm, *at| at.* = .{ arm.line, arm.column };
    try std.testing.expectEqualSlices([2]u32, &want, &arms);
    // Every line of probe's body holds a counter; its signature, the type function and the
    // test hold none.
    var counted: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (got.lines) |line| try counted.put(std.testing.allocator, line.line, {});
    defer counted.deinit(std.testing.allocator);
    for (3..20) |line| if (line != 10 and line != 14) {
        if (!counted.contains(@intCast(line))) std.debug.print("line {d} holds no counter\n{s}\n", .{ line, got.bytes });
        try std.testing.expect(counted.contains(@intCast(line)));
    };
    for ([_]u32{ 1, 2, 10, 14, 20, 21, 22, 23, 24, 25, 26 }) |line| try std.testing.expect(!counted.contains(line));
}

test "a statement's arm takes its `;` into the block it is wrapped in, an arm's value is its block's" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = try instrumentedForTests(arena.allocator(),
        \\fn f(c: bool) u8 {
        \\    if (c) g() else if (!c) g();
        \\    defer if (c) g();
        \\    return if (c) 1 else h() catch unreachable;
        \\}
    );
    // The arms are numbered first, in the order they start, then each block's runs.
    const want = comptime "fn f(c: bool) u8 {\n" ++
        "    " ++ hitForTests(7) ++ "if (c) { " ++ hitForTests(0) ++ "g(); } else if (!c) { " ++ hitForTests(1) ++ "g(); }\n" ++
        "    " ++ hitForTests(8) ++ "defer { " ++ hitForTests(2) ++ "if (c) { " ++ hitForTests(3) ++ "g(); } }\n" ++
        "    " ++ hitForTests(9) ++ "return if (c) pfcov_1: { " ++ hitForTests(4) ++ "break :pfcov_1 1; } else pfcov_2: { " ++
        hitForTests(5) ++ "break :pfcov_2 h() catch { " ++ hitForTests(6) ++ "unreachable; }; };\n}";
    try std.testing.expectEqualStrings(want, got.bytes);
}

test "an arm that never gives a value is one Zig lowers, instrumented, in parentheses or after `nosuspend` too" {
    for ([_][]const u8{
        "return error.Missing",             "(return error.Missing)",
        "((return error.Missing))",         "(unreachable)",
        "(@panic(\"missing\"))",            "nosuspend return error.Missing",
        "nosuspend (return error.Missing)", "(nosuspend unreachable)",
    }) |form| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const got = try instrumentedForTests(a, try a.print(
            \\fn f(o: ?u32, e: anyerror!u32, c: bool) !u32 {{
            \\    const x = o orelse {s};
            \\    const y = e catch {s};
            \\    const z = if (c) x else {s};
            \\    return switch (z) {{
            \\        0 => {s},
            \\        else => y,
            \\    }};
            \\}}
        , .{ form, form, form, form }));
        var lowered = try File.init(std.testing.allocator, got.bytes, .{});
        defer lowered.deinit();
        if (lowered.status != .parsed) std.debug.print("{t}, instrumented:\n{s}\n", .{ lowered.status, got.bytes });
        try std.testing.expectEqual(.parsed, lowered.status);
    }
}

test "no counter stands where Zig evaluates at compile time by syntax, whatever the syntax, and each does beside it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = try instrumentedForTests(arena.allocator(),
        \\fn g() void {}
        \\fn f(comptime c: bool, x: u8) u8 {
        \\    comptime {
        \\        if (c) g() else g();
        \\        g();
        \\    }
        \\    const bytes: [if (c) 2 else 4]u8 align(if (c) 8 else 4) = @splat(x);
        \\    asm volatile ("" ++ (if (c) "" else ""));
        \\    const S = struct {
        \\        n: if (c) u8 else u16 = if (c) 1 else 2,
        \\        fn m(y: ?u8) u8 {
        \\            return y orelse 3;
        \\        }
        \\    };
        \\    return switch (x) {
        \\        if (c) 1 else 2 => bytes[0],
        \\        else => comptime if (c) 5 else S.m(null),
        \\    };
        \\}
    );
    // The method's `orelse` and the run-time switch's two prongs alone.
    const want = [_][2]u32{ .{ 12, 29 }, .{ 16, 28 }, .{ 17, 17 } };
    var arms: [want.len][2]u32 = undefined;
    if (got.arms.len != want.len) std.debug.print("{s}\n", .{got.bytes});
    try std.testing.expectEqual(want.len, got.arms.len);
    for (got.arms, &arms) |arm, *at| at.* = .{ arm.line, arm.column };
    try std.testing.expectEqualSlices([2]u32, &want, &arms);
    // Every counter left is one AstGen takes: the file lowers.
    var lowered = try File.init(std.testing.allocator, got.bytes, .{});
    defer lowered.deinit();
    try std.testing.expectEqual(.parsed, lowered.status);
}

test "instrumented, a file is one Zig takes wherever its source is, whatever form an arm has and wherever it stands" {
    // A place for an arm, at `@`, in a function's body, and what may stand there.
    const places = [_][]const u8{
        "if (c) @;",                                 "if (c) @",
        "if (c) @ else f();",                        "if (c) f() else @;",
        "if (c) f() else @",                         "if (c) f() else if (!c) @;",
        "while (c) @;",                              "while (c) @",
        "while (c) : (x += 1) f() else @;",          "for (0..2) |_| @;",
        "for (0..2) |_| @",                          "for (0..2) |_| f() else @;",
        "defer @;",                                  "defer @",
        "errdefer @;",                               "switch (x) { 0 => @, else => {} }",
        "if (c) if (!c) @;",                         "if (c) while (c) @;",
        "_ = if (c) @ else @;",                      "_ = while (c) @;",
        "const z = while (true) @; _ = z;",          "const z = while (c) @ else 1; _ = z;",
        "const z = for (0..2) |_| @ else 1; _ = z;", "_ = switch (x) { 0 => @, else => {} };",
        "_ = o orelse @;",                           "_ = e catch @;",
        "return while (c) @;",                       "_ = if (c) while (c) @ else {};",
        "nosuspend if (c) @;",                       "f2(while (c) @);",
    };
    const arm_forms = [_][]const u8{
        "f()",                                                 "x = 1",
        "return",                                              "break",
        "break 1",                                             "{}",
        "{ f(); }",                                            "blk: { break :blk; }",
        "blk: { break :blk e; } catch {}",                     "if (c) f()",
        "if (c) f() else f()",                                 "if (c) {} else {}",
        "if (c) f() else if (!c) f()",                         "while (c) f()",
        "while (c) {}",                                        "lp: while (c) break :lp",
        "inline for (0..2) |_| f()",                           "while (c) f() else f()",
        "switch (x) { else => f() }",                          "switch (x) { else => e } catch {}",
        "switch (x) { else => S{} }.m()",                      "sw: switch (x) { 0 => continue :sw 1, else => e } catch {}",
        "switch (x) { else => &x }.* = 1",                     "comptime {}",
        "comptime f()",                                        "comptime if (c) {} else {}",
        "nosuspend {}",                                        "nosuspend f()",
        "nosuspend switch (x) { else => e } catch {}",         "o orelse return",
        "break e catch |err| switch (err) { else => return }", "\\\\a\n",
        "g(\n\\\\a\n)",                                        "(switch (x) { else => e }) catch {}",
    };
    var taken: usize = 0;
    var wrong: usize = 0;
    for (places) |place| for (arm_forms) |form| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try std.mem.replaceOwned(u8, a, place, "@", form);
        const source = try a.printSentinel("fn probe(c: bool) !void {{\n{s}\n}}\n", .{body}, 0);
        const tree = try Ast.parse(a, source, .{});
        if (tree.errors.len != 0) continue;
        taken += 1;
        var project = try glint.Project.init(a, &.{.{ .name = "probe.zig", .bytes = source }}, &.{}, .{ .lowering = false, .io = std.testing.io });
        const got = try instrument(a, project.at(try project.fileAt(0)).file, 0);
        const instrumented = try Ast.parse(a, try a.dupeSentinel(u8, got.bytes, 0), .{});
        if (instrumented.errors.len == 0) continue;
        wrong += 1;
        std.debug.print("{t}, instrumented from `{s}`:\n{s}\n", .{ instrumented.errors[0].tag, body, got.bytes });
    };
    try std.testing.expectEqual(0, wrong);
    // Most of them are Zig: a form or a place mistyped would hold nothing.
    try std.testing.expect(taken > places.len * arm_forms.len / 2);
}

fn hitForTests(comptime counter: u32) []const u8 {
    return std.fmt.comptimePrint("if (!" ++ sets ++ "{d}], 1, .monotonic); ", .{counter});
}
