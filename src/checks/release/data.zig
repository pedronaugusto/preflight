//! The data a release offers whoever reads it, beside its notes: three files at fixed names
//! that the release's proving runs leave as `release-<file>` artifacts, each a zip of that one
//! file, which `bay release` attaches to the tag's GitHub Release as `<file>`. So
//! `/releases/download/<tag>/<file>` and `/releases/latest/download/<file>` reach each:
//!
//! - `site.json` (`Site`): what the package is, written by `api-docs` beside the docs, from the
//!   package's manifest, its CHANGELOG, its configuration's `site` and the run.
//! - `api-docs.tar.gz` (`docs_file`): each documented module's autodoc under
//!   `<module>/`, as Zig emits it, and an index naming them. A package that exports no module
//!   has none, and its `site.json` names no archive.
//! - `coverage.json` (`Coverage`): the nightly's coverage, written by `preflight coverage`
//!   (`coverage.zig`'s `writeDataFile`)
//!   beside the summary the package's site reads.
//!
//! The release run's source checks leave the first two, and so does a nightly's, which runs
//! every release-only job; the nightly alone leaves the third. So any proof bay accepts carries
//! what its runs made. The schema is this file's types, described for readers in
//! docs/release-data.md. `schema_version` grows only when a field is taken away or changes what
//! it means: a field added keeps it, and a reader ignores fields it does not know (`parseSite`,
//! `parseCoverage`).
const std = @import("std");
const strand = @import("strand");
const almanac = @import("almanac");
const gantry = @import("gantry");
const src = @import("../source.zig");
const zon = @import("../../zon.zig");
const matrix = @import("../matrix.zig");

/// The schema's version, every file's `schema_version`.
pub const schema_version: u32 = 1;

/// The files' names, as the Release holds them.
pub const site_file = "site.json";
pub const docs_file = "api-docs.tar.gz";
pub const coverage_file = "coverage.json";

/// The configuration's key the package describes itself under (`ci/preflight.json`).
pub const config_key = "site";

/// What the package is: `site.json`.
pub const Site = struct {
    schema_version: u32,
    /// build.zig.zon's `.name`.
    name: []const u8,
    /// The configuration's `site.description`, one line; absent where it names none.
    description: ?[]const u8 = null,
    /// build.zig.zon's `.version`.
    version: []const u8,
    /// build.zig.zon's `.minimum_zig_version`; absent where it names none.
    minimum_zig_version: ?[]const u8 = null,
    /// The configuration's `site.license`, an SPDX expression; `NOASSERTION` where it names none.
    license: []const u8,
    /// The repository's page, `<server>/<owner>/<name>`.
    repository: []const u8,
    /// The configuration's `site.category`; absent where it names none.
    category: ?[]const u8 = null,
    /// build.zig.zon's `.dependencies`, then its `.dev_dependencies`, then its `.tools`, each in
    /// the order written.
    dependencies: []const Dependency,
    /// The systems the package runs on (ci/workflow.json's `systems`), each with where the
    /// release's proving runs ran its suites; empty in a file written before they were named.
    systems: []const System = &.{},
    /// The documented modules, by name, each its directory in `docs`.
    modules: []const Module,
    /// The docs' archive, `api-docs.tar.gz`; absent for a package that exports no module, which
    /// has no docs, and whose Release holds no archive.
    docs: ?[]const u8 = null,
    /// The date CHANGELOG.md's section for `version` gives, `YYYY-MM-DD`; absent where it has
    /// no dated section for it.
    released: ?[]const u8 = null,
    /// The commit the run built.
    commit: []const u8,
    /// The release's page, `<repository>/releases/tag/v<version>`, which holds its notes.
    notes: []const u8,
};

/// A package the manifest pins.
pub const Dependency = struct {
    /// Its name in the manifest.
    name: []const u8,
    /// Whether the package is developed with it (`.dev_dependencies` or `.tools`), so that a
    /// consumer never fetches it.
    development: bool,
    /// Its version, as its package hash names it; absent for a path, or a hash that names none.
    version: ?[]const u8 = null,
    /// Where it is fetched from, without the ref; absent for a path.
    url: ?[]const u8 = null,
    /// The ref after the URL's `#` (a commit, a tag); absent where the URL has none.
    ref: ?[]const u8 = null,
    /// The directory it is taken from (`.path`), relative to the package; absent for a URL.
    path: ?[]const u8 = null,
};

