//! The values of the package's options that a compile of their own proves: each value of each
//! boolean and enum option once, or, where the package gives a depth (`option_values` in
//! `ci/workflow.json`), builds that hold every value of that many options together. One spelling
//! names a build in the lock, the plan and the logs: `name=value`, and `one=value,other=value`
//! where it gives several.
const std = @import("std");
const src = @import("source.zig");

/// The key of `ci/workflow.json`.
pub const key = "option_values";

/// The most options whose values are held together: the builds grow with every one, and few faults
/// need more than three options to show.
pub const deepest = 4;

/// What an `InvalidOptionValues` says, for the caller to name with the file.
pub var problem: []const u8 = "";

/// An option the build declares: a boolean, an enum and its tags, or another kind, which has no
/// values to name.
pub const Declared = struct {
    name: []const u8,
    kind: union(enum) { flag, choice: []const []const u8, other },
};

/// The option and the value of a build's name, or the option alone where `value` is null.
const Term = struct { name: []const u8, value: ?[]const u8 };

/// What the package asks: how many options' values are held together, and what no build of
/// these gives.
pub const Asked = struct {
    depth: usize = 1,
    exclude: []const Excluded = &.{},

    /// Values no build gives together; a value alone, which none gives; or an option alone, which
    /// every build leaves at its default.
    pub const Excluded = struct { spelled: []const u8, terms: []const Term };

    pub fn read(a: std.mem.Allocator, config: src.Value) error{ OutOfMemory, InvalidOptionValues }!Asked {
        const value = src.get(config, key);
        if (value == .null_value) return .{};
        if (value != .object) return refuse(a, "an object of `depth` and `exclude`", .{});
        var asked: Asked = .{};
        for (value.object) |member| {
            if (std.mem.eql(u8, member.key, "depth")) {
                const depth = src.integer(member.value) orelse 0;
                if (depth < 1 or depth > deepest) return refuse(a, "`depth` is how many options' values are compiled together, from 1 (each value alone) to {d}", .{deepest});
                asked.depth = @intCast(depth);
            } else if (std.mem.eql(u8, member.key, "exclude")) {
                asked.exclude = try excluded(a, member.value);
            } else return refuse(a, "`{s}` is not a key of it, which holds `depth` and `exclude`", .{member.key});
        }
        for (asked.exclude) |each| if (each.terms.len > 1 and asked.depth == 1) return refuse(a, "`exclude` holds `{s}`, and no build gives several options a value without a `depth` from 2", .{each.spelled});
        return asked;
    }

    fn excluded(a: std.mem.Allocator, value: src.Value) error{ OutOfMemory, InvalidOptionValues }![]const Excluded {
        if (value != .object) return refuse(a, "`exclude` is an object of values, `name=value` or `one=value,other=value`, each with the reason no build gives them", .{});
        const all = try a.alloc(Excluded, value.object.len);
        for (value.object, all) |member, *each| {
            if (member.value != .string or std.mem.trim(u8, member.value.string, " ").len == 0) return refuse(a, "`exclude`: `{s}` says no reason", .{member.key});
            var terms: std.ArrayList(Term) = .empty;
            var words = std.mem.splitScalar(u8, member.key, ',');
            while (words.next()) |word| {
                const equals = std.mem.findScalar(u8, word, '=');
                const term: Term = .{ .name = word[0 .. equals orelse word.len], .value = if (equals) |at| word[at + 1 ..] else null };
                for (terms.items) |before| if (std.mem.eql(u8, before.name, term.name)) return refuse(a, "`exclude`: `{s}` names `{s}` twice, which no build gives two values", .{ member.key, term.name });
                try terms.append(a, term);
            }
            for (terms.items) |term| if (term.value == null and terms.items.len > 1) return refuse(a, "`exclude`: `{s}` gives `{s}` no value; an option is left out alone, by its name", .{ member.key, term.name });
            each.* = .{ .spelled = member.key, .terms = terms.items };
        }
        return all;
    }
};

fn refuse(a: std.mem.Allocator, comptime format: []const u8, given: anytype) error{ OutOfMemory, InvalidOptionValues } {
    problem = a.print(key ++ ": " ++ format, given) catch return error.OutOfMemory;
    return error.InvalidOptionValues;
}

/// An option with the values that are compiled.
const Option = struct { name: []const u8, values: []const []const u8 };
/// An option, by its place, and one of its values.
const Pick = struct { option: usize, value: usize };

