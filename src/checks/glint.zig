//! The code rules are glint's. This is the linter that runs them for a
//! repository: its glint.json's policy over the repository's files, in one
//! project glint holds in memory, so that nothing stands between a finding
//! and the gate, and a run that did not finish is not a run that passed.
const std = @import("std");
const aegis = @import("aegis");
const glint = @import("glint");
const src = @import("source.zig");
const seam = @import("input.zig");
const family = @import("../family.zig");
const lint_policy = @import("lint_policy.zig");
const Policy = lint_policy.Policy;
pub const assembly = @import("glint/assembly.zig");

test {
    _ = assembly;
}

pub const Inputs = struct {
    gpa: std.mem.Allocator,
    /// The package's policy as its files give it (`lint_policy.read`), which the run gives the
    /// rules its packages declare.
    policy: *Policy,
    /// Whose floor the policy is held to (`ci/preflight.json`'s `policy`).
    held: family.Policy = .adapt,
    build: assembly.Build = .{},
    /// Apply the findings' fixes to the package's sources (`zig build fix`).
    fix: bool = false,
    /// The release tier's bar: every shipped ban's finding fails, the reported ones too. The
    /// family's policy holds it in every tier; without it a landing only reads the reported ones.
    release: bool = false,
    /// The package's compiled roots (`--compiled`): binaries its build compiled with Zig's
    /// self-hosted x86_64 backend, for each system: its test roots and the root that references
    /// its exported modules' public declarations. A site a ban decides by a type is decided where a
    /// root holds its function, on each system one does, and counted not reached where none does.
    compiled: []const Root = &.{},
    /// The project's own compiled rules (`Config.lint_rules`), run beside glint's and the
    /// packages'.
    project_rules: []const glint.ProjectRule = &.{},
};

/// How many lines of one kind a run prints before it counts the rest.
const printed = 25;

/// Fails the run on a finding the policy gates and on any analysis glint
/// did not finish: a file it could not parse or lower, work it ran out of
/// budget for, a site a gating rule could not decide, a suppression that
/// suppresses nothing.
pub fn check(c: *src.Context, inputs: Inputs) !void {
    const chosen = inputs.policy;
    const paths = (try assembly.select(c, chosen)) orelse return;
    const known = (try knownFindings(c, chosen)) orelse return;
    var assembled = (try assembly.assemble(c, inputs.gpa, chosen, paths, inputs.build)) orelse return;
    defer assembled.deinit();
    // The rules the program's packages declare join the policy, and every name glint itself
    // does not have resolves against them.
    const declared = glint.packageRules(c.a, &assembled.project) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        // Two packages with one rule id, else more rules than ids.
        error.InvalidSelection => {
            if (try glint.packageClash(c.a, &assembled.project)) |clash| {
                const first, const second = clash.files;
                c.fail("glint: `{s}` is declared by two packages, in {s} and in {s}: a run reads one rule under an id", .{ clash.id, assembled.project.at(first).input.name, assembled.project.at(second).input.name });
            } else c.fail("glint: the program's packages declare more rules than glint has ids for", .{});
            return;
        },
        else => {
            c.fail("glint: the packages' lint_rules could not be read ({t})", .{err});
            return;
        },
    };
    if (!try lint_policy.resolve(c, chosen, inputs.held, declared, inputs.project_rules)) return;
    var files: std.ArrayList(glint.FileConfig) = .empty;
    for (assembled.selected, 0..) |file, index| {
        try files.append(c.a, .{ .file = try assembled.project.fileAt(index), .config = try chosen.forFile(c.a, file.path) });
    }
    var report = (judged(c, inputs, &assembled.project, .{
        .config = chosen.config(),
        .project_rules = inputs.project_rules,
        .files = files.items,
        .io = c.io,
        .known = known,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => {
            c.fail("glint: the run did not finish ({t})", .{err});
            return;
        },
    }) orelse return;
    defer report.deinit();
    // The run read every file the lint checks: an entry of one it did not is of a file that is gone.
    try glint.Known.settle(&report, c.io, c.directory(), known, true);
    const kept = upstreamCopies(c, chosen);
    if (inputs.fix) try applyFixes(c, kept, &assembled.project, &report);
    judge(c, chosen, declared, kept, &assembled.project, &report, inputs.release or inputs.held == .family);
    if (inputs.held == .family) cleanUnder(c, chosen, declared, kept, &assembled.project, &report);
    assertions(c, &assembled.project, &report);
}

/// The package's known findings, from the file its glint.json names (`known`): none where it names
/// none. Null where the file is not there or is refused, which is failed.
fn knownFindings(c: *src.Context, chosen: *const Policy) !?[]const glint.Known.Entry {
    const path = chosen.known() orelse return &.{};
    const bytes = seam.document(c.io, c.directory(), path, c.a, .whole) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => {
            c.fail("glint.json: known: {s}: not read ({t})", .{ path, err });
            return null;
        },
    };
    var problem: glint.Known.Problem = .{};
    return glint.Known.parse(c.a, bytes, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidKnown => {
            c.fail("{s}:{d}:{d}: {s}", .{ path, problem.line, problem.column, problem.why });
            return null;
        },
    };
}

/// Writes each source glint's fixes change (`zig build fix`): the deterministic answers and an
/// unused escape gone. The run's report is the one before them; the next lint reads what is
/// left. An upstream's unchanged copy (`kept`) is left as its upstream wrote it: edited, it
/// would be the package's own code, its entry's SHA-256 another file's.
fn applyFixes(c: *src.Context, kept: []const Policy.Vendored, project: *const glint.Project, report: *const glint.Report) !void {
    const changed = try glint.Fix.apply(c.a, project, report);
    var made: usize = 0;
    for (changed) |file| {
        const path = project.at(file.file).input.name;
        if (copyOf(kept, path)) |entry| {
            c.report("preflight: fix: {s}: {s}'s file, kept as it wrote it: its {d} sites are its upstream's to change\n", .{ path, entry.upstream, file.edits });
            continue;
        }
        if (!writeFixed(c, path, project.at(file.file).input.bytes, file.bytes)) continue;
        made += file.edits;
    }
    c.report("preflight: glint: fixed {d} sites in {d} files; what follows is the run before them\n", .{ made, changed.len });
}

/// Puts `fixed` in place of the package's source at `path`, whole, by glint's own write: one that
/// fails, or a machine that stops, leaves the file as it was. Whether it was written: a file that
/// is no longer `source`, what the fix was made from, is left, named.
fn writeFixed(c: *src.Context, path: []const u8, source: []const u8, fixed: []const u8) bool {
    const written = replace(c, path, source, fixed) catch |err| {
        c.fail("fix: {s}: the fixed source was not written ({t})", .{ path, err });
        return false;
    };
    if (!written) c.fail("fix: {s}: it changed since it was read, so it is left as it is; run fix again", .{path});
    return written;
}

fn replace(c: *src.Context, path: []const u8, source: []const u8, fixed: []const u8) !bool {
    // glint names the file from the working directory, which the package's need not be.
    const at = try c.directory().realPathFileAlloc(c.io, path, c.a);
    return glint.Fix.write(c.a, c.io, at, source, fixed);
}

/// `zig build fix`'s first act: each source in a form this Zig release took out of the language
/// (`a ** n`), which does not parse, rewritten by glint (`glint.Dropped`) and written, before the
/// configured build or the compiled roots read it, as neither could. A site glint does not
/// rewrite is named; the lint after it reports the file as Zig's parser does. An upstream's
/// unchanged copy among `copies` is left as its upstream wrote it, and named.
pub fn repairDropped(c: *src.Context, sources: []const src.Source, copies: []const Policy.Vendored) !void {
    var rewritten: usize = 0;
    var files: usize = 0;
    for (sources) |source| {
        if (source.tree.errors.len == 0) continue;
        if (copyOf(copies, source.path)) |entry| if (entry.unchanged(source.text)) {
            c.report("preflight: fix: {s}: {s}'s file, kept as it wrote it: a new copy of its upstream changes it\n", .{ source.path, entry.upstream });
            continue;
        };
        const repaired = try glint.Dropped.repair(c.a, source.text);
        for (repaired.left) |site| {
            const line = 1 + std.mem.count(u8, source.text[0..site.offset], "\n");
            c.report("preflight: fix: {s}:{d}: {s}\n", .{ source.path, line, site.form.byHand() });
        }
        if (repaired.rewritten == 0) continue;
        if (!writeFixed(c, source.path, source.text, repaired.text)) continue;
        rewritten += repaired.rewritten;
        files += 1;
    }
    if (rewritten != 0) c.report("preflight: fix: rewrote {d} sites of forms this Zig took out of the language in {d} files\n", .{ rewritten, files });
}