/// A system the package runs on, as `<arch>-<os>`, and where the release's runs ran its suites
/// there: the hosted runner, or the kernel and the runner it runs on.
pub const System = struct { name: []const u8, runner: []const u8 };

/// A documented module: its name, and its directory in the docs' archive (`<name>/`).
pub const Module = struct { name: []const u8, docs: []const u8 };

/// The nightly's coverage: `coverage.json`.
pub const Coverage = struct {
    schema_version: u32,
    /// The commit the nightly measured.
    commit: []const u8,
    /// The day it measured it, `YYYY-MM-DD`, UTC.
    date: []const u8,
    totals: Measures,
    /// Each file measured, by its path under the package, in order.
    files: []const File,

    /// Lines and branches. Functions are not measured: a later schema version adds them.
    pub const Measures = struct { lines: Count, branches: Count };
    pub const Count = struct { covered: u64, total: u64 };
    pub const File = struct { path: []const u8, lines: Count, branches: Count };
};

/// What the package says of itself, its configuration's `site`.
pub const Described = struct {
    description: ?[]const u8 = null,
    category: ?[]const u8 = null,
    license: []const u8 = no_license,
};

/// The license of a package that names none: SPDX's word for "not said".
pub const no_license = "NOASSERTION";

/// `site.json`'s text, as the Release holds it.
pub fn writeSite(a: std.mem.Allocator, made: Site) ![]u8 {
    return src.writeJson(a, made, written);
}

/// `coverage.json`'s text, as the Release holds it.
pub fn writeCoverage(a: std.mem.Allocator, report: Coverage) ![]u8 {
    return src.writeJson(a, report, written);
}

const written: strand.json.WriteOptions = .{ .whitespace = .indent_2, .nulls = .omit };

/// `site.json` read as a reader of this schema reads it: a field it does not know is ignored.
pub fn parseSite(arena: std.mem.Allocator, text: []const u8) !Site {
    return strand.json.parseLeaky(Site, arena, text, .{ .ignore_unknown_fields = true });
}

/// `coverage.json` read as a reader of this schema reads it: a field it does not know is ignored.
pub fn parseCoverage(arena: std.mem.Allocator, text: []const u8) !Coverage {
    return strand.json.parseLeaky(Coverage, arena, text, .{ .ignore_unknown_fields = true });
}

/// What the run that writes `site.json` gives it beside the package's files.
pub const Run = struct {
    /// The host's address, `GITHUB_SERVER_URL` (`https://github.com`).
    server: []const u8,
    /// `owner/name`, `GITHUB_REPOSITORY`.
    repository: []const u8,
    /// `GITHUB_SHA`.
    commit: []const u8,
};

/// The package's `site.json`: from its manifest's text, its configuration, its CHANGELOG's text
/// (null where it has none), the modules documented (in order), the systems it runs on and the
/// run.
pub fn site(a: std.mem.Allocator, manifest: []const u8, config: src.Value, changelog: ?[]const u8, modules: []const []const u8, systems: []const System, run: Run) !Site {
    const read = try readManifest(a, manifest);
    var problem: []const u8 = "";
    const described = describedBy(config, &problem) catch return error.InvalidConfiguration;
    const repository = try a.print("{s}/{s}", .{ std.mem.trimEnd(u8, run.server, "/"), run.repository });
    const listed = try a.alloc(Module, modules.len);
    for (modules, listed) |name, *module| module.* = .{ .name = name, .docs = try a.print("{s}/", .{name}) };
    return .{
        .schema_version = schema_version,
        .name = read.name,
        .description = described.description,
        .version = read.version,
        .minimum_zig_version = read.minimum_zig_version,
        .license = described.license,
        .repository = repository,
        .category = described.category,
        .dependencies = read.dependencies,
        .systems = systems,
        .modules = listed,
        .docs = if (modules.len == 0) null else docs_file,
        .released = if (changelog) |text| releasedOn(text, read.version) else null,
        .commit = run.commit,
        .notes = try a.print("{s}/releases/tag/v{s}", .{ repository, read.version }),
    };
}

