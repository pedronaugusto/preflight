//! The package's site on GitHub Pages: its API docs and its coverage report, published by one
//! path. The release tier's source checks job builds the docs (`ci-api-docs`: Zig's autodoc of
//! each module the package exports, gathered here by `apiDocs`, beside their archive, which the
//! tag's GitHub Release carries); the nightly's Linux release legs job writes the coverage
//! summary (`ci-coverage`). Each job leaves its part in the package's `directory`, uploaded as
//! its artifact, and the run's pages job (`preflight pages`, `assemble`) makes the site of its
//! own tier's part and the other's last one: a nightly takes the docs from the latest release's
//! archive, a release the coverage from the last nightly's artifact, each through `gh`, the
//! run's token; so does a nightly whose own summary did not reach the job. A site holds what it
//! has: docs alone where no nightly reported, coverage alone before any release. What GitHub did
//! not answer is no absence (`ask`): the job fails, and the site published before it stays. The
//! site's root holds the release's own data (release/data.zig): the `site.json` its docs came
//! with, and the nightly's `coverage.json` beside it, each the file a release attaches, so a
//! package is described one way wherever it is read.
const std = @import("std");
const hold = @import("hold");
const warp = @import("warp");
const src = @import("source.zig");
const seam = @import("input.zig");
const github = @import("github.zig");
const coverage = @import("coverage.zig");
const manifest = @import("manifest.zig");
const release_data = @import("release/data.zig");
const sources = @import("pages/sources.zig");

/// Where, under the package's directory, the jobs leave their parts: the docs (`docs_tree`, the
/// archive `docs_archive`) and the coverage summary (`coverage_summary`).
pub const directory = ".zig-cache/preflight-pages";
pub const docs_tree = "api-docs";
pub const docs_archive = release_data.docs_file;
/// What the docs' part holds in place of the tree where the package exports no module: a
/// program's package has no API to document, and its release publishes no docs, by design.
pub const no_docs = "api-docs.none";
pub const coverage_summary = "coverage.txt";
/// The nightly's artifact holding its coverage summary, which a release's pages job takes.
pub const coverage_artifact = "preflight-coverage";

/// What the site's index shows: the package, its docs and its coverage. Not written: the
/// site's data is the release's (`release_data`).
const Shown = struct {
    name: []const u8,
    /// The version of a release's run; null in a nightly's, whose commit no version names yet.
    version: ?[]const u8,
    /// The commit the run published from.
    commit: []const u8,
    /// The docs' directory under the site, and each module documented there, by name (its
    /// docs at `docs/<module>/`); null before any release, and for a package that exports no
    /// module.
    docs: ?Docs,
    /// The coverage report's directory and its totals; null before any nightly reported.
    coverage: ?Coverage,

    /// `version`: the release's whose docs they are, as its `site.json` says; null without one.
    pub const Docs = struct { path: []const u8, modules: []const []const u8, version: ?[]const u8 = null };
    pub const Coverage = struct { path: []const u8, lines: coverage.Tally, branches: coverage.Tally };
};

/// A module's docs as autodoc wrote them: `NAME=DIR`, as `ci-api-docs` passes each.
fn splitModule(given: []const u8) ?struct { name: []const u8, dir: []const u8 } {
    const at = std.mem.findScalar(u8, given, '=') orelse return null;
    const name = given[0..at];
    if (!safeName(name)) return null;
    return .{ .name = name, .dir = given[at + 1 ..] };
}

/// Whether `name` is a path's one part: no separator, no `.` or `..`, not empty.
fn safeName(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.findAny(u8, name, "/\\\x00") == null;
}

/// The package's modules, as `ci-api-docs` passes them.
pub const Modules = struct {
    /// Each exported one's docs as autodoc wrote them, `NAME=DIR`.
    documented: []const []const u8 = &.{},
    /// The root file of each module of the package's own: the documented ones', in their order, then
    /// those they import.
    roots: []const []const u8 = &.{},
    /// Those modules' imports of each other.
    imports: []const sources.Import = &.{},
};

/// What `apiDocs` wrote: how many modules' docs, and the archive's size.
pub const Archived = struct { modules: usize, bytes: usize };