/// glint's assertion counts, each call by the declaration it resolves to
/// (std's `debug.assert`, and what a package names in its place), never by its
/// spelling: a report, never a gate, since a count says nothing of what an
/// assertion checks. In a hosted job the per-file table goes to its summary.
fn assertions(c: *src.Context, project: *const glint.Project, report: *const glint.Report) void {
    const metrics = report.metrics orelse return;
    const t = metrics.total;
    c.report("preflight: assertions: {d} in {d} functions, {d} of them with one\n", .{ t.total(), t.functions, t.asserted });
    const path = c.summary_path orelse return;
    var text: std.Io.Writer.Allocating = .init(c.a);
    text.writer.writeAll("\nAssertions (report only)\n\n| File | Functions | With one | Assertions |\n|---|---:|---:|---:|\n") catch @panic("OOM");
    for (metrics.files) |file| {
        const n = file.counts;
        if (n.functions == 0) continue;
        text.writer.print("| `{s}` | {d} | {d} | {d} |\n", .{ project.at(file.file).input.name, n.functions, n.asserted, n.total() }) catch @panic("OOM");
    }
    // The summary is a copy for the hosted job: one not written leaves the line printed above.
    appendTo(c.*, c.directory(), path, text.written()) catch |err| c.report("preflight: assertions: the job's summary {s} was not written ({t})\n", .{ path, err });
}

fn judge(c: *src.Context, chosen: *const Policy, declared: []const glint.RuleDefinition, kept: []const Policy.Vendored, project: *const glint.Project, report: *const glint.Report, release: bool) void {
    var failing: usize = 0;
    var warned: usize = 0;
    var shown: std.AutoHashMapUnmanaged(glint.Rule, usize) = .empty;
    // Every finding, where the run prints the first `printed` of a rule.
    var all: std.Io.Writer.Allocating = .init(c.a);
    var held = false;
    var summed: std.array_hash_map.Auto(glint.Rule, Summed) = .empty;
    const carried = c.a.alloc(usize, kept.len) catch @panic("OOM");
    @memset(carried, 0);
    for (report.diagnostics) |d| {
        const file = project.at(d.span.file).input.name;
        const on = onSystems(c, d.systems);
        all.writer.print("{s}: {s}:{d}:{d}: {s}{s}", .{ d.name, file, d.span.line, d.span.column, d.message, on }) catch @panic("OOM");
        // A finding in an upstream's unchanged file is the upstream's, which its verification
        // carries: whatever the rule, the copy is its upstream's text, as go vet and cargo leave
        // vendored code to its authors.
        if (for (kept, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.path, file)) break i;
        } else null) |at| {
            all.writer.print(" (vendored: carried by {s}'s verification)\n", .{kept[at].upstream}) catch @panic("OOM");
            carried[at] += 1;
            continue;
        }
        all.writer.writeByte('\n') catch @panic("OOM");
        const fails = chosen.fails(d.rule, d.level, release);
        // A ban the profile leaves reported is one line, after these: its sites are in the list.
        if (!fails and std.mem.findScalar(glint.Rule, chosen.summed(), d.rule) != null) {
            const sum = summed.getOrPutValue(c.a, d.rule, .{ .first = d }) catch @panic("OOM");
            sum.value_ptr.sites += 1;
            warned += 1;
            continue;
        }
        const seen = shown.getOrPutValue(c.a, d.rule, 0) catch null;
        if (seen) |count| {
            count.value_ptr.* += 1;
            if (count.value_ptr.* == printed + 1) c.report("glint: more {s} follow\n", .{d.name});
            held = held or count.value_ptr.* > printed;
        }
        const quiet = if (seen) |count| count.value_ptr.* > printed else false;
        if (fails) {
            if (quiet) c.errors += 1 else c.fail("{s}: {s}:{d}:{d}: {s}{s}", .{ d.name, file, d.span.line, d.span.column, d.message, on });
            failing += 1;
        } else {
            if (!quiet) {
                c.report("glint: {s}: {s}:{d}:{d}: {s}{s}\n", .{ d.name, file, d.span.line, d.span.column, d.message, on });
                c.notes += 1;
            }
            warned += 1;
        }
    }

    for (kept, carried) |entry, count| c.report("preflight: vendored: {s}: {d} findings, carried by {s}'s verification: {s}\n", .{ entry.path, count, entry.upstream, entry.verification });
    // Every list is the run's own, written whether or not the run prints all of it: a list
    // an earlier run left would read as this run's.
    const findings_at = writeList(c, findings_path, all.written());
    for (summed.values()) |ban| {
        c.report("glint: {s}: {d} site{s}, only reported: {s}\n", .{ ban.first.name, ban.sites, if (ban.sites == 1) "" else "s", ban.first.bug_class });
        c.notes += 1;
    }
    if (held or summed.count() != 0) c.report("glint: every finding: {s}\n", .{findings_at});
    for (report.known.over) |entry| c.report("glint: known: {s}: {s}: {d} known of `{s}`, and {d} are here: which is new cannot be told, so none is held\n", .{ entry.file, entry.rule, entry.count, entry.code, entry.lines.len });

    var unfinished: usize = 0;
    // Every run error, where the run prints the first `printed`: glint's output is findings,
    // reports and run errors, and a run error stops the run.
    var sites: std.Io.Writer.Allocating = .init(c.a);
    for (report.errors) |run_error| {
        const start = sites.written().len;
        if (run_error.file) |file| {
            sites.writer.print("glint: error: {s}: {s}\n", .{ project.at(file).input.name, run_error.why }) catch @panic("OOM");
        } else sites.writer.print("glint: error: {s}\n", .{run_error.why}) catch @panic("OOM");
        if (unfinished < printed) c.report("{s}", .{sites.written()[start..]});
        unfinished += 1;
    }
    for (report.malformed) |entry| {
        const start = sites.written().len;
        sites.writer.print("glint: incomplete: {s}:{d}: malformed: {s}\n", .{ project.at(entry.span.file).input.name, entry.span.line, entry.why }) catch @panic("OOM");
        if (unfinished < printed) c.report("{s}", .{sites.written()[start..]});
        unfinished += 1;
    }
    for (report.stale) |stale| {
        const start = sites.written().len;
        sites.writer.print("glint: incomplete: {s}:{d}: {s} suppression suppresses nothing\n", .{ project.at(stale.span.file).input.name, stale.span.line, stale.name }) catch @panic("OOM");
        if (unfinished < printed) c.report("{s}", .{sites.written()[start..]});
        unfinished += 1;
    }
    for (report.known.gone) |entry| {
        const start = sites.written().len;
        sites.writer.print("glint: incomplete: known: {s}: {s}: {d} known of `{s}`, and {d} are here: take the rest out of {s}\n", .{ entry.file, entry.rule, entry.count, entry.code, entry.there, chosen.known().? }) catch @panic("OOM");
        if (unfinished < printed) c.report("{s}", .{sites.written()[start..]});
        unfinished += 1;
    }
    const sites_at = writeList(c, sites_path, sites.written());
    if (unfinished > printed) {
        summarizeSites(c, sites.written());
        c.report("glint: {d} more incomplete sites; all {d}: {s}\n", .{ unfinished - printed, unfinished, sites_at });
    }
    if (!report.complete) {
        c.fail("glint: the run did not complete ({d} run errors, malformed or stale suppressions and known findings that are gone, {d} of them suppressions that suppress nothing): an incomplete run is not a pass", .{ unfinished, report.stale_suppressions });
    }
    c.report("preflight: glint: {d} files, {d} findings fail, {d} reported, {d} suppressed, {d} incomplete\n", .{ project.count(), failing, warned, report.suppressed, unfinished });
    notReached(c, chosen, declared, report.not_reached, release);
    counted(c, "not read, of the bans that only report here (glint does not resolve what it reads there)", report.unread);
    counted(c, "known findings held, which fail nothing", report.known.held);
    byRule(c, declared, shown);
}

/// The findings of a ban that only reports: how many, and the first.
const Summed = struct { sites: usize = 0, first: glint.Report.Diagnostic };

/// One line of `rules`, each with its sites, after `what`; nothing where there are none.
fn counted(c: *src.Context, what: []const u8, rules: []const glint.Report.RuleSites) void {
    if (rules.len == 0) return;
    var line: std.Io.Writer.Allocating = .init(c.a);
    for (rules, 0..) |rule, i| line.writer.print("{s}{s} {d}", .{ if (i == 0) "" else ", ", rule.name, rule.sites }) catch @panic("OOM");
    c.report("preflight: glint: {s}: {s}\n", .{ what, line.written() });
}

/// A compiled root and the system it was compiled for: none for the roots of a run that names
/// none, which all do or none does.
pub const Root = struct { system: ?std.Target.Os.Tag = null, path: []const u8 };

/// The systems whose code an everyday lint takes types from, of those the package names: a landing's
/// lint, and the desk's. Each costs a compile of the package's API and tests, cold and after a change,
/// so the others' code is read at the release tier's bar (`-Dci-release`), at which the release and
/// the nightly tiers run the lint. Windows is here because its code is the most a package has besides
/// Linux's: read too, it brings within reach half or more of what Linux alone leaves in most packages that
/// have such code. After a line more in one file relic's lint took 98 s of CPU for
/// Linux alone, 180 with Windows, 275 with macOS and 349 with FreeBSD.
pub const everyday_systems = [_]std.Target.Os.Tag{ .linux, .windows };