/// The day `at` falls on, UTC, `YYYY-MM-DD`.
pub fn day(a: std.mem.Allocator, at: almanac.Timestamp) ![]const u8 {
    const date = (try almanac.instant.toDateTime(at, .utc)).date;
    return a.print("{f}", .{date});
}

/// The date CHANGELOG.md's section for `version` gives (`## [0.9.1] - 2026-12-19`), null where
/// it has no section for it or the section gives no date.
pub fn releasedOn(changelog: []const u8, version: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, changelog, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "## [")) continue;
        const rest = line["## [".len..];
        if (!std.mem.startsWith(u8, rest, version) or !std.mem.startsWith(u8, rest[version.len..], "] - ")) continue;
        const date = rest[version.len + "] - ".len ..];
        return if (isDate(date)) date else null;
    }
    return null;
}

/// Whether `text` is a date as `YYYY-MM-DD` writes one.
fn isDate(text: []const u8) bool {
    if (text.len != 10 or text[4] != '-' or text[7] != '-') return false;
    for (text, 0..) |char, i| if (i != 4 and i != 7 and !std.ascii.isDigit(char)) return false;
    return true;
}

/// The configuration's `site`: refused, with what is wrong in `problem`, where it is no object,
/// names a key it has no use for, or gives a value that is no one-line text.
pub fn describedBy(config: src.Value, problem: *[]const u8) error{InvalidConfiguration}!Described {
    const given = src.get(config, config_key);
    if (given == .null_value) return .{};
    if (given != .object) return refuse(problem, "is no object of `description`, `category` and `license`");
    var described: Described = .{};
    for (given.object) |member| {
        if (member.value != .string) return refuse(problem, "gives a value that is no text: each of `description`, `category` and `license` is one line");
        const text = member.value.string;
        if (std.mem.trim(u8, text, " \t").len == 0 or std.mem.findAny(u8, text, "\r\n") != null)
            return refuse(problem, "gives a value that is empty or more than one line: each of `description`, `category` and `license` is one line");
        if (std.mem.eql(u8, member.key, "description")) {
            described.description = text;
        } else if (std.mem.eql(u8, member.key, "category")) {
            described.category = text;
        } else if (std.mem.eql(u8, member.key, "license")) {
            described.license = text;
        } else return refuse(problem, "names a key other than `description`, `category` and `license`");
    }
    return described;
}

fn refuse(problem: *[]const u8, what: []const u8) error{InvalidConfiguration} {
    problem.* = what;
    return error.InvalidConfiguration;
}

/// The lint's check of the configuration at `path`: its `site`, refused by what is wrong.
pub fn check(c: *src.Context, path: []const u8, config: src.Value) void {
    var problem: []const u8 = "";
    _ = describedBy(config, &problem) catch c.fail("{s}: `{s}` {s}", .{ path, config_key, problem });
}

/// What `site.json` reads from build.zig.zon.
const Manifest = struct {
    name: []const u8,
    version: []const u8,
    minimum_zig_version: ?[]const u8,
    dependencies: []const Dependency,
};