/// `api-docs`: each documented module's autodoc in `<out>/api-docs/<NAME>`, the viewer as Zig
/// emits it and the sources it reads as `pages/sources.zig` finds them, with an index naming the modules,
/// and the tree's archive at `<out>/api-docs.tar.gz`. With no module, the package exports none:
/// `<out>/api-docs.none` says so in their place, there is nothing for a release to attach, and the
/// answer is null.
pub fn apiDocs(c: *src.Context, out: []const u8, modules: Modules) !?Archived {
    const a = c.a;
    const cwd = std.Io.Dir.cwd();
    const tree = try std.Io.Dir.path.join(a, &.{ out, docs_tree });
    const archive_path = try std.Io.Dir.path.join(a, &.{ out, docs_archive });
    const none_path = try std.Io.Dir.path.join(a, &.{ out, no_docs });
    // One part or the other, never an earlier run's beside this one's.
    try cwd.deleteTree(c.io, tree);
    for ([_][]const u8{ archive_path, none_path }) |path| cwd.deleteFile(c.io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    if (modules.documented.len == 0) {
        try cwd.createDirPath(c.io, out);
        try cwd.writeFile(c.io, .{ .sub_path = none_path, .data = "the package exports no module of its own (b.addModule): no API docs to publish\n" });
        c.report("api-docs: the package exports no module of its own (b.addModule): no API docs to publish\n", .{});
        // A release of it still says what the package is, with no module to name.
        try release_data.writeSiteFile(c, out, &.{});
        return null;
    }
    if (modules.roots.len < modules.documented.len) {
        c.fail("api-docs: {d} --module and {d} --root: each module's root is given, in their order", .{ modules.documented.len, modules.roots.len });
        return null;
    }
    const tracked = try sources.tracked(c) orelse return null;
    // Iterable, as `pack` walks it: a directory opened without `.iterate` is an O_PATH handle
    // on Linux, which a walk cannot read (lseek's EBADF, std's error.Unexpected: warp's
    // release run 47731935188), though macOS reads it.
    var into = try std.Io.Dir.cwd().createDirPathOpen(c.io, tree, .{ .open_options = .{ .iterate = true } });
    defer into.close(c.io);
    var names: std.ArrayList([]const u8) = .empty;
    for (modules.documented, 0..) |given, at| {
        const module = splitModule(given) orelse {
            c.fail("api-docs: `{s}` is no module's docs, NAME=DIR", .{given});
            continue;
        };
        var from = try std.Io.Dir.cwd().openDir(c.io, module.dir, .{ .iterate = true });
        defer from.close(c.io);
        try copyTree(c, from, into, module.name, sources.name);
        const members = try sources.members(c, tracked, module.name, at, modules.roots, modules.imports);
        try into.writeFile(c.io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ module.name, sources.name }), .data = try sources.archive(a, members) });
        try names.append(a, module.name);
    }
    if (c.errors != 0) return null;
    std.mem.sort([]const u8, names.items, {}, lessThan);
    try into.writeFile(c.io, .{ .sub_path = "index.html", .data = try docsIndex(a, names.items) });
    const archive = try pack(c, into);
    try cwd.writeFile(c.io, .{ .sub_path = archive_path, .data = archive });
    c.report("api-docs: {d} modules in {s}, archived as {s}, {d} bytes\n", .{ names.items.len, tree, docs_archive, archive.len });
    // What a release says of the package, naming each module's directory in the archive.
    try release_data.writeSiteFile(c, out, names.items);
    return .{ .modules = names.items.len, .bytes = archive.len };
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// Copies the tree `from` into `to` under `under`, but for its file `but`.
fn copyTree(c: *src.Context, from: std.Io.Dir, to: std.Io.Dir, under: []const u8, but: ?[]const u8) !void {
    try to.createDirPath(c.io, under);
    var walker = try from.walk(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| {
        if (but) |left| if (std.mem.eql(u8, entry.path, left)) continue;
        const target = try std.Io.Dir.path.join(c.a, &.{ under, entry.path });
        switch (entry.kind) {
            .directory => try to.createDirPath(c.io, target),
            .file => from.copyFile(entry.path, to, target, c.io, .{}) catch |err| {
                c.report("api-docs: {s} not copied to {s}: {t}\n", .{ entry.path, target, err });
                return err;
            },
            else => {},
        }
    }
}

/// The tree `dir` as a gzip'd tar, its files by their paths under it in order, each with no
/// owner or time: the same tree is the same archive.
fn pack(c: *src.Context, dir: std.Io.Dir) ![]u8 {
    const a = c.a;
    var paths: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| if (entry.kind == .file) try paths.append(a, try a.dupe(u8, entry.path));
    std.mem.sort([]const u8, paths.items, {}, lessThan);
    var tarred: std.Io.Writer.Allocating = .init(a);
    var tar: hold.tar.Writer = .init(&tarred.writer, &.{}, .{});
    for (paths.items) |path| {
        const bytes = try seam.file(c.io, dir, path, a, .site);
        // A tar names its members with `/`, whatever the system.
        const name = try std.mem.replaceOwned(u8, a, path, std.Io.Dir.path.sep_str, "/");
        try tar.add(.{ .entry = .{ .name = name, .mode = 0o644, .uid = 0, .gid = 0 } }, bytes);
    }
    try tar.finish();
    var compressor: warp.Compressor = try .init(a, .{});
    defer compressor.deinit();
    const out = try a.alloc(u8, warp.Compressor.bound(tarred.written().len, .{ .container = .gzip }));
    return out[0..try compressor.compress(tarred.written(), out, .{ .container = .gzip })];
}

/// The archive `archive` (`pack`'s) written out under `to`: its files alone, each a relative
/// path that stays under it; any other member refuses the archive.
fn unpack(c: *src.Context, archive: []const u8, to: std.Io.Dir) !usize {
    const a = c.a;
    var input: std.Io.Reader = .fixed(archive);
    var inflate_buffer: [(1 << 15) + 4096]u8 = undefined;
    var inflate: warp.Inflate.Reader = try .init(&input, &inflate_buffer, .{ .accept = .gzip });
    const tarred = inflate.interface.allocRemaining(a, .limited(site_limit)) catch |err| switch (err) {
        error.ReadFailed => return inflate.err() orelse err,
        else => |e| return e,
    };
    var members: std.Io.Reader = .fixed(tarred);
    var buffer: [4096]u8 = undefined;
    var reader: hold.tar.Reader = .init(a, &members, &buffer, .{});
    defer reader.deinit();
    var files: usize = 0;
    while (try reader.next()) |entry| {
        if (entry.kind != .file) return error.InvalidDocsArchive;
        var parts = std.mem.splitScalar(u8, entry.name, '/');
        while (parts.next()) |part| if (!safeName(part)) return error.InvalidDocsArchive;
        const bytes = reader.contents().allocRemaining(a, .limited(site_limit)) catch |err| switch (err) {
            error.ReadFailed => return reader.err() orelse err,
            else => |e| return e,
        };
        if (std.Io.Dir.path.dirname(entry.name)) |parent| try to.createDirPath(c.io, parent);
        try to.writeFile(c.io, .{ .sub_path = entry.name, .data = bytes });
        files += 1;
    }
    return files;
}

/// The most a site's file, or its docs' archive whole, may hold.
const site_limit = 256 * 1024 * 1024;

/// What a tier's pages job publishes: its own part, built in its run, and the other's last.
pub const Tier = enum { release, nightly };

/// `pages`: the site at `out`, from the parts `input` holds (the run's artifacts: the docs tree
/// or archive, or `no_docs` where the package exports no module, and the release's
/// `site.json`; the coverage summary and `coverage.json`), the
/// other part's last one fetched through `gh` from `repository` where `input` lacks it, and the
/// package's manifest here for its name and version. `commit` is the run's. Returns whether it
/// made a site: none where a package with no module to document has no coverage yet either, or a
/// nightly has no coverage (its plan has no coverage job without x86_64 Linux) and no release
/// carries docs yet, which is said, not failed; a run with neither part otherwise fails, and so
/// does one whose other part went unread after a wait of each of `waits`: the site it made would take the
/// published one's place without that part.
pub fn assemble(c: *src.Context, tier: Tier, input: []const u8, out: []const u8, repository: ?[]const u8, commit: []const u8, waits: []const std.Io.Duration) !bool {
    const a = c.a;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(c.io, input);
    var given = try cwd.openDir(c.io, input, .{ .iterate = true });
    defer given.close(c.io);
    // The other tier's part, its last: a nightly's docs from the latest release, and the
    // coverage from the last nightly, where this run's own did not reach the job.
    if (repository) |repo| {
        const before = c.errors;
        if (tier == .nightly and !try exists(c, given, docs_tree) and !try exists(c, given, docs_archive)) try latestDocs(c, repo, input, waits);
        if (!try exists(c, given, coverage_summary)) try lastCoverage(c, repo, given, waits);
        if (c.errors != before) return false;
    }
    try cwd.deleteTree(c.io, out);
    var site_dir = try cwd.createDirPathOpen(c.io, out, .{});
    defer site_dir.close(c.io);
    const version = try manifest.version(c);
    var site: Shown = .{ .name = try manifest.name(c), .version = if (tier == .release) version else null, .commit = commit, .docs = null, .coverage = null };
    // The docs: the tree a release's run built, else the latest release's archive.
    if (try exists(c, given, docs_tree)) {
        var tree = try given.openDir(c.io, docs_tree, .{ .iterate = true });
        defer tree.close(c.io);
        try copyTree(c, tree, site_dir, "docs", null);
    } else if (try exists(c, given, docs_archive)) {
        var docs = try site_dir.createDirPathOpen(c.io, "docs", .{});
        defer docs.close(c.io);
        _ = try unpack(c, try seam.file(c.io, given, docs_archive, a, .site), docs);
    }
    if (try exists(c, site_dir, "docs")) {
        var modules: std.ArrayList([]const u8) = .empty;
        var docs = try site_dir.openDir(c.io, "docs", .{ .iterate = true });
        defer docs.close(c.io);
        var entries = docs.iterate();
        while (try entries.next(c.io)) |entry| if (entry.kind == .directory) try modules.append(a, try a.dupe(u8, entry.name));
        std.mem.sort([]const u8, modules.items, {}, lessThan);
        site.docs = .{ .path = "docs/", .modules = modules.items, .version = try docsVersion(c, given) };
    }
    // The coverage: the summary the nightly's job wrote, as its report.
    if (try exists(c, given, coverage_summary)) {
        const text = try seam.document(c.io, given, coverage_summary, a, .whole);
        var report: coverage.Report = .{};
        coverage.merge(a, &report, text) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidSummary => {
                c.fail("pages: {s} is no summary `preflight coverage` wrote", .{coverage_summary});
                return false;
            },
        };
        try coverage.print(c, site.name, &report);
        var report_dir = try site_dir.createDirPathOpen(c.io, "coverage", .{});
        defer report_dir.close(c.io);
        try report_dir.writeFile(c.io, .{ .sub_path = "index.html", .data = try coverageHtml(a, site.name, &report) });
        try report_dir.writeFile(c.io, .{ .sub_path = coverage_summary, .data = text });
        const totals = coverage.totals(report);
        site.coverage = .{ .path = "coverage/", .lines = totals.lines, .branches = totals.branches };
    }
    if (site.docs == null and site.coverage == null) {
        if (try exists(c, given, no_docs)) {
            c.report("pages: nothing to publish yet: {s} exports no module to document, and no nightly has reported coverage\n", .{site.name});
            return false;
        }
        // GitHub answered, both times, that it holds none (`latestDocs`, `lastCoverage`).
        if (tier == .nightly and repository != null) {
            c.report("pages: nothing to publish yet: no release of {s} carries docs, and no nightly has reported coverage\n", .{site.name});
            return false;
        }
        c.fail("pages: nothing to publish: no docs in {s} or from a release, and no coverage summary", .{input});
        return false;
    }
    // The release's data, as the Release holds it, each file only once it reads as the schema.
    if (!try publishData(c, given, site_dir, release_data.site_file)) return false;
    if (site.coverage != null and !try publishData(c, given, site_dir, release_data.coverage_file)) return false;
    try site_dir.writeFile(c.io, .{ .sub_path = "index.html", .data = try siteIndex(a, site) });
    const docs_said = if (site.docs != null) "published" else if (try exists(c, given, no_docs)) "none (it exports no module)" else "none yet";
    c.report("pages: {s} {s}: docs {s}, coverage {s}\n", .{ site.name, version, docs_said, if (site.coverage != null) "published" else "none yet" });
    return true;
}