/// glint's report over `project`, each system judged with its own roots, which are read when its
/// turn comes and let go after it, so a run holds one system's at a time (relic's three together
/// are 9 GB of objects). Null where a root was not read, which is said.
fn judged(c: *src.Context, inputs: Inputs, project: *const glint.Project, options: glint.RunOptions) !?glint.Report {
    const tags = try c.a.alloc(?std.Target.Os.Tag, inputs.compiled.len);
    for (inputs.compiled, tags) |root, *tag| tag.* = root.system;
    var runner: glint.Runner = undefined;
    try runner.begin(inputs.gpa, project, options);
    defer runner.deinit();
    for (try glint.Runner.inOrder(c.a, tags)) |tag| {
        var paths: std.ArrayList([]const u8) = .empty;
        for (inputs.compiled) |root| if (root.system == tag) try paths.append(c.a, root.path);
        const roots = (try loadCompiled(c, inputs.gpa, paths.items)) orelse return null;
        defer for (roots) |*root| root.deinit();
        const compiled: []*const glint.Compiled = try c.a.alloc(*const glint.Compiled, roots.len);
        for (compiled, roots) |*one, *root| {
            root.system = tag;
            one.* = root;
        }
        try runner.judge(tag, compiled);
    }
    return try runner.finish();
}

/// What a finding that does not hold on every system judged says after its message.
fn onSystems(c: *src.Context, systems: []const std.Target.Os.Tag) []const u8 {
    var said: std.Io.Writer.Allocating = .init(c.a);
    for (systems, 0..) |system, i| said.writer.print("{s}{t}", .{ if (i == 0) " (on " else ", ", system }) catch @panic("OOM");
    if (systems.len != 0) said.writer.writeByte(')') catch @panic("OOM");
    return said.written();
}

/// The compiled roots at `paths`, each read by glint's one loader with its files named under
/// the package's directory, as the build compiled them there. One that is not such a root fails
/// the run, named: the build made it, so it must load. Null when one failed.
fn loadCompiled(c: *src.Context, gpa: std.mem.Allocator, paths: []const []const u8) !?[]glint.Compiled {
    if (paths.len == 0) return &.{};
    const root = try c.directory().realPathFileAlloc(c.io, ".", c.a);
    const roots = try c.a.alloc(glint.Compiled, paths.len);
    for (paths, roots, 0..) |path, *loaded, at| loaded.* = glint.Compiled.load(gpa, c.io, path, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => {
            for (roots[0..at]) |*made| made.deinit();
            c.fail("glint: compiled root {s}: not read ({t}): it is no x86_64 binary of Zig's self-hosted backend with its DWARF", .{ path, err });
            return null;
        },
    };
    return roots;
}

/// The sites each ban read in code no compiled root holds, said by rule: never a finding and
/// never a pass, counted, so a run whose ban sites went undecided says so. Those of a rule whose
/// finding fails this run are said of a lint that passes too: its green is not theirs.
fn notReached(c: *src.Context, chosen: *const Policy, declared: []const glint.RuleDefinition, rules: []const glint.Report.RuleSites, release: bool) void {
    var gating: std.Io.Writer.Allocating = .init(c.a);
    var reporting: std.Io.Writer.Allocating = .init(c.a);
    for (rules) |rule| {
        const line = if (failsNamed(chosen, declared, rule.name, release)) &gating else &reporting;
        line.writer.print("{s}{s} {d}", .{ if (line.written().len == 0) "" else ", ", rule.name, rule.sites }) catch @panic("OOM");
    }
    if (gating.written().len != 0) {
        c.report("preflight: glint: not reached (no compiled root holds them): {s}\n", .{gating.written()});
        c.notes += 1;
    }
    if (reporting.written().len != 0) c.report("preflight: glint: not reached, of the rules that only report here: {s}\n", .{reporting.written()});
}

/// Names the rules the family's policy reports (`lint_policy.reported`) that find nothing in the
/// package, for it to gate them. A rule with a site this run did not decide, or one the package
/// carries as known, is none of them. A vendored copy's finding fails at no level, so it is no place of the
/// package's.
fn cleanUnder(c: *src.Context, chosen: *const Policy, declared: []const glint.RuleDefinition, kept: []const Policy.Vendored, project: *const glint.Project, report: *const glint.Report) void {
    if (!report.complete) return;
    var line: std.Io.Writer.Allocating = .init(c.a);
    for (lint_policy.reported) |name| {
        const rule = ruleNamed(declared, name) orelse continue;
        if (chosen.config().level(rule) != .report) continue;
        const found = for (report.diagnostics) |d| {
            if (d.rule == rule and copyOf(kept, project.at(d.span.file).input.name) == null) break true;
        } else false;
        if (found or hasSites(report.not_reached, name) or hasSites(report.unread, name) or hasSites(report.known.held, name)) continue;
        line.writer.print("{s}{s}", .{ if (line.written().len == 0) "" else ", ", name }) catch @panic("OOM");
    }
    if (line.written().len == 0) return;
    c.report("preflight: glint: no place left of {s}: set it to gate in {s}, so that none comes back\n", .{ line.written(), Policy.document_path });
    // Seen in a passing lint too, which holds the rest back.
    c.notes += 1;
}

fn hasSites(rules: []const glint.Report.RuleSites, name: []const u8) bool {
    for (rules) |rule| if (std.mem.eql(u8, rule.name, name)) return rule.sites != 0;
    return false;
}

/// The rule `name` names: one of glint's, or one a package of the program declares.
fn ruleNamed(declared: []const glint.RuleDefinition, name: []const u8) ?glint.Rule {
    if (std.meta.stringToEnum(glint.Rule, name)) |rule| return rule;
    for (declared) |definition| if (std.mem.eql(u8, definition.name, name)) return definition.id;
    return null;
}

/// Whether a finding of the rule `name` fails this run. A project's own compiled rule, which
/// `ruleNamed` does not know, does.
fn failsNamed(chosen: *const Policy, declared: []const glint.RuleDefinition, name: []const u8, release: bool) bool {
    const rule = ruleNamed(declared, name) orelse return true;
    return chosen.fails(rule, chosen.config().level(rule), release);
}

/// The vendored files that are still their upstream's copy, by the SHA-256 their entries record.
/// One that is not fails the run: changed, it is the package's own code, and its danger sites
/// need their own reasons.
fn upstreamCopies(c: *src.Context, chosen: *const Policy) []const Policy.Vendored {
    var out: std.ArrayList(Policy.Vendored) = .empty;
    for (chosen.vendored()) |entry| {
        const bytes = seam.document(c.io, c.directory(), entry.path, c.a, .whole) catch |err| {
            c.fail("vendored: {s}: not read ({t})", .{ entry.path, err });
            continue;
        };
        if (!entry.unchanged(bytes)) {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
            c.fail("vendored: {s}: its SHA-256 is {x}, not the {s} of {s}'s file its entry records; changed, it is the package's own code", .{ entry.path, &digest, &entry.sha256, entry.upstream });
            continue;
        }
        out.append(c.a, entry) catch @panic("OOM");
    }
    return out.items;
}

/// The entry of `copies` whose file is `path`.
fn copyOf(copies: []const Policy.Vendored, path: []const u8) ?Policy.Vendored {
    for (copies) |entry| if (std.mem.eql(u8, entry.path, path)) return entry;
    return null;
}

/// Each shipped ban's findings, counted: the line a sizing or a review reads (P007, P008, P009,
/// then the rules the packages declare).
fn byRule(c: *src.Context, declared: []const glint.RuleDefinition, shown: std.AutoHashMapUnmanaged(glint.Rule, usize)) void {
    var line: std.Io.Writer.Allocating = .init(c.a);
    var bans: std.ArrayList(glint.Rule) = .empty;
    bans.appendSlice(c.a, &.{ .P007, .P008, .P009 }) catch @panic("OOM");
    for (declared) |definition| bans.append(c.a, definition.id) catch @panic("OOM");
    for (bans.items) |id| {
        const found = shown.get(id) orelse 0;
        if (found == 0) continue;
        line.writer.print("{s}{s} {d}", .{ if (line.written().len == 0) "" else ", ", ruleName(declared, id), found }) catch @panic("OOM");
    }
    if (line.written().len != 0) c.report("preflight: glint: shipped bans' findings: {s}\n", .{line.written()});
}

fn ruleName(declared: []const glint.RuleDefinition, rule: glint.Rule) []const u8 {
    for (declared) |definition| if (definition.id == rule) return definition.name;
    return @tagName(rule);
}

/// In a hosted job, the whole list of incomplete sites in the job's summary too,
/// when the run's report holds only the first `printed`.
fn summarizeSites(c: *src.Context, sites: []const u8) void {
    const dir = c.directory();
    // The summary is a copy for the hosted job: one not written leaves the list's file, named in the report.
    if (c.summary_path) |path| appendTo(c.*, dir, path, c.a.print("<details><summary>glint: every incomplete site</summary>\n\n```\n{s}```\n</details>\n", .{sites}) catch @panic("OOM")) catch |err| c.report("preflight: glint: the job's summary {s} was not written ({t})\n", .{ path, err });
}

