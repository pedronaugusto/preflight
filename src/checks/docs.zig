const std = @import("std");
const src = @import("source.zig");
const seam = @import("input.zig");

/// What a block's configuration (`docs` in ci/preflight.json) may say.
const keys = [_][]const u8{ "source", "region", "module", "imports", "command" };

/// The first line where `wanted`, what a generator writes, and `found`, what the document holds,
/// differ, from 1 in the block; a side that has ended there is null.
fn difference(wanted: []const u8, found: []const u8) ?struct { line: usize, wanted: ?[]const u8, found: ?[]const u8 } {
    // Each ends its last line: what follows that is no line of either.
    const ended = std.mem.endsWith(u8, wanted, "\n") and std.mem.endsWith(u8, found, "\n");
    var made = std.mem.splitScalar(u8, wanted[0 .. wanted.len - @intFromBool(ended)], '\n');
    var held = std.mem.splitScalar(u8, found[0 .. found.len - @intFromBool(ended)], '\n');
    var line: usize = 1;
    while (true) : (line += 1) {
        const left = made.next();
        const right = held.next();
        if (left == null and right == null) return null;
        if (left == null or right == null or !std.mem.eql(u8, left.?, right.?)) return .{ .line = line, .wanted = left, .found = right };
    }
}

/// A line as a failure quotes it.
fn quoted(a: std.mem.Allocator, line: ?[]const u8) ![]const u8 {
    const text = line orelse return "no more lines";
    return if (text.len == 0) "an empty line" else a.print("`{s}`", .{text});
}

pub fn snippet(c: src.Context, generator: src.Value) ![]const u8 {
    const source = try src.string(src.get(generator, "source"), "");
    const text = try c.read(source);
    const marker = try c.a.print("// --- README:{s} ---", .{try src.string(src.get(generator, "region"), "usage")});
    var parts = std.mem.splitSequence(u8, text, marker);
    _ = parts.next();
    const body = parts.next() orelse return error.MissingReadmeMarker;
    _ = parts.next() orelse return error.MissingReadmeMarker;
    if (parts.next() != null) return error.DuplicateReadmeMarker;
    var out: std.Io.Writer.Allocating = .init(c.a);
    try out.writer.writeAll("```zig\n");
    const imports = src.get(generator, "imports");
    const named: []const src.Value = if (imports == .null_value) &.{src.get(generator, "module")} else try src.items(imports);
    for (named) |name| try appendImport(c.a, &out.writer, text, try src.string(name, ""));
    // The line that parts the imports from the example, where there are any: an example that
    // brings its own has them in its region, and names none (`"imports": []`).
    if (named.len != 0) try out.writer.writeByte('\n');
    const dedented = try dedent(c.a, body);
    try out.writer.writeAll(dedented);
    try out.writer.writeAll("\n```\n");
    return out.written();
}

fn appendImport(a: std.mem.Allocator, writer: *std.Io.Writer, text: []const u8, name: []const u8) !void {
    const prefix = try a.print("const {s} = @import(", .{name});
    var lines = std.mem.splitScalar(u8, text, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        try writer.writeAll(line);
        try writer.writeByte('\n');
        count += 1;
    }
    if (count != 1) return error.MissingModuleImport;
}

fn dedent(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var indent: usize = std.math.maxInt(usize);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        indent = @min(indent, line.len - std.mem.trimStart(u8, line, " \t").len);
    }
    if (indent == std.math.maxInt(usize)) return "";
    lines.reset();
    var out: std.Io.Writer.Allocating = .init(a);
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (std.mem.trim(u8, trimmed, " \t").len != 0) try out.writer.writeAll(trimmed[@min(indent, trimmed.len)..]);
        try out.writer.writeByte('\n');
    }
    return std.mem.trim(u8, out.written(), "\n");
}

pub fn generate(c: src.Context, generator: src.Value) ![]const u8 {
    const command = src.get(generator, "command");
    if (command == .null_value) return snippet(c, generator);
    const argv = try c.buildOf(try zigWords(c.a, command));
    const result = try seam.runReport(c.a, c.io, .{ .argv = argv, .cwd = c.childCwd(), .environ_map = c.environ_map }, .text);
    if (result.term != .exited or result.term.exited != 0) {
        c.report("docs: generator failed: {s}\n", .{result.stderr});
        return error.GeneratorFailed;
    }
    const text = try c.a.dupe(u8, result.stdout);
    const normalized = try std.mem.replaceOwned(u8, c.a, text, "\r\n", "\n");
    return c.a.print("{s}\n", .{std.mem.trimEnd(u8, normalized, "\n")});
}