fn readManifest(a: std.mem.Allocator, text: []const u8) !Manifest {
    const source = (try zon.source(a, text)) orelse return error.InvalidManifest;
    const ast = try std.zig.Ast.parse(a, source, .{ .mode = .zon });
    if (ast.errors.len != 0) return error.InvalidManifest;
    const zoir = try a.create(std.zig.Zoir);
    zoir.* = try std.zig.ZonGen.generate(a, ast, .{});
    if (zoir.hasCompileErrors()) return error.InvalidManifest;
    const top = std.zig.Zoir.Node.Index.root.get(zoir);
    if (top != .struct_literal) return error.InvalidManifest;
    const name = field(zoir, top, "name") orelse return error.InvalidManifest;
    const version = field(zoir, top, "version") orelse return error.InvalidManifest;
    if (name != .enum_literal or version != .string_literal) return error.InvalidManifest;
    const minimum: ?[]const u8 = if (field(zoir, top, "minimum_zig_version")) |value| switch (value) {
        .string_literal => |given| given,
        else => return error.InvalidManifest,
    } else null;
    var dependencies: std.ArrayList(Dependency) = .empty;
    for (gantry.manifests.zon_lists) |list| {
        const scope = src.scopeOf(list);
        // Which copy of a package this build takes, not a package it depends on.
        if (scope == .override) continue;
        const pinned = field(zoir, top, list) orelse continue;
        if (pinned == .empty_literal) continue;
        if (pinned != .struct_literal) return error.InvalidManifest;
        for (pinned.struct_literal.names, 0..) |each, i| {
            const entry = pinned.struct_literal.vals.at(@intCast(i)).get(zoir); // safe: i < names.len, which is vals.len, a u32
            if (entry != .struct_literal) return error.InvalidManifest;
            try dependencies.append(a, try dependency(zoir, entry, each.get(zoir), scope == .development));
        }
    }
    return .{ .name = name.enum_literal.get(zoir), .version = version.string_literal, .minimum_zig_version = minimum, .dependencies = dependencies.items };
}

fn dependency(zoir: *const std.zig.Zoir, entry: std.zig.Zoir.Node, name: []const u8, development: bool) !Dependency {
    var found: Dependency = .{ .name = name, .development = development };
    if (field(zoir, entry, "path")) |path| {
        if (path != .string_literal) return error.InvalidManifest;
        found.path = path.string_literal;
        return found;
    }
    const url = field(zoir, entry, "url") orelse return error.InvalidManifest;
    if (url != .string_literal) return error.InvalidManifest;
    const at = std.mem.findScalar(u8, url.string_literal, '#');
    found.url = if (at) |hash_at| url.string_literal[0..hash_at] else url.string_literal;
    found.ref = if (at) |hash_at| url.string_literal[hash_at + 1 ..] else null;
    if (field(zoir, entry, "hash")) |hash| {
        if (hash != .string_literal) return error.InvalidManifest;
        found.version = hashVersion(hash.string_literal);
    }
    return found;
}

/// The version a package hash names (`name-version-hashplus`, Zig's: the hashplus 44
/// characters of base64), null for a hash of another form.
pub fn hashVersion(hash: []const u8) ?[]const u8 {
    const hashplus = 44;
    if (hash.len < hashplus + 4 or hash[hash.len - hashplus - 1] != '-') return null;
    const named = hash[0 .. hash.len - hashplus - 1];
    // A package's name is an identifier: its first `-` ends it.
    const dash = std.mem.findScalar(u8, named, '-') orelse return null;
    const version = named[dash + 1 ..];
    _ = std.SemanticVersion.parse(version) catch return null;
    return version;
}

fn field(zoir: *const std.zig.Zoir, node: std.zig.Zoir.Node, wanted: []const u8) ?std.zig.Zoir.Node {
    if (node != .struct_literal) return null;
    for (node.struct_literal.names, 0..) |name, i| {
        if (std.mem.eql(u8, name.get(zoir), wanted)) return node.struct_literal.vals.at(@intCast(i)).get(zoir); // safe: i < names.len, which is vals.len, a u32
    }
    return null;
}