/// The name of each build that proves the options' values: what `zig build check` compiles of the
/// package's options beside its configurations. preflight's own options (`ci-`) and `optimize` are
/// not the package's. At depth 1, each value once, but for those a configuration of `config` gives
/// already. From 2, the fewest builds a greedy choice finds that hold every value of each `depth`
/// options together, each build giving every option a value: far fewer than the values' product.
/// The build's default is not known here; a build that is it comes from the cache.
///
/// `a` is an arena.
pub fn builds(a: std.mem.Allocator, declared: []const Declared, config: src.Value) (error{ OutOfMemory, InvalidOptionValues } || src.TypeError)![]const []const u8 {
    const asked: Asked = try .read(a, config);
    for (asked.exclude) |each| for (each.terms) |term| if (!declares(declared, term)) return refuse(a, "`exclude` holds `{s}`, and the build declares no such option or value", .{each.spelled});
    var options: std.ArrayList(Option) = .empty;
    for (declared) |option| {
        if (std.mem.startsWith(u8, option.name, "ci-") or std.mem.eql(u8, option.name, "optimize")) continue;
        const all: []const []const u8 = switch (option.kind) {
            .flag => &.{ "true", "false" },
            .choice => |tags| tags,
            .other => continue,
        };
        var values: std.ArrayList([]const u8) = .empty;
        for (all) |value| {
            for (asked.exclude) |each| {
                if (each.terms.len == 1 and std.mem.eql(u8, each.terms[0].name, option.name) and std.mem.eql(u8, each.terms[0].value orelse value, value)) break;
            } else try values.append(a, value);
        }
        if (values.items.len != 0) try options.append(a, .{ .name = option.name, .values = values.items });
    }
    var cover: Cover = .{ .a = a, .options = options.items, .apart = try apart(a, options.items, asked.exclude) };
    // A package with fewer options than the depth has all of them together.
    try cover.wants(config, @min(asked.depth, options.items.len));
    var names: std.ArrayList([]const u8) = .empty;
    if (asked.depth == 1) {
        for (cover.wanted.items) |picks| try names.append(a, try spelled(a, options.items, picks));
        return names.items;
    }
    while (cover.next()) |picks| {
        const row = try a.alloc(?usize, options.items.len);
        @memset(row, null);
        for (picks) |pick| row[pick.option] = pick.value;
        if (!try cover.fill(row, 0)) return refuse(a, "`exclude` leaves `{s}` no value of another option to be compiled with: exclude it too", .{try spelled(a, options.items, picks)});
        const full = try a.alloc(Pick, row.len);
        for (row, full, 0..) |value, *pick, option| pick.* = .{ .option = option, .value = value.? }; // safe: `fill` gives every option a value
        cover.took(row);
        try names.append(a, try spelled(a, options.items, full));
    }
    return names.items;
}

/// The arguments that give a build named `name` its values, `-D<name>=<value>` each.
pub fn arguments(a: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    var words = std.mem.splitScalar(u8, name, ',');
    while (words.next()) |word| try all.append(a, try std.mem.concat(a, u8, &.{ "-D", word }));
    return all.items;
}

fn declares(declared: []const Declared, term: Term) bool {
    const option = for (declared) |each| {
        if (std.mem.eql(u8, each.name, term.name)) break each;
    } else return false;
    const value = term.value orelse return option.kind != .other;
    const all: []const []const u8 = switch (option.kind) {
        .flag => &.{ "true", "false" },
        .choice => |tags| tags,
        .other => return false,
    };
    for (all) |each| if (std.mem.eql(u8, each, value)) return true;
    return false;
}

/// The sets of `exclude` of several values, by place; one that holds a value no build gives is met
/// by none.
fn apart(a: std.mem.Allocator, options: []const Option, exclude: []const Asked.Excluded) error{OutOfMemory}![]const []const Pick {
    var all: std.ArrayList([]const Pick) = .empty;
    next: for (exclude) |each| {
        if (each.terms.len < 2) continue;
        const picks = try a.alloc(Pick, each.terms.len);
        for (each.terms, picks) |term, *pick| pick.* = place(options, term) orelse continue :next;
        try all.append(a, picks);
    }
    return all.items;
}

fn place(options: []const Option, term: Term) ?Pick {
    for (options, 0..) |option, at| {
        if (!std.mem.eql(u8, option.name, term.name)) continue;
        for (option.values, 0..) |value, of| if (std.mem.eql(u8, value, term.value.?)) return .{ .option = at, .value = of }; // safe: `Asked.excluded` holds a value to each term of several
    }
    return null;
}