/// Writes a list in the package's cache, whole, empty when the run has none: its path,
/// or why it was not written, which is reported, since the list an earlier run left stays.
fn writeList(c: *src.Context, path: []const u8, text: []const u8) []const u8 {
    const dir = c.directory();
    const why = why: {
        dir.createDirPath(c.io, std.Io.Dir.path.dirname(path).?) catch |err| break :why err;
        dir.writeFile(c.io, .{ .sub_path = path, .data = text }) catch |err| break :why err;
        return path;
    };
    const said = c.a.print("not written ({t})", .{why}) catch @panic("OOM");
    c.report("preflight: {s}: {s}\n", .{ path, said });
    return said;
}

/// The whole list of a lint's incomplete sites, relative to the package; empty after a run with none.
pub const sites_path = ".zig-cache/preflight-lint/incomplete.txt";

/// Every finding of a lint, relative to the package; empty after a run with none.
pub const findings_path = ".zig-cache/preflight-lint/findings.txt";

fn appendTo(c: src.Context, dir: std.Io.Dir, path: []const u8, text: []const u8) !void {
    const file = try dir.createFile(c.io, path, .{ .truncate = false, .read = true });
    defer file.close(c.io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(c.io, &buffer);
    writer.pos = (try file.stat(c.io)).size;
    try writer.interface.writeAll(text);
    try writer.interface.flush();
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    /// The test's temporary directory, which the test owns and cleans up (`std.testing.tmpDir`).
    dir: aegis.own.Unowned(std.Io.Dir),
    c: src.Context,
    /// The files each run compiles as compiled roots (`compile`).
    roots: std.ArrayList([]const u8),

    fn init(dir: std.Io.Dir) !*Fixture {
        const self = try std.testing.allocator.create(Fixture);
        self.arena = .init(std.testing.allocator);
        self.dir = .of(dir);
        self.c = .{ .a = self.arena.allocator(), .io = std.testing.io, .dir = self.dir };
        self.roots = .empty;
        // What a package of the tests ships: the danger rules' scope.
        try self.dir.get().writeFile(self.c.io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .fixture, .version = \"0.0.0\", .paths = .{ \"build.zig\", \"build.zig.zon\", \"src\" } }\n" });
        return self;
    }
    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        std.testing.allocator.destroy(self);
    }
    fn file(self: *Fixture, path: []const u8, text: []const u8) !void {
        if (std.Io.Dir.path.dirname(path)) |parent| try self.dir.get().createDirPath(self.c.io, parent);
        try self.dir.get().writeFile(self.c.io, .{ .sub_path = path, .data = text });
    }
    /// Each run from now on compiles `path`, as it then reads, as the build compiles a compiled
    /// root: a test object for x86_64 Linux on Zig's own backend (no LLVM, no LLD), every
    /// public declaration of the file referenced, never linked or run. A site glint decides only
    /// from a compiled root is decided where one holds it, and not reached where none does.
    fn compile(self: *Fixture, path: []const u8) !void {
        try self.roots.append(self.c.a, path);
    }
    /// Runs from now on compile `path` no more: a file no build could compile is no root.
    fn uncompile(self: *Fixture, path: []const u8) void {
        for (self.roots.items, 0..) |root, i| if (std.mem.eql(u8, root, path)) {
            _ = self.roots.orderedRemove(i);
            return;
        };
    }
    /// The objects of the roots `compile` named, each as its file reads now; a root whose file
    /// is gone is none. Compiled in the fixture's directory as it resolves, so the objects name
    /// its files as the lint, run there, names them.
    fn compiled(self: *Fixture) ![]const Root {
        const a = self.c.a;
        const io = self.c.io;
        const here = try self.dir.get().realPathFileAlloc(io, ".", a);
        var objects: std.ArrayList(Root) = .empty;
        for (self.roots.items, 0..) |path, i| {
            self.dir.get().access(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            // The root lives apart from the sources the lint reads, and references the file as
            // a module of its own, so the file is compiled exactly as written.
            try self.dir.get().createDirPath(io, ".compiled");
            const refs = try a.print(".compiled/root{d}.zig", .{i});
            try self.dir.get().writeFile(io, .{ .sub_path = refs, .data = "test {\n    @import(\"std\").testing.refAllDecls(@import(\"fixture\"));\n}\n" });
            const object = try std.Io.Dir.path.join(a, &.{ here, try a.print(".compiled/root{d}.o", .{i}) });
            const argv = [_][]const u8{
                @import("test_options").zig, "test-obj",                               "--test-no-exec",
                "-fno-llvm",                 "-fno-lld",                               "-target",
                "x86_64-linux",              try a.print("-femit-bin={s}", .{object}), "--dep",
                "fixture",                   try a.print("-Mroot={s}", .{refs}),       try a.print("-Mfixture={s}", .{path}),
            };
            const result = try seam.build(a, io, .{ .argv = &argv, .cwd = .{ .path = here } });
            if (result.term != .exited or result.term.exited != 0) {
                self.c.report("the compiled root of {s} did not compile:\n{s}\n", .{ path, result.stderr });
                return error.FixtureRootFailed;
            }
            try objects.append(a, .{ .path = object });
        }
        return objects.items;
    }
    /// Runs the check on the files written so far, `document` their glint.json, held to the
    /// policy `held`, with the roots `compile` named compiled from them; the errors it counted.
    fn run(self: *Fixture, held: family.Policy, document: []const u8, build: assembly.Build) !usize {
        return self.checked(held, document, build, .{});
    }
    /// As `run`, with glint's fixes written (`zig build fix`); the errors of the run before them.
    fn fixing(self: *Fixture, held: family.Policy, document: []const u8) !usize {
        return self.checked(held, document, .{}, .{ .fix = true });
    }
    fn checked(self: *Fixture, held: family.Policy, document: []const u8, build: assembly.Build, mode: struct { fix: bool = false, release: bool = false }) !usize {
        self.c.errors = 0;
        try self.file(Policy.document_path, document);
        var chosen = (try lint_policy.read(&self.c, .all)) orelse return self.c.errors;
        try check(&self.c, .{ .gpa = std.testing.allocator, .policy = &chosen, .held = held, .build = build, .compiled = try self.compiled(), .fix = mode.fix, .release = mode.release });
        return self.c.errors;
    }
};

/// The least glint.json the family's policy takes.
const strict = "{\"profile\":\"strict\"}";

test "fix rewrites a source in a form this Zig took out of the language before a build reads it, and names a site glint does not rewrite" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    const old = "const a = [_]u8{0} ** 4;\nconst b = [_]u8{ 1, 2 } ** 2;\n";
    try f.file("src/root.zig", old);
    const sources = [_]src.Source{
        try .parse(f.c.a, "src/root.zig", old),
        try .parse(f.c.a, "src/clean.zig", "const c = 1;\n"),
    };
    try repairDropped(&f.c, &sources, &.{});
    try std.testing.expectEqualStrings("const a = @as([4]u8, @splat(0));\nconst b = [_]u8{ 1, 2 } ** 2;\n", try f.dir.get().readFileAlloc(f.c.io, "src/root.zig", f.c.a, .limited(1 << 16)));
    // src/clean.zig parses: it is not written, and does not exist.
    try std.testing.expectError(error.FileNotFound, f.dir.get().access(f.c.io, "src/clean.zig", .{}));
}

test "fix puts a source's new bytes in place of the file whole, and leaves one that changed since it was read" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    const old = "const a = [_]u8{0} ** 4;\n";
    try f.file("src/root.zig", old);
    const sources = [_]src.Source{try .parse(f.c.a, "src/root.zig", old)};
    // A reader that has the file open reads one of the two, never part of each.
    const reading = try f.dir.get().openFile(f.c.io, "src/root.zig", .{});
    defer reading.close(f.c.io);
    try repairDropped(&f.c, &sources, &.{});
    try std.testing.expectEqual(0, f.c.errors);
    try std.testing.expectEqualStrings("const a = @as([4]u8, @splat(0));\n", try f.c.read("src/root.zig"));
    var buffer: [64]u8 = undefined;
    const read = try reading.readPositionalAll(f.c.io, &buffer, 0);
    try std.testing.expectEqualStrings(old, buffer[0..read]);
    // The source given is no longer the file's: what was written meanwhile is kept, and named.
    var held: std.Io.Writer.Allocating = .init(f.c.a);
    f.c.held = &held;
    const newer = "const a = [_]u8{1} ** 4;\n";
    try f.file("src/root.zig", newer);
    try repairDropped(&f.c, &sources, &.{});
    try std.testing.expectEqual(1, f.c.errors);
    try std.testing.expectEqualStrings(newer, try f.c.read("src/root.zig"));
    try std.testing.expect(std.mem.find(u8, held.written(), "fix: src/root.zig: it changed since it was read") != null);
}

test "the step a build compiles its roots by, and where it installs them, are the ones glint's programs read" {
    const roots = @import("../compiled.zig");
    try std.testing.expectEqualStrings(glint.Compiled.step_name, roots.step_name);
    try std.testing.expectEqualStrings(glint.Compiled.directory, roots.directory);
}

