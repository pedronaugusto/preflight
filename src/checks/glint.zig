//! The code rules are glint's. This is the linter that runs them for a
//! repository: the default policy, amended, over the repository's files, in one
//! project glint holds in memory, so that nothing stands between a finding
//! and the gate, and a run that did not finish is not a run that passed.
const std = @import("std");
const aegis = @import("aegis");
const glint = @import("glint");
const src = @import("source.zig");
const seam = @import("input.zig");
const families = @import("../family.zig");
/// The package's glint configuration, resolved as comlink resolves it for the editor.
pub const policy = @import("lint_policy");
pub const assembly = @import("glint/assembly.zig");

test {
    _ = assembly;
}

pub const Inputs = struct {
    gpa: std.mem.Allocator,
    /// `ci/preflight.json`'s bytes (or the file the lint was given in its place); null where the
    /// package has none.
    config: ?[]const u8,
    build: assembly.Build = .{},
    /// Apply the findings' fixes to the package's sources (`zig build fix`).
    fix: bool = false,
    /// The release tier's bar: every shipped ban's finding fails, the reported ones too,
    /// which the default policy only reports while a landing reads them.
    release: bool = false,
    /// The package's compiled roots (`--compiled`): binaries its build compiled with Zig's
    /// self-hosted x86_64 backend, its test roots and the root that references its exported
    /// modules' public declarations. A site a ban decides by a type is decided where a root
    /// holds its function, and counted not reached where none does.
    compiled: []const []const u8 = &.{},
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
    var chosen = (try resolvePolicy(c, inputs.config)) orelse return;
    const paths = (try assembly.select(c, chosen)) orelse return;
    var assembled = (try assembly.assemble(c, inputs.gpa, chosen, paths, inputs.build)) orelse return;
    defer assembled.deinit();
    // The rules the program's packages declare join the policy, and every name glint itself
    // does not have resolves against them.
    const errors = c.errors;
    const declared = glint.packageRules(c.a, &assembled.project) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            c.fail("glint: the packages' lint_rules could not be read ({t}): two packages declare one rule id, or more rules than ids", .{err});
            return;
        },
    };
    var problems: policy.Problems = .{ .a = c.a };
    const project_definitions = try policy.projectDefinitions(&problems, inputs.project_rules, declared);
    try chosen.resolve(&problems, declared, project_definitions);
    forward(c, problems);
    if (c.errors != errors) return;
    var files: std.ArrayList(glint.FileConfig) = .empty;
    for (assembled.selected, 0..) |file, index| {
        try files.append(c.a, .{ .file = try assembled.project.fileAt(index), .config = try chosen.forFile(c.a, file.path) });
    }
    const roots = (try loadCompiled(c, inputs.gpa, inputs.compiled)) orelse return;
    defer for (roots) |*root| root.deinit();
    const compiled: []*const glint.Compiled = try c.a.alloc(*const glint.Compiled, roots.len);
    for (compiled, roots) |*one, *root| one.* = root;
    var report = glint.run(inputs.gpa, &assembled.project, .{
        .config = chosen.base,
        .project_rules = inputs.project_rules,
        .files = files.items,
        .io = c.io,
        .compiled = compiled,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => {
            c.fail("glint: the run did not finish ({t})", .{err});
            return;
        },
    };
    defer report.deinit();
    const kept = upstreamCopies(c, chosen);
    if (inputs.fix) try applyFixes(c, kept, &assembled.project, &report);
    judge(c, chosen, kept, &assembled.project, &report, inputs.release);
    assertions(c, &assembled.project, &report);
}

/// The package's policy before its packages are read, from its files as `policy.read` takes
/// them (`config` the configuration's bytes the lint read), as comlink resolves it for the
/// editor. Null, its refusals failed, where one cannot be honoured.
pub fn resolvePolicy(c: *src.Context, config: ?[]const u8) !?policy.Policy {
    const manifest = c.read(policy.manifest_path) catch |err| switch (err) {
        error.FileNotFound => {
            c.fail("build.zig.zon: not found: what it ships is the danger rules' scope", .{});
            return null;
        },
        else => return err,
    };
    const glint_json = seam.document(c.io, c.directory(), policy.glint_path, c.a, .source) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    var problems: policy.Problems = .{ .a = c.a };
    const chosen = policy.read(&problems, .{ .config = config, .glint = glint_json, .manifest = manifest }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            forward(c, problems);
            c.fail("glint: {s}: a setting is of the wrong type ({t})", .{ policy.config_path, err });
            return null;
        },
    };
    forward(c, problems);
    return chosen;
}