/// `site.json` beside the docs in `out`, for `modules`, of the package in the context's
/// directory, from the run's environment (`GITHUB_SERVER_URL`, `GITHUB_REPOSITORY`,
/// `GITHUB_SHA`): a run elsewhere has no repository or commit to name, and writes none, saying so.
pub fn writeSiteFile(c: *src.Context, out: []const u8, modules: []const []const u8) !void {
    const env = c.environ_map orelse {
        c.report("api-docs: {s} not written: no run on GitHub names the repository and the commit\n", .{site_file});
        return;
    };
    const repository = env.get("GITHUB_REPOSITORY") orelse "";
    const commit = env.get("GITHUB_SHA") orelse "";
    if (repository.len == 0 or commit.len == 0) {
        c.report("api-docs: {s} not written: GITHUB_REPOSITORY and GITHUB_SHA name the repository and the commit, which a run on GitHub sets\n", .{site_file});
        return;
    }
    const run: Run = .{ .server = env.get("GITHUB_SERVER_URL") orelse "https://github.com", .repository = repository, .commit = commit };
    const config = try c.options("ci/preflight.json");
    const changelog: ?[]const u8 = if (try c.exists("CHANGELOG.md")) try c.read("CHANGELOG.md") else null;
    // The systems the package runs on, as ci/workflow.json names them, each where the plan runs
    // its suites: no plan is made here, where the build's facts the planner reads are not.
    const declared = try matrix.supportedSystems(c.a, try c.options("ci/workflow.json"));
    const systems = try c.a.alloc(System, declared.len);
    for (systems, declared) |*system, each| system.* = .{ .name = each.name, .runner = each.runner };
    const made = site(c.a, try c.read("build.zig.zon"), config, changelog, modules, systems, run) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidConfiguration => return check(c, "ci/preflight.json", config),
        else => {
            c.fail("api-docs: {s} not written: build.zig.zon is no manifest it reads ({t})", .{ site_file, err });
            return;
        },
    };
    try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = try std.Io.Dir.path.join(c.a, &.{ out, site_file }), .data = try writeSite(c.a, made) });
    c.report("api-docs: {s} {s}, {d} modules, {d} dependencies, released {s}\n", .{ site_file, made.version, made.modules.len, made.dependencies.len, made.released orelse "on no date CHANGELOG.md gives" });
}

const sample_manifest =
    \\.{
    \\    .name = .knot,
    \\    .version = "1.2.0",
    \\    .fingerprint = 0x1,
    \\    .minimum_zig_version = "0.17.0",
    \\    .dependencies = .{
    \\        .strand = .{
    \\            .url = "git+https://github.com/o/strand#163fb149437a6503855e782e047888e4e08ad7d2",
    \\            .hash = "strand-0.15.0-8LNWVihxJwDfnyiFW2IAopol-E-zGg8WgTkod0NIyxDN",
    \\        },
    \\        .local = .{ .path = "lib/local" },
    \\    },
    \\    .dev_dependencies = .{
    \\        .shakedown = .{
    \\            .url = "https://example.invalid/shakedown.tar.gz",
    \\            .hash = "shakedown-0.7.0-dev.3-BR8U42nOHACeWEaVduefdoCZ7pmy2kI55wo4oZwMGg5Q",
    \\        },
    \\    },
    \\    .tools = .{ .preflight = .{ .path = "../preflight" } },
    \\    .overrides = .{ .strand = .{ .path = "../strand" } },
    \\    .paths = .{""},
    \\}
;

const sample_systems: []const System = &.{
    .{ .name = "x86_64-linux", .runner = "ubuntu-latest" },
    .{ .name = "riscv64-linux", .runner = "riscv64 Linux's kernel under QEMU, on ubuntu-latest" },
};

const sample_run: Run = .{ .server = "https://github.com/", .repository = "o/knot", .commit = "0123abcd" };