/// What a configured `zig build ...` command gives the build, which is run as the package builds
/// (`Context.buildOf`): `zig build` with the Zig running the checks, or `bay dev` under bay.
fn zigWords(a: std.mem.Allocator, command: src.Value) ![]const []const u8 {
    const values = try src.items(command);
    if (values.len < 2 or !std.mem.eql(u8, try src.string(values[0], ""), "zig") or !std.mem.eql(u8, try src.string(values[1], ""), "build")) return error.CheckMustUseZigBuild;
    const words = try a.alloc([]const u8, values.len - 2);
    for (values[2..], words) |value, *word| word.* = try src.string(value, "");
    return words;
}

/// The package's documentation, by its path from the package's directory: the Markdown at its
/// top and every one under `docs`.
pub fn documents(c: src.Context) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    var top = try c.directory().openDir(c.io, ".", .{ .iterate = true });
    defer top.close(c.io);
    var iterator = top.iterate();
    while (try iterator.next(c.io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".md")) try found.append(c.a, try c.a.dupe(u8, entry.name));
    }
    var under = top.openDir(c.io, "docs", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return found.items,
        else => return err,
    };
    defer under.close(c.io);
    var walker = try under.walk(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".md")) continue;
        const document = try c.a.print("docs/{s}", .{entry.path});
        if (std.Io.Dir.path.sep != '/') std.mem.replaceScalar(u8, document, std.Io.Dir.path.sep, '/');
        try found.append(c.a, document);
    }
    return found.items;
}

/// Holds each generated block of the package's documentation (`documents`) to what its
/// generator writes, and each generator configured to a block.
pub fn check(c: *src.Context, config: src.Value) !void {
    const generators = src.get(config, "docs");
    var seen = std.StringHashMap(void).init(c.a);
    for (try documents(c.*)) |document| {
        const text = try c.read(document);
        var offset: usize = 0;
        const begin = "<!-- BEGIN GENERATED ";
        while (std.mem.findPos(u8, text, offset, begin)) |start| {
            const label_end = std.mem.findPos(u8, text, start + begin.len, " -->\n") orelse return error.MalformedGeneratedBlock;
            const label = std.mem.trim(u8, text[start + begin.len .. label_end], " \t");
            const body_start = label_end + 5;
            const end = std.mem.findPos(u8, text, body_start, "<!-- END GENERATED") orelse return error.MissingGeneratedBlockEnd;
            offset = end + "<!-- END GENERATED".len;
            const generator = src.get(generators, label);
            if (generator == .null_value) {
                c.fail("{s}: generated block '{s}' has no ci/ configuration", .{ document, label });
                continue;
            }
            try seen.put(label, {});
            if (generator == .object) for (generator.object) |member| {
                for (keys) |known| {
                    if (std.mem.eql(u8, known, member.key)) break;
                } else c.fail("ci/preflight.json: the block '{s}' has a key `{s}`, which no block takes: {s}; an example with imports of its own says `\"imports\": []`", .{ label, member.key, try std.mem.join(c.a, ", ", &keys) });
            };
            const wanted = generate(c.*, generator) catch |err| {
                c.fail("{s}: {s}: {t}", .{ document, label, err });
                continue;
            };
            const differs = difference(wanted, text[body_start..end]) orelse continue;
            const above = std.mem.countScalar(u8, text[0..body_start], '\n');
            c.fail("{s}:{d}: generated block '{s}' differs from its example: it has {s}, and the example gives {s}", .{ document, above + differs.line, label, try quoted(c.a, differs.found), try quoted(c.a, differs.wanted) });
        }
    }
    if (generators == .object) {
        for (generators.object) |member| {
            if (!seen.contains(member.key)) c.fail("docs: configured block '{s}' is absent", .{member.key});
        }
    }
}

test "dedent preserves relative indentation and excludes marker whitespace" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try std.testing.expectEqualStrings("const x = 1;\nif (x) {\n    foo();\n}", try dedent(arena.allocator(), "\n    const x = 1;\n    if (x) {\n        foo();\n    }\n    "));
}

test "configured generators cannot call other runtimes" {
    const a = std.testing.allocator;
    var value = try src.parsedValue(a, "[\"python3\",\"ci/docs.py\"]");
    defer value.deinit();
    try std.testing.expectError(error.CheckMustUseZigBuild, zigWords(a, value.value));
}