/// Each problem the policy met, in its order: a refusal fails the run, a note is shown.
fn forward(c: *src.Context, problems: policy.Problems) void {
    for (problems.list.items) |problem| switch (problem.kind) {
        .refusal => c.fail("{s}", .{problem.message}),
        .note => {
            c.report("{s}\n", .{problem.message});
            c.notes += 1;
        },
    };
}

/// Writes each source glint's fixes change (`zig build fix`): the deterministic answers and an
/// unused escape gone. The run's report is the one before them; the next lint reads what is
/// left. An upstream's unchanged copy (`kept`) is left as its upstream wrote it: edited, it
/// would be the package's own code, its entry's SHA-256 another file's.
fn applyFixes(c: *src.Context, kept: []const policy.Vendored, project: *const glint.Project, report: *const glint.Report) !void {
    const changed = try glint.Fix.apply(c.a, project, report);
    var made: usize = 0;
    for (changed) |file| {
        const path = project.at(file.file).input.name;
        if (copyOf(kept, path)) |entry| {
            c.report("preflight: fix: {s}: {s}'s file, kept as it wrote it: its {d} sites are its upstream's to change\n", .{ path, entry.upstream, file.edits });
            continue;
        }
        c.directory().writeFile(c.io, .{ .sub_path = path, .data = file.bytes }) catch |err| {
            c.fail("glint: {s}: the fixed source was not written ({t})", .{ path, err });
            continue;
        };
        made += file.edits;
    }
    c.report("preflight: glint: fixed {d} sites in {d} files; what follows is the run before them\n", .{ made, changed.len });
}