test "site.json names the package from its manifest, its configuration, its CHANGELOG and the run, and reads back as written" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try src.parseValue(a,
        \\{"policy": "family", "site": {"description": "Knots, tied.", "category": "data", "license": "MIT OR Apache-2.0"}}
    );
    const log = "# Changelog\n\n## [Unreleased]\n\n## [1.2.0] - 2026-12-19\n\n### Added\n\n- A knot.\n";
    const made = try site(a, sample_manifest, config, log, &.{ "knot", "knot_extra" }, sample_systems, sample_run);
    try std.testing.expectEqualStrings("knot", made.name);
    try std.testing.expectEqualStrings("1.2.0", made.version);
    try std.testing.expectEqualStrings("0.17.0", made.minimum_zig_version.?);
    try std.testing.expectEqualStrings("Knots, tied.", made.description.?);
    try std.testing.expectEqualStrings("data", made.category.?);
    try std.testing.expectEqualStrings("MIT OR Apache-2.0", made.license);
    try std.testing.expectEqualStrings("https://github.com/o/knot", made.repository);
    try std.testing.expectEqualStrings("https://github.com/o/knot/releases/tag/v1.2.0", made.notes);
    try std.testing.expectEqualStrings("2026-12-19", made.released.?);
    try std.testing.expectEqualStrings("api-docs.tar.gz", made.docs.?);
    try std.testing.expectEqualStrings("knot_extra/", made.modules[1].docs);
    try std.testing.expectEqual(@as(usize, 4), made.dependencies.len);
    const strand_pin = made.dependencies[0];
    try std.testing.expectEqualStrings("git+https://github.com/o/strand", strand_pin.url.?);
    try std.testing.expectEqualStrings("163fb149437a6503855e782e047888e4e08ad7d2", strand_pin.ref.?);
    try std.testing.expectEqualStrings("0.15.0", strand_pin.version.?);
    try std.testing.expect(!strand_pin.development);
    try std.testing.expectEqualStrings("lib/local", made.dependencies[1].path.?);
    try std.testing.expect(made.dependencies[1].url == null and made.dependencies[1].version == null);
    try std.testing.expect(made.dependencies[2].development and made.dependencies[2].ref == null);
    try std.testing.expectEqualStrings("0.7.0-dev.3", made.dependencies[2].version.?);
    try std.testing.expect(made.dependencies[3].development);
    try std.testing.expectEqualStrings("preflight", made.dependencies[3].name);
    try std.testing.expectEqualStrings("riscv64-linux", made.systems[1].name);
    try std.testing.expectEqualStrings("ubuntu-latest", made.systems[0].runner);
    // Written, it reads back as it was, and strictly: no field the schema does not hold.
    const text = try writeSite(a, made);
    try std.testing.expectEqualDeep(made, try parseSite(a, text));
    try std.testing.expectEqualDeep(made, try strand.json.parseLeaky(Site, a, text, .{}));
    // The same package and run, the same bytes.
    try std.testing.expectEqualStrings(text, try writeSite(a, try site(a, sample_manifest, config, log, &.{ "knot", "knot_extra" }, sample_systems, sample_run)));
}

test "site.json leaves out what the package does not say, names its license NOASSERTION, and names no docs for a package that exports no module" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const made = try site(a, sample_manifest, .{ .object = &.{} }, "## [1.1.0] - 2026-01-01\n", &.{}, &.{}, sample_run);
    try std.testing.expectEqualStrings(no_license, made.license);
    try std.testing.expect(made.description == null and made.category == null and made.released == null);
    try std.testing.expect(made.docs == null and made.modules.len == 0);
    const text = try writeSite(a, made);
    for ([_][]const u8{ "\"description\"", "\"category\"", "\"released\"", "\"docs\"" }) |absent| try std.testing.expect(std.mem.find(u8, text, absent) == null);
    try std.testing.expectEqualDeep(made, try parseSite(a, text));
}

test "a reader of this schema reads a site.json that holds a field it does not know" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const made = try site(a, sample_manifest, .{ .object = &.{} }, null, &.{"knot"}, &.{}, sample_run);
    const text = try writeSite(a, made);
    const later = try std.mem.concat(a, u8, &.{ "{\"added_later\": [1, 2],", text[1..] });
    try std.testing.expectEqualDeep(made, try parseSite(a, later));
}

test "a package hash names its version; a hash of another form names none" {
    try std.testing.expectEqualStrings("0.15.0", hashVersion("strand-0.15.0-8LNWVihxJwDfnyiFW2IAopol-E-zGg8WgTkod0NIyxDN").?);
    try std.testing.expectEqualStrings("0.7.0-dev.3", hashVersion("shakedown-0.7.0-dev.3-BR8U42nOHACeWEaVduefdoCZ7pmy2kI55wo4oZwMGg5Q").?);
    try std.testing.expect(hashVersion("1220b8b8e8e9a7c5fc3c3f1d6d1f2a8b9c0d1e2f3a4b5c6d7e8f9a0b1c2d3e4f5a6b") == null);
    try std.testing.expect(hashVersion("strand-notaversion-8LNWVihxJwDfnyiFW2IAopol-E-zGg8WgTkod0NIyxDN") == null);
}