/// The version of the release `given`'s docs are, as its `site.json` says; null where it holds none,
/// or one `publishData` refuses.
fn docsVersion(c: *src.Context, given: std.Io.Dir) !?[]const u8 {
    if (!try exists(c, given, release_data.site_file)) return null;
    const described = release_data.parseSite(c.a, try seam.file(c.io, given, release_data.site_file, c.a, .site)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return null,
    };
    return described.version;
}

/// Whether the run deploys the site to `repository`'s Pages, as GitHub answers its Pages site: one once its owner
/// enabled Pages (Settings, Pages, source GitHub Actions), and 404 where none did. A site built
/// for a repository with none is uploaded all the same and deployed nowhere: its deploy was
/// refused, "Ensure GitHub Pages has been enabled", in every nightly of a package that had not
/// (preflight's 50414008698, where no package of the family had). Any other answer is unread,
/// which is no reason to skip a deploy: asked again after each of `waits`, the last fails the run.
pub fn deploys(c: *src.Context, repository: []const u8, waits: []const std.Io.Duration) !bool {
    const what = try c.a.print("whether {s} publishes a site", .{repository});
    return switch (try ask(c, what, &.{ "gh", "api", try c.a.print("repos/{s}/pages", .{repository}) }, .listing, &.{"(HTTP 404)"}, waits)) {
        .given => true,
        .none, .unread => false,
    };
}

/// `name`, one of the release's data files, from `given` into the site as it is: none where
/// `given` lacks it, said; false, failed, where it is not the schema's (`release_data`).
fn publishData(c: *src.Context, given: std.Io.Dir, site_dir: std.Io.Dir, name: []const u8) !bool {
    if (!try exists(c, given, name)) {
        c.report("pages: no {s} to publish: no run or release gave one\n", .{name});
        return true;
    }
    const text = try seam.file(c.io, given, name, c.a, .site);
    checkData(c.a, name, text) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => {
            c.fail("pages: {s} is not the release data preflight writes ({t})", .{ name, err });
            return false;
        },
    };
    try site_dir.writeFile(c.io, .{ .sub_path = name, .data = text });
    return true;
}

/// Whether `text` reads as `name`'s schema, as a reader of it reads it.
fn checkData(a: std.mem.Allocator, name: []const u8, text: []const u8) !void {
    if (std.mem.eql(u8, name, release_data.site_file)) {
        _ = try release_data.parseSite(a, text);
    } else _ = try release_data.parseCoverage(a, text);
}