/// `zig build fix`'s first act: each source in a form this Zig release took out of the language
/// (`a ** n`), which does not parse, rewritten by glint (`glint.Dropped`) and written, before the
/// configured build or the compiled roots read it, as neither could. A site glint does not
/// rewrite is named; the lint after it reports the file as Zig's parser does. An upstream's
/// unchanged copy among `copies` is left as its upstream wrote it, and named.
pub fn repairDropped(c: *src.Context, sources: []const src.Source, copies: []const policy.Vendored) !void {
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
        c.directory().writeFile(c.io, .{ .sub_path = source.path, .data = repaired.text }) catch |err| {
            c.fail("fix: {s}: the rewritten source was not written ({t})", .{ source.path, err });
            continue;
        };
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

fn judge(c: *src.Context, chosen: policy.Policy, kept: []const policy.Vendored, project: *const glint.Project, report: *const glint.Report, release: bool) void {
    var failing: usize = 0;
    var warned: usize = 0;
    var shown: std.AutoHashMapUnmanaged(glint.Rule, usize) = .empty;
    // Every finding, where the run prints the first `printed` of a rule.
    var all: std.Io.Writer.Allocating = .init(c.a);
    var held = false;
    const carried = c.a.alloc(usize, kept.len) catch @panic("OOM");
    @memset(carried, 0);
    for (report.diagnostics) |d| {
        const file = project.at(d.span.file).input.name;
        all.writer.print("{s}: {s}:{d}:{d}: {s}", .{ d.name, file, d.span.line, d.span.column, d.message }) catch @panic("OOM");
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
        const fails = chosen.failing(d.rule, d.level, release);
        const seen = shown.getOrPutValue(c.a, d.rule, 0) catch null;
        if (seen) |count| {
            count.value_ptr.* += 1;
            if (count.value_ptr.* == printed + 1) c.report("glint: more {s} follow\n", .{d.name});
            held = held or count.value_ptr.* > printed;
        }
        const quiet = if (seen) |count| count.value_ptr.* > printed else false;
        if (fails) {
            if (quiet) c.errors += 1 else c.fail("{s}: {s}:{d}:{d}: {s}", .{ d.name, file, d.span.line, d.span.column, d.message });
            failing += 1;
        } else {
            if (!quiet) {
                c.report("glint: {s}: {s}:{d}:{d}: {s}\n", .{ d.name, file, d.span.line, d.span.column, d.message });
                c.notes += 1;
            }
            warned += 1;
        }
    }

    for (kept, carried) |entry, count| c.report("preflight: vendored: {s}: {d} findings, carried by {s}'s verification: {s}\n", .{ entry.path, count, entry.upstream, entry.verification });
    // Every list is the run's own, written whether or not the run prints all of it: a list
    // an earlier run left would read as this run's.
    const findings_at = writeList(c, findings_path, all.written());
    if (held) c.report("glint: every finding: {s}\n", .{findings_at});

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
    const sites_at = writeList(c, sites_path, sites.written());
    if (unfinished > printed) {
        summarizeSites(c, sites.written());
        c.report("glint: {d} more incomplete sites; all {d}: {s}\n", .{ unfinished - printed, unfinished, sites_at });
    }
    if (!report.complete) {
        c.fail("glint: the run did not complete ({d} run errors, malformed or stale suppressions, {d} of them suppressions that suppress nothing): an incomplete run is not a pass", .{ unfinished, report.stale_suppressions });
    }
    c.report("preflight: glint: {d} files, {d} findings fail, {d} reported, {d} suppressed, {d} incomplete\n", .{ project.count(), failing, warned, report.suppressed, unfinished });
    notReached(c, report.not_reached);
    byRule(c, chosen, shown);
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
/// never a pass, counted, so a run whose ban sites went undecided says so.
fn notReached(c: *src.Context, rules: []const glint.Report.RuleSites) void {
    if (rules.len == 0) return;
    var line: std.Io.Writer.Allocating = .init(c.a);
    for (rules, 0..) |rule, i| line.writer.print("{s}{s} {d}", .{ if (i == 0) "" else ", ", rule.name, rule.sites }) catch @panic("OOM");
    c.report("preflight: glint: not reached (no compiled root holds them): {s}\n", .{line.written()});
}

/// The vendored files that are still their upstream's copy, by the SHA-256 their entries record.
/// One that is not fails the run: changed, it is the package's own code, and its danger sites
/// need their own reasons.
fn upstreamCopies(c: *src.Context, chosen: policy.Policy) []const policy.Vendored {
    var out: std.ArrayList(policy.Vendored) = .empty;
    for (chosen.vendored) |entry| {
        const bytes = seam.document(c.io, c.directory(), entry.path, c.a, .whole) catch |err| {
            c.fail("vendored: {s}: not read ({t})", .{ entry.path, err });
            continue;
        };
        if (!entry.unchanged(bytes)) {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
            c.fail("vendored: {s}: its SHA-256 is {x}, not the {x} of {s}'s file its entry records; changed, it is the package's own code", .{ entry.path, &digest, &entry.sha256, entry.upstream });
            continue;
        }
        out.append(c.a, entry) catch @panic("OOM");
    }
    return out.items;
}

/// The entry of `copies` whose file is `path`.
fn copyOf(copies: []const policy.Vendored, path: []const u8) ?policy.Vendored {
    for (copies) |entry| if (std.mem.eql(u8, entry.path, path)) return entry;
    return null;
}

/// Each shipped ban's findings, counted: the line a sizing or a review reads (P007, P008, P009,
/// then the rules the packages declare).
fn byRule(c: *src.Context, chosen: policy.Policy, shown: std.AutoHashMapUnmanaged(glint.Rule, usize)) void {
    var line: std.Io.Writer.Allocating = .init(c.a);
    var bans: std.ArrayList(glint.Rule) = .empty;
    bans.appendSlice(c.a, &.{ .P007, .P008, .P009 }) catch @panic("OOM");
    for (chosen.declared) |definition| bans.append(c.a, definition.id) catch @panic("OOM");
    for (bans.items) |id| {
        const found = shown.get(id) orelse 0;
        if (found == 0) continue;
        line.writer.print("{s}{s} {d}", .{ if (line.written().len == 0) "" else ", ", ruleName(chosen, id), found }) catch @panic("OOM");
    }
    if (line.written().len != 0) c.report("preflight: glint: shipped bans' findings: {s}\n", .{line.written()});
}

fn ruleName(chosen: policy.Policy, rule: glint.Rule) []const u8 {
    for (chosen.declared) |definition| if (definition.id == rule) return definition.name;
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
    fn compiled(self: *Fixture) ![]const []const u8 {
        const a = self.c.a;
        const io = self.c.io;
        const here = try self.dir.get().realPathFileAlloc(io, ".", a);
        var objects: std.ArrayList([]const u8) = .empty;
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
            try objects.append(a, object);
        }
        return objects.items;
    }
    /// Runs the check on the files written so far, with the roots `compile` named compiled from
    /// them; the errors it counted.
    fn run(self: *Fixture, config: []const u8, build: assembly.Build) !usize {
        self.c.errors = 0;
        try check(&self.c, .{ .gpa = std.testing.allocator, .config = config, .build = build, .compiled = try self.compiled() });
        return self.c.errors;
    }
    /// As `run`, with glint's fixes written (`zig build fix`); the errors of the run before them.
    fn fixing(self: *Fixture, config: []const u8) !usize {
        self.c.errors = 0;
        try check(&self.c, .{ .gpa = std.testing.allocator, .config = config, .build = .{}, .compiled = try self.compiled(), .fix = true });
        return self.c.errors;
    }
};

test "the policy's copies of the family's key and the test patterns are family.zig's and source.zig's, which builds without glint read" {
    const samples = [_]std.json.Value{ .null, .{ .string = "family" }, .{ .string = "famliy" }, .{ .bool = true }, .{ .integer = 1 } };
    for (samples) |value| {
        const named: ?bool = if (families.of(value)) |kind| kind == .family else |_| null;
        try std.testing.expectEqual(named, policy.familyOf(value));
    }
    try std.testing.expectEqualStrings(families.refusal, policy.family_refusal);
    try std.testing.expectEqualStrings(families.key, "policy");
    try std.testing.expectEqualDeep(&src.test_files, &policy.test_files);
    try std.testing.expectEqualDeep(&src.default_support, &policy.default_support);
}

test "the lint and the editor's one function choose the same rules for every file of a real package" {
    // preflight's own: the family's policy, glint.json's seams, rules raised by name and rules
    // its packages declare (aegis's A001 and A004).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var root = try std.Io.Dir.cwd().openDir(io, @import("test_options").root, .{});
    defer root.close(io);
    var c: src.Context = .{ .a = a, .io = io, .dir = .of(root) };
    // The lint's way: its Context reads the package's files through the checks' input seam.
    const config = try c.read(policy.config_path);
    var linted = (try resolvePolicy(&c, config)).?;
    try std.testing.expectEqual(@as(usize, 0), c.errors);
    // The editor's way: the bytes as any reader reads them, into the same function.
    const limit: std.Io.Limit = .limited(1 << 20);
    var problems: policy.Problems = .{ .a = a };
    var edited = (try policy.read(&problems, .{
        .config = try root.readFileAlloc(io, policy.config_path, a, limit),
        .glint = try root.readFileAlloc(io, policy.glint_path, a, limit),
        .manifest = try root.readFileAlloc(io, policy.manifest_path, a, limit),
    })).?;
    try std.testing.expectEqual(@as(usize, 0), problems.refusals());
    try std.testing.expect(linted.family and edited.family);
    try std.testing.expect(linted.base.seams.len != 0);
    // The rules the run's packages declare, as glint reads them from aegis: the same table
    // resolves both.
    const declared = [_]glint.RuleDefinition{
        .{ .id = @fromBackingInt(@intCast(2000)), .name = "A001", .group = .family_policy, .purpose = "p", .declared = .{ .package = "aegis", .kind = .ban, .reads = .replaces, .default = true, .root = 0 } },
        .{ .id = @fromBackingInt(@intCast(2001)), .name = "A004", .group = .family_policy, .purpose = "p", .declared = .{ .package = "aegis", .kind = .hygiene, .reads = .exits, .default = true, .root = 0 } },
    };
    try linted.resolve(&problems, &declared, &.{});
    try edited.resolve(&problems, &declared, &.{});
    try std.testing.expectEqual(@as(usize, 0), problems.refusals());
    try std.testing.expectEqualSlices(glint.Rule, linted.findings, edited.findings);
    const paths = (try assembly.select(&c, linted)).?;
    try std.testing.expect(paths.len > 100);
    var rules: std.ArrayList(glint.Rule) = .empty;
    try rules.appendSlice(a, std.enums.values(glint.Rule));
    for (declared) |definition| try rules.append(a, definition.id);
    for (paths) |path| {
        const by_lint = try linted.forFile(a, path);
        const by_editor = try edited.forFile(a, path);
        try std.testing.expectEqual(by_lint.max_function_lines, by_editor.max_function_lines);
        try std.testing.expectEqualDeep(by_lint.function_exceptions, by_editor.function_exceptions);
        try std.testing.expectEqual(linted.kind(path), edited.kind(path));
        for (rules.items) |rule| try std.testing.expectEqual(by_lint.level(rule), by_editor.level(rule));
    }
}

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

test "a clean repository passes and one finding of the policy's gate fails it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.compile("src/root.zig");
    try f.file("src/root.zig", "pub fn answer() u32 {\n    return 42;\n}\n");
    try std.testing.expectEqual(@as(usize, 0), try f.run("{\"policy\":\"family\",\"glint_paths\":[\"src\"]}", .{}));
    // A pointer conversion is P007's site: a suppression names it.
    try f.file("src/root.zig", "pub fn run(p: *const u8) *const u8 {\n    return @ptrCast(p);\n}\n");
    try std.testing.expect(try f.run("{\"policy\":\"family\",\"glint_paths\":[\"src\"]}", .{}) != 0);
    try f.file("src/root.zig", "pub fn run(p: *const u8) *const u8 {\n    return @ptrCast(p); // glint-ignore: P007 -- the same type\n}\n");
    try std.testing.expectEqual(@as(usize, 0), try f.run("{\"policy\":\"family\",\"glint_paths\":[\"src\"]}", .{}));
    // A discarded error fails unless its reason is written at the site; under the family's
    // policy a repository cannot lower it to a report, and without it the report is its choice.
    try f.file("src/root.zig", "pub fn drop(f: anytype) void {\n    f() catch {};\n}\n");
    const reported = "{\"glint_paths\":[\"src\"],\"glint\":{\"rules\":[{\"id\":\"Z026\",\"level\":\"report\"}]}}";
    try std.testing.expect(try f.run("{\"glint_paths\":[\"src\"]}", .{}) != 0);
    try std.testing.expect(try f.run("{\"policy\":\"family\"," ++ reported[1..], .{}) != 0);
    try std.testing.expectEqual(@as(usize, 0), try f.run(reported, .{}));
    try f.file("src/root.zig", "pub fn drop(f: anytype) void {\n    // glint-ignore: Z026 -- cleanup after a failure the caller already gets\n    f() catch {};\n}\n");
    try std.testing.expectEqual(@as(usize, 0), try f.run("{\"glint_paths\":[\"src\"]}", .{}));
}

