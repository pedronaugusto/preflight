//! The package's lint as glint reads it, from its `glint.json` and its `build.zig.zon`: the one
//! policy every source check asks what the package's sources are, which files are test code and
//! how a finding weighs, and the floor the family's policy holds it to.
const std = @import("std");
const gantry = @import("gantry");
const glint = @import("glint");
const src = @import("source.zig");
const seam = @import("input.zig");
const family = @import("../family.zig");

pub const Policy = glint.Policy;

/// What of the policy a reader says: every problem, or what is refused alone, for a check that
/// runs beside the lint, which says the rest.
pub const Say = enum { all, refusals };

/// The policy of the package in the context's directory, on its allocator; with no `glint.json`,
/// glint's defaults. Null where glint refuses it, each refusal failed by the file it is in.
pub fn read(c: *src.Context, say: Say) !?Policy {
    const document = try text(c, Policy.document_path);
    const manifest = try text(c, Policy.manifest_path);
    var said: Policy.Diagnostics = .init(c.a);
    const policy = Policy.read(c.a, document, manifest, .{ .diagnostics = &said }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidConfiguration => {
            tell(c, &said, say);
            return null;
        },
    };
    tell(c, &said, say);
    return policy;
}

/// The bytes of the package's file at `path`, or null where it has none.
fn text(c: *src.Context, path: []const u8) !?[]const u8 {
    return seam.document(c.io, c.directory(), path, c.a, .source) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

/// The opt-in rules the family's policy reports in every package, whatever its glint.json says of
/// them: aegis's A012 (a list that grows with no limit) and A021, code left in a comment (Z072) and a
/// task in one that names no issue (Z073). A package that is clean under one gates it in its own
/// glint.json, which the lint says.
pub const reported = [_][]const u8{ "A012", "A021", "Z072", "Z073" };

/// Gives `policy` the rules the run's packages declare and the project's own. Where `held` is the
/// family's it is held to the family's floor, glint's profile `strict`, which no rule may be under, and
/// `reported` are at report where they were off. False where it is refused, each refusal failed.
pub fn resolve(c: *src.Context, policy: *Policy, held: family.Policy, declared: []const glint.RuleDefinition, project_rules: []const glint.ProjectRule) !bool {
    const compiled = try c.a.alloc(glint.RuleDefinition, project_rules.len);
    for (project_rules, compiled) |rule, *definition| definition.* = rule.definition;
    var said: Policy.Diagnostics = .init(c.a);
    policy.resolve(declared, compiled, .{ .diagnostics = &said }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidConfiguration => {
            tell(c, &said, .all);
            return false;
        },
    };
    tell(c, &said, .all);
    if (held != .family) return true;
    const under = try policy.below(c.a, .strict);
    for (under) |rule| c.fail("{s}: {s} is at {t}, under the {t} of glint's profile `strict`, the least the family's policy takes", .{ Policy.document_path, rule.name, rule.level, rule.floor });
    // A rule of aegis's is none of a program without aegis.
    for (reported) |name| _ = try policy.raise(name, .report);
    return under.len == 0;
}

/// Each problem glint found, in its order: a refusal fails the run, a note is shown.
fn tell(c: *src.Context, said: *const Policy.Diagnostics, say: Say) void {
    for (said.items()) |problem| {
        const file = switch (problem.file) {
            .document => Policy.document_path,
            .manifest => Policy.manifest_path,
            .project_rules => "Config.lint_rules",
        };
        // What Zig says of a manifest it cannot read names the file by itself.
        const lead: []const u8 = if (std.mem.startsWith(u8, problem.message, file)) "" else c.a.print("{s}: ", .{file}) catch @panic("OOM");
        switch (problem.kind) {
            .refusal => c.fail("{s}{s}", .{ lead, problem.message }),
            .note => if (say == .all) {
                c.report("{s}{s}\n", .{ lead, problem.message });
                c.notes += 1;
            },
        }
    }
}

const manifest_text = ".{ .name = .fixture, .version = \"0.0.0\", .paths = .{ \"build.zig\", \"build.zig.zon\", \"src\" } }\n";

test "what glint refuses is failed by the name of its file, and what it notes is said once, by the lint" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var held: std.Io.Writer.Allocating = .init(arena.allocator());
    var c: src.Context = .{ .a = arena.allocator(), .io = std.testing.io, .dir = .of(tmp.dir), .held = &held };
    try tmp.dir.writeFile(c.io, .{ .sub_path = "build.zig.zon", .data = manifest_text });
    // No glint.json: glint's defaults.
    try std.testing.expect(try read(&c, .all) != null);
    try std.testing.expectEqual(0, c.errors);
    try std.testing.expectEqualStrings("", held.written());
    try tmp.dir.writeFile(c.io, .{ .sub_path = "glint.json", .data = "{\"rules\":[{\"id\":\"Z026\",\"level\":\"report\"}]}" });
    try std.testing.expect(try read(&c, .refusals) != null);
    try std.testing.expectEqualStrings("", held.written());
    try std.testing.expect(try read(&c, .all) != null);
    try std.testing.expectEqual(0, c.errors);
    try std.testing.expectEqual(1, c.notes);
    try std.testing.expect(std.mem.find(u8, held.written(), "glint.json: Z026 is set to report") != null);
    held.clearRetainingCapacity();
    try tmp.dir.writeFile(c.io, .{ .sub_path = "glint.json", .data = "{\"function_limit\":20}" });
    try std.testing.expect(try read(&c, .refusals) == null);
    try std.testing.expectEqual(1, c.errors);
    try std.testing.expect(std.mem.find(u8, held.written(), "glint.json: 1:") != null);
    held.clearRetainingCapacity();
    c.errors = 0;
    try tmp.dir.writeFile(c.io, .{ .sub_path = "glint.json", .data = "{}" });
    try tmp.dir.writeFile(c.io, .{ .sub_path = "build.zig.zon", .data = ".{ .paths = 1 }" });
    try std.testing.expect(try read(&c, .all) == null);
    try std.testing.expect(c.errors != 0);
    try std.testing.expect(std.mem.find(u8, held.written(), "build.zig.zon:1:") != null);
    try std.testing.expectEqual(0, std.mem.count(u8, held.written(), "build.zig.zon: build.zig.zon"));
}