fn exists(c: *src.Context, dir: std.Io.Dir, path: []const u8) !bool {
    dir.access(c.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

/// What GitHub answered through `gh`.
const Answer = union(enum) {
    /// What `gh` wrote.
    given: []const u8,
    /// GitHub has none of what was asked, in gh's words.
    none: []const u8,
    /// Neither, on the last try: the run has failed, naming it.
    unread,
};

/// `argv`, a `gh` command that reads `what`. A failure whose words hold one of `absences` says
/// GitHub has none; any other (a 5xx, a rate limit, no connection) says nothing of what GitHub
/// has, and is asked again after each of `waits`, the last failing the run.
fn ask(c: *src.Context, what: []const u8, argv: []const []const u8, output: seam.Output, absences: []const []const u8, waits: []const std.Io.Duration) !Answer {
    for (0..waits.len + 1) |attempt| {
        if (attempt != 0) try std.Io.sleep(c.io, waits[attempt - 1], .awake);
        const ran = try seam.run(c.a, c.io, .{ .argv = argv, .environ_map = c.environ_map }, output);
        if (@import("conduit").succeeded(ran.term)) return .{ .given = ran.stdout };
        const said = std.mem.trim(u8, ran.stderr, " \n");
        for (absences) |absence| if (std.mem.find(u8, said, absence) != null) return .{ .none = said };
        if (attempt < waits.len) {
            c.report("pages: {s} went unread ({s}); try {d}/{d}\n", .{ what, said, attempt + 2, waits.len + 1 });
        } else c.fail("pages: {s} went unread, asked {d} times ({s}): nothing is published without it, and the published site stays", .{ what, attempt + 1, said });
    }
    return .unread;
}

/// The latest release's docs archive and its `site.json` into `input`, through `gh release
/// download`; none where the package has no release yet, or its release carries none.
fn latestDocs(c: *src.Context, repository: []const u8, input: []const u8, waits: []const std.Io.Duration) !void {
    for ([_]struct { file: []const u8, what: []const u8 }{
        .{ .file = docs_archive, .what = "docs" },
        .{ .file = release_data.site_file, .what = release_data.site_file },
    }) |asset| {
        // A try cut short may leave a part of the file, which the next writes over (--clobber).
        switch (try ask(c, try c.a.print("the latest release's {s}", .{asset.what}), &.{ "gh", "release", "download", "--repo", repository, "--pattern", asset.file, "--dir", input, "--clobber" }, .line, &.{ "release not found", "no assets to download", "no assets match the file pattern" }, waits)) {
            .given => {},
            .none => |said| c.report("pages: no {s} from the latest release ({s})\n", .{ asset.what, said }),
            .unread => return,
        }
    }
}

/// The last nightly's coverage summary and its `coverage.json` into `into`: the newest
/// unexpired `coverage_artifact` a run of `repository`'s own code left on its default branch
/// (`newestOwn`), through `gh api`; none where no nightly left one.
fn lastCoverage(c: *src.Context, repository: []const u8, into: std.Io.Dir, waits: []const std.Io.Duration) !void {
    const a = c.a;
    const described = switch (try ask(c, "the repository's default branch", &.{ "gh", "api", try a.print("repos/{s}", .{repository}) }, .listing, &.{}, waits)) {
        .given => |text| text,
        .none, .unread => return,
    };
    const branch = try src.string(src.get(try src.parseValue(a, described), "default_branch"), "");
    var found: ?i64 = null;
    var page: usize = 1;
    while (found == null) : (page += 1) {
        const listed = switch (try ask(c, "the listing of the nightlies' coverage", &.{ "gh", "api", try a.print("repos/{s}/actions/artifacts?name={s}&per_page={d}&page={d}", .{ repository, coverage_artifact, per_page, page }) }, .listing, &.{}, waits)) {
            .given => |text| text,
            .none, .unread => return,
        };
        const artifacts = try src.items(src.get(try src.parseValue(a, listed), "artifacts"));
        found = try newestOwn(artifacts, branch);
        if (found == null and artifacts.len < per_page) {
            c.report("pages: no coverage from a nightly: none kept\n", .{});
            return;
        }
    }
    const id = found.?; // safe: the loop ends with one found
    // One deleted or expired since the listing is gone (404, 410).
    const zipped = switch (try ask(c, "the last nightly's coverage", &.{ "gh", "api", try a.print("repos/{s}/actions/artifacts/{d}/zip", .{ repository, id }) }, .archive, &.{ "(HTTP 404)", "(HTTP 410)" }, waits)) {
        .given => |bytes| bytes,
        .none => |said| {
            c.report("pages: no coverage from a nightly ({s})\n", .{said});
            return;
        },
        .unread => return,
    };
    var input: std.Io.Reader = .fixed(zipped);
    var buffer: [4096]u8 = undefined;
    var stream: hold.zip.Stream = .init(a, &input, &buffer, .{});
    defer stream.deinit();
    var summary = false;
    while (try stream.next()) |record| {
        const name = record.entry.name;
        if (!std.mem.eql(u8, name, coverage_summary) and !std.mem.eql(u8, name, release_data.coverage_file)) continue;
        const text = stream.contents().allocRemaining(a, .limited(site_limit)) catch |err| switch (err) {
            error.ReadFailed => return stream.err() orelse err,
            else => |e| return e,
        };
        try into.writeFile(c.io, .{ .sub_path = name, .data = text });
        if (std.mem.eql(u8, name, coverage_summary)) summary = true;
    }
    if (!summary) c.report("pages: the last nightly's coverage artifact holds no {s}\n", .{coverage_summary});
}

/// The artifacts on one page of the listing, the API's most.
const per_page = 100;

/// The id of the newest of `artifacts`, a page of GitHub's listing in its order (the newest
/// first), that is kept and that a run of the repository's own code (`github.ownRun`) left on
/// `branch`: the listing holds those of every run, each with the run that left it. Null where
/// the page holds none.
fn newestOwn(artifacts: []const src.Value, branch: []const u8) !?i64 {
    for (artifacts) |artifact| {
        const expired = src.get(artifact, "expired");
        if (expired == .boolean and expired.boolean) continue;
        if (!github.ownRun(artifact, null)) continue;
        const from = src.get(src.get(artifact, "workflow_run"), "head_branch");
        if (from != .string or !std.mem.eql(u8, from.string, branch)) continue;
        return src.integer(src.get(artifact, "id")) orelse error.InvalidArtifactListing;
    }
    return null;
}

// --- The pages ------------------------------------------------------------------------------

const style =
    \\<style>body{font:15px/1.5 system-ui,sans-serif;max-width:60rem;margin:2rem auto;padding:0 1rem}
    \\table{border-collapse:collapse;width:100%}td,th{padding:.25rem .5rem;border-bottom:1px solid #8884;text-align:left}
    \\td.n{text-align:right;font-variant-numeric:tabular-nums}code{font-size:90%}</style>
;

fn escaped(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |byte| switch (byte) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        else => try w.writeByte(byte),
    };
}

fn head(w: *std.Io.Writer, title: []const u8) !void {
    try w.writeAll("<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\"><title>");
    try escaped(w, title);
    try w.writeAll("</title>" ++ style ++ "<body>");
}

/// The site's root: the package, its docs' modules and its coverage's totals.
fn siteIndex(a: std.mem.Allocator, site: Shown) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try head(w, site.name);
    try w.writeAll("<h1>");
    try escaped(w, site.name);
    if (site.version) |version| {
        try w.writeAll(" ");
        try escaped(w, version);
    }
    try w.writeAll("</h1><h2>API docs");
    if (site.docs) |docs| if (docs.version) |version| {
        try w.writeAll(" of ");
        try escaped(w, version);
    };
    try w.writeAll("</h2>");
    if (site.docs) |docs| {
        try w.writeAll("<ul>");
        for (docs.modules) |module| {
            try w.writeAll("<li><a href=\"docs/");
            try escaped(w, module);
            try w.writeAll("/\"><code>");
            try escaped(w, module);
            try w.writeAll("</code></a></li>");
        }
        try w.writeAll("</ul>");
    } else try w.writeAll("<p>None yet: the docs are published with each release.</p>");
    try w.writeAll("<h2>Coverage</h2>");
    if (site.coverage) |covered| {
        try w.print("<p><a href=\"coverage/\">Lines {d}/{d} ({d:.1}%), branches {d}/{d} ({d:.1}%)</a>, from the nightly's tests.</p>", .{ covered.lines.ran, covered.lines.of, covered.lines.percent(), covered.branches.ran, covered.branches.of, covered.branches.percent() });
    } else try w.writeAll("<p>None yet: the nightly publishes it.</p>");
    try w.print("<p><small>Commit <code>{s}</code></small></p></body></html>\n", .{site.commit});
    return out.written();
}

/// The docs' own index, naming each module's.
fn docsIndex(a: std.mem.Allocator, modules: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try head(w, "API docs");
    try w.writeAll("<h1>API docs</h1><ul>");
    for (modules) |module| {
        try w.writeAll("<li><a href=\"");
        try escaped(w, module);
        try w.writeAll("/\"><code>");
        try escaped(w, module);
        try w.writeAll("</code></a></li>");
    }
    try w.writeAll("</ul></body></html>\n");
    return out.written();
}

/// The coverage report: the totals, then each file's lines and branches and the lines it never
/// ran, as ranges.
fn coverageHtml(a: std.mem.Allocator, name: []const u8, report: *coverage.Report) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try head(w, try a.print("{s}: coverage", .{name}));
    const totals = coverage.totals(report.*);
    try w.writeAll("<h1>");
    try escaped(w, name);
    try w.print(": coverage</h1><p>Lines {d}/{d} ({d:.1}%), branches {d}/{d} ({d:.1}%): the lines and branches of the package's own files the nightly's tests ran, of every function's body.</p>", .{ totals.lines.ran, totals.lines.of, totals.lines.percent(), totals.branches.ran, totals.branches.of, totals.branches.percent() });
    try w.writeAll("<table><tr><th>File</th><th>Lines</th><th>%</th><th>Branches</th><th>%</th><th>Lines not run</th></tr>");
    for (report.files.keys(), report.files.values()) |path, f| {
        const l = coverage.lines(f);
        const b = coverage.branches(f);
        try w.writeAll("<tr><td><code>");
        try escaped(w, path);
        try w.print("</code></td><td class=n>{d}/{d}</td><td class=n>{d:.1}</td><td class=n>{d}/{d}</td><td class=n>{d:.1}</td><td>", .{ l.ran, l.of, l.percent(), b.ran, b.of, b.percent() });
        try missed(a, w, f);
        try w.writeAll("</td></tr>");
    }
    try w.writeAll("</table></body></html>\n");
    return out.written();
}

/// The lines of `f` that never ran, ascending, as `3-5, 9`.
fn missed(a: std.mem.Allocator, w: *std.Io.Writer, f: coverage.File) !void {
    var numbers: std.ArrayList(u32) = .empty;
    for (f.lines.keys(), f.lines.values()) |line, ran| if (!ran) try numbers.append(a, line);
    std.mem.sort(u32, numbers.items, {}, std.sort.asc(u32));
    var i: usize = 0;
    while (i < numbers.items.len) {
        var j = i;
        while (j + 1 < numbers.items.len and numbers.items[j + 1] == numbers.items[j] + 1) j += 1;
        if (i != 0) try w.writeAll(", ");
        if (j == i) try w.print("{d}", .{numbers.items[i]}) else try w.print("{d}-{d}", .{ numbers.items[i], numbers.items[j] });
        i = j + 1;
    }
}

test "a repository deploys its site once it answers a Pages site, not where GitHub answers none, and any other answer is asked again before it fails" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // the stand-in for gh is a shell script
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    for ([_]struct { gh: []const u8, deploys: bool, errors: usize, asked: usize }{
        .{ .gh = "echo '{}'\n", .deploys = true, .errors = 0, .asked = 1 },
        // gh's own words for the nightly's repository, which had enabled no Pages.
        .{ .gh = "echo 'gh: Not Found (HTTP 404)' >&2; exit 1\n", .deploys = false, .errors = 0, .asked = 1 },
        .{ .gh = "if [ \"$(wc -l < \"$0.asked\")\" -eq 1 ]; then echo 'gh: Server Error (HTTP 502)' >&2; exit 1; fi\necho '{}'\n", .deploys = true, .errors = 0, .asked = 2 },
        .{ .gh = "echo 'error connecting to api.github.com' >&2; exit 1\n", .deploys = false, .errors = 1, .asked = 3 },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "gh", .data = try std.mem.concat(a, u8, &.{ "#!/bin/sh\necho \"$*\" >> \"$0.asked\"\n", case.gh }), .flags = .{ .permissions = .fromMode(0o755) } });
        var env: std.process.Environ.Map = .init(a);
        try env.put("PATH", try a.print("{s}:/usr/bin:/bin", .{try tmp.dir.realPathFileAlloc(io, ".", a)}));
        var held: std.Io.Writer.Allocating = .init(a);
        var c: src.Context = .{ .a = a, .io = io, .environ_map = &env, .held = &held };
        errdefer std.debug.print("{s}\n", .{held.written()});
        try std.testing.expectEqual(case.deploys, try deploys(&c, "o/r", &.{ .zero, .zero }));
        try std.testing.expectEqual(case.errors, c.errors);
        try std.testing.expectEqual(case.asked, std.mem.count(u8, try seam.file(io, tmp.dir, "gh.asked", a, .record), "\n"));
    }
}