test "the shipped bans are findings under the family's policy and reports elsewhere" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.compile("src/root.zig");
    try f.file("src/root.zig", "pub fn run(p: *const u8) *const u8 {\n    return @ptrCast(p);\n}\n");
    try std.testing.expect(try f.run("{\"policy\":\"family\",\"glint_paths\":[\"src\"]}", .{}) != 0);
    try std.testing.expectEqual(@as(usize, 0), try f.run("{\"glint_paths\":[\"src\"]}", .{}));
    // `glint.escapes` went with the escape form.
    try std.testing.expect(try f.run("{\"glint_paths\":[\"src\"],\"glint\":{\"escapes\":{\"no-danger\":{\"P007\":1}}}}", .{}) != 0);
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
    try std.testing.expect(try f.run("{\"policy\":\"family\",\"glint_paths\":[\"src\"]}", .{}) != 0);
    for ([_][]const u8{ findings_path, sites_path }) |path| try std.testing.expect((try f.c.read(path)).len != 0);
    try f.file("src/root.zig", "pub fn answer() u32 {\n    return 42;\n}\n");
    try std.testing.expectEqual(@as(usize, 0), try f.run("{\"policy\":\"family\",\"glint_paths\":[\"src\"]}", .{}));
    for ([_][]const u8{ findings_path, sites_path }) |path| try std.testing.expectEqualStrings("", try f.c.read(path));
}