test "a clean repository passes and one finding of the policy's gate fails it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.compile("src/root.zig");
    try f.file("src/root.zig", "pub fn answer() u32 {\n    return 42;\n}\n");
    try std.testing.expectEqual(@as(usize, 0), try f.run(.family, strict, .{}));
    // A pointer conversion is P007's site: a suppression names it.
    try f.file("src/root.zig", "pub fn run(p: *const u8) *const u8 {\n    return @ptrCast(p);\n}\n");
    try std.testing.expect(try f.run(.family, strict, .{}) != 0);
    try f.file("src/root.zig", "pub fn run(p: *const u8) *const u8 {\n    return @ptrCast(p); // glint-ignore: P007 -- the same type\n}\n");
    try std.testing.expectEqual(@as(usize, 0), try f.run(.family, strict, .{}));
    // A discarded error fails unless its reason is written at the site; under the family's
    // policy a repository cannot lower it to a report, and without it the report is its choice.
    try f.file("src/root.zig", "pub fn drop(f: anytype) void {\n    f() catch {};\n}\n");
    const reported = "\"rules\":[{\"id\":\"Z026\",\"level\":\"report\"}]}";
    try std.testing.expect(try f.run(.adapt, "{}", .{}) != 0);
    try std.testing.expect(try f.run(.family, "{\"profile\":\"strict\"," ++ reported, .{}) != 0);
    try std.testing.expectEqual(@as(usize, 0), try f.run(.adapt, "{" ++ reported, .{}));
    try f.file("src/root.zig", "pub fn drop(f: anytype) void {\n    // glint-ignore: Z026 -- cleanup after a failure the caller already gets\n    f() catch {};\n}\n");
    try std.testing.expectEqual(@as(usize, 0), try f.run(.adapt, "{}", .{}));
}

test "the shipped bans are findings under the family's policy and reports elsewhere" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.compile("src/root.zig");
    try f.file("src/root.zig", "pub fn run(p: *const u8) *const u8 {\n    return @ptrCast(p);\n}\n");
    try std.testing.expect(try f.run(.family, strict, .{}) != 0);
    try std.testing.expectEqual(@as(usize, 0), try f.run(.adapt, "{}", .{}));
    // Under the family's policy a document that holds them at a report is refused.
    try std.testing.expect(try f.run(.family, "{}", .{}) != 0);
}

test "the gate fails on what Policy.fails says" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.compile("src/root.zig");
    // One finding of a shipped ban, and one of a style rule, each reported by glint's own defaults:
    // the release tier fails on the first alone.
    const cases = [_]struct { rule: glint.Rule, source: []const u8 }{
        .{ .rule = .P007, .source = "pub fn run(p: *const u8) *const u8 {\n    return @ptrCast(p);\n}\n" },
        .{ .rule = .Z006, .source = "pub const BadName = 1;\n" },
    };
    for (cases) |case| {
        try f.file("src/root.zig", case.source);
        for ([_]glint.Config.Level{ .report, .gate }) |level| for ([_]bool{ false, true }) |release| {
            const document = try f.c.a.print("{{\"rules\":[{{\"id\":\"{t}\",\"level\":\"{t}\"}}]}}", .{ case.rule, level });
            const chosen = try Policy.read(f.c.a, document, null, .{});
            const fails = chosen.fails(case.rule, level, release);
            try std.testing.expectEqual(level == .gate or (release and case.rule == .P007), fails);
            try std.testing.expectEqual(fails, try f.checked(.adapt, document, .{}, .{ .release = release }) != 0);
        };
    }
}

test "two revisions of one package are linted by its rules once, and two packages with one rule id are refused, both named" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    const rules =
        \\pub fn bare() void {}
        \\pub fn held() void {}
        \\pub const lint_rules = .{ .version = 2, .rules = .{.{ .id = .X001, .name = "bare", .kind = .ban, .reads = .replaces, .default = true, .purpose = "p" }}, .replaces = .{.{ .rule = .X001, .decl = bare, .with = .{held}, .why = "w" }} };
        \\
    ;
    // As a plain `zig build` keeps them: the package's own revision, and the one `dep` pins.
    try f.file("zig-pkg/checks-0.2.0/src/root.zig", rules);
    try f.file("zig-pkg/checks-0.1.0/src/root.zig", rules);
    try f.file("zig-pkg/dep-0.1.0/src/root.zig", "pub const checks = @import(\"checks\");\n");
    try f.file("zig-pkg/dep-0.1.0/build.zig.zon", ".{ .name = .dep, .version = \"0.1.0\", .fingerprint = 0x3, .paths = .{\"\"} }\n");
    try f.file("zig-pkg/checks-0.2.0/build.zig.zon", ".{ .name = .checks, .version = \"0.2.0\", .fingerprint = 0x7, .paths = .{\"\"} }\n");
    try f.file("src/root.zig", "const checks = @import(\"checks\");\npub const dep = @import(\"dep\");\npub fn run() void {\n    checks.bare();\n}\n");
    const modules = [_]src.BuildModule{
        .{ .root = "src/root.zig", .imports = &.{ .{ .name = "checks", .module = 1 }, .{ .name = "dep", .module = 2 } } },
        .{ .root = "zig-pkg/checks-0.2.0/src/root.zig", .imports = &.{} },
        .{ .root = "zig-pkg/dep-0.1.0/src/root.zig", .imports = &.{.{ .name = "checks", .module = 3 }} },
        .{ .root = "zig-pkg/checks-0.1.0/src/root.zig", .imports = &.{} },
    };
    var said: std.Io.Writer.Allocating = .init(f.c.a);
    f.c.held = &said;
    errdefer std.debug.print("{s}\n", .{said.written()});
    // The older revision's manifest: the same package's, then another's.
    try f.file("zig-pkg/checks-0.1.0/build.zig.zon", ".{ .name = .checks, .version = \"0.1.0\", .fingerprint = 0x7, .paths = .{\"\"} }\n");
    try std.testing.expectEqual(@as(usize, 1), try f.run(.family, strict, .{ .modules = &modules }));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, said.written(), "X001: src/root.zig:4:"));
    said.clearRetainingCapacity();
    try f.file("zig-pkg/checks-0.1.0/build.zig.zon", ".{ .name = .other, .version = \"0.1.0\", .fingerprint = 0x8, .paths = .{\"\"} }\n");
    try std.testing.expectEqual(@as(usize, 1), try f.run(.family, strict, .{ .modules = &modules }));
    for ([_][]const u8{ "`X001` is declared by two packages", "zig-pkg/checks-0.2.0/src/root.zig", "zig-pkg/checks-0.1.0/src/root.zig" }) |part| {
        try std.testing.expect(std.mem.find(u8, said.written(), part) != null);
    }
}

test "what a package's reported rule finds fails every tier under the family's policy, and the release tier alone without it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    // The package's rule is hygiene, which every profile of glint's holds at a report.
    try f.file("zig-pkg/checks-0.1.0/src/root.zig",
        \\pub fn bare() void {}
        \\pub fn held() void {}
        \\pub const lint_rules = .{ .version = 2, .rules = .{.{ .id = .X001, .name = "bare", .kind = .hygiene, .reads = .replaces, .default = true, .purpose = "p" }}, .replaces = .{.{ .rule = .X001, .decl = bare, .with = .{held}, .why = "w" }} };
        \\
    );
    try f.file("zig-pkg/checks-0.1.0/build.zig.zon", ".{ .name = .checks, .version = \"0.1.0\", .fingerprint = 0x7, .paths = .{\"\"} }\n");
    try f.file("src/root.zig", "const checks = @import(\"checks\");\npub fn run() void {\n    checks.bare();\n}\n");
    const modules = [_]src.BuildModule{
        .{ .root = "src/root.zig", .imports = &.{.{ .name = "checks", .module = 1 }} },
        .{ .root = "zig-pkg/checks-0.1.0/src/root.zig", .imports = &.{} },
    };
    var printed_lines: std.Io.Writer.Allocating = .init(f.c.a);
    f.c.held = &printed_lines;
    for ([_]family.Policy{ .adapt, .family }) |held| for ([_]bool{ false, true }) |release| {
        errdefer std.debug.print("{t}, release {}:\n{s}\n", .{ held, release, printed_lines.written() });
        printed_lines.clearRetainingCapacity();
        const errors = try f.checked(held, strict, .{ .modules = &modules }, .{ .release = release });
        try std.testing.expectEqual(@as(usize, if (held == .family or release) 1 else 0), errors);
        try std.testing.expect(std.mem.find(u8, printed_lines.written(), "X001: src/root.zig:3:") != null);
    };
}

