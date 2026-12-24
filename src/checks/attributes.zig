//! The repository's `.gitattributes`, which `generate` writes beside the caller and the lint and
//! the gate hold to it, as they hold the caller: every text file LF on every system, so no
//! checkout writes CRLF into a file a test reads byte for byte (datapad's spec texts on Windows,
//! its first ci run); the files the package holds as bytes, from `binary` in
//! `ci/preflight.json`; and CHANGELOG.md merged as a union, so two changes that add entries under
//! one group both keep them. Nothing but `generate` writes it.
const std = @import("std");

/// The file's path, from the repository's top.
pub const path = ".gitattributes";

/// A package's patterns of files held as bytes, its `binary` (gitattributes patterns from its
/// directory), and that directory from the repository's top ("." at the top).
pub const Held = struct {
    directory: []const u8,
    binary: []const []const u8,

    /// Where the package declares them, from the repository's top.
    pub fn declared(a: std.mem.Allocator, directory: []const u8) ![]const u8 {
        return if (std.mem.eql(u8, directory, ".")) "ci/preflight.json" else try a.print("{s}/ci/preflight.json", .{directory});
    }
};

/// How a file `render` made begins.
const made_by = "# Made by preflight's `generate`";

/// The file for `packages`, each package of the repository with a caller, in the order given: a
/// repository has one, whichever of its packages makes it. A pattern the file could not hold as
/// one is refused (`error.InvalidBinary`, `problem` set to where it is and why).
pub fn render(a: std.mem.Allocator, packages: []const Held, problem: *[]const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll(made_by ++
        \\, which the lint and the gate hold this file to: the files
        \\# held as bytes are `binary` in ci/preflight.json.
        \\
        \\# Everything this repository holds is LF on every system, so no diff and no gate reads
        \\# a line ending as a change, and no checkout writes CRLF into a file a test reads.
        \\* text=auto eol=lf
        \\
    );
    for (packages) |package| {
        if (package.binary.len != 0) break;
    } else {
        return ended(&out);
    }
    try w.writeAll("\n# The files the package holds as bytes, read exactly as they are.\n");
    for (packages) |package| for (package.binary) |pattern| {
        const directory = package.directory;
        if (refusal(pattern)) |why| {
            problem.* = try a.print("{s}: refused: binary: `{s}`: {s}", .{ try Held.declared(a, directory), pattern, why });
            return error.InvalidBinary;
        }
        // Git reads a pattern that holds a `/` from the file's directory, and one that holds
        // none at any depth below it: what the package wrote keeps its reading from its own.
        const relative = std.mem.trimStart(u8, pattern, "/");
        const anchored = std.mem.findScalar(u8, std.mem.trimEnd(u8, pattern, "/"), '/') != null;
        const deep = std.mem.findScalar(u8, std.mem.trimEnd(u8, relative, "/"), '/') != null;
        if (std.mem.eql(u8, directory, ".")) {
            try w.print("{s}{s} binary\n", .{ if (anchored and !deep) "/" else "", relative });
            continue;
        }
        // Git ends a pattern at a space, unless it is quoted.
        const quote = if (std.mem.findAny(u8, directory, " \t") != null) "\"" else "";
        try w.print("{s}{s}/{s}{s}{s} binary\n", .{ quote, directory, if (anchored) "" else "**/", relative, quote });
    };
    return ended(&out);
}

/// The rules `old` holds and `wanted`, the file made in its place, does not, joined by commas:
/// what a package wrote before it had preflight. Null where there are none, or `old` is one
/// `render` made, whose rules are its own to take back.
pub fn dropped(a: std.mem.Allocator, old: []const u8, wanted: []const u8) !?[]const u8 {
    if (std.mem.startsWith(u8, old, made_by)) return null;
    var kept: std.array_hash_map.String(void) = .empty;
    var made = std.mem.tokenizeAny(u8, wanted, "\r\n");
    while (made.next()) |line| try kept.put(a, try spaced(a, line), {});
    var rules: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, old, "\r\n");
    while (lines.next()) |line| {
        const rule = try spaced(a, line);
        if (rule.len == 0 or rule[0] == '#' or kept.contains(rule)) continue;
        try rules.append(a, try a.print("`{s}`", .{rule}));
    }
    return if (rules.items.len == 0) null else try std.mem.join(a, ", ", rules.items);
}

/// `line` with one space where it holds any whitespace, and none at its ends.
fn spaced(a: std.mem.Allocator, line: []const u8) ![]const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.tokenizeAny(u8, line, " \t");
    while (parts.next()) |part| try words.append(a, part);
    return std.mem.join(a, " ", words.items);
}

/// `out`, the file up to its patterns, ended by CHANGELOG.md's merge.
fn ended(out: *std.Io.Writer.Allocating) ![]const u8 {
    try out.writer.writeAll(
        \\
        \\# Two changes that add lines under one group of CHANGELOG.md both keep them, with no
        \\# conflict to resolve; `bay release` orders the section.
        \\CHANGELOG.md merge=union
        \\
    );
    return out.written();
}