test "style is reported and does not fail; a repository may gate it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.file("src/root.zig", "pub const BadName = 1;\n");
    try std.testing.expectEqual(@as(usize, 0), try f.run("{\"glint_paths\":[\"src\"]}", .{}));
    try std.testing.expect(try f.run("{\"glint_paths\":[\"src\"],\"glint\":{\"rules\":[{\"id\":\"Z006\",\"level\":\"gate\"}]}}", .{}) != 0);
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
    const paths = "{\"policy\":\"family\",\"glint_paths\":[\"src\"]}";
    try f.file("src/root.zig", cast);
    try std.testing.expect(try f.run(paths, .{}) != 0);
    try f.file("src/root.zig", "pub fn view(p: *u8) *u32 {\n    return @ptrCast(@alignCast(p)); // glint-ignore: P007 -- p points at a u32 the kernel wrote\n}\n");
    try std.testing.expectEqual(@as(usize, 0), try f.run(paths, .{}));
    // The old escape form is read no more: the run is incomplete until `zig build fix` rewrites it.
    try f.file("src/root.zig", "pub fn view(p: *u8) *u32 {\n    return @ptrCast(@alignCast(p)); // aegis: boundary(A019): p points at a u32 the kernel wrote\n}\n");
    try std.testing.expect(try f.run(paths, .{}) != 0);
    try f.file("src/root.zig", "pub const x = 1;\n");
    try f.file("src/root_test.zig", cast);
    try f.file("src/testing/harness.zig", cast);
    try std.testing.expectEqual(@as(usize, 0), try f.run(paths, .{}));
    try f.file("src/root_test.zig", "pub const t = 1;\n");
    try f.file("src/testing/harness.zig", "pub const h = 1;\n");
    // An upstream's file kept unchanged: its verification is the reason its danger sites carry,
    // while it is the copy the entry's SHA-256 names: a site a ban cannot decide is a finding it
    // carries as any other.
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cast, &digest, .{});
    const entry = "{{\"policy\":\"family\",\"glint_paths\":[\"src\"],\"vendored\":{{\"src/vendor/fiat.zig\":{{\"upstream\":\"fiat-crypto\",\"verification\":\"fiat's CI regenerates it\",\"sha256\":\"{x}\"}}}}}}";
    var buffer: [512]u8 = undefined;
    var vendored: std.Io.Writer = .fixed(&buffer);
    try vendored.print(entry, .{&digest});
    try f.file("src/vendor/fiat.zig", cast);
    try std.testing.expectEqual(@as(usize, 0), try f.run(vendored.buffered(), .{}));
    try f.file("src/vendor/fiat.zig", cast ++ "pub const edited = 1;\n");
    try std.testing.expect(try f.run(vendored.buffered(), .{}) != 0);
    const unsure = "const flags = struct { var checked: bool = true; };\npub fn f() void {\n    @setRuntimeSafety(flags.checked);\n}\n";
    // Zig wants `@setRuntimeSafety`'s operand known at compile time, so no build compiles this
    // copy: no root holds it.
    f.uncompile("src/vendor/fiat.zig");
    std.crypto.hash.sha2.Sha256.hash(unsure, &digest, .{});
    try f.file("src/vendor/fiat.zig", unsure);
    vendored = .fixed(&buffer);
    try vendored.print(entry, .{&digest});
    try std.testing.expectEqual(@as(usize, 0), try f.run(vendored.buffered(), .{}));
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
    try config.print("{{\"policy\":\"family\",\"glint_paths\":[\"src\"],\"vendored\":{{\"src/vendor/fiat.zig\":{{\"upstream\":\"fiat-crypto\",\"verification\":\"fiat's CI regenerates it\",\"sha256\":\"{x}\"}}}}}}", .{&digest});
    try f.file("src/vendor/fiat.zig", copy);
    try f.file("src/root.zig", deprecated);
    _ = try f.fixing(config.buffered());
    // The package's own file takes the fix; the copy keeps the upstream's bytes, which its
    // entry's SHA-256 names: an edit of them would make it the package's own code.
    try std.testing.expectEqualStrings(copy, try f.c.read("src/vendor/fiat.zig"));
    try std.testing.expect(!std.mem.eql(u8, deprecated, try f.c.read("src/root.zig")));
    try std.testing.expectEqual(@as(usize, 0), try f.run(config.buffered(), .{}));
    // The package's own deprecated spelling still fails.
    try f.file("src/root.zig", deprecated);
    try std.testing.expect(try f.run(config.buffered(), .{}) != 0);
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
    const copies = [_]policy.Vendored{.{ .path = "src/vendor/up.zig", .upstream = "up", .verification = "up's CI", .sha256 = digest }};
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
    try config.print("{{\"policy\":\"family\",\"glint_paths\":[\"src\"],\"vendored\":{{\"src/vendor/fiat.zig\":{{\"upstream\":\"fiat-crypto\",\"verification\":\"fiat's CI regenerates it\",\"sha256\":\"{x}\"}}}}}}", .{&digest});
    try std.testing.expect(try f.run(config.buffered(), .{}) != 0);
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
    try std.testing.expect(try f.run("{\"policy\":\"family\",\"glint_paths\":[\"src\"]}", .{}) != 0);
}