test "a ban on what a package replaces is one line with its number of sites where it only reports, a release's check among them, and each site under strict" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.file("zig-pkg/checks-0.1.0/src/root.zig",
        \\pub fn bare() void {}
        \\pub fn held() void {}
        \\pub const lint_rules = .{ .version = 2, .rules = .{.{ .id = .X001, .name = "bare", .kind = .ban, .reads = .replaces, .default = true, .purpose = "p" }}, .replaces = .{.{ .rule = .X001, .decl = bare, .with = .{held}, .why = "w" }} };
        \\
    );
    try f.file("zig-pkg/checks-0.1.0/build.zig.zon", ".{ .name = .checks, .version = \"0.1.0\", .fingerprint = 0x7, .paths = .{\"\"} }\n");
    try f.file("src/root.zig", "const checks = @import(\"checks\");\npub fn run() void {\n    checks.bare();\n    checks.bare();\n    checks.bare();\n}\n");
    const modules = [_]src.BuildModule{
        .{ .root = "src/root.zig", .imports = &.{.{ .name = "checks", .module = 1 }} },
        .{ .root = "zig-pkg/checks-0.1.0/src/root.zig", .imports = &.{} },
    };
    var said: std.Io.Writer.Allocating = .init(f.c.a);
    f.c.held = &said;
    errdefer std.debug.print("{s}\n", .{said.written()});
    for ([_]bool{ false, true }) |release| {
        said.clearRetainingCapacity();
        try std.testing.expectEqual(@as(usize, 0), try f.checked(.adapt, "{}", .{ .modules = &modules }, .{ .release = release }));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, said.written(), "X001"));
        try std.testing.expect(std.mem.find(u8, said.written(), "glint: X001: 3 sites, only reported: ") != null);
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, try f.c.read(findings_path), "X001: src/root.zig:"));
    }
    // At gate, by the profile or by the package's name in `rules`: each of its sites.
    for ([_][]const u8{ strict, "{\"rules\":[{\"id\":\"checks\",\"level\":\"gate\"}]}" }) |document| {
        said.clearRetainingCapacity();
        try std.testing.expectEqual(@as(usize, 3), try f.checked(.adapt, document, .{ .modules = &modules }, .{}));
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, said.written(), "X001: src/root.zig:"));
    }
}

test "the family's policy reports an opt-in rule no glint.json names, in one line, and says when no place is left" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.file("zig-pkg/checks-0.1.0/src/root.zig",
        \\pub fn bare() void {}
        \\pub fn held() void {}
        \\pub const lint_rules = .{ .version = 2, .rules = .{.{ .id = .A012, .name = "bare", .kind = .ban, .reads = .replaces, .default = false, .purpose = "p" }}, .replaces = .{.{ .rule = .A012, .decl = bare, .with = .{held}, .why = "w" }} };
        \\
    );
    try f.file("zig-pkg/checks-0.1.0/build.zig.zon", ".{ .name = .checks, .version = \"0.1.0\", .fingerprint = 0x7, .paths = .{\"\"} }\n");
    const modules = [_]src.BuildModule{
        .{ .root = "src/root.zig", .imports = &.{.{ .name = "checks", .module = 1 }} },
        .{ .root = "zig-pkg/checks-0.1.0/src/root.zig", .imports = &.{} },
    };
    var said: std.Io.Writer.Allocating = .init(f.c.a);
    f.c.held = &said;
    errdefer std.debug.print("{s}\n", .{said.written()});
    const two = "const checks = @import(\"checks\");\npub fn run() void {\n    checks.bare();\n    checks.bare();\n}\n// TODO: a limit\n";
    try f.file("src/root.zig", two);
    try std.testing.expectEqual(@as(usize, 0), try f.checked(.family, strict, .{ .modules = &modules }, .{ .release = true }));
    for ([_][]const u8{ "glint: A012: 2 sites, only reported: ", "glint: Z073: src/root.zig:6:", "preflight: glint: no place left of Z072: " }) |part| {
        try std.testing.expect(std.mem.find(u8, said.written(), part) != null);
    }
    // A package outside the family's policy asks for the rule by name.
    said.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), try f.checked(.adapt, strict, .{ .modules = &modules }, .{}));
    for ([_][]const u8{ "A012", "Z073", "no place left" }) |part| try std.testing.expect(std.mem.find(u8, said.written(), part) == null);
    // Clean under all the program has, one of which the package gates already. A021 is no rule here.
    said.clearRetainingCapacity();
    try f.file("src/root.zig", "const checks = @import(\"checks\");\npub fn run() void {\n    checks.held();\n}\n");
    const gated = "{\"profile\":\"strict\",\"rules\":[{\"id\":\"Z072\",\"level\":\"gate\"}]}";
    f.c.notes = 0;
    try std.testing.expectEqual(@as(usize, 0), try f.checked(.family, gated, .{ .modules = &modules }, .{}));
    try std.testing.expect(f.c.notes != 0);
    try std.testing.expect(std.mem.find(u8, said.written(), "preflight: glint: no place left of A012, Z073: ") != null);
    // At gate it holds the package from then on.
    said.clearRetainingCapacity();
    try f.file("src/root.zig", two);
    try std.testing.expectEqual(@as(usize, 2), try f.checked(.family, "{\"profile\":\"strict\",\"rules\":[{\"id\":\"A012\",\"level\":\"gate\"}]}", .{ .modules = &modules }, .{}));
}

test "the known findings a package names fail nothing, at a release neither, and one that is gone fails the run until it leaves the file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.file("src/root.zig", "pub fn drop(f: anytype) void {\n    f() catch {};\n}\n");
    const document = "{\"known\":\"known.json\"}";
    var said: std.Io.Writer.Allocating = .init(f.c.a);
    f.c.held = &said;
    errdefer std.debug.print("{s}\n", .{said.written()});
    try std.testing.expect(try f.run(.adapt, document, .{}) != 0);
    try std.testing.expect(std.mem.find(u8, said.written(), "glint.json: known: known.json: not read") != null);
    try f.file("known.json", "{\"findings\": [{\"rule\": \"Z026\"}]}");
    try std.testing.expect(try f.run(.adapt, document, .{}) != 0);
    try f.file("known.json", "{\"findings\": [{\"rule\": \"Z026\", \"file\": \"src/root.zig\", \"code\": \"f() catch {};\"}]}");
    for ([_]bool{ false, true }) |release| {
        said.clearRetainingCapacity();
        try std.testing.expectEqual(@as(usize, 0), try f.checked(.adapt, document, .{}, .{ .release = release }));
        try std.testing.expect(std.mem.find(u8, said.written(), "known findings held, which fail nothing: Z026 1") != null);
    }
    try f.file("src/root.zig", "pub fn drop(f: anytype) !void {\n    try f();\n}\n");
    said.clearRetainingCapacity();
    try std.testing.expect(try f.run(.adapt, document, .{}) != 0);
    try std.testing.expect(std.mem.find(u8, said.written(), "known: src/root.zig: Z026: 1 known of `f() catch {};`, and 0 are here: take the rest out of known.json") != null);
}

test "a clean run leaves its lists empty, not as the run before it wrote them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.compile("src/root.zig");
    // More findings than the run prints, a suppression, and one that suppresses nothing.
    var dirty: std.Io.Writer.Allocating = .init(f.c.a);
    for (0..printed + 1) |i| try dirty.writer.print("pub fn view{d}(p: *u8) *u32 {{\n    return @ptrCast(@alignCast(p));\n}}\n", .{i});
    try dirty.writer.writeAll("pub fn same(p: *const u8) *const u8 {\n    return @ptrCast(p); // glint-ignore: P007 -- the same type\n}\n");
    try dirty.writer.writeAll("pub fn plain() u32 {\n    return 1; // glint-ignore: P007 -- nothing here\n}\n");
    try f.file("src/root.zig", dirty.written());
    try std.testing.expect(try f.run(.family, strict, .{}) != 0);
    for ([_][]const u8{ findings_path, sites_path }) |path| try std.testing.expect((try f.c.read(path)).len != 0);
    try f.file("src/root.zig", "pub fn answer() u32 {\n    return 42;\n}\n");
    try std.testing.expectEqual(@as(usize, 0), try f.run(.family, strict, .{}));
    for ([_][]const u8{ findings_path, sites_path }) |path| try std.testing.expectEqualStrings("", try f.c.read(path));
}

test "style is reported and does not fail; a repository may gate it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.file("src/root.zig", "pub const BadName = 1;\n");
    try std.testing.expectEqual(@as(usize, 0), try f.run(.adapt, "{}", .{}));
    try std.testing.expect(try f.run(.adapt, "{\"rules\":[{\"id\":\"Z006\",\"level\":\"gate\"}]}", .{}) != 0);
}