test "a docs archive unpacks to the tree it was packed from, and a member that leaves it is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var c: src.Context = .{ .a = a, .io = std.testing.io };
    try tmp.dir.createDirPath(c.io, "tree/warp");
    try tmp.dir.writeFile(c.io, .{ .sub_path = "tree/warp/index.html", .data = "<html>" });
    try tmp.dir.writeFile(c.io, .{ .sub_path = "tree/warp/sources.tar", .data = "tar" });
    var tree = try tmp.dir.openDir(c.io, "tree", .{ .iterate = true });
    defer tree.close(c.io);
    const archive = try pack(&c, tree);
    // The same tree is the same archive.
    try std.testing.expectEqualSlices(u8, archive, try pack(&c, tree));
    var back = try tmp.dir.createDirPathOpen(c.io, "back", .{});
    defer back.close(c.io);
    try std.testing.expectEqual(@as(usize, 2), try unpack(&c, archive, back));
    try std.testing.expectEqualStrings("tar", try seam.file(c.io, back, "warp/sources.tar", a, .site));
    // A member named out of the tree.
    var tarred: std.Io.Writer.Allocating = .init(a);
    var tar: hold.tar.Writer = .init(&tarred.writer, &.{}, .{});
    try tar.add(.{ .entry = .{ .name = "../escape", .mode = 0o644 } }, "x");
    try tar.finish();
    var compressor: warp.Compressor = try .init(a, .{});
    defer compressor.deinit();
    const bad = try a.alloc(u8, warp.Compressor.bound(tarred.written().len, .{ .container = .gzip }));
    const n = try compressor.compress(tarred.written(), bad, .{ .container = .gzip });
    try std.testing.expectError(error.InvalidDocsArchive, unpack(&c, bad[0..n], back));
}

/// Makes `dir` a repository that tracks what it holds, with none of the user's git settings.
fn track(a: std.mem.Allocator, dir: std.Io.Dir) !void {
    var env = try std.testing.environ.createMap(a);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    for ([_][]const []const u8{ &.{ "git", "init", "-q" }, &.{ "git", "add", "-A" } }) |argv| {
        const ran = try seam.run(a, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir }, .environ_map = &env }, .line);
        if (ran.term != .exited or ran.term.exited != 0) return error.FixtureGitFailed;
    }
}

test "api-docs gathers each module's docs into the tree, an index naming them, and archives the tree" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var c: src.Context = .{ .a = a, .io = std.testing.io };
    try tmp.dir.createDirPath(c.io, "o/1/docs_warp");
    try tmp.dir.writeFile(c.io, .{ .sub_path = "o/1/docs_warp/index.html", .data = "<html>" });
    try tmp.dir.writeFile(c.io, .{ .sub_path = "o/1/docs_warp/sources.tar", .data = "tar" });
    try tmp.dir.createDirPath(c.io, "package/src");
    try tmp.dir.writeFile(c.io, .{ .sub_path = "package/src/warp.zig", .data = "pub const x = 1;\n" });
    var package = try tmp.dir.openDir(c.io, "package", .{});
    defer package.close(c.io);
    try track(a, package);
    c.dir = .of(package);
    const root = try tmp.dir.realPathFileAlloc(c.io, ".", a);
    const out = try std.Io.Dir.path.join(a, &.{ root, "pages" });
    const module = try a.print("warp={s}", .{try std.Io.Dir.path.join(a, &.{ root, "o", "1", "docs_warp" })});
    var held: std.Io.Writer.Allocating = .init(a);
    c.held = &held;
    const written = (try apiDocs(&c, out, .{ .documented = &.{module}, .roots = &.{"src/warp.zig"} })).?;
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try std.testing.expect(std.mem.startsWith(u8, held.written(), "api-docs: 1 modules in "));
    // Autodoc's sources are not published: the package's own are, as `pages/sources.zig` finds them.
    try std.testing.expectEqualStrings(try sources.archive(a, &.{.{ .name = "warp/src/warp.zig", .bytes = "pub const x = 1;\n" }}), try seam.file(c.io, tmp.dir, "pages/api-docs/warp/sources.tar", a, .site));
    try std.testing.expectEqual(written.bytes, (try seam.file(c.io, tmp.dir, "pages/api-docs.tar.gz", a, .site)).len);
    try std.testing.expect(std.mem.find(u8, held.written(), try a.print("api-docs.tar.gz, {d} bytes\n", .{written.bytes})) != null);
    try tmp.dir.access(c.io, "pages/api-docs/index.html", .{});
    // The archive holds the tree: its index and the module's two files.
    var back = try tmp.dir.createDirPathOpen(c.io, "back", .{});
    defer back.close(c.io);
    try std.testing.expectEqual(@as(usize, 3), try unpack(&c, try seam.file(c.io, tmp.dir, "pages/api-docs.tar.gz", a, .site), back));
    // A root git does not track publishes nothing, and says which.
    try package.writeFile(c.io, .{ .sub_path = "src/new.zig", .data = "" });
    try std.testing.expect(try apiDocs(&c, out, .{ .documented = &.{module}, .roots = &.{"src/new.zig"} }) == null);
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    try std.testing.expect(std.mem.find(u8, held.written(), "api-docs: module `warp`: its docs would publish src/new.zig, which git does not track\n") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(c.io, "pages/api-docs.tar.gz", .{}));
}

test "a module's docs are NAME=DIR, its name one part of a path" {
    try std.testing.expectEqualStrings("warp", splitModule("warp=/c/o/1/docs").?.name);
    try std.testing.expectEqualStrings("/c/o/1/docs", splitModule("warp=/c/o/1/docs").?.dir);
    try std.testing.expectEqualStrings("frontend.zig", splitModule("frontend.zig=d").?.name);
    for ([_][]const u8{ "warp", "=d", "../x=d", "a/b=d", "..=d" }) |bad| try std.testing.expect(splitModule(bad) == null);
}

test "the site's pages name what it has, escaped, and a file's lines not run as ranges" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const index = try siteIndex(a, .{ .name = "w<p>", .version = "0.1.0", .commit = "abc", .docs = .{ .path = "docs/", .modules = &.{"warp"} }, .coverage = null });
    try std.testing.expect(std.mem.find(u8, index, "w&lt;p&gt; 0.1.0") != null);
    try std.testing.expect(std.mem.find(u8, index, "href=\"docs/warp/\"") != null);
    try std.testing.expect(std.mem.find(u8, index, "None yet: the nightly publishes it.") != null);
    var report: coverage.Report = .{};
    try coverage.merge(a, &report, "preflight coverage 1\nF src/a.zig\nL 1 1\nL 3 0\nL 4 0\nL 5 0\nL 9 0\nB 1 1 0 1\n");
    const html = try coverageHtml(a, "warp", &report);
    try std.testing.expect(std.mem.find(u8, html, "<td>3-5, 9</td>") != null);
    try std.testing.expect(std.mem.find(u8, html, "Lines 1/5 (20.0%), branches 1/1 (100.0%)") != null);
}