fn spelled(a: std.mem.Allocator, options: []const Option, picks: []const Pick) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (picks, 0..) |pick, at| {
        if (at != 0) try out.append(a, ',');
        try out.print(a, "{s}={s}", .{ options[pick.option].name, options[pick.option].values[pick.value] });
    }
    return out.items;
}

/// The values still to be compiled together, and the builds chosen to hold them.
const Cover = struct {
    a: std.mem.Allocator,
    options: []const Option,
    apart: []const []const Pick,
    /// Each set of `depth` values no build holds yet, in the options' order.
    wanted: std.ArrayList([]const Pick) = .empty,

    /// Wants every set of `depth` values of different options, but for those a build of `config`
    /// gives already and those kept apart.
    fn wants(cover: *Cover, config: src.Value, depth: usize) (error{OutOfMemory} || src.TypeError)!void {
        if (depth == 0) return;
        const picks = try cover.a.alloc(Pick, depth);
        try cover.choose(config, picks, 0);
    }

    fn choose(cover: *Cover, config: src.Value, picks: []Pick, at: usize) (error{OutOfMemory} || src.TypeError)!void {
        if (at == picks.len) {
            const row = try cover.a.alloc(?usize, cover.options.len);
            defer cover.a.free(row);
            @memset(row, null);
            for (picks) |pick| row[pick.option] = pick.value;
            if (cover.keptApart(row) or try configured(config, cover.options, picks)) return;
            return cover.wanted.append(cover.a, try cover.a.dupe(Pick, picks));
        }
        const first = if (at == 0) 0 else picks[at - 1].option + 1;
        for (first..cover.options.len) |option| for (0..cover.options[option].values.len) |value| {
            picks[at] = .{ .option = option, .value = value };
            try cover.choose(config, picks, at + 1);
        };
    }

    fn next(cover: *const Cover) ?[]const Pick {
        return if (cover.wanted.items.len == 0) null else cover.wanted.items[0];
    }

    /// Gives each option of `row` from `from` on that has none the value that holds the most sets
    /// still wanted, the first of those on a tie, and another where that one cannot stand with the
    /// rest. False where no values can.
    fn fill(cover: *const Cover, row: []?usize, from: usize) error{OutOfMemory}!bool {
        const option = for (from..row.len) |at| {
            if (row[at] == null) break at;
        } else return !cover.keptApart(row);
        const Choice = struct {
            value: usize,
            holds: usize,
            fn before(_: void, x: @This(), y: @This()) bool {
                return if (x.holds == y.holds) x.value < y.value else x.holds > y.holds;
            }
        };
        const choices = try cover.a.alloc(Choice, cover.options[option].values.len);
        for (choices, 0..) |*choice, value| {
            row[option] = value;
            choice.* = .{ .value = value, .holds = cover.held(row) };
        }
        std.mem.sort(Choice, choices, {}, Choice.before);
        for (choices) |choice| {
            row[option] = choice.value;
            if (!cover.keptApart(row) and try cover.fill(row, option + 1)) return true;
        }
        row[option] = null;
        return false;
    }

    fn held(cover: *const Cover, row: []const ?usize) usize {
        var count: usize = 0;
        for (cover.wanted.items) |picks| count += @intFromBool(holds(row, picks));
        return count;
    }

    fn keptApart(cover: *const Cover, row: []const ?usize) bool {
        for (cover.apart) |picks| if (holds(row, picks)) return true;
        return false;
    }

    /// Drops the sets `row` holds.
    fn took(cover: *Cover, row: []const ?usize) void {
        var kept: usize = 0;
        for (cover.wanted.items) |picks| if (!holds(row, picks)) {
            cover.wanted.items[kept] = picks;
            kept += 1;
        };
        cover.wanted.shrinkRetainingCapacity(kept);
    }

    fn holds(row: []const ?usize, picks: []const Pick) bool {
        for (picks) |pick| if (row[pick.option] != pick.value) return false;
        return true;
    }
};

