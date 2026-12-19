//! The package's site on GitHub Pages: its API docs and its coverage report, published by one
//! path. The release tier's source checks job builds the docs (`ci-api-docs`: Zig's autodoc of
//! each module the package exports, gathered here by `apiDocs`, beside their archive, which the
//! tag's GitHub Release carries); the nightly's Linux release legs job writes the coverage
//! summary (`ci-coverage`). Each job leaves its part in the package's `directory`, uploaded as
//! its artifact, and the run's pages job (`preflight pages`, `assemble`) makes the site of its
//! own tier's part and the other's last one: a nightly takes the docs from the latest release's
//! archive, a release the coverage from the last nightly's artifact, each through `gh`, the
//! run's token. A site holds what it has: docs alone where no nightly reported, coverage alone
//! before any release. The site's root names both in `site.json` (`Site`), which the family's
//! catalogue reads.
const std = @import("std");
const hold = @import("hold");
const warp = @import("warp");
const src = @import("source.zig");
const seam = @import("input.zig");
const coverage = @import("coverage.zig");
const manifest = @import("manifest.zig");

/// Where, under the package's directory, the jobs leave their parts: the docs (`docs_tree`, the
/// archive `docs_archive`) and the coverage summary (`coverage_summary`).
pub const directory = ".zig-cache/preflight-pages";
pub const docs_tree = "api-docs";
pub const docs_archive = "api-docs.tar.gz";
pub const coverage_summary = "coverage.txt";
/// The nightly's artifact holding its coverage summary, which a release's pages job takes.
pub const coverage_artifact = "preflight-coverage";