test "a typed ban's site no compiled root holds is counted and not judged; where a root holds it, it is decided" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    var held: std.Io.Writer.Allocating = .init(f.c.a);
    f.c.held = &held;
    const family = "{\"policy\":\"family\",\"glint_paths\":[\"src\"]}";
    try f.file("src/root.zig", "pub fn run(p: *const u8) *const u8 {\n    return @ptrCast(p);\n}\n");
    // No root holds the conversion: the run counts it, says so, and finds nothing of it.
    try std.testing.expectEqual(@as(usize, 0), try f.run(family, .{}));
    try std.testing.expect(std.mem.find(u8, held.written(), "preflight: glint: not reached (no compiled root holds them): P007 1") != null);
    try std.testing.expectEqual(null, std.mem.find(u8, held.written(), "P007: src/root.zig:"));
    // Its file compiled as a root: P007 decides the site, a finding the family's policy fails.
    held.clearRetainingCapacity();
    try f.compile("src/root.zig");
    try std.testing.expect(try f.run(family, .{}) != 0);
    try std.testing.expect(std.mem.find(u8, held.written(), "P007: src/root.zig:2:") != null);
    try std.testing.expectEqual(null, std.mem.find(u8, held.written(), "not reached"));
}

test "function length: the limit, a per-path ceiling and a reasoned exception that cannot grow or go stale" {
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
    try std.testing.expectEqual(@as(usize, 0), try f.run("{\"glint_paths\":[\"src\"],\"function_limit\":20}", .{}));
    const paths = "\"glint_paths\":[\"src\"],\"glint\":{\"rules\":[{\"id\":\"P003\",\"level\":\"gate\"}]}";
    try std.testing.expectEqual(@as(usize, 0), try f.run("{" ++ paths ++ "}", .{}));
    try std.testing.expect(try f.run("{" ++ paths ++ ",\"function_limit\":20}", .{}) != 0);
    try std.testing.expect(try f.run("{" ++ paths ++ ",\"function_limits\":{\"src/**\":20}}", .{}) != 0);
    try std.testing.expectEqual(@as(usize, 0), try f.run("{" ++ paths ++ ",\"function_limit\":20,\"function_limits\":{\"bench/**\":10},\"function_exceptions\":{\"src/root.zig:long\":{\"lines\":32,\"reason\":\"a table\"}}}", .{}));
    // Grown past its ceiling.
    try std.testing.expect(try f.run("{" ++ paths ++ ",\"function_limit\":20,\"function_exceptions\":{\"src/root.zig:long\":{\"lines\":31,\"reason\":\"a table\"}}}", .{}) != 0);
    // Named for a function that is gone: the exception is stale, and a stale one is not a pass.
    try std.testing.expect(try f.run("{" ++ paths ++ ",\"function_exceptions\":{\"src/root.zig:gone\":{\"lines\":200,\"reason\":\"a table\"}}}", .{}) != 0);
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
    const paths = "{\"glint_paths\":[\"src\"]}";
    var held: std.Io.Writer.Allocating = .init(f.c.a);
    f.c.held = &held;
    try f.file("src/root.zig", "const std = @import(\"std\");\npub fn run() void {\n    std.debug.print(\"hi\", .{});\n}\n");
    try f.file("src/deprecated.zig", "const std = @import(\"std\");\npub fn run(text: []const u8) ?usize {\n    return std.mem.indexOfScalar(u8, text, 'x');\n}\n");
    // A file's own sync is airlock's to judge, by the rules airlock declares where it is
    // imported: preflight holds no list of its own, under any policy.
    try f.file("src/sync.zig", "const std = @import(\"std\");\npub fn flush(file: std.Io.File, io: std.Io) !void {\n    try file.sync(io);\n}\n");
    try std.testing.expect(try f.run(paths, build) != 0);
    try std.testing.expect(std.mem.find(u8, held.written(), "src/root.zig:") != null);
    try std.testing.expect(std.mem.find(u8, held.written(), "src/deprecated.zig:") != null);
    try std.testing.expect(std.mem.find(u8, held.written(), "src/sync.zig:") == null);
    try f.dir.get().deleteFile(f.c.io, "src/root.zig");
    try f.dir.get().deleteFile(f.c.io, "src/deprecated.zig");
    held.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), try f.run("{\"policy\":\"family\",\"glint_paths\":[\"src\"]}", build));
    try std.testing.expect(std.mem.find(u8, held.written(), "src/sync.zig:") == null);
    // Without the standard library the import names nothing the run maps: the run stops.
    try std.testing.expect(try f.run(paths, .{}) != 0);
    // A print its site allows, and a test's own print, are no findings.
    try f.file("src/root.zig", "const std = @import(\"std\");\npub fn run() void {\n    std.debug.print(\"hi\", .{}); // glint-ignore: P005 -- the tool's one line of output\n}\n");
    try f.file("src/root_test.zig", "const std = @import(\"std\");\ntest {\n    std.debug.print(\"in a test\", .{});\n}\n");
    try std.testing.expectEqual(@as(usize, 0), try f.run(paths, build));
}