/// Whether a build of `config` gives every value of `picks` already: every job's `build_args`, a
/// configuration, or the two together.
fn configured(config: src.Value, options: []const Option, picks: []const Pick) src.TypeError!bool {
    const configurations = try src.items(src.get(config, "configurations"));
    // The build that is none of them has the `build_args` alone.
    for (0..configurations.len + 1) |at| {
        const given: src.Value = if (at == configurations.len) .null_value else src.get(configurations[at], "options");
        for (picks) |pick| {
            const name = options[pick.option].name;
            const value = options[pick.option].values[pick.value];
            if (!try everywhere(config, name, value) and !gives(given, name, value)) break;
        } else return true;
    }
    return false;
}

fn gives(given: src.Value, name: []const u8, value: []const u8) bool {
    return switch (src.get(given, name)) {
        .boolean => |flag| std.mem.eql(u8, if (flag) "true" else "false", value),
        .string => |text| std.mem.eql(u8, text, value),
        else => false,
    };
}

fn everywhere(config: src.Value, name: []const u8, value: []const u8) src.TypeError!bool {
    for (try src.items(src.get(config, "build_args"))) |arg| {
        const given = std.mem.cutPrefix(u8, try src.string(arg, ""), "-D") orelse continue;
        const equals = std.mem.findScalar(u8, given, '=') orelse continue;
        if (std.mem.eql(u8, given[0..equals], name) and std.mem.eql(u8, given[equals + 1 ..], value)) return true;
    }
    return false;
}

fn expectBuilds(want: []const []const u8, declared: []const Declared, config: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try builds(a, declared, try src.parseValue(a, config));
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |each, is| try std.testing.expectEqualStrings(each, is);
}

test "each value of each boolean and enum option of the package's, less those a configuration gives it" {
    const declared = [_]Declared{
        .{ .name = "http", .kind = .flag },
        .{ .name = "mode", .kind = .{ .choice = &.{ "fast", "small", "broken" } } },
        .{ .name = "test-filter", .kind = .other },
        .{ .name = "ci-lint", .kind = .flag },
        .{ .name = "optimize", .kind = .{ .choice = &.{ "Debug", "ReleaseSafe" } } },
    };
    try expectBuilds(&.{ "http=true", "http=false", "mode=fast", "mode=small", "mode=broken" }, &declared, "{}");
    // Every job's `build_args` compiles its value already.
    try expectBuilds(&.{ "http=true", "mode=fast", "mode=small", "mode=broken" }, &declared, "{\"build_args\": [\"-Dhttp=false\"]}");
    try expectBuilds(&.{ "mode=fast", "mode=broken" }, &declared, "{\"configurations\": [{\"name\": \"default\", \"options\": {\"http\": true}}, {\"name\": \"small\", \"options\": {\"http\": false, \"mode\": \"small\"}}]}");
    // A value left out, and an option.
    try expectBuilds(&.{ "http=true", "http=false", "mode=fast", "mode=small" }, &declared, "{\"option_values\": {\"exclude\": {\"mode=broken\": \"fails by design\"}}}");
    try expectBuilds(&.{ "http=true", "http=false" }, &declared, "{\"option_values\": {\"exclude\": {\"mode\": \"the docs' alone\"}}}");
}

test "from a depth of 2 the builds hold every value of that many options together, each with a value for every option, in far fewer than the product" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const declared = [_]Declared{
        .{ .name = "http", .kind = .flag },
        .{ .name = "tls", .kind = .flag },
        .{ .name = "mode", .kind = .{ .choice = &.{ "fast", "small", "plain" } } },
        .{ .name = "logs", .kind = .flag },
        .{ .name = "name", .kind = .other },
    };
    // The product is 24 builds, and each value alone 9.
    for ([_]struct { depth: usize, most: usize }{ .{ .depth = 2, .most = 8 }, .{ .depth = 3, .most = 16 }, .{ .depth = 4, .most = 24 } }) |each| {
        const got = try builds(a, &declared, try src.parseValue(a, try a.print("{{\"option_values\": {{\"depth\": {d}}}}}", .{each.depth})));
        try std.testing.expect(got.len <= each.most);
        for (got) |name| for ([_][]const u8{ "http=", "tls=", "mode=", "logs=" }) |option| try std.testing.expectEqual(1, std.mem.count(u8, name, option));
        const values = [_][]const []const u8{ &.{ "http=true", "http=false" }, &.{ "tls=true", "tls=false" }, &.{ "mode=fast", "mode=small", "mode=plain" }, &.{ "logs=true", "logs=false" } };
        for (values, 0..) |first, at| for (values[at + 1 ..]) |second| for (first) |one| for (second) |other| {
            for (got) |name| {
                if (std.mem.find(u8, name, one) != null and std.mem.find(u8, name, other) != null) break;
            } else return error.TestPairUnbuilt;
        };
    }
    // Three pairs of a configuration's own are its compile's already.
    try expectBuilds(&.{ "http=true,tls=false", "http=false,tls=true", "http=false,tls=false" }, declared[0..2], "{\"configurations\": [{\"name\": \"both\", \"options\": {\"http\": true, \"tls\": true}}], \"option_values\": {\"depth\": 2}}");
    // A package with one option has its values, whatever the depth, and one with none has no build.
    try expectBuilds(&.{ "http=true", "http=false" }, declared[0..1], "{\"option_values\": {\"depth\": 3}}");
    try expectBuilds(&.{}, declared[4..], "{\"option_values\": {\"depth\": 2}}");
}