test "a nightly whose latest release carries no docs publishes its coverage alone, the docs named missing" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // the stand-in for gh is a shell script
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    // airlock's nightly 50432227484: its latest release carried no docs archive, and gh said so.
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/gh", .data = "#!/bin/sh\necho 'no assets to download' >&2\nexit 1\n", .flags = .{ .permissions = .fromMode(0o755) } });
    try tmp.dir.createDirPath(io, "package");
    try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = ".{ .name = .airlock, .version = \"0.3.0\", .fingerprint = 0x1, .paths = .{\"\"} }\n" });
    try tmp.dir.createDirPath(io, "in");
    try tmp.dir.writeFile(io, .{ .sub_path = "in/" ++ coverage_summary, .data = "preflight coverage 1\nF src/a.zig\nL 4 1\nL 5 0\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", try a.print("{s}/bin:/usr/bin:/bin", .{root}));
    var held: std.Io.Writer.Allocating = .init(a);
    var package = try tmp.dir.openDir(io, "package", .{});
    defer package.close(io);
    var c: src.Context = .{ .a = a, .io = io, .dir = .of(package), .environ_map = &env, .held = &held };
    try std.testing.expect(try assemble(&c, .nightly, try std.Io.Dir.path.join(a, &.{ root, "in" }), try std.Io.Dir.path.join(a, &.{ root, "site" }), "pedronaugusto/airlock", "abc", &.{}));
    errdefer std.debug.print("{s}\n", .{held.written()});
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try std.testing.expect(std.mem.find(u8, held.written(), "pages: no docs from the latest release (no assets to download)\n") != null);
    try std.testing.expect(std.mem.find(u8, held.written(), "pages: airlock 0.3.0: docs none yet, coverage published\n") != null);
    // No release carried a site.json either: the site has none, said, and no data of its own.
    try std.testing.expect(std.mem.find(u8, held.written(), "pages: no site.json from the latest release (no assets to download)\n") != null);
    try std.testing.expect(std.mem.find(u8, held.written(), "pages: no site.json to publish: no run or release gave one\n") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "site/site.json", .{}));
    try tmp.dir.access(io, "site/coverage/index.html", .{});
}

test "a part GitHub does not answer is asked again, then fails the run with no site made, so the published one stays" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // the stand-in for gh is a shell script
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const summary = "preflight coverage 1\nF src/a.zig\nL 4 1\nL 5 0\n";
    const main = "case \"$*\" in 'api repos/pedronaugusto/airlock') echo '{\"default_branch\":\"main\"}'; exit 0;; esac\n";
    const down = "echo 'HTTP 502: Server Error (https://api.github.com/)' >&2; exit 1\n";
    const Case = struct {
        tier: Tier,
        /// The run's own part.
        part: []const u8,
        /// What the stand-in for gh does, after it has noted that it was asked.
        gh: []const u8,
        made: bool,
        asked: usize,
        said: []const u8,
    };
    for ([_]Case{
        .{ .tier = .nightly, .part = coverage_summary, .gh = down, .made = false, .asked = 3, .said = "pages: the latest release's docs went unread, asked 3 times (HTTP 502: Server Error (https://api.github.com/)): nothing is published without it, and the published site stays\n" },
        .{ .tier = .release, .part = docs_tree ++ "/airlock/index.html", .gh = down, .made = false, .asked = 3, .said = "pages: the repository's default branch went unread, asked 3 times" },
        .{ .tier = .release, .part = docs_tree ++ "/airlock/index.html", .gh = main ++ down, .made = false, .asked = 4, .said = "pages: the listing of the nightlies' coverage went unread, asked 3 times" },
        // The listing answered, and the artifact's zip not.
        .{ .tier = .release, .part = docs_tree ++ "/airlock/index.html", .gh = main ++ "case \"$*\" in *'/zip') " ++ down ++ ";; esac\necho '{\"total_count\":1,\"artifacts\":[{\"id\":7,\"expired\":false,\"workflow_run\":{\"repository_id\":1,\"head_repository_id\":1,\"head_branch\":\"main\"}}]}'\n", .made = false, .asked = 5, .said = "pages: the last nightly's coverage went unread, asked 3 times" },
        // A nightly whose own summary did not reach the job reads the last one kept.
        .{ .tier = .nightly, .part = docs_tree ++ "/airlock/index.html", .gh = main ++ down, .made = false, .asked = 4, .said = "pages: the listing of the nightlies' coverage went unread, asked 3 times" },
        // Answered on the second try: the release carries none, which the site says.
        .{ .tier = .nightly, .part = coverage_summary, .gh = "if [ \"$(wc -l < \"$0.asked\")\" -eq 1 ]; then " ++ down ++ "fi\necho 'no assets match the file pattern' >&2\nexit 1\n", .made = true, .asked = 3, .said = "pages: no docs from the latest release (no assets match the file pattern)\n" },
    }) |case| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "bin");
        try tmp.dir.writeFile(io, .{ .sub_path = "bin/gh", .data = try std.mem.concat(a, u8, &.{ "#!/bin/sh\necho \"$*\" >> \"$0.asked\"\n", case.gh }), .flags = .{ .permissions = .fromMode(0o755) } });
        try tmp.dir.createDirPath(io, "package");
        try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = ".{ .name = .airlock, .version = \"0.3.0\", .fingerprint = 0x1, .paths = .{\"\"} }\n" });
        const part = try std.Io.Dir.path.join(a, &.{ "in", case.part });
        try tmp.dir.createDirPath(io, std.Io.Dir.path.dirname(part).?);
        try tmp.dir.writeFile(io, .{ .sub_path = part, .data = summary });
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        var env: std.process.Environ.Map = .init(a);
        try env.put("PATH", try a.print("{s}/bin:/usr/bin:/bin", .{root}));
        var held: std.Io.Writer.Allocating = .init(a);
        var package = try tmp.dir.openDir(io, "package", .{});
        defer package.close(io);
        var c: src.Context = .{ .a = a, .io = io, .dir = .of(package), .environ_map = &env, .held = &held };
        errdefer std.debug.print("{s}\n", .{held.written()});
        const made = try assemble(&c, case.tier, try std.Io.Dir.path.join(a, &.{ root, "in" }), try std.Io.Dir.path.join(a, &.{ root, "site" }), "pedronaugusto/airlock", "abc", &.{ .zero, .zero });
        try std.testing.expectEqual(case.made, made);
        try std.testing.expectEqual(@as(usize, @intFromBool(!case.made)), c.errors);
        try std.testing.expect(std.mem.find(u8, held.written(), case.said) != null);
        try std.testing.expectEqual(case.asked, std.mem.count(u8, try seam.file(io, tmp.dir, "bin/gh.asked", a, .record), "\n"));
        if (!case.made) try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "site", .{}));
    }
}