test "an analysis glint did not finish is never a pass, whatever its findings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    const paths = "\"glint_paths\":[\"src\"]";
    // Source Zig's parser rejects.
    try f.file("src/root.zig", "pub fn broken( {\n");
    try std.testing.expect(try f.run("{" ++ paths ++ "}", .{}) != 0);
    // Source its lowering rejects.
    try f.file("src/root.zig", "pub fn twice() void {\n    const a = 1;\n    const a = 2;\n    _ = a;\n}\n");
    try std.testing.expect(try f.run("{" ++ paths ++ "}", .{}) != 0);
    // A key glint's configuration does not hold, refused as glint refuses it.
    try f.file("src/root.zig", "pub const x = 1;\n");
    try f.file("glint.json", "{\"fact_budget\":4000000}");
    try std.testing.expect(try f.run("{" ++ paths ++ "}", .{}) != 0);
    try f.file("glint.json", "{}");
    try std.testing.expectEqual(@as(usize, 0), try f.run("{" ++ paths ++ "}", .{}));
    // A suppression that suppresses nothing.
    try f.file("src/root.zig", "// glint-ignore: Z026 -- there is no empty catch here\npub const x = 1;\n");
    try std.testing.expect(try f.run("{" ++ paths ++ "}", .{}) != 0);
    // A finding its site allows does not hide what else is wrong.
    try f.file("src/root.zig", "pub fn drop(f: anytype) void {\n    // glint-ignore: Z026 -- cleanup after a failure the caller already gets\n    f() catch {};\n}\npub fn broken( {\n");
    try std.testing.expect(try f.run("{" ++ paths ++ "}", .{}) != 0);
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
    try std.testing.expect(try f.run("{\"glint_paths\":[\"src\"]}", .{}) != 0);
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
    _ = try f.run("{\"glint_paths\":[\"src\"]}", .{ .std_dir = "stdlib" });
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
    var canceled: Canceled = .init(std.testing.io, 0);
    f.c.io = canceled.io();
    f.c.errors = 0;
    try std.testing.expectError(error.Canceled, check(&f.c, .{ .gpa = std.testing.allocator, .config = "{\"glint_paths\":[\"src\"]}" }));
    try std.testing.expect(f.c.errors == 0);
    f.c.io = std.testing.io;
    try std.testing.expectEqual(@as(usize, 0), try f.run("{\"glint_paths\":[\"src\"]}", .{}));
}

test "a file that cannot be read fails the run with the cause, never a pass" {
    const FaultIo = @import("shakedown").FaultIo;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const f = try Fixture.init(tmp.dir);
    defer f.deinit();
    try f.file("src/root.zig", "pub const x = 1;\n");
    for ([_]anyerror{ error.AccessDenied, error.Canceled }) |failure| {
        const faults = try FaultIo.init(std.testing.allocator, std.testing.io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1 } }, .fault = .{ .fail = failure } }} });
        defer faults.deinit();
        f.c.io = faults.io();
        f.c.errors = 0;
        const result = check(&f.c, .{ .gpa = std.testing.allocator, .config = "{\"glint_paths\":[\"src\"]}" });
        try std.testing.expectError(failure, result);
        try std.testing.expectEqual(@as(u64, 1), faults.count(.dirOpenFile));
    }
    f.c.io = std.testing.io;
    try std.testing.expectEqual(@as(usize, 0), try f.run("{\"glint_paths\":[\"src\"]}", .{}));
}