test "values kept apart stand in no build, and every other two still do" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const declared = [_]Declared{ .{ .name = "http", .kind = .flag }, .{ .name = "tls", .kind = .flag }, .{ .name = "logs", .kind = .flag } };
    const got = try builds(a, &declared, try src.parseValue(a, "{\"option_values\": {\"depth\": 2, \"exclude\": {\"http=false,tls=true\": \"TLS is HTTP's\"}}}"));
    for (got) |name| try std.testing.expect(std.mem.find(u8, name, "http=false,tls=true") == null);
    for ([_][2][]const u8{ .{ "http=false", "logs=true" }, .{ "http=false", "logs=false" }, .{ "tls=true", "logs=true" }, .{ "tls=true", "logs=false" }, .{ "http=true", "tls=true" }, .{ "http=false", "tls=false" } }) |pair| {
        for (got) |name| {
            if (std.mem.find(u8, name, pair[0]) != null and std.mem.find(u8, name, pair[1]) != null) break;
        } else return error.TestPairUnbuilt;
    }
    const given = try arguments(a, "http=false,tls=true");
    try std.testing.expectEqual(2, given.len);
    try std.testing.expectEqualStrings("-Dhttp=false", given[0]);
    try std.testing.expectEqualStrings("-Dtls=true", given[1]);
}

test "an option_values that says nothing the build can do is refused by what is wrong in it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const declared = [_]Declared{ .{ .name = "http", .kind = .flag }, .{ .name = "tls", .kind = .flag }, .{ .name = "logs", .kind = .flag }, .{ .name = "name", .kind = .other } };
    for ([_][2][]const u8{
        .{ "3", "an object of `depth` and `exclude`" },
        .{ "{\"deep\": 2}", "`deep` is not a key of it" },
        .{ "{\"depth\": 0}", "from 1 (each value alone) to 4" },
        .{ "{\"depth\": 5}", "from 1 (each value alone) to 4" },
        .{ "{\"exclude\": [\"http\"]}", "`exclude` is an object of values" },
        .{ "{\"exclude\": {\"http=true\": \" \"}}", "`http=true` says no reason" },
        .{ "{\"exclude\": {\"http=true,tls=true\": \"r\"}}", "without a `depth` from 2" },
        .{ "{\"depth\": 2, \"exclude\": {\"http=true,http=false\": \"r\"}}", "names `http` twice" },
        .{ "{\"depth\": 2, \"exclude\": {\"http,tls=true\": \"r\"}}", "gives `http` no value" },
        .{ "{\"exclude\": {\"https=true\": \"r\"}}", "`https=true`, and the build declares no such option or value" },
        .{ "{\"exclude\": {\"http=yes\": \"r\"}}", "`http=yes`, and the build declares no such option or value" },
        .{ "{\"exclude\": {\"name\": \"r\"}}", "`name`, and the build declares no such option or value" },
        // tls=true stands with no value of http.
        .{ "{\"depth\": 2, \"exclude\": {\"http=true,tls=true\": \"r\", \"http=false,tls=true\": \"r\"}}", "`tls=true,logs=true` no value of another option" },
    }) |case| {
        try std.testing.expectError(error.InvalidOptionValues, builds(a, &declared, try src.parseValue(a, try a.print("{{\"option_values\": {s}}}", .{case[0]}))));
        if (std.mem.find(u8, problem, case[1]) == null) {
            std.debug.print("expected {s} to say:\n{s}\nand it says:\n{s}\n", .{ case[0], case[1], problem });
            return error.TestUnexpectedResult;
        }
    }
}