/// Why `pattern` cannot be one line's pattern of the file, or null: it would be empty, read as
/// a comment or a negation, split at a space, or name a path from outside the package.
fn refusal(pattern: []const u8) ?[]const u8 {
    if (std.mem.trim(u8, pattern, "/").len == 0) return "names no file";
    if (pattern[pattern.len - 1] == '/') return "ends in `/`, which matches no file: `/**` is all a directory holds";
    if (pattern[0] == '#') return "would be a comment";
    if (pattern[0] == '!') return "a negative pattern is not allowed in .gitattributes";
    for (pattern) |byte| switch (byte) {
        ' ', '\t', '\r', '\n' => return "holds whitespace, which ends a pattern",
        '\\' => return "holds `\\`: a pattern separates its directories with `/`",
        else => {},
    };
    var parts = std.mem.splitScalar(u8, pattern, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return "leaves the package's directory";
    return null;
}

test "the file holds LF for everything, the package's bytes and CHANGELOG.md's union merge, in that order" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: []const u8 = "";
    const text = try render(a, &.{.{ .directory = ".", .binary = &.{ "src/zone/tzdb.bin", "/testdata/zoneinfo/**" } }}, &problem);
    const eol = std.mem.find(u8, text, "\n* text=auto eol=lf\n").?;
    const bytes = std.mem.find(u8, text, "\nsrc/zone/tzdb.bin binary\ntestdata/zoneinfo/** binary\n").?;
    const changelog = std.mem.find(u8, text, "\nCHANGELOG.md merge=union\n").?;
    // A later line wins in .gitattributes: the bytes' after the line-ending rule.
    try std.testing.expect(eol < bytes and bytes < changelog);
    try std.testing.expect(std.mem.endsWith(u8, text, "CHANGELOG.md merge=union\n"));
    // None declared: no section for them; a package below the top has its patterns from there.
    try std.testing.expect(std.mem.find(u8, try render(a, &.{.{ .directory = ".", .binary = &.{} }}, &problem), "binary\n") == null);
    try std.testing.expect(std.mem.find(u8, try render(a, &.{.{ .directory = "sample", .binary = &.{"data/*.bin"} }}, &problem), "\nsample/data/*.bin binary\n") != null);
}

test "the rules of a file the package wrote are named where the one made lacks them, and none of one made before" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: []const u8 = "";
    const wanted = try render(a, &.{.{ .directory = ".", .binary = &.{"*.png"} }}, &problem);
    try std.testing.expectEqualStrings("`*.psd filter=lfs -text`, `*.sh eol=lf`", (try dropped(a, "# ours\n*  text=auto\teol=lf\r\n*.psd filter=lfs -text\n\n*.png binary\n*.sh eol=lf\n", wanted)).?);
    try std.testing.expectEqual(null, try dropped(a, "# ours\n*.png binary\n", wanted));
    try std.testing.expectEqual(null, try dropped(a, try render(a, &.{.{ .directory = ".", .binary = &.{"old/**"} }}, &problem), wanted));
}

test "the file holds the patterns of every package of the repository, each from its own directory, in the order given" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var problem: []const u8 = "";
    const text = try render(arena.allocator(), &.{ .{ .directory = ".", .binary = &.{} }, .{ .directory = "a", .binary = &.{"testdata/**"} }, .{ .directory = "b", .binary = &.{ "x/y.bin", "*.dat" } } }, &problem);
    try std.testing.expect(std.mem.find(u8, text, "read exactly as they are.\na/testdata/** binary\nb/x/y.bin binary\nb/**/*.dat binary\n\n") != null);
    try std.testing.expect(std.mem.find(u8, try render(arena.allocator(), &.{.{ .directory = "my lib", .binary = &.{ "data/**", "*.dat" } }}, &problem), "\n\"my lib/data/**\" binary\n\"my lib/**/*.dat\" binary\n") != null);
    try std.testing.expectError(error.InvalidBinary, render(arena.allocator(), &.{.{ .directory = "b", .binary = &.{"!x"} }}, &problem));
    try std.testing.expect(std.mem.startsWith(u8, problem, "b/ci/preflight.json: refused: binary: `!x`"));
}

test "a binary pattern matches from the package's directory as it does at the repository's top: at any depth with no slash, there alone with one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: []const u8 = "";
    for ([_][3][]const u8{
        .{ "*.bin", "\n*.bin binary\n", "\nsample/**/*.bin binary\n" },
        .{ "/x.bin", "\n/x.bin binary\n", "\nsample/x.bin binary\n" },
        .{ "data/x.bin", "\ndata/x.bin binary\n", "\nsample/data/x.bin binary\n" },
        .{ "/data/**", "\ndata/** binary\n", "\nsample/data/** binary\n" },
    }) |case| {
        try std.testing.expect(std.mem.find(u8, try render(a, &.{.{ .directory = ".", .binary = &.{case[0]} }}, &problem), case[1]) != null);
        try std.testing.expect(std.mem.find(u8, try render(a, &.{.{ .directory = "sample", .binary = &.{case[0]} }}, &problem), case[2]) != null);
    }
}

test "a binary pattern the file cannot hold as one is refused by name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: []const u8 = "";
    for ([_][2][]const u8{
        .{ "", "names no file" },
        .{ "testdata/", "`/**` is all a directory holds" },
        .{ "#notes", "would be a comment" },
        .{ "!keep.bin", "negative pattern" },
        .{ "test data/x.bin", "whitespace" },
        .{ "testdata\\x.bin", "separates its directories with `/`" },
        .{ "../other/x.bin", "leaves the package's directory" },
    }) |case| {
        try std.testing.expectError(error.InvalidBinary, render(a, &.{.{ .directory = ".", .binary = &.{case[0]} }}, &problem));
        try std.testing.expect(std.mem.find(u8, problem, case[1]) != null);
    }
}