test "a release's date is its CHANGELOG section's, and a section with no date gives none" {
    const log = "## [Unreleased]\n\n## [1.2.0] - 2026-12-19\r\n\n## [1.1.0]\n\n## [1.0.0] - soon\n";
    try std.testing.expectEqualStrings("2026-12-19", releasedOn(log, "1.2.0").?);
    try std.testing.expect(releasedOn(log, "1.1.0") == null);
    try std.testing.expect(releasedOn(log, "1.0.0") == null);
    try std.testing.expect(releasedOn(log, "1.2") == null);
    try std.testing.expect(releasedOn(log, "0.9.0") == null);
}

test "a day is written YYYY-MM-DD, UTC" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("1970-01-01", try day(a, try almanac.text.parseTimestamp("1970-01-01T00:00:00Z", .{})));
    try std.testing.expectEqualStrings("2026-12-19", try day(a, try almanac.text.parseTimestamp("2026-12-19T23:59:59Z", .{})));
    // A time east of UTC that is already the next day there is still the day UTC gives.
    try std.testing.expectEqualStrings("2026-12-19", try day(a, try almanac.text.parseTimestamp("2026-12-20T01:00:00+02:00", .{})));
}

test "the configuration's site is one-line text under three keys, and anything else is refused by what is wrong" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: []const u8 = "";
    const none = try describedBy(try src.parseValue(a, "{}"), &problem);
    try std.testing.expectEqualStrings(no_license, none.license);
    for ([_][]const u8{
        \\{"site": "Knots"}
        ,
        \\{"site": {"description": 3}}
        ,
        \\{"site": {"description": "two\nlines"}}
        ,
        \\{"site": {"license": " "}}
        ,
        \\{"site": {"homepage": "https://example.invalid"}}
    }) |bad| {
        problem = "";
        try std.testing.expectError(error.InvalidConfiguration, describedBy(try src.parseValue(a, bad), &problem));
        try std.testing.expect(problem.len != 0);
    }
}

/// The fuzz property of a reader of the schema: any bytes, mutated from `seed`, are refused, or
/// read as a value that, written, reads back as itself.
fn readsBackAsRead(comptime T: type, comptime parse: anytype, comptime write: anytype, seed: []const u8, case: anytype) !void {
    const shake = @import("shakedown");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: [16 * 1024]u8 = undefined;
    const bytes = shake.gen.mutated(case.source, &out, &.{seed});
    const read: T = parse(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        // Refused is one of the two outcomes the property allows: bytes that are not the schema.
        else => return,
    };
    try std.testing.expectEqualDeep(read, try parse(a, try write(a, read)));
}

test "fuzz: site.json, whatever its bytes, is refused or reads back as it was read" {
    const shake = @import("shakedown");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try src.parseValue(a,
        \\{"site": {"description": "Knots, tied.", "category": "data", "license": "MIT"}}
    );
    const example = try writeSite(a, try site(a, sample_manifest, config, "## [1.2.0] - 2026-12-19\n", &.{"knot"}, sample_systems, sample_run));
    try shake.check(std.testing.allocator, example, struct {
        fn run(seed: []const u8, case: *shake.Case) !void {
            try readsBackAsRead(Site, parseSite, writeSite, seed, case);
        }
    }.run, .{});
}

test "fuzz: coverage.json, whatever its bytes, is refused or reads back as it was read" {
    const shake = @import("shakedown");
    const example =
        \\{"schema_version": 1, "commit": "0123abcd", "date": "2026-12-19",
        \\ "totals": {"lines": {"covered": 2, "total": 3}, "branches": {"covered": 1, "total": 2}},
        \\ "files": [{"path": "src/a.zig", "lines": {"covered": 1, "total": 1}, "branches": {"covered": 0, "total": 0}}]}
    ;
    try shake.check(std.testing.allocator, @as([]const u8, example), struct {
        fn run(seed: []const u8, case: *shake.Case) !void {
            try readsBackAsRead(Coverage, parseCoverage, writeCoverage, seed, case);
        }
    }.run, .{});
}