/// The site's own description, its root's `site.json`: what the family's catalogue links.
pub const Site = struct {
    name: []const u8,
    version: []const u8,
    /// The commit the run published from.
    commit: []const u8,
    /// The docs' directory under the site, and each module documented there, by name (its
    /// docs at `docs/<module>/`); null before any release.
    docs: ?Docs,
    /// The coverage report's directory and its totals; null before any nightly reported.
    coverage: ?Coverage,

    pub const Docs = struct { path: []const u8, modules: []const []const u8 };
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

/// `api-docs`: each module's autodoc (`modules`, `NAME=DIR`) copied into `<out>/api-docs/<NAME>`,
/// with an index naming them, and the tree's archive at `<out>/api-docs.tar.gz`.
pub fn apiDocs(c: *src.Context, out: []const u8, modules: []const []const u8) !void {
    const a = c.a;
    const tree = try std.Io.Dir.path.join(a, &.{ out, docs_tree });
    try std.Io.Dir.cwd().deleteTree(c.io, tree);
    // Iterable, as `pack` walks it: a directory opened without `.iterate` is an O_PATH handle
    // on Linux, which a walk cannot read (lseek's EBADF, std's error.Unexpected: warp's
    // release run 47731935188), though macOS reads it.
    var into = try std.Io.Dir.cwd().createDirPathOpen(c.io, tree, .{ .open_options = .{ .iterate = true } });
    defer into.close(c.io);
    var names: std.ArrayList([]const u8) = .empty;
    for (modules) |given| {
        const module = splitModule(given) orelse {
            c.fail("api-docs: `{s}` is no module's docs, NAME=DIR", .{given});
            continue;
        };
        var from = try std.Io.Dir.cwd().openDir(c.io, module.dir, .{ .iterate = true });
        defer from.close(c.io);
        try copyTree(c, from, into, module.name);
        try names.append(a, module.name);
    }
    if (c.errors != 0) return;
    std.mem.sort([]const u8, names.items, {}, lessThan);
    try into.writeFile(c.io, .{ .sub_path = "index.html", .data = try docsIndex(a, names.items) });
    const archive = try pack(c, into);
    try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ out, docs_archive }), .data = archive });
    c.report("api-docs: {d} modules in {s}, archived as {s}\n", .{ names.items.len, tree, docs_archive });
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// Copies the tree `from` into `to` under `under`.
fn copyTree(c: *src.Context, from: std.Io.Dir, to: std.Io.Dir, under: []const u8) !void {
    try to.createDirPath(c.io, under);
    var walker = try from.walk(c.a);
    defer walker.deinit();
    while (try walker.next(c.io)) |entry| {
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
/// or archive, the coverage summary), the other part's last one fetched through `gh` from
/// `repository` where `input` lacks it, and the package's manifest here for its name and
/// version. `commit` is the run's.
pub fn assemble(c: *src.Context, tier: Tier, input: []const u8, out: []const u8, repository: ?[]const u8, commit: []const u8) !void {
    const a = c.a;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(c.io, input);
    var given = try cwd.openDir(c.io, input, .{ .iterate = true });
    defer given.close(c.io);
    // The other tier's part, its last: a nightly's docs from the latest release, a release's
    // coverage from the last nightly.
    if (repository) |repo| switch (tier) {
        .nightly => if (!try exists(c, given, docs_tree) and !try exists(c, given, docs_archive)) try latestDocs(c, repo, input),
        .release => if (!try exists(c, given, coverage_summary)) try lastCoverage(c, repo, given),
    };
    try cwd.deleteTree(c.io, out);
    var site_dir = try cwd.createDirPathOpen(c.io, out, .{});
    defer site_dir.close(c.io);
    var site: Site = .{ .name = try manifest.name(c), .version = try manifest.version(c), .commit = commit, .docs = null, .coverage = null };
    // The docs: the tree a release's run built, else the latest release's archive.
    if (try exists(c, given, docs_tree)) {
        var tree = try given.openDir(c.io, docs_tree, .{ .iterate = true });
        defer tree.close(c.io);
        try copyTree(c, tree, site_dir, "docs");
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
        site.docs = .{ .path = "docs/", .modules = modules.items };
    }
    // The coverage: the summary the nightly's job wrote, as its report.
    if (try exists(c, given, coverage_summary)) {
        const text = try seam.document(c.io, given, coverage_summary, a, .whole);
        var report: coverage.Report = .{};
        coverage.merge(a, &report, text) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidSummary => {
                c.fail("pages: {s} is no summary `preflight coverage` wrote", .{coverage_summary});
                return;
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
        c.fail("pages: nothing to publish: no docs in {s} or from a release, and no coverage summary", .{input});
        return;
    }
    try site_dir.writeFile(c.io, .{ .sub_path = "site.json", .data = try src.writeJson(a, site, .{}) });
    try site_dir.writeFile(c.io, .{ .sub_path = "index.html", .data = try siteIndex(a, site) });
    c.report("pages: {s} {s}: docs {s}, coverage {s}\n", .{ site.name, site.version, if (site.docs != null) "published" else "none yet", if (site.coverage != null) "published" else "none yet" });
}

/// Whether a repository publishes a site, as GitHub answers its Pages site: one once its owner
/// enabled Pages (Settings, Pages, source GitHub Actions), and 404 where none did. A site built
/// for a repository with none is uploaded all the same and deployed nowhere: its deploy was
/// refused, "Ensure GitHub Pages has been enabled", in every nightly of a package that had not
/// (preflight's 50414008698, where no package of the family had). Any other answer is unread,
/// which is no reason to skip a deploy: the job fails.
pub const Publishing = enum { enabled, not_enabled, unread };

/// `answered` and `stderr` are `gh api repos/OWNER/REPO/pages`'s: whether it succeeded, and
/// what it wrote on failing, which names the status as `(HTTP 404)`.
pub fn publishing(answered: bool, stderr: []const u8) Publishing {
    if (answered) return .enabled;
    return if (std.mem.find(u8, stderr, "(HTTP 404)") != null) .not_enabled else .unread;
}

/// Whether the run deploys the site to `repository`'s Pages (`publishing`); an answer that went
/// unread fails the run.
pub fn deploys(c: *src.Context, repository: []const u8) !bool {
    const ran = try seam.run(c.a, c.io, .{ .argv = &.{ "gh", "api", try c.a.print("repos/{s}/pages", .{repository}) }, .environ_map = c.environ_map }, .listing);
    switch (publishing(@import("conduit").succeeded(ran.term), ran.stderr)) {
        .enabled => return true,
        .not_enabled => return false,
        .unread => {
            c.fail("pages: whether {s} publishes a site went unread: {s}", .{ repository, std.mem.trim(u8, ran.stderr, " \n") });
            return false;
        },
    }
}

fn exists(c: *src.Context, dir: std.Io.Dir, path: []const u8) !bool {
    dir.access(c.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

/// The latest release's docs archive into `input`, through `gh release download`; none where
/// the package has no release yet, or its release carries none.
fn latestDocs(c: *src.Context, repository: []const u8, input: []const u8) !void {
    const ran = try seam.run(c.a, c.io, .{ .argv = &.{ "gh", "release", "download", "--repo", repository, "--pattern", docs_archive, "--dir", input }, .environ_map = c.environ_map }, .line);
    if (!@import("conduit").succeeded(ran.term)) c.report("pages: no docs from the latest release ({s})\n", .{std.mem.trim(u8, ran.stderr, " \n")});
}

/// The last nightly's coverage summary into `into`: the newest unexpired `coverage_artifact`
/// of `repository`, through `gh api`; none where no nightly left one.
fn lastCoverage(c: *src.Context, repository: []const u8, into: std.Io.Dir) !void {
    const a = c.a;
    const listed = try seam.run(a, c.io, .{ .argv = &.{ "gh", "api", try a.print("repos/{s}/actions/artifacts?name={s}&per_page=1", .{ repository, coverage_artifact }) }, .environ_map = c.environ_map }, .listing);
    if (!@import("conduit").succeeded(listed.term)) {
        c.report("pages: no coverage from a nightly ({s})\n", .{std.mem.trim(u8, listed.stderr, " \n")});
        return;
    }
    const value = try src.parseValue(a, listed.stdout);
    const artifacts = try src.items(src.get(value, "artifacts"));
    const expired: src.Value = if (artifacts.len == 0) .null_value else src.get(artifacts[0], "expired");
    if (artifacts.len == 0 or (expired == .boolean and expired.boolean)) {
        c.report("pages: no coverage from a nightly: none kept\n", .{});
        return;
    }
    const id = src.integer(src.get(artifacts[0], "id")) orelse return error.InvalidArtifactListing;
    const zipped = try seam.run(a, c.io, .{ .argv = &.{ "gh", "api", try a.print("repos/{s}/actions/artifacts/{d}/zip", .{ repository, id }) }, .environ_map = c.environ_map }, .archive);
    if (!@import("conduit").succeeded(zipped.term)) {
        c.report("pages: the last nightly's coverage was not fetched ({s})\n", .{std.mem.trim(u8, zipped.stderr, " \n")});
        return;
    }
    var input: std.Io.Reader = .fixed(zipped.stdout);
    var buffer: [4096]u8 = undefined;
    var stream: hold.zip.Stream = .init(a, &input, &buffer, .{});
    defer stream.deinit();
    while (try stream.next()) |record| {
        if (!std.mem.eql(u8, record.entry.name, coverage_summary)) continue;
        const text = stream.contents().allocRemaining(a, .limited(site_limit)) catch |err| switch (err) {
            error.ReadFailed => return stream.err() orelse err,
            else => |e| return e,
        };
        try into.writeFile(c.io, .{ .sub_path = coverage_summary, .data = text });
        return;
    }
    c.report("pages: the last nightly's coverage artifact holds no {s}\n", .{coverage_summary});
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
fn siteIndex(a: std.mem.Allocator, site: Site) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try head(w, site.name);
    try w.writeAll("<h1>");
    try escaped(w, site.name);
    try w.writeAll(" ");
    try escaped(w, site.version);
    try w.writeAll("</h1><h2>API docs</h2>");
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

test "a repository deploys its site once it answers a Pages site, not where GitHub answers none, and fails on any other answer" {
    try std.testing.expectEqual(Publishing.enabled, publishing(true, ""));
    // gh's own words for the nightly's repository, which had enabled no Pages.
    try std.testing.expectEqual(Publishing.not_enabled, publishing(false, "gh: Not Found (HTTP 404)\n"));
    try std.testing.expectEqual(Publishing.unread, publishing(false, "gh: Server Error (HTTP 502)\n"));
    try std.testing.expectEqual(Publishing.unread, publishing(false, "error connecting to api.github.com\n"));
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
    const root = try tmp.dir.realPathFileAlloc(c.io, ".", a);
    const out = try std.Io.Dir.path.join(a, &.{ root, "pages" });
    const module = try a.print("warp={s}", .{try std.Io.Dir.path.join(a, &.{ root, "o", "1", "docs_warp" })});
    var held: std.Io.Writer.Allocating = .init(a);
    c.held = &held;
    try apiDocs(&c, out, &.{module});
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try std.testing.expect(std.mem.startsWith(u8, held.written(), "api-docs: 1 modules in "));
    try std.testing.expectEqualStrings("tar", try seam.file(c.io, tmp.dir, "pages/api-docs/warp/sources.tar", a, .site));
    try tmp.dir.access(c.io, "pages/api-docs/index.html", .{});
    // The archive holds the tree: its index and the module's two files.
    var back = try tmp.dir.createDirPathOpen(c.io, "back", .{});
    defer back.close(c.io);
    try std.testing.expectEqual(@as(usize, 3), try unpack(&c, try seam.file(c.io, tmp.dir, "pages/api-docs.tar.gz", a, .site), back));
}

test "a module's docs are NAME=DIR, its name one part of a path" {
    try std.testing.expectEqualStrings("warp", splitModule("warp=/c/o/1/docs").?.name);
    try std.testing.expectEqualStrings("/c/o/1/docs", splitModule("warp=/c/o/1/docs").?.dir);
    try std.testing.expectEqualStrings("gantry.zig", splitModule("gantry.zig=d").?.name);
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
    try assemble(&c, .nightly, try std.Io.Dir.path.join(a, &.{ root, "in" }), try std.Io.Dir.path.join(a, &.{ root, "site" }), "pedronaugusto/airlock", "abc");
    errdefer std.debug.print("{s}\n", .{held.written()});
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    try std.testing.expect(std.mem.find(u8, held.written(), "pages: no docs from the latest release (no assets to download)\n") != null);
    try std.testing.expect(std.mem.find(u8, held.written(), "pages: airlock 0.3.0: docs none yet, coverage published\n") != null);
    const site = try seam.file(io, tmp.dir, "site/site.json", a, .site);
    try std.testing.expect(std.mem.find(u8, site, "\"docs\":null") != null);
    try tmp.dir.access(io, "site/coverage/index.html", .{});
}