test "a source is test code to the structure check where it is to glint, whatever its pattern" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "{}",
        // A name with no `/` is a file of the package's own directory, and none under src.
        "{\"test_support\":[\"support.zig\",\"src/fakes/*.zig\"]}",
        "{\"test_support\":[\"*.zig\"]}",
        "{\"test_support\":[\"**\"]}",
    }) |document| {
        const policy = try Policy.read(a, document, manifest_text, .{});
        for ([_][]const u8{ "src/support.zig", "src/fakes/clock.zig", "src/fakes/deep/clock.zig", "src/a_test.zig", "src/testing/disk.zig", "support.zig" }) |path| {
            const matched = for (policy.testPaths()) |pattern| {
                if (try gantry.rules.matches(pattern, path)) break true;
            } else false;
            try std.testing.expectEqual(policy.kind(path) != .production, matched);
        }
    }
}

test "a document under the floor is refused, each rule named" {
    const definitions = [_]glint.RuleDefinition{
        .{ .id = @fromBackingInt(@intCast(2000)), .name = "A001", .group = .family_policy, .purpose = "p", .declared = .{ .package = "aegis", .kind = .ban, .reads = .replaces, .default = true, .root = 0 } },
    };
    const cases = [_]struct { document: []const u8, under: []const []const u8 }{
        .{ .document = "{\"profile\":\"strict\"}", .under = &.{} },
        // A rule may be held above the floor.
        .{ .document = "{\"profile\":\"strict\",\"rules\":[{\"id\":\"Z006\",\"level\":\"gate\"}]}", .under = &.{} },
        .{ .document = "{}", .under = &.{ "P007", "P008", "P009", "Z069", "A001" } },
        .{ .document = "{\"profile\":\"strict\",\"strict_suppressions\":false,\"rules\":[{\"id\":\"Z026\",\"level\":\"report\"},{\"id\":\"A001\",\"level\":\"off\"}]}", .under = &.{ "Z026", "A001", "strict_suppressions" } },
    };
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var held: std.Io.Writer.Allocating = .init(arena.allocator());
        var c: src.Context = .{ .a = arena.allocator(), .io = std.testing.io, .held = &held };
        var policy = try Policy.read(c.a, case.document, manifest_text, .{});
        try std.testing.expectEqual(case.under.len == 0, try resolve(&c, &policy, .family, &definitions, &.{}));
        try std.testing.expectEqual(case.under.len, c.errors);
        for (case.under) |name| try std.testing.expect(std.mem.find(u8, held.written(), try c.a.print("glint.json: {s} is at ", .{name})) != null);
        // Without the family's policy the document is the project's own choice.
        c.errors = 0;
        var own = try Policy.read(c.a, case.document, manifest_text, .{});
        try std.testing.expect(try resolve(&c, &own, .adapt, &definitions, &.{}));
        try std.testing.expectEqual(0, c.errors);
    }
}