test "a nightly's site names the release its docs are, not the version its commit is yet to be" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    const zon = ".{{ .name = .warp, .version = \"{s}\", .fingerprint = 0x1, .paths = .{{\"\"}} }}\n";
    try tmp.dir.createDirPath(io, "package");
    try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = try a.print(zon, .{"0.4.0"}) });
    try tmp.dir.createDirPath(io, "in/" ++ docs_tree ++ "/warp");
    try tmp.dir.writeFile(io, .{ .sub_path = "in/" ++ docs_tree ++ "/warp/index.html", .data = "<html>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "in/" ++ coverage_summary, .data = "preflight coverage 1\nF src/a.zig\nL 4 1\n" });
    // The last release's.
    const described = try release_data.writeSite(a, try release_data.site(a, try a.print(zon, .{"0.3.0"}), .{ .object = &.{} }, null, &.{"warp"}, &.{}, .{ .server = "https://github.com", .repository = "o/warp", .commit = "abc" }));
    try tmp.dir.writeFile(io, .{ .sub_path = "in/" ++ release_data.site_file, .data = described });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var package = try tmp.dir.openDir(io, "package", .{});
    defer package.close(io);
    for ([_]struct { Tier, []const u8 }{ .{ .nightly, "<h1>warp</h1>" }, .{ .release, "<h1>warp 0.4.0</h1>" } }) |case| {
        var held: std.Io.Writer.Allocating = .init(a);
        var c: src.Context = .{ .a = a, .io = io, .dir = .of(package), .held = &held };
        errdefer std.debug.print("{s}\n", .{held.written()});
        try std.testing.expect(try assemble(&c, case[0], try std.Io.Dir.path.join(a, &.{ root, "in" }), try std.Io.Dir.path.join(a, &.{ root, "site" }), null, "abc", &.{}));
        const index = try seam.file(io, tmp.dir, "site/index.html", a, .site);
        try std.testing.expect(std.mem.find(u8, index, case[1]) != null);
        try std.testing.expect(std.mem.find(u8, index, "<h2>API docs of 0.3.0</h2>") != null);
    }
}

test "a nightly of a package that runs no coverage and has no released docs has no site yet, said and not failed" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // the stand-in for gh is a shell script
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    for ([_][]const u8{ "bin", "package", "in" }) |path| try tmp.dir.createDirPath(io, path);
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/gh", .data = "#!/bin/sh\ncase \"$*\" in 'api repos/o/mac') echo '{\"default_branch\":\"main\"}' ;; api*) echo '{\"total_count\":0,\"artifacts\":[]}' ;; *) echo 'release not found' >&2; exit 1 ;; esac\n", .flags = .{ .permissions = .fromMode(0o755) } });
    try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = ".{ .name = .mac, .version = \"0.1.0\", .fingerprint = 0x1, .paths = .{\"\"} }\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", try a.print("{s}/bin:/usr/bin:/bin", .{root}));
    var package = try tmp.dir.openDir(io, "package", .{});
    defer package.close(io);
    for ([_]struct { Tier, usize }{ .{ .nightly, 0 }, .{ .release, 1 } }) |case| {
        var held: std.Io.Writer.Allocating = .init(a);
        var c: src.Context = .{ .a = a, .io = io, .dir = .of(package), .environ_map = &env, .held = &held };
        errdefer std.debug.print("{s}\n", .{held.written()});
        try std.testing.expect(!try assemble(&c, case[0], try std.Io.Dir.path.join(a, &.{ root, "in" }), try std.Io.Dir.path.join(a, &.{ root, "site" }), "o/mac", "abc", &.{}));
        // A release makes its own docs: without them it has failed.
        try std.testing.expectEqual(case[1], c.errors);
        try std.testing.expectEqual(case[0] == .nightly, std.mem.find(u8, held.written(), "pages: nothing to publish yet: no release of mac carries docs, and no nightly has reported coverage\n") != null);
    }
}