test "a shipped ban's site fails in production unless a suppression names it; tests are not shipped, a vendored file is" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.compile("src/root.zig");
    try f.compile("src/root_test.zig");
    try f.compile("src/testing/harness.zig");
    try f.compile("src/vendor/fiat.zig");
    const cast = "pub fn view(p: *u8) *u32 {\n    return @ptrCast(@alignCast(p));\n}\n";
    try f.file("src/root.zig", cast);
    try std.testing.expect(try f.run(.family, strict, .{}) != 0);
    try f.file("src/root.zig", "pub fn view(p: *u8) *u32 {\n    return @ptrCast(@alignCast(p)); // glint-ignore: P007 -- p points at a u32 the kernel wrote\n}\n");
    try std.testing.expectEqual(@as(usize, 0), try f.run(.family, strict, .{}));
    // The old escape form is read no more: the run is incomplete until `zig build fix` rewrites it.
    try f.file("src/root.zig", "pub fn view(p: *u8) *u32 {\n    return @ptrCast(@alignCast(p)); // aegis: boundary(A019): p points at a u32 the kernel wrote\n}\n");
    try std.testing.expect(try f.run(.family, strict, .{}) != 0);
    try f.file("src/root.zig", "pub const x = 1;\n");
    try f.file("src/root_test.zig", cast);
    try f.file("src/testing/harness.zig", cast);
    try std.testing.expectEqual(@as(usize, 0), try f.run(.family, strict, .{}));
    try f.file("src/root_test.zig", "pub const t = 1;\n");
    try f.file("src/testing/harness.zig", "pub const h = 1;\n");
    // An upstream's file kept unchanged: its verification is the reason its danger sites carry,
    // while it is the copy the entry's SHA-256 names: a site a ban cannot decide is a finding it
    // carries as any other.
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cast, &digest, .{});
    const entry = "{{\"profile\":\"strict\",\"vendored\":[{{\"path\":\"src/vendor/fiat.zig\",\"upstream\":\"fiat-crypto\",\"verification\":\"fiat's CI regenerates it\",\"sha256\":\"{x}\"}}]}}";
    var buffer: [512]u8 = undefined;
    var vendored: std.Io.Writer = .fixed(&buffer);
    try vendored.print(entry, .{&digest});
    try f.file("src/vendor/fiat.zig", cast);
    try std.testing.expectEqual(@as(usize, 0), try f.run(.family, vendored.buffered(), .{}));
    try f.file("src/vendor/fiat.zig", cast ++ "pub const edited = 1;\n");
    try std.testing.expect(try f.run(.family, vendored.buffered(), .{}) != 0);
    const unsure = "const flags = struct { var checked: bool = true; };\npub fn f() void {\n    @setRuntimeSafety(flags.checked);\n}\n";
    // Zig wants `@setRuntimeSafety`'s operand known at compile time, so no build compiles this
    // copy: no root holds it.
    f.uncompile("src/vendor/fiat.zig");
    std.crypto.hash.sha2.Sha256.hash(unsure, &digest, .{});
    try f.file("src/vendor/fiat.zig", unsure);
    vendored = .fixed(&buffer);
    try vendored.print(entry, .{&digest});
    try std.testing.expectEqual(@as(usize, 0), try f.run(.family, vendored.buffered(), .{}));
}

test "fix leaves an upstream's unchanged copy as its upstream wrote it, and every finding there is its upstream's" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    // fiat-crypto's generated files read `@import("builtin").mode`, which this Zig deprecates.
    const deprecated = "const mode = @import(\"builtin\").mode;\npub fn checked() bool {\n    return mode == .Debug;\n}\n";
    // And a discarded error, which the family's policy gates: every finding of the copy is its
    // upstream's, whatever the rule.
    const copy = deprecated ++ "pub fn drop(f: anytype) void {\n    f() catch {};\n}\n";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(copy, &digest, .{});
    var buffer: [512]u8 = undefined;
    var config: std.Io.Writer = .fixed(&buffer);
    try config.print("{{\"profile\":\"strict\",\"vendored\":[{{\"path\":\"src/vendor/fiat.zig\",\"upstream\":\"fiat-crypto\",\"verification\":\"fiat's CI regenerates it\",\"sha256\":\"{x}\"}}]}}", .{&digest});
    try f.file("src/vendor/fiat.zig", copy);
    try f.file("src/root.zig", deprecated);
    _ = try f.fixing(.family, config.buffered());
    // The package's own file takes the fix; the copy keeps the upstream's bytes, which its
    // entry's SHA-256 names: an edit of them would make it the package's own code.
    try std.testing.expectEqualStrings(copy, try f.c.read("src/vendor/fiat.zig"));
    try std.testing.expect(!std.mem.eql(u8, deprecated, try f.c.read("src/root.zig")));
    try std.testing.expectEqual(@as(usize, 0), try f.run(.family, config.buffered(), .{}));
    // The package's own deprecated spelling still fails.
    try f.file("src/root.zig", deprecated);
    try std.testing.expect(try f.run(.family, config.buffered(), .{}) != 0);
}

test "fix leaves an upstream's unchanged copy in a form this Zig took out of the language as its upstream wrote it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    const old = "const a = [_]u8{0} ** 4;\n";
    try f.file("src/vendor/up.zig", old);
    try f.file("src/root.zig", old);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(old, &digest, .{});
    const copies = [_]Policy.Vendored{.{ .path = "src/vendor/up.zig", .upstream = "up", .verification = "up's CI", .sha256 = std.fmt.bytesToHex(digest, .lower) }};
    const sources = [_]src.Source{
        try .parse(f.c.a, "src/vendor/up.zig", old),
        try .parse(f.c.a, "src/root.zig", old),
    };
    try repairDropped(&f.c, &sources, &copies);
    try std.testing.expectEqualStrings(old, try f.c.read("src/vendor/up.zig"));
    try std.testing.expectEqualStrings("const a = @as([4]u8, @splat(0));\n", try f.c.read("src/root.zig"));
}

test "the list of every finding names a vendored file's carried sites as carried" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.compile("src/root.zig");
    try f.compile("src/vendor/fiat.zig");
    const cast = "pub fn view(p: *u8) *u32 {\n    return @ptrCast(@alignCast(p));\n}\n";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cast, &digest, .{});
    try f.file("src/vendor/fiat.zig", cast);
    // More sites of the package's own than the run prints, so it writes the list.
    var own: std.Io.Writer.Allocating = .init(f.c.a);
    for (0..printed + 1) |i| try own.writer.print("pub fn view{d}(p: *u8) *u32 {{\n    return @ptrCast(@alignCast(p));\n}}\n", .{i});
    try f.file("src/root.zig", own.written());
    var buffer: [512]u8 = undefined;
    var config: std.Io.Writer = .fixed(&buffer);
    try config.print("{{\"profile\":\"strict\",\"vendored\":[{{\"path\":\"src/vendor/fiat.zig\",\"upstream\":\"fiat-crypto\",\"verification\":\"fiat's CI regenerates it\",\"sha256\":\"{x}\"}}]}}", .{&digest});
    try std.testing.expect(try f.run(.family, config.buffered(), .{}) != 0);
    const list = try f.dir.get().readFileAlloc(f.c.io, findings_path, f.c.a, .limited(1 << 20));
    var lines = std.mem.splitScalar(u8, list, '\n');
    var carried: usize = 0;
    var failing: usize = 0;
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "src/vendor/fiat.zig:") != null) {
            try std.testing.expect(std.mem.endsWith(u8, line, " (vendored: carried by fiat-crypto's verification)"));
            carried += 1;
        } else if (std.mem.find(u8, line, "src/root.zig:") != null) {
            try std.testing.expect(std.mem.find(u8, line, "vendored") == null);
            failing += 1;
        }
    }
    try std.testing.expect(carried > 0);
    try std.testing.expect(failing > printed);
}

test "a site a ban cannot decide is a finding" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    // `@setRuntimeSafety` with a computed argument: P007 cannot show the checks stay on.
    try f.file("src/root.zig", "pub fn run(comptime on: bool) void {\n    @setRuntimeSafety(on);\n}\n");
    try std.testing.expect(try f.run(.family, strict, .{}) != 0);
}

test "a typed ban's site no compiled root holds is counted and not judged; where a root holds it, it is decided" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    var held: std.Io.Writer.Allocating = .init(f.c.a);
    f.c.held = &held;
    try f.file("src/root.zig", "pub fn run(p: *const u8) *const u8 {\n    return @ptrCast(p);\n}\n");
    // No root holds the conversion: the run counts it, says so, and finds nothing of it.
    try std.testing.expectEqual(@as(usize, 0), try f.run(.family, strict, .{}));
    try std.testing.expect(std.mem.find(u8, held.written(), "preflight: glint: not reached (no compiled root holds them): P007 1") != null);
    try std.testing.expectEqual(null, std.mem.find(u8, held.written(), "P007: src/root.zig:"));
    // Its file compiled as a root: P007 decides the site, a finding the family's policy fails.
    held.clearRetainingCapacity();
    try f.compile("src/root.zig");
    try std.testing.expect(try f.run(.family, strict, .{}) != 0);
    try std.testing.expect(std.mem.find(u8, held.written(), "P007: src/root.zig:2:") != null);
    try std.testing.expectEqual(null, std.mem.find(u8, held.written(), "not reached"));
}

test "function length: the limit, and a reasoned exception that cannot grow or go stale" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(f.c.a, "pub fn long() void {\n");
    for (0..30) |_| try body.appendSlice(f.c.a, "    _ = 1;\n");
    try body.appendSlice(f.c.a, "}\n");
    try f.file("src/root.zig", body.items);
    // A house style: reported until the package gates it.
    try std.testing.expectEqual(@as(usize, 0), try f.run(.adapt, "{\"max_function_lines\":20}", .{}));
    const gated = "{\"rules\":[{\"id\":\"P003\",\"level\":\"gate\"}]";
    const long = gated ++ ",\"max_function_lines\":20,\"function_exceptions\":[{\"path\":\"src/root.zig\",\"function\":\"long\",\"reason\":\"a table\",\"lines\":";
    try std.testing.expectEqual(@as(usize, 0), try f.run(.adapt, gated ++ "}", .{}));
    try std.testing.expect(try f.run(.adapt, gated ++ ",\"max_function_lines\":20}", .{}) != 0);
    try std.testing.expectEqual(@as(usize, 0), try f.run(.adapt, long ++ "32}]}", .{}));
    // Grown past its ceiling.
    try std.testing.expect(try f.run(.adapt, long ++ "31}]}", .{}) != 0);
    // Named for a function that is gone: the exception is stale, and a stale one is not a pass.
    try std.testing.expect(try f.run(.adapt, gated ++ ",\"function_exceptions\":[{\"path\":\"src/root.zig\",\"function\":\"gone\",\"lines\":200,\"reason\":\"a table\"}]}", .{}) != 0);
}