test "documentation matches examples and refuses drift and missing markers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var c: src.Context = .{ .a = a, .io = std.testing.io, .dir = .of(tmp.dir) };
    try tmp.dir.writeFile(c.io, .{ .sub_path = "usage.zig", .data = "const example = @import(\"example\");\nfn main() void {\n // --- README:usage ---\n const x = 1;\n // --- README:usage ---\n}\n" });
    const config = try src.parseValue(a, "{\"docs\":{\"usage\":{\"source\":\"usage.zig\",\"region\":\"usage\",\"module\":\"example\"}}}");
    const wanted = try snippet(c, src.get(src.get(config, "docs"), "usage"));
    const readme = try a.print("<!-- BEGIN GENERATED usage -->\n{s}<!-- END GENERATED -->\n", .{wanted});
    try tmp.dir.writeFile(c.io, .{ .sub_path = "README.md", .data = readme });
    try check(&c, config);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try tmp.dir.writeFile(c.io, .{ .sub_path = "README.md", .data = "<!-- BEGIN GENERATED usage -->\nstale\n<!-- END GENERATED -->\n" });
    try check(&c, config);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    // A block in a page under `docs` is held as one at the top is: it was read by nothing.
    try tmp.dir.writeFile(c.io, .{ .sub_path = "README.md", .data = readme });
    try tmp.dir.createDirPath(c.io, "docs/guide");
    try tmp.dir.writeFile(c.io, .{ .sub_path = "docs/guide/start.md", .data = "<!-- BEGIN GENERATED usage -->\nstale\n<!-- END GENERATED -->\n" });
    try check(&c, config);
    try std.testing.expectEqual(@as(usize, 2), c.errors);
    try tmp.dir.writeFile(c.io, .{ .sub_path = "docs/guide/start.md", .data = readme });
    try check(&c, config);
    try std.testing.expectEqual(@as(usize, 2), c.errors);
    // An example with its own imports in its region names none: no line of the block is the generator's.
    try tmp.dir.writeFile(c.io, .{ .sub_path = "usage.zig", .data = "// --- README:usage ---\nconst std = @import(\"std\");\n\nconst x = 1;\n// --- README:usage ---\n" });
    const own = try src.parseValue(a, "{\"docs\":{\"usage\":{\"source\":\"usage.zig\",\"imports\":[]}}}");
    try std.testing.expectEqualStrings("```zig\nconst std = @import(\"std\");\n\nconst x = 1;\n```\n", try snippet(c, src.get(src.get(own, "docs"), "usage")));
    // A block that differs says where and how; one that ends early, or runs on, says that.
    var said: std.Io.Writer.Allocating = .init(a);
    c.held = &said;
    try tmp.dir.deleteTree(c.io, "docs");
    for ([_]struct { block: []const u8, says: []const u8 }{
        .{ .block = "```zig\n\nconst std = @import(\"std\");\n\nconst x = 1;\n```\n", .says = "README.md:3: generated block 'usage' differs from its example: it has an empty line, and the example gives `const std = @import(\"std\");`" },
        .{ .block = "```zig\nconst std = @import(\"std\");\n\nconst x = 2;\n```\n", .says = "README.md:5: generated block 'usage' differs from its example: it has `const x = 2;`, and the example gives `const x = 1;`" },
        .{ .block = "```zig\nconst std = @import(\"std\");\n\nconst x = 1;\n```\nmore\n", .says = "README.md:7: generated block 'usage' differs from its example: it has `more`, and the example gives no more lines" },
    }) |case| {
        said.clearRetainingCapacity();
        try tmp.dir.writeFile(c.io, .{ .sub_path = "README.md", .data = try a.print("<!-- BEGIN GENERATED usage -->\n{s}<!-- END GENERATED -->\n", .{case.block}) });
        try check(&c, own);
        errdefer std.debug.print("{s}\n", .{said.written()});
        try std.testing.expect(std.mem.find(u8, said.written(), case.says) != null);
    }
    // A key no block takes is named, never passed over.
    said.clearRetainingCapacity();
    try check(&c, try src.parseValue(a, "{\"docs\":{\"usage\":{\"source\":\"usage.zig\",\"imports\":[],\"shown\":false}}}"));
    try std.testing.expect(std.mem.find(u8, said.written(), "the block 'usage' has a key `shown`, which no block takes") != null);
    try tmp.dir.writeFile(c.io, .{ .sub_path = "usage.zig", .data = "// marker missing\n" });
    try std.testing.expectError(error.MissingReadmeMarker, snippet(c, src.get(src.get(config, "docs"), "usage")));
}