test "a release publishes the newest coverage a run of the repository's own left on its default branch, wherever the listing holds it" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // the stand-in for gh is a shell script
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    // A whole page of other runs' artifacts, then the default branch's on the second: another
    // repository's run, a run on another branch, an expired one and one whose run the listing
    // does not name come before it, an older one after.
    var first: std.Io.Writer.Allocating = .init(a);
    try first.writer.writeAll("{\"total_count\":106,\"artifacts\":[");
    for (0..per_page) |i| try first.writer.print("{s}{{\"id\":{d},\"expired\":false,\"workflow_run\":{{\"repository_id\":1,\"head_repository_id\":2,\"head_branch\":\"main\"}}}}", .{ if (i == 0) "" else ",", 200 - i });
    try first.writer.writeAll("]}");
    const second =
        \\{"total_count":106,"artifacts":[
        \\ {"id":9,"expired":false,"workflow_run":{"repository_id":1,"head_repository_id":2,"head_branch":"main"}},
        \\ {"id":8,"expired":false,"workflow_run":{"repository_id":1,"head_repository_id":1,"head_branch":"feature"}},
        \\ {"id":7,"expired":true,"workflow_run":{"repository_id":1,"head_repository_id":1,"head_branch":"main"}},
        \\ {"id":6,"expired":false,"workflow_run":null},
        \\ {"id":5,"expired":false,"workflow_run":{"repository_id":1,"head_repository_id":1,"head_branch":"main"}},
        \\ {"id":4,"expired":false,"workflow_run":{"repository_id":1,"head_repository_id":1,"head_branch":"main"}}]}
    ;
    const summary = "preflight coverage 1\nF src/a.zig\nL 4 1\nL 5 0\n";
    var zip: std.Io.Writer.Allocating = .init(a);
    var writer: hold.zip.Writer = .init(a, &zip.writer, .{});
    try writer.add(.{ .entry = .{ .name = coverage_summary }, .method = .stored }, summary);
    try writer.finish("");
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/first", .data = first.written() });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/second", .data = second });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/zip", .data = zip.written() });
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/gh", .data =
        \\#!/bin/sh
        \\here=${0%/*}
        \\case "$*" in
        \\'api repos/pedronaugusto/airlock') echo '{"id":1,"default_branch":"main"}' ;;
        \\*'&page=1') cat "$here/first" ;;
        \\*'&page=2') cat "$here/second" ;;
        \\'api repos/pedronaugusto/airlock/actions/artifacts/5/zip') cat "$here/zip" ;;
        \\*) echo "unexpected: $*" >&2; exit 1 ;;
        \\esac
        \\
    , .flags = .{ .permissions = .fromMode(0o755) } });
    try tmp.dir.createDirPath(io, "package");
    try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = ".{ .name = .airlock, .version = \"0.3.0\", .fingerprint = 0x1, .paths = .{\"\"} }\n" });
    try tmp.dir.createDirPath(io, "in/" ++ docs_tree ++ "/airlock");
    try tmp.dir.writeFile(io, .{ .sub_path = "in/" ++ docs_tree ++ "/airlock/index.html", .data = "<html>" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    try env.put("PATH", try a.print("{s}/bin:/usr/bin:/bin", .{root}));
    var held: std.Io.Writer.Allocating = .init(a);
    var package = try tmp.dir.openDir(io, "package", .{});
    defer package.close(io);
    var c: src.Context = .{ .a = a, .io = io, .dir = .of(package), .environ_map = &env, .held = &held };
    errdefer std.debug.print("{s}\n", .{held.written()});
    try std.testing.expect(try assemble(&c, .release, try std.Io.Dir.path.join(a, &.{ root, "in" }), try std.Io.Dir.path.join(a, &.{ root, "site" }), "pedronaugusto/airlock", "abc", &.{}));
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try std.testing.expectEqualStrings(summary, try seam.file(io, tmp.dir, "site/coverage/" ++ coverage_summary, a, .site));
}

test "api-docs of a package that exports no module writes no docs and says so in their place, an earlier run's docs gone" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var c: src.Context = .{ .a = a, .io = std.testing.io };
    // An earlier run's docs, from when the package exported a module.
    try tmp.dir.createDirPath(c.io, "pages/" ++ docs_tree ++ "/warp");
    try tmp.dir.writeFile(c.io, .{ .sub_path = "pages/" ++ docs_archive, .data = "old" });
    const out = try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(c.io, ".", a), "pages" });
    var held: std.Io.Writer.Allocating = .init(a);
    c.held = &held;
    try std.testing.expect(try apiDocs(&c, out, .{}) == null);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    // Off GitHub, no run names the repository and the commit `site.json` gives.
    try std.testing.expectEqualStrings("api-docs: the package exports no module of its own (b.addModule): no API docs to publish\n" ++
        "api-docs: site.json not written: no run on GitHub names the repository and the commit\n", held.written());
    try tmp.dir.access(c.io, "pages/" ++ no_docs, .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(c.io, "pages/" ++ docs_archive, .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(c.io, "pages/" ++ docs_tree, .{}));
    // Run again with a module, the record of none goes.
    try tmp.dir.createDirPath(c.io, "o/docs_warp");
    try tmp.dir.writeFile(c.io, .{ .sub_path = "o/docs_warp/index.html", .data = "<html>" });
    try tmp.dir.createDirPath(c.io, "package");
    try tmp.dir.writeFile(c.io, .{ .sub_path = "package/warp.zig", .data = "" });
    var package = try tmp.dir.openDir(c.io, "package", .{});
    defer package.close(c.io);
    try track(a, package);
    c.dir = .of(package);
    try std.testing.expect(try apiDocs(&c, out, .{ .documented = &.{try a.print("warp={s}", .{try tmp.dir.realPathFileAlloc(c.io, "o/docs_warp", a)})}, .roots = &.{"warp.zig"} }) != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(c.io, "pages/" ++ no_docs, .{}));
}

test "api-docs on a run on GitHub writes site.json beside the docs, naming the modules and the archive, or no archive where the package exports no module" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "package/ci");
    try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = ".{ .name = .warp, .version = \"0.3.0\", .fingerprint = 0x1, .minimum_zig_version = \"0.17.1\", .paths = .{\"\"} }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "package/ci/preflight.json", .data = "{\"site\": {\"license\": \"MIT\"}}\n" });
    // The systems it runs on: the run's plan proves these and no other.
    try tmp.dir.writeFile(io, .{ .sub_path = "package/ci/workflow.json", .data = "{\"systems\": [\"x86_64-linux\", \"aarch64-macos\"]}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "package/CHANGELOG.md", .data = "## [Unreleased]\n\n## [0.3.0] - 2026-12-20\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig", .data = "" });
    try tmp.dir.createDirPath(io, "o/docs_warp");
    try tmp.dir.writeFile(io, .{ .sub_path = "o/docs_warp/index.html", .data = "<html>" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const out = try std.Io.Dir.path.join(a, &.{ root, "pages" });
    var env: std.process.Environ.Map = .init(a);
    const path_variable = std.testing.environ.getAlloc(a, "PATH") catch "/usr/bin:/bin";
    try env.put("PATH", path_variable);
    try env.put("GITHUB_REPOSITORY", "o/warp");
    try env.put("GITHUB_SHA", "0123abcd");
    var held: std.Io.Writer.Allocating = .init(a);
    var package = try tmp.dir.openDir(io, "package", .{});
    defer package.close(io);
    try track(a, package);
    var c: src.Context = .{ .a = a, .io = io, .dir = .of(package), .environ_map = &env, .held = &held };
    errdefer std.debug.print("{s}\n", .{held.written()});

    try std.testing.expect(try apiDocs(&c, out, .{ .documented = &.{try a.print("warp={s}", .{try std.Io.Dir.path.join(a, &.{ root, "o", "docs_warp" })})}, .roots = &.{"build.zig"} }) != null);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    const with_docs = try release_data.parseSite(a, try seam.file(io, tmp.dir, "pages/" ++ release_data.site_file, a, .site));
    try std.testing.expectEqualStrings("warp", with_docs.name);
    try std.testing.expectEqualStrings("MIT", with_docs.license);
    try std.testing.expectEqualStrings("2026-12-20", with_docs.released.?);
    try std.testing.expectEqualStrings("https://github.com/o/warp", with_docs.repository);
    try std.testing.expectEqual(@as(usize, 2), with_docs.systems.len);
    try std.testing.expectEqualStrings("aarch64-macos", with_docs.systems[1].name);
    try std.testing.expectEqualStrings("macos-latest", with_docs.systems[1].runner);
    try std.testing.expectEqualStrings(docs_archive, with_docs.docs.?);
    try std.testing.expectEqual(@as(usize, 1), with_docs.modules.len);
    try std.testing.expectEqualStrings("warp/", with_docs.modules[0].docs);

    // A package that exports no module still says what it is, naming no archive: its Release
    // has none (retrofit 0.1.0's).
    try std.testing.expect(try apiDocs(&c, out, .{}) == null);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    const text = try seam.file(io, tmp.dir, "pages/" ++ release_data.site_file, a, .site);
    const without = try release_data.parseSite(a, text);
    try std.testing.expect(without.docs == null and without.modules.len == 0);
    try std.testing.expect(std.mem.find(u8, text, "\"docs\"") == null);
}

test "a release of a package that exports no module publishes its coverage alone, or no site and no failure before any nightly" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "package");
    try tmp.dir.writeFile(io, .{ .sub_path = "package/build.zig.zon", .data = ".{ .name = .retrofit, .version = \"0.1.0\", .fingerprint = 0x1, .paths = .{\"\"} }\n" });
    // The source checks job's part: none, by design (retrofit 0.1.0's release run 50476958558).
    try tmp.dir.createDirPath(io, "in");
    try tmp.dir.writeFile(io, .{ .sub_path = "in/" ++ no_docs, .data = "none\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var held: std.Io.Writer.Allocating = .init(a);
    var package = try tmp.dir.openDir(io, "package", .{});
    defer package.close(io);
    var c: src.Context = .{ .a = a, .io = io, .dir = .of(package), .held = &held };
    const in = try std.Io.Dir.path.join(a, &.{ root, "in" });
    const out = try std.Io.Dir.path.join(a, &.{ root, "site" });
    // No nightly has reported: nothing to publish, said, not failed.
    try std.testing.expect(!try assemble(&c, .release, in, out, null, "abc", &.{}));
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try std.testing.expect(std.mem.find(u8, held.written(), "pages: nothing to publish yet: retrofit exports no module to document, and no nightly has reported coverage\n") != null);
    // With the nightly's coverage, the site holds it alone.
    try tmp.dir.writeFile(io, .{ .sub_path = "in/" ++ coverage_summary, .data = "preflight coverage 1\nF src/a.zig\nL 4 1\nL 5 0\n" });
    try std.testing.expect(try assemble(&c, .release, in, out, null, "abc", &.{}));
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try std.testing.expect(std.mem.find(u8, held.written(), "pages: retrofit 0.1.0: docs none (it exports no module), coverage published\n") != null);
    // Its data is the release's, as given: site.json naming no docs, and coverage.json beside it.
    const manifest_text = try seam.file(io, tmp.dir, "package/build.zig.zon", a, .site);
    const described = try release_data.writeSite(a, try release_data.site(a, manifest_text, .{ .object = &.{} }, null, &.{}, &.{}, .{ .server = "https://github.com", .repository = "o/retrofit", .commit = "abc" }));
    var report: coverage.Report = .{};
    try coverage.merge(a, &report, "preflight coverage 1\nF src/a.zig\nL 4 1\nL 5 0\n");
    const measured = try release_data.writeCoverage(a, try coverage.dataOf(a, report, "abc", "2026-12-20"));
    try tmp.dir.writeFile(io, .{ .sub_path = "in/" ++ release_data.site_file, .data = described });
    try tmp.dir.writeFile(io, .{ .sub_path = "in/" ++ release_data.coverage_file, .data = measured });
    try std.testing.expect(try assemble(&c, .release, in, out, null, "abc", &.{}));
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try std.testing.expectEqualStrings(described, try seam.file(io, tmp.dir, "site/" ++ release_data.site_file, a, .site));
    try std.testing.expectEqualStrings(measured, try seam.file(io, tmp.dir, "site/" ++ release_data.coverage_file, a, .site));
    try std.testing.expect((try release_data.parseSite(a, described)).docs == null);
    // A site.json that is not the schema is not published: the run fails, naming it.
    try tmp.dir.writeFile(io, .{ .sub_path = "in/" ++ release_data.site_file, .data = "{\"name\": \"retrofit\"}" });
    try std.testing.expect(!try assemble(&c, .release, in, out, null, "abc", &.{}));
    try std.testing.expectEqual(@as(usize, 1), c.errors);
    c.errors = 0;
    try tmp.dir.deleteFile(io, "in/" ++ release_data.site_file);
    try tmp.dir.deleteFile(io, "in/" ++ release_data.coverage_file);
    // A run with neither part, and no record that the package exports none, still fails.
    try tmp.dir.deleteFile(io, "in/" ++ no_docs);
    try tmp.dir.deleteFile(io, "in/" ++ coverage_summary);
    try std.testing.expect(!try assemble(&c, .release, in, out, null, "abc", &.{}));
    try std.testing.expectEqual(@as(usize, 1), c.errors);
}