test "a debug print and a deprecated call are findings the standard library's declarations decide; a file's sync is no rule of preflight's" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.compile("src/root.zig");
    try f.compile("src/deprecated.zig");
    try f.compile("src/sync.zig");
    // The standard library of the Zig that builds these tests: the debug print and the
    // deprecated calls name its declarations. Each run maps it whole, so the files share runs,
    // and each finding is told by its file.
    const build: assembly.Build = .{ .std_dir = @import("test_options").zig_std };
    var held: std.Io.Writer.Allocating = .init(f.c.a);
    f.c.held = &held;
    try f.file("src/root.zig", "const std = @import(\"std\");\npub fn run() void {\n    std.debug.print(\"hi\", .{});\n}\n");
    try f.file("src/deprecated.zig", "const std = @import(\"std\");\npub fn run(text: []const u8) ?usize {\n    return std.mem.indexOfScalar(u8, text, 'x');\n}\n");
    // A file's own sync is airlock's to judge, by the rules airlock declares where it is
    // imported: preflight holds no list of its own, under any policy.
    try f.file("src/sync.zig", "const std = @import(\"std\");\npub fn flush(file: std.Io.File, io: std.Io) !void {\n    try file.sync(io);\n}\n");
    try std.testing.expect(try f.run(.adapt, "{}", build) != 0);
    try std.testing.expect(std.mem.find(u8, held.written(), "src/root.zig:") != null);
    try std.testing.expect(std.mem.find(u8, held.written(), "src/deprecated.zig:") != null);
    try std.testing.expect(std.mem.find(u8, held.written(), "src/sync.zig:") == null);
    try f.dir.get().deleteFile(f.c.io, "src/root.zig");
    try f.dir.get().deleteFile(f.c.io, "src/deprecated.zig");
    held.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), try f.run(.family, strict, build));
    try std.testing.expect(std.mem.find(u8, held.written(), "src/sync.zig:") == null);
    // Without the standard library the import names nothing the run maps: the run stops.
    try std.testing.expect(try f.run(.adapt, "{}", .{}) != 0);
    // A print its site allows, and a test's own print, are no findings.
    try f.file("src/root.zig", "const std = @import(\"std\");\npub fn run() void {\n    std.debug.print(\"hi\", .{}); // glint-ignore: P005 -- the tool's one line of output\n}\n");
    try f.file("src/root_test.zig", "const std = @import(\"std\");\ntest {\n    std.debug.print(\"in a test\", .{});\n}\n");
    try std.testing.expectEqual(@as(usize, 0), try f.run(.adapt, "{}", build));
}

test "an analysis glint did not finish is never a pass, whatever its findings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    // Source Zig's parser rejects.
    try f.file("src/root.zig", "pub fn broken( {\n");
    try std.testing.expect(try f.run(.adapt, "{}", .{}) != 0);
    // Source its lowering rejects.
    try f.file("src/root.zig", "pub fn twice() void {\n    const a = 1;\n    const a = 2;\n    _ = a;\n}\n");
    try std.testing.expect(try f.run(.adapt, "{}", .{}) != 0);
    // A key glint's configuration does not hold, refused as glint refuses it.
    try f.file("src/root.zig", "pub const x = 1;\n");
    try std.testing.expect(try f.run(.adapt, "{\"fact_budget\":4000000}", .{}) != 0);
    try std.testing.expectEqual(@as(usize, 0), try f.run(.adapt, "{}", .{}));
    // A suppression that suppresses nothing.
    try f.file("src/root.zig", "// glint-ignore: Z026 -- there is no empty catch here\npub const x = 1;\n");
    try std.testing.expect(try f.run(.adapt, "{}", .{}) != 0);
    // A finding its site allows does not hide what else is wrong.
    try f.file("src/root.zig", "pub fn drop(f: anytype) void {\n    // glint-ignore: Z026 -- cleanup after a failure the caller already gets\n    f() catch {};\n}\npub fn broken( {\n");
    try std.testing.expect(try f.run(.adapt, "{}", .{}) != 0);
}

test "a run counts every incomplete site, prints the first ones and lists them all in the cache and the job's summary" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    for (0..printed + 5) |i| try f.file(try f.c.a.print("src/broken{d}.zig", .{i}), "pub fn broken( {\n");
    var held: std.Io.Writer.Allocating = .init(f.c.a);
    f.c.held = &held;
    f.c.summary_path = "summary.md";
    try std.testing.expect(try f.run(.adapt, "{}", .{}) != 0);
    const out = held.written();
    try std.testing.expectEqual(@as(usize, printed), std.mem.count(u8, out, "glint: error: "));
    try std.testing.expect(std.mem.find(u8, out, "glint: 5 more incomplete sites; all 30: " ++ sites_path) != null);
    try std.testing.expect(std.mem.find(u8, out, ", 30 incomplete") != null);
    const all = try f.c.read(sites_path);
    try std.testing.expectEqual(@as(usize, printed + 5), std.mem.count(u8, all, "glint: error: "));
    const summary = try f.c.read("summary.md");
    try std.testing.expectEqual(@as(usize, printed + 5), std.mem.count(u8, summary, "glint: error: "));
}

test "assertions are counted by the declaration a call resolves to, never by its spelling" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    // A stub standard library: `debug.assert` is the declaration the counts look for.
    try f.file("stdlib/std.zig", "pub const debug = @import(\"debug.zig\");\n");
    try f.file("stdlib/debug.zig", "pub fn assert(ok: bool) void {\n    if (!ok) unreachable; // unreachable: what an assertion is\n}\n");
    try f.file("src/root.zig",
        \\const std = @import("std");
        \\pub fn checked(x: u8) u8 {
        \\    std.debug.assert(x != 0);
        \\    return mine(x);
        \\}
        \\fn mine(x: u8) u8 {
        \\    assert(x == 1);
        \\    const text = "assert(false)";
        \\    return @intCast(text.len);
        \\}
        \\fn assert(ok: bool) void {
        \\    _ = ok;
        \\}
        \\
    );
    var held: std.Io.Writer.Allocating = .init(f.c.a);
    f.c.held = &held;
    f.c.summary_path = "summary.md";
    _ = try f.run(.adapt, "{}", .{ .std_dir = "stdlib" });
    const out = held.written();
    try std.testing.expect(std.mem.find(u8, out, "preflight: assertions: 1 in 3 functions, 1 of them with one") != null);
    const summary = try f.c.read("summary.md");
    try std.testing.expect(std.mem.find(u8, summary, "| `src/root.zig` | 3 | 1 | 1 |") != null);
}

/// An `Io` on which every task has been asked to stop.
const Canceled = @import("shakedown").Layer(u8, .{
    .checkCancel = struct {
        fn checkCancel(_: ?*anyopaque) std.Io.Cancelable!void {
            return error.Canceled;
        }
    }.checkCancel,
});

test "a cancel while glint builds the project or runs its rules ends the check with Canceled, never a failure or a pass" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.file("src/root.zig", "pub const x = 1;\n");
    var chosen = (try lint_policy.read(&f.c, .all)).?;
    var canceled: Canceled = .init(std.testing.io, 0);
    f.c.io = canceled.io();
    f.c.errors = 0;
    try std.testing.expectError(error.Canceled, check(&f.c, .{ .gpa = std.testing.allocator, .policy = &chosen }));
    try std.testing.expect(f.c.errors == 0);
    f.c.io = std.testing.io;
    try std.testing.expectEqual(@as(usize, 0), try f.run(.adapt, "{}", .{}));
}

test "a file that cannot be read fails the run with the cause, never a pass" {
    const FaultIo = @import("shakedown").FaultIo;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.file("src/root.zig", "pub const x = 1;\n");
    for ([_]anyerror{ error.AccessDenied, error.Canceled }) |failure| {
        var chosen = (try lint_policy.read(&f.c, .all)).?;
        const faults = try FaultIo.init(std.testing.allocator, std.testing.io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1 } }, .fault = .{ .fail = failure } }} });
        defer faults.deinit();
        f.c.io = faults.io();
        f.c.errors = 0;
        const result = check(&f.c, .{ .gpa = std.testing.allocator, .policy = &chosen });
        try std.testing.expectError(failure, result);
        try std.testing.expectEqual(@as(u64, 1), faults.count(.dirOpenFile));
        f.c.io = std.testing.io;
    }
    try std.testing.expectEqual(@as(usize, 0), try f.run(.adapt, "{}", .{}));
}
