//! A package's glint configuration as preflight's lint resolves it: preflight's default
//! policy (the family's, or the adapting one), amended by `ci/preflight.json`'s `glint.rules`,
//! with the code options of the package's `glint.json` and the scope its `build.zig.zon`
//! ships, then the rules the run's packages declare. One function for every reader, so an
//! editor flags what the gate flags (as gopls runs vet's analyzers and rust-analyzer runs
//! clippy with the project's own configuration): preflight's lint and comlink both call
//! `read`, then `Policy.resolve`. Bytes in, a `Policy` and its `Problems` out: the caller
//! reads the files, and says what is wrong where it says anything.
//!
//! It imports std, glint and gantry alone. The family's policy key and the test-file
//! patterns are also read by preflight's build script and structure runner, which build no
//! glint; preflight's checks suite holds them equal to this file's (`family.zig`,
//! `checks/source.zig`).
const std = @import("std");
const gantry = @import("gantry");
const glint = @import("glint");

/// Where a configuration's file is read from, relative to the package.
pub const config_path = "ci/preflight.json";
pub const glint_path = "glint.json";
pub const manifest_path = "build.zig.zon";

/// Test files by name, wherever they sit.
pub const test_files = [_][]const u8{ "*_test.zig", "test_*.zig", "tests.zig" };
/// Test support when `test_support` is not configured.
pub const default_support = [_][]const u8{"src/testing/**"};
/// The source directories when `sources` names none.
pub const default_sources = [_][]const u8{"src"};
/// The directories a repository keeps code in beside what it ships, which the lint reads.
pub const code_directories = [_][]const u8{ "examples", "ci", "conformance", "bench" };
/// The directories that hold no source, beside the hidden ones: the build's outputs.
pub const build_directories = [_][]const u8{ "zig-out", "zig-pkg" };

/// What a configuration says that cannot be honoured (a refusal: the policy is null, and the
/// lint fails) and what the lint shows without failing (a note), in the order read, each with
/// the file it is about.
pub const Problems = struct {
    a: std.mem.Allocator,
    list: std.ArrayList(Problem) = .empty,

    pub const Problem = struct { kind: Kind, file: File, message: []const u8 };
    pub const Kind = enum { refusal, note };
    pub const File = enum {
        /// `ci/preflight.json`, or the file the lint was given in its place.
        config,
        /// `glint.json`.
        glint,
        /// `build.zig.zon`.
        manifest,
        /// The project's compiled rules (`Config.lint_rules`), a build's input.
        project_rules,

        /// The file's path in the package; the compiled rules have none.
        pub fn path(file: File) ?[]const u8 {
            return switch (file) {
                .config => config_path,
                .glint => glint_path,
                .manifest => manifest_path,
                .project_rules => null,
            };
        }
    };

    pub fn refusals(problems: Problems) usize {
        var count: usize = 0;
        for (problems.list.items) |problem| count += @intFromBool(problem.kind == .refusal);
        return count;
    }

    fn refuse(problems: *Problems, file: File, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!void {
        try problems.list.append(problems.a, .{ .kind = .refusal, .file = file, .message = try problems.a.print(fmt, args) });
    }

    fn note(problems: *Problems, file: File, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!void {
        try problems.list.append(problems.a, .{ .kind = .note, .file = file, .message = try problems.a.print(fmt, args) });
    }
};

/// The files `read` resolves a policy from, as bytes the caller read.
pub const Inputs = struct {
    /// `ci/preflight.json`; null where the package has none, which is every default.
    config: ?[]const u8,
    /// `glint.json`; null where the package has none.
    glint: ?[]const u8,
    /// `build.zig.zon`: what its `.paths` ships is the danger rules' scope.
    manifest: []const u8,
};

pub const Error = std.mem.Allocator.Error || gantry.rules.CompileError || error{InvalidConfiguration};

/// How a rule weighs on the gate.
///
/// `gate` is glint's: its findings fail the run, and so does any site it
/// could not decide. `finding` is preflight's for rules whose sites glint
/// can only partly resolve (a call through an unknown receiver is not a
/// verdict either way): glint reports them, and any finding it does make
/// fails the run, while the sites it could not resolve are counted and do not.
/// `report` prints and never fails. `off` does not run.
pub const Weight = enum { gate, finding, report, off };

const Entry = struct { rule: glint.Rule, weight: Weight };
/// preflight's default policy, for any project with no configuration. Correctness gates, and so
/// does a debug print the project forbids (P005). glint's shipped bans (P007's unchecked
/// operations, P008's same-typed ids, P009's frame pointer carried out) weigh as findings under
/// the family's policy and report elsewhere; the rules the program's packages declare join once
/// the run reads them (`Policy.resolve`), a ban a finding and hygiene a report: each rule's own
/// default, with the family's configuration over it, not a second mechanism. glint leaves no
/// site undecided: a site is a finding, a report or nothing. The function reading budget (P003) is a
/// house style, reported until a package gates it in its `glint.rules`. A discarded error (Z026,
/// an empty `catch` with no reason written at it) is a result nobody read, and gates: a
/// best-effort cleanup is a fine reason, silence is not. Two operators Zig 0.18 refuses to order
/// without parentheses (Z034) gate, so a package fixes them while 0.17 still reads them, before
/// they stop its build. The Zig style rules are reported until a package is clean under them and
/// gates them itself. A private declaration its file never names (D001) is dead code or a use
/// gone missing, and is reported. A container whose teardown frees each element on its own
/// (P015), one free per element where a pool or arena would free them at once, is reported:
/// glint leaves the rule off until it is named, and preflight names it so every package sees its
/// sites before one gates it. The readability report (Z024) stays off, as the fork's selection
/// kept it.
const defaults = [_]Entry{
    .{ .rule = .Z003, .weight = .gate },
    .{ .rule = .Z011, .weight = .finding },
    .{ .rule = .Z013, .weight = .gate },
    .{ .rule = .P003, .weight = .report },
    .{ .rule = .P005, .weight = .finding },
    .{ .rule = .Z026, .weight = .gate },
    .{ .rule = .P006, .weight = .gate },
    .{ .rule = .Z034, .weight = .gate },
    .{ .rule = .Z012, .weight = .report },
    .{ .rule = .Z016, .weight = .report },
    .{ .rule = .Z001, .weight = .report },
    .{ .rule = .Z005, .weight = .report },
    .{ .rule = .Z006, .weight = .report },
    .{ .rule = .Z009, .weight = .report },
    .{ .rule = .Z014, .weight = .report },
    .{ .rule = .Z031, .weight = .report },
    .{ .rule = .Z032, .weight = .report },
    .{ .rule = .D001, .weight = .report },
    .{ .rule = .P015, .weight = .report },
    .{ .rule = .P007, .weight = .finding },
    .{ .rule = .P008, .weight = .finding },
    .{ .rule = .P009, .weight = .finding },
};

/// The family's bans that hold what a package ships: glint's P007, P008 and P009. The rules the
/// run's packages declare hold it too (`Policy.declared`).
pub const shipped_bans = [_]glint.Rule{ .P007, .P008, .P009 };

const glint_keys = [_][]const u8{"rules"};

/// A file or directory the lint reads the Zig files of: what the package ships and its build
/// script (`ships`), then the directories it keeps code in and what `glint_paths` names (`kept`,
/// `named`, as the configuration wrote it: one that is not there is refused). Each path relative
/// to the package, resolved, `/` between its parts, `""` for the package's whole directory.
pub const Root = struct { path: []const u8, scope: Policy.Scope, named: ?[]const u8 = null };

pub const Limit = struct { pattern: *const gantry.rules.Pattern, lines: u32 };
/// A rule name glint itself does not have, as the repository wrote it in `rules`, with its level.
pub const Pending = struct { name: []const u8, level: glint.Config.Level = .report };
pub const Exception = struct { path: []const u8, function: []const u8, lines: u32, reason: []const u8 };
/// A file kept as its upstream wrote it: where it comes from, how the upstream's copy is
/// verified, and the SHA-256 of that copy. While the file is the copy (`unchanged`), its
/// verification is the reason every danger site in it carries, as an escape's is for its line,
/// and its text is the upstream's: no fix writes it.
pub const Vendored = struct {
    path: []const u8,
    upstream: []const u8,
    verification: []const u8,
    sha256: [32]u8,

    /// Whether `bytes`, the file's, are the upstream's file the entry records.
    pub fn unchanged(entry: Vendored, bytes: []const u8) bool {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return std.mem.eql(u8, &digest, &entry.sha256);
    }
};

pub const Policy = struct {
    /// glint's configuration for a file nothing below sets apart.
    base: glint.Config,
    /// Rules whose findings fail the run although glint reports them.
    findings: []const glint.Rule,
    /// Under the family's policy a repository may only raise a rule.
    family: bool,
    /// Rule names glint itself does not have, from `rules`: a package's, until
    /// the run's packages are read (`resolve`).
    pending: []const Pending = &.{},
    /// The rules the run's packages declare, once `resolve` read them.
    declared: []const glint.RuleDefinition = &.{},
    /// The project's own compiled rules (`Config.lint_rules`), once `resolve` read them: run
    /// over every file the lint reads, not only what the package ships.
    compiled: []const glint.RuleDefinition = &.{},
    function_limit: u32,
    /// Where function length is checked: the shipped `sources`, and any path
    /// a `function_limits` pattern names.
    sources: []const []const u8,
    limits: []const Limit,
    exceptions: []const Exception,
    vendored: []const Vendored,
    /// Test code by name and by `test_support`.
    tests: []const *const gantry.rules.Pattern,
    /// The part of `tests` that is a test by its file name alone.
    named_tests: []const *const gantry.rules.Pattern,
    /// `glint_paths`: what the repository lints beside what it ships.
    paths: ?[]const []const u8,
    /// What `build.zig.zon`'s `.paths` ships, files and directories, each as Zig resolves it
    /// (`resolved`): the danger rules' scope, which no setting narrows.
    shipped: []const []const u8,
    /// Where the lint finds the files it reads, in the order it looks (`selection`).
    roots: []const Root = &.{},

    /// Whether the lint reads `path` (relative to the package, `/` between its parts), and
    /// why: a Zig file under one of `roots` with no hidden or build directory below that root;
    /// what ships whole (every file of it reaches the package's users), beside it a nested
    /// build left to its own build. `builds.nested(directory)` answers whether a directory
    /// (`""` the package's own) is one, a `build.zig` or `build.zig.zon` there: the file system
    /// tells, asked only of the directories from a `kept` root down to the file. The lint's
    /// walk and the editor's one file at a time both decide by this.
    pub fn selects(policy: Policy, path: []const u8, builds: anytype) !?Scope {
        if (!std.mem.endsWith(u8, path, ".zig")) return null;
        var kept = false;
        for (policy.roots) |root| {
            const rest = below(path, root.path) orelse continue;
            if (!sourceDirectories(rest)) continue;
            if (root.scope == .ships) return .ships;
            if (!kept) kept = !try nestedOnTheWay(path, root.path, rest, builds);
        }
        return if (kept) .kept else null;
    }
    pub const Scope = enum { ships, kept };

    /// Whether `path` is in what the package ships.
    pub fn ships(policy: Policy, path: []const u8) bool {
        for (policy.shipped) |entry| if (below(path, entry) != null) return true;
        return false;
    }

    /// A test file, one that tests name, or neither.
    pub fn kind(policy: Policy, path: []const u8) Kind {
        if (gantry.rules.anyOf(policy.named_tests, path)) return .test_file;
        return if (gantry.rules.anyOf(policy.tests, path)) .support else .production;
    }
    pub const Kind = enum { production, test_file, support };

    fn inSources(policy: Policy, path: []const u8) bool {
        for (policy.sources) |root| if (below(path, root)) |rest| if (rest.len != 0) return true;
        return false;
    }

    pub fn isVendored(policy: Policy, path: []const u8) bool {
        for (policy.vendored) |entry| if (std.mem.eql(u8, entry.path, path)) return true;
        return false;
    }

    pub fn fails(policy: Policy, rule: glint.Rule) bool {
        for (policy.findings) |named| if (named == rule) return true;
        return false;
    }

    /// Whether `rule` is a ban that holds what the package ships: P007, P008, P009, or one a
    /// package of the run declares.
    pub fn shippedBan(policy: Policy, rule: glint.Rule) bool {
        if (std.mem.findScalar(glint.Rule, &shipped_bans, rule) != null) return true;
        for (policy.declared) |definition| if (definition.id == rule) return true;
        return false;
    }

    /// Whether a finding of `rule` fails the gate: one glint gates, one the policy weighs as a
    /// finding, and at the release tier every shipped ban's.
    pub fn failing(policy: Policy, rule: glint.Rule, level: glint.Config.Level, release: bool) bool {
        return level == .gate or policy.fails(rule) or (release and policy.shippedBan(rule));
    }

    /// The policy once the run's packages are read: each rule they declare at its weight (a ban
    /// a finding, hygiene a report, each off where it is off by default), amended by what the
    /// repository named; each of the project's compiled rules a finding, or the level the
    /// repository named for it, which the family's floor does not bound, the rule being the
    /// project's own; then each name glint itself does not have resolved against them. A name
    /// no rule of the run has is refused.
    pub fn resolve(policy: *Policy, problems: *Problems, definitions: []const glint.RuleDefinition, compiled: []const glint.RuleDefinition) std.mem.Allocator.Error!void {
        const a = problems.a;
        policy.declared = definitions;
        policy.compiled = compiled;
        var findings: std.ArrayList(glint.Rule) = .empty;
        try findings.appendSlice(a, policy.findings);
        for (definitions) |definition| {
            const declared = definition.declared orelse continue;
            const default: Weight = if (!declared.default) .off else if (declared.kind == .ban) .finding else .report;
            var weight = default;
            for (policy.pending) |named| if (std.mem.eql(u8, named.name, definition.name)) {
                const asked = weightOf(named.level);
                if (rank(asked) >= rank(default)) {
                    weight = asked;
                } else if (policy.family) {
                    try problems.refuse(.config, "glint: {s} is {t} by its package's default, and under the family's policy a repository may only raise a rule, not set it to {t}", .{ definition.name, default, named.level });
                } else {
                    // As one of glint's own set below preflight's default is (`read`).
                    try problems.note(.config, "glint: {s} is set to {t}, below its package's default ({t})", .{ definition.name, named.level, default });
                    weight = asked;
                }
            };
            if (weight == .finding) try findings.append(a, definition.id);
            policy.base = try withLevel(a, policy.base, definition.id, levelOf(weight));
        }
        for (compiled) |definition| {
            var weight: Weight = .finding;
            for (policy.pending) |named| if (std.mem.eql(u8, named.name, definition.name)) {
                weight = weightOf(named.level);
            };
            if (weight == .finding) try findings.append(a, definition.id);
            policy.base = try withLevel(a, policy.base, definition.id, levelOf(weight));
        }
        for (policy.pending) |named| {
            const resolvable = for (definitions) |each| {
                if (std.mem.eql(u8, each.name, named.name)) break true;
            } else for (compiled) |each| {
                if (std.mem.eql(u8, each.name, named.name)) break true;
            } else false;
            if (!resolvable) try problems.refuse(.config, "glint: {s}", .{try refusal(a, named.name)});
        }
        policy.findings = findings.items;
    }

    /// glint's configuration for one file: the base, its function ceilings
    /// and exceptions, what a vendored fork is exempt from and what
    /// test support is not.
    pub fn forFile(policy: Policy, a: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!glint.Config {
        var config = policy.base;
        var limit = policy.function_limit;
        var named = false;
        for (policy.limits) |entry| if (entry.pattern.matches(path)) {
            limit = @min(limit, entry.lines);
            named = true;
        };
        config.max_function_lines = limit;
        // The length of a function was never checked outside the sources, and a
        // build script or an example is long for reasons of its own: a
        // repository that wants a ceiling there names the path.
        if (!named and !policy.inSources(path)) config = try withLevel(a, config, .P003, .off);
        // The danger rules hold what the package ships, as its manifest lists it: its
        // sources, its build script and whatever else a consumer fetches. Its CI programs,
        // benchmarks and the baselines they compare against are its own tools.
        if (!policy.ships(path)) {
            for (shipped_bans) |rule| config = try withLevel(a, config, rule, .off);
            for (policy.declared) |definition| config = try withLevel(a, config, definition.id, .off);
        }
        var exceptions: std.ArrayList(glint.Config.FunctionException) = .empty;
        for (policy.exceptions) |entry| if (std.mem.eql(u8, entry.path, path)) {
            try exceptions.append(a, .{ .function = entry.function, .lines = entry.lines, .reason = entry.reason });
        };
        config.function_exceptions = try exceptions.toOwnedSlice(a);
        if (policy.isVendored(path)) for (std.enums.values(glint.Rule)) |rule| {
            if (upstreamText(rule)) config = try withLevel(a, config, rule, .off);
        };
        return config;
    }
};

/// What of `path` lies below `entry`: all of it below the package's whole directory (`""`),
/// nothing for `entry` itself, null for a path not under it.
fn below(path: []const u8, entry: []const u8) ?[]const u8 {
    if (entry.len == 0) return path;
    if (std.mem.eql(u8, path, entry)) return "";
    if (std.mem.startsWith(u8, path, entry) and path.len > entry.len and path[entry.len] == '/') return path[entry.len + 1 ..];
    return null;
}

/// Whether a directory from `root` down to `path`'s own, `rest` of it below `root`, is a nested
/// build. A root that is the file itself has none.
fn nestedOnTheWay(path: []const u8, root: []const u8, rest: []const u8, builds: anytype) !bool {
    if (rest.len == 0) return false;
    if (try builds.nested(root)) return true;
    const start = if (root.len == 0) 0 else root.len + 1;
    var end = std.mem.findScalarPos(u8, path, start, '/');
    while (end) |at| : (end = std.mem.findScalarPos(u8, path, at + 1, '/')) {
        if (try builds.nested(path[0..at])) return true;
    }
    return false;
}

/// The lint's roots, in the order it looks: what ships, the build script, the directories a
/// repository keeps code in, then `named` (`glint_paths`).
fn rootsOf(a: std.mem.Allocator, shipped: []const []const u8, named: []const []const u8) std.mem.Allocator.Error![]const Root {
    var out: std.ArrayList(Root) = .empty;
    for (shipped) |path| try out.append(a, .{ .path = path, .scope = .ships });
    try out.append(a, .{ .path = "build.zig", .scope = .ships });
    for (code_directories) |path| try out.append(a, .{ .path = path, .scope = .kept });
    for (named) |path| try out.append(a, .{ .path = try resolved(a, path), .scope = .kept, .named = path });
    return out.items;
}

/// A path the configuration writes, as the lint names it: resolved (`./`, `..` and a closing
/// `/` gone), `/` between its parts on every system, `""` for the package's directory.
pub fn resolved(a: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]const u8 {
    const forward = try a.dupe(u8, path);
    std.mem.replaceScalar(u8, forward, '\\', '/');
    const clean = try std.Io.Dir.path.resolveAllocPosix(a, &.{forward});
    return if (std.mem.eql(u8, clean, ".")) "" else clean;
}

/// Each of `paths` as the lint names it.
fn allResolved(a: std.mem.Allocator, paths: []const []const u8) std.mem.Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, paths.len);
    for (paths, out) |path, *clean| clean.* = try resolved(a, path);
    return out;
}

/// Whether no directory of `rest` (each part but its file's) is hidden or a build's output.
fn sourceDirectories(rest: []const u8) bool {
    var parts = std.mem.splitScalar(u8, rest, '/');
    while (parts.next()) |part| {
        if (parts.peek() == null) break;
        if (generated(part)) return false;
    }
    return true;
}

/// Whether a directory named `name` holds no repository source: a hidden one, such as
/// `.zig-cache`, or one of `build_directories`.
pub fn generated(name: []const u8) bool {
    if (name.len != 0 and name[0] == '.') return true;
    for (build_directories) |directory| if (std.mem.eql(u8, name, directory)) return true;
    return false;
}

/// A rule whose finding only an edit of the file's text clears, and which claims nothing of
/// what the code does or whether it builds: the house style (Zig's style, the reading budget,
/// the advisory on assertions) and dead code (a private declaration or import named nowhere).
/// A vendored file leaves these off, since its text is its upstream's (fiat's generator writes
/// every helper whether a curve calls it or not).
fn upstreamText(rule: glint.Rule) bool {
    return switch (rule) {
        .P003, .Z016, .D001, .Z013 => true,
        else => rule.group() == .zig_style,
    };
}

fn withLevel(a: std.mem.Allocator, config: glint.Config, rule: glint.Rule, level: glint.Config.Level) std.mem.Allocator.Error!glint.Config {
    const selections = try a.alloc(glint.Config.Selection, config.selections.len + 1);
    @memcpy(selections[0..config.selections.len], config.selections);
    var count = config.selections.len;
    for (selections[0..count]) |*selection| if (selection.rule == rule) {
        selection.level = level;
        var changed = config;
        changed.selections = selections[0..count];
        return changed;
    };
    selections[count] = .{ .rule = rule, .level = level };
    count += 1;
    var changed = config;
    changed.selections = selections[0..count];
    return changed;
}

/// How much a weight holds a package to: off, reported, a finding, gated.
fn rank(weight: Weight) u2 {
    return switch (weight) {
        .off => 0,
        .report => 1,
        .finding => 2,
        .gate => 3,
    };
}

fn levelOf(weight: Weight) glint.Config.Level {
    return switch (weight) {
        .gate => .gate,
        .finding, .report => .report,
        .off => .off,
    };
}

fn weightOf(level: glint.Config.Level) Weight {
    return switch (level) {
        .gate => .gate,
        .report => .report,
        .off => .off,
    };
}

/// The default policy and the repository's amendments to it, from the package's files.
/// Anything the repository wrote that cannot be honoured is a refusal in `problems`, and
/// yields null: a setting that is ignored is a gate that is not there. The rules the run's
/// packages declare join it in `Policy.resolve`.
pub fn read(problems: *Problems, inputs: Inputs) Error!?Policy {
    const a = problems.a;
    const before = problems.refusals();
    const shipped = (try shippedPaths(problems, inputs.manifest)) orelse return null;
    const config: std.json.Value = if (inputs.config) |text| std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try problems.refuse(.config, "{s}: not JSON ({t})", .{ config_path, err });
            return null;
        },
    } else .{ .object = .empty };
    const family = familyOf(get(config, "policy")) orelse fail: {
        try problems.refuse(.config, "{s}", .{family_refusal});
        break :fail true;
    };

    var base: glint.Config = glint.Config.none();
    base.strict_suppressions = true;
    base.metrics = true;
    // glint's own code options have one home, the repository's glint.json, which a glint run
    // without preflight reads too: its seams, test inputs, limits and disallowed
    // declarations. Its profile and rules are the glint command line's selection, which
    // preflight's policy replaces.
    if (inputs.glint) |bytes| try glintOptions(problems, &base, bytes);

    const block = get(config, "glint");
    var chosen: std.ArrayList(glint.Config.Selection) = .empty;
    var pending: std.ArrayList(Pending) = .empty;
    if (block != .null and block != .object) try problems.refuse(.config, "glint: the `glint` setting is an object", .{});
    if (block == .object) {
        for (block.object.keys()) |key| {
            if (std.mem.eql(u8, key, "profile")) {
                try problems.refuse(.config, "glint: `profile` is not a setting: the default policy is preflight's, and a repository amends it by rule in `rules`", .{});
            } else if (!known(&glint_keys, key)) try problems.refuse(.config, "glint: unknown setting `{s}`", .{key});
        }
        try parseBlock(problems, block, &chosen, &pending);
    }
    if (problems.refusals() != before) return null;

    // The default rules at their weight, each amended by the repository's
    // choice; then the rules only the repository chose.
    var all: std.ArrayList(glint.Config.Selection) = .empty;
    var findings: std.ArrayList(glint.Rule) = .empty;
    for (defaults) |listed| {
        // The family's shipped bans are findings under its policy; elsewhere they report, as a
        // project outside the family has not taken them on.
        var entry = listed;
        if (!family and std.mem.findScalar(glint.Rule, &shipped_bans, entry.rule) != null) entry.weight = .report;
        var weight = entry.weight;
        for (chosen.items) |amendment| if (amendment.rule == entry.rule) {
            // Under the family's policy a repository may only raise a rule: a lower level would
            // be a hole in the family's bar. Without it a project sets any level, and the lint
            // shows each one below the default, so the choice is seen.
            const asked = weightOf(amendment.level);
            if (rank(asked) >= rank(entry.weight)) {
                weight = asked;
            } else if (family) {
                try problems.refuse(.config, "glint: {s} is {t} in preflight's default policy, and under the family's policy a repository may only raise a rule, not set it to {t}", .{ @tagName(entry.rule), entry.weight, amendment.level });
            } else {
                try problems.note(.config, "glint: {s} is set to {t}, below preflight's default ({t})", .{ @tagName(entry.rule), amendment.level, entry.weight });
                weight = asked;
            }
        };
        if (weight == .finding) try findings.append(a, entry.rule);
        try all.append(a, .{ .rule = entry.rule, .level = levelOf(weight) });
    }
    for (chosen.items) |amendment| {
        var named = false;
        for (defaults) |entry| named = named or entry.rule == amendment.rule;
        if (!named) try all.append(a, amendment);
    }
    base.selections = try all.toOwnedSlice(a);
    base.validate() catch {
        try problems.refuse(.config, "glint: the `glint` setting is not valid: a rule is listed twice, or a disallowed declaration lacks its reason or replacement, or names a symbol with dots", .{});
        return null;
    };

    var globs: gantry.rules.Globs = .{ .arena = a };
    var policy: Policy = .{
        .base = base,
        .findings = findings.items,
        .family = family,
        .function_limit = 120,
        .sources = try allResolved(a, try sourceRoots(a, try stringsOf(get(config, "sources")))),
        .limits = &.{},
        .exceptions = &.{},
        .vendored = &.{},
        .tests = try globs.list(.path, try testPaths(a, try supportOf(get(config, "test_support")))),
        .named_tests = try globs.list(.path, &test_files),
        .paths = null,
        .shipped = shipped,
    };
    const limit = get(config, "function_limit");
    if (limit != .null) {
        const lines = integer(limit) orelse 0;
        if (lines < 1 or lines > std.math.maxInt(u32)) try problems.refuse(.config, "glint: function_limit is a positive line count", .{}) else policy.function_limit = @intCast(lines);
    }
    policy.limits = try parseLimits(problems, &globs, get(config, "function_limits"));
    policy.exceptions = try parseExceptions(problems, get(config, "function_exceptions"));
    policy.vendored = try parseVendored(problems, get(config, "vendored"));
    policy.paths = try parsePaths(problems, get(config, "glint_paths"));
    policy.roots = try rootsOf(a, shipped, policy.paths orelse &.{});
    policy.pending = pending.items;
    return if (problems.refusals() == before) policy else null;
}

/// The refusal of a `policy` that names none, as `family.zig` words it.
pub const family_refusal = "policy: the one policy is \"family\" (`\"policy\": \"family\"` in ci/preflight.json); without the key preflight adapts to the project";

/// Whether `value` names the family's policy: false when it is absent, null for anything else
/// (`family.zig`'s `of`, for std's JSON value).
pub fn familyOf(value: std.json.Value) ?bool {
    return switch (value) {
        .null => false,
        .string => |name| if (std.mem.eql(u8, name, "family")) true else null,
        else => null,
    };
}

/// The patterns of test code: test files by name, and `support` (the `test_support` setting),
/// `default_support` where it is absent.
pub fn testPaths(a: std.mem.Allocator, support: ?[]const []const u8) std.mem.Allocator.Error![]const []const u8 {
    return std.mem.concat(a, []const u8, &.{ &test_files, support orelse &default_support });
}

/// The source directories `sources` names, `default_sources` when it names none.
pub fn sourceRoots(a: std.mem.Allocator, sources: ?[]const []const u8) std.mem.Allocator.Error![]const []const u8 {
    return a.dupe([]const u8, sources orelse &default_sources);
}

/// What `build.zig.zon`'s `.paths` ships, each path resolved, as Zig takes it: the danger rules'
/// scope. Null, refused, for a manifest Zig would not read.
pub fn shippedPaths(problems: *Problems, manifest: []const u8) std.mem.Allocator.Error!?[]const []const u8 {
    const a = problems.a;
    if (!std.unicode.utf8ValidateSlice(manifest)) {
        try problems.refuse(.manifest, "{s}: not UTF-8", .{manifest_path});
        return null;
    }
    var diagnostics: std.zon.parse.Diagnostics = .{ .errors = &.{} };
    const parsed = std.zon.parse.fromSlice(struct { paths: []const []const u8 }, .{
        .gpa = a,
        .arena = a,
        .source = try a.dupeSentinel(u8, manifest, 0),
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            try problems.refuse(.manifest, "{f}", .{diagnostics.fmt(manifest_path)});
            return null;
        },
    };
    return try allResolved(a, parsed.paths);
}

/// A package by its identity: the name and fingerprint its `build.zig.zon` gives, each where
/// it gives one. glint knows a package's declared rules by it (`glint.Project.Input`).
pub const Identity = struct { name: []const u8 = "", fingerprint: ?u64 = null };

/// The identity `manifest`, a `build.zig.zon`, gives; null where it is not one.
pub fn identity(a: std.mem.Allocator, manifest: []const u8) std.mem.Allocator.Error!?Identity {
    if (!std.unicode.utf8ValidateSlice(manifest)) return null;
    const ast = try std.zig.Ast.parse(a, try a.dupeSentinel(u8, manifest, 0), .{ .mode = .zon });
    const zoir = try std.zig.ZonGen.generate(a, ast, .{});
    if (ast.errors.len != 0 or zoir.hasCompileErrors()) return null;
    const root = std.zig.Zoir.Node.Index.root.get(&zoir);
    if (root != .struct_literal) return null;
    var found: Identity = .{};
    for (root.struct_literal.names, 0..) |each, i| {
        const value = root.struct_literal.vals.at(@intCast(i)).get(&zoir);
        const key = each.get(&zoir);
        if (std.mem.eql(u8, key, "name") and value == .enum_literal) found.name = try a.dupe(u8, value.enum_literal.get(&zoir));
        if (std.mem.eql(u8, key, "fingerprint") and value == .int_literal) found.fingerprint = switch (value.int_literal) {
            .small => |small| std.math.cast(u64, small),
            .big => |big| big.toInt(u64) catch null,
        };
    }
    return found;
}

/// A file of the package as the lint gives it to glint: its name (relative to the package),
/// bytes, what it is (`kind`, the policy's), whether glint checks it or only reads it for
/// another's imports (`selected`), and the package whose tree holds it (`identity` of the
/// nearest `build.zig.zon`): glint attaches a package's declared rules by that.
pub fn input(name: []const u8, bytes: []const u8, kind: Policy.Kind, selected: bool, package: Identity) glint.Project.Input {
    const base = std.Io.Dir.path.basenamePosix(name);
    return .{
        .name = name,
        .bytes = bytes,
        .stem = if (std.mem.endsWith(u8, base, ".zig")) base[0 .. base.len - 4] else base,
        // A ZON file a Zig file imports is data, read as ZON.
        .kind = if (std.mem.endsWith(u8, base, ".zon")) .zon else .zig,
        .selected = selected,
        .classification = if (kind == .production) .production else .@"test",
        .package = package.name,
        .fingerprint = package.fingerprint,
    };
}

/// The definitions of the project's compiled rules, each refused by name where glint would
/// refuse the whole run: an id below 1000, which glint keeps for its own rules; a name of
/// glint's form (a letter and digits, as Z001), not letters, digits and underscores, or over 64
/// bytes; no purpose; version 0; an id or a name another project rule or a package's rule has.
pub fn projectDefinitions(problems: *Problems, rules: []const glint.ProjectRule, declared: []const glint.RuleDefinition) std.mem.Allocator.Error![]const glint.RuleDefinition {
    const definitions = try problems.a.alloc(glint.RuleDefinition, rules.len);
    for (rules, definitions, 0..) |rule, *definition, i| {
        definition.* = rule.definition;
        const name = definition.name;
        const id = @backingInt(definition.id);
        if (id < 1000) try problems.refuse(.project_rules, "glint: the project rule {s} has id {d}: glint keeps the ids below 1000 for its own rules", .{ name, id });
        const formed = name.len != 0 and name.len <= 64 and for (name) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_') break false;
        } else true;
        if (!formed) try problems.refuse(.project_rules, "glint: the project rule `{s}`: a name is 1 to 64 letters, digits and underscores", .{name});
        if (glint.parseRule(name, &.{}) != null or (name.len != 0 and std.mem.findScalar(u8, "ZPD", name[0]) != null)) try problems.refuse(.project_rules, "glint: the project rule {s}: a name starting Z, P or D is of glint's own form", .{name});
        if (definition.purpose.len == 0) try problems.refuse(.project_rules, "glint: the project rule {s} says no purpose", .{name});
        if (definition.version == 0) try problems.refuse(.project_rules, "glint: the project rule {s} has version 0: a rule's version starts at 1", .{name});
        for (definitions[0..i]) |earlier| if (earlier.id == definition.id or std.mem.eql(u8, earlier.name, name)) try problems.refuse(.project_rules, "glint: the project rules {s} and {s} share an id or a name", .{ earlier.name, name });
        for (declared) |other| if (other.id == definition.id or std.mem.eql(u8, other.name, name)) try problems.refuse(.project_rules, "glint: the project rule {s} has the id or the name of {s}, which {s} declares", .{ name, other.name, if (other.declared) |by| by.package else "a package" });
    }
    return definitions;
}

fn get(v: std.json.Value, key: []const u8) std.json.Value {
    if (v != .object) return .null;
    return v.object.get(key) orelse .null;
}

/// The whole number `v` writes, or null for any other value, a fraction or an exponent among them.
fn integer(v: std.json.Value) ?i64 {
    return if (v == .integer) v.integer else null;
}

/// The string `v`, or `fallback` when it is absent (`null`); any other value is refused.
fn string(v: std.json.Value, fallback: []const u8) error{InvalidConfiguration}![]const u8 {
    return switch (v) {
        .string => |text| text,
        .null => fallback,
        else => error.InvalidConfiguration,
    };
}

/// The strings of an array, null when it is absent; anything else is refused.
fn stringsOf(v: std.json.Value) error{InvalidConfiguration}!?[]const []const u8 {
    if (v == .null) return null;
    if (v != .array) return error.InvalidConfiguration;
    const out = v.array.allocator.alloc([]const u8, v.array.items.len) catch return error.InvalidConfiguration;
    for (v.array.items, out) |item, *text| text.* = try string(item, "src");
    return out;
}

/// `test_support`'s patterns, null when it is absent; anything but strings is refused.
fn supportOf(v: std.json.Value) error{InvalidConfiguration}!?[]const []const u8 {
    if (v == .null) return null;
    if (v != .array) return error.InvalidConfiguration;
    const out = v.array.allocator.alloc([]const u8, v.array.items.len) catch return error.InvalidConfiguration;
    for (v.array.items, out) |item, *text| text.* = if (item == .string) item.string else return error.InvalidConfiguration;
    return out;
}

fn known(names: []const []const u8, key: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, key)) return true;
    return false;
}

fn parseBlock(problems: *Problems, block: std.json.Value, selections: *std.ArrayList(glint.Config.Selection), pending: *std.ArrayList(Pending)) Error!void {
    const a = problems.a;
    const rules = get(block, "rules");
    if (rules != .null and rules != .array) try problems.refuse(.config, "glint: `rules` is a list of {{id, level}}", .{});
    const listed: []const std.json.Value = if (rules == .array) rules.array.items else &.{};
    for (listed) |entry| {
        const id = get(entry, "id");
        const named = get(entry, "level");
        if (id != .string or named != .string) {
            try problems.refuse(.config, "glint: a rule needs an `id` and a `level` (off, report or gate)", .{});
            continue;
        }
        const chosen = std.meta.stringToEnum(glint.Config.Level, named.string) orelse {
            try problems.refuse(.config, "glint: {s}: level `{s}` is not off, report or gate", .{ id.string, named.string });
            continue;
        };
        const rule = glint.parseRule(id.string, &.{}) orelse {
            // A name of glint's own form that glint does not have is no package's either.
            if (glintForm(id.string)) {
                try problems.refuse(.config, "glint: {s}", .{try refusal(a, id.string)});
                continue;
            }
            for (pending.items) |earlier| if (std.mem.eql(u8, earlier.name, id.string)) try problems.refuse(.config, "glint: {s} is listed twice", .{id.string});
            try pending.append(a, .{ .name = id.string, .level = chosen });
            continue;
        };
        for (selections.items) |earlier| if (earlier.rule == rule) try problems.refuse(.config, "glint: {s} is listed twice", .{id.string});
        try selections.append(a, .{ .rule = rule, .level = chosen });
    }
}

/// The options the repository's glint.json sets, onto `base`, read as glint reads them
/// (`glint.cli.configure`: a key it does not hold, a profile it does not have and a limit out
/// of range are refused there). A key glint.json leaves out is glint's default, which is
/// preflight's too, so preflight's defaults hold where it is silent.
fn glintOptions(problems: *Problems, base: *glint.Config, bytes: []const u8) std.mem.Allocator.Error!void {
    const configured = glint.cli.configure(problems.a, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try problems.refuse(.glint, "glint.json: not a configuration glint reads ({t})", .{err});
            return;
        },
    };
    if (configured.refused_profile) |profile| {
        try problems.refuse(.glint, "glint.json: profile `{s}` is not one glint has: `core`, `none` or `reviewed`", .{profile});
        return;
    }
    const options = configured.config;
    base.max_line_length = options.max_line_length;
    base.max_parameters = options.max_parameters;
    base.max_nesting = options.max_nesting;
    base.max_stack_array = options.max_stack_array;
    base.disallowed = options.disallowed;
    base.seams = options.seams;
    base.test_inputs = options.test_inputs;
    // The function-length options are preflight's (`function_limit`, `function_exceptions`):
    // one home for each.
    const unset: glint.Config = .{};
    if (options.max_function_lines != unset.max_function_lines) try problems.refuse(.glint, "glint.json: `max_function_lines` is set in ci/preflight.json (`function_limit`), its one home under preflight", .{});
    if (options.function_exceptions.len != 0) try problems.refuse(.glint, "glint.json: `function_exceptions` is set in ci/preflight.json (`function_exceptions`), its one home under preflight", .{});
    if (configured.settings.len != 0 or !configured.package_defaults or !std.meta.eql(options.enabled, unset.enabled)) {
        try problems.note(.glint, "glint.json: its profile and rules are the glint command line's; preflight's policy sets the levels (`glint.rules` in ci/preflight.json)", .{});
    }
}

/// What a configuration naming `name`, which no rule of the run has, is told.
fn refusal(a: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error![]const u8 {
    return a.print("`{s}` is not a rule glint has", .{name});
}

/// Whether `name` is of glint's own form (Z, P or D and a number), which no package may declare.
fn glintForm(name: []const u8) bool {
    if (name.len < 2 or std.mem.findScalar(u8, "ZPD", name[0]) == null) return false;
    for (name[1..]) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

fn parseLimits(problems: *Problems, globs: *gantry.rules.Globs, value: std.json.Value) Error![]const Limit {
    if (value == .null) return &.{};
    if (value != .object) {
        try problems.refuse(.config, "glint: function_limits maps path patterns to line counts", .{});
        return &.{};
    }
    var out: std.ArrayList(Limit) = .empty;
    var members = value.object.iterator();
    while (members.next()) |member| {
        const given = integer(member.value_ptr.*) orelse 0;
        const count: u32 = if (given >= 1) std.math.cast(u32, given) orelse 0 else 0;
        if (count == 0) {
            try problems.refuse(.config, "glint: function_limits: {s}: a positive line count", .{member.key_ptr.*});
            continue;
        }
        try out.append(problems.a, .{ .pattern = try globs.get(.path, member.key_ptr.*), .lines = count });
    }
    return out.items;
}

fn parseExceptions(problems: *Problems, value: std.json.Value) Error![]const Exception {
    if (value == .null) return &.{};
    if (value != .object) {
        try problems.refuse(.config, "glint: function_exceptions maps `path:function` to a ceiling and a reason", .{});
        return &.{};
    }
    var out: std.ArrayList(Exception) = .empty;
    var members = value.object.iterator();
    while (members.next()) |member| {
        const label = member.key_ptr.*;
        const split = std.mem.findScalarLast(u8, label, ':') orelse {
            try problems.refuse(.config, "glint: function_exceptions: {s}: name it `path:function`", .{label});
            continue;
        };
        const lines = get(member.value_ptr.*, "lines");
        const reason = std.mem.trim(u8, try string(get(member.value_ptr.*, "reason"), ""), " \t\r\n");
        const ceiling = integer(lines) orelse 0;
        if (ceiling < 1 or ceiling > std.math.maxInt(u32) or reason.len == 0 or split == 0 or split + 1 == label.len) {
            try problems.refuse(.config, "glint: function_exceptions: {s}: needs a line ceiling and a reason", .{label});
            continue;
        }
        try out.append(problems.a, .{ .path = label[0..split], .function = label[split + 1 ..], .lines = @intCast(ceiling), .reason = reason });
    }
    return out.items;
}

fn parseVendored(problems: *Problems, value: std.json.Value) Error![]const Vendored {
    if (value == .null) return &.{};
    if (value != .object) {
        try problems.refuse(.config, "glint: vendored maps a path to its upstream, how it is verified and its SHA-256", .{});
        return &.{};
    }
    var out: std.ArrayList(Vendored) = .empty;
    var members = value.object.iterator();
    while (members.next()) |member| {
        const entry = (try vendoredEntry(member.key_ptr.*, member.value_ptr.*)) orelse {
            try problems.refuse(.config, "vendored: {s} needs its upstream, its verification and the SHA-256 of the upstream file, 64 hex digits", .{member.key_ptr.*});
            continue;
        };
        try out.append(problems.a, entry);
    }
    return out.items;
}

/// The well-formed vendored entries of `config`, preflight.json's bytes, for `zig build fix`'s
/// first act, which runs before the lint's policy: the lint names an entry this leaves out,
/// and a configuration that is no JSON, which this reads as holding none.
pub fn vendoredCopies(a: std.mem.Allocator, config: ?[]const u8) error{OutOfMemory}![]const Vendored {
    const text = config orelse return &.{};
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    const value = get(parsed, "vendored");
    if (value != .object) return &.{};
    var out: std.ArrayList(Vendored) = .empty;
    var members = value.object.iterator();
    while (members.next()) |member| {
        // A member that is no entry is the lint's to name.
        const entry = (vendoredEntry(member.key_ptr.*, member.value_ptr.*) catch |err| switch (err) {
            error.InvalidConfiguration => null,
        }) orelse continue;
        try out.append(a, entry);
    }
    return out.items;
}

/// `path`'s vendored entry, `value`: null where it lacks its upstream, its verification or a
/// SHA-256 of 64 hex digits.
fn vendoredEntry(path: []const u8, value: std.json.Value) error{InvalidConfiguration}!?Vendored {
    const upstream = std.mem.trim(u8, try string(get(value, "upstream"), ""), " \t\r\n");
    const verification = std.mem.trim(u8, try string(get(value, "verification"), ""), " \t\r\n");
    var sha256: [32]u8 = undefined;
    const digest = try string(get(value, "sha256"), "");
    const hex = digest.len == 64 and if (std.fmt.hexToBytes(&sha256, digest)) |_| true else |_| false;
    if (value != .object or upstream.len == 0 or verification.len == 0 or !hex) return null;
    return .{ .path = path, .upstream = upstream, .verification = verification, .sha256 = sha256 };
}

fn parsePaths(problems: *Problems, value: std.json.Value) std.mem.Allocator.Error!?[]const []const u8 {
    if (value == .null) return null;
    if (value != .array or value.array.items.len == 0) {
        try problems.refuse(.config, "glint: glint_paths is a nonempty list of files and directories", .{});
        return null;
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (value.array.items) |item| {
        if (item != .string or item.string.len == 0) {
            try problems.refuse(.config, "glint: glint_paths names files and directories", .{});
            continue;
        }
        try out.append(problems.a, item.string);
    }
    return out.items;
}

/// What a package of the tests ships, as most do: its build files and its sources.
const test_manifest = ".{ .name = .fixture, .version = \"0.0.0\", .paths = .{ \"build.zig\", \"build.zig.zon\", \"src\" } }\n";

/// The policy `config` and `glint_json` resolve to beside the test manifest, or null with its
/// refusals in `problems`.
fn readTest(problems: *Problems, config: []const u8) !?Policy {
    return read(problems, .{ .config = config, .glint = null, .manifest = test_manifest });
}

test "the default policy reports P015's per-element teardowns, which glint leaves off until a run names the rule" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problems: Problems = .{ .a = arena.allocator() };
    try std.testing.expect(glint.Rule.P015.optIn());
    for ([_][]const u8{ "{}", "{\"policy\":\"family\"}" }) |text| {
        const policy = (try readTest(&problems, text)).?;
        try std.testing.expectEqual(.report, policy.base.level(.P015));
        try std.testing.expect(!policy.fails(.P015));
    }
    try std.testing.expectEqual(@as(usize, 0), problems.refusals());
}

test "the default policy gates correctness, weighs the shipped bans as findings under the family's policy, and reports the rest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problems: Problems = .{ .a = arena.allocator() };
    const policy = (try readTest(&problems, "{}")).?;
    try std.testing.expectEqual(@as(usize, 0), problems.refusals());
    try std.testing.expect(policy.base.strict_suppressions);
    for ([_]glint.Rule{ .Z003, .Z013, .Z026, .Z034 }) |rule| try std.testing.expectEqual(.gate, policy.base.level(rule));
    for ([_]glint.Rule{ .P003, .Z011, .P005, .Z012, .Z016, .Z001, .Z006, .Z032, .D001 }) |rule| try std.testing.expectEqual(.report, policy.base.level(rule));
    try std.testing.expectEqual(.off, policy.base.level(.Z024));
    try std.testing.expect(policy.base.metrics);
    // What a package declares is its own (airlock's durability, aegis's whole-file read, each in
    // its lint_rules): preflight disallows nothing itself, under any policy. The shipped bans
    // are findings under the family's policy and reports elsewhere.
    try std.testing.expectEqual(.gate, policy.base.level(.P006));
    try std.testing.expectEqual(@as(usize, 0), policy.base.disallowed.len);
    try std.testing.expect(!policy.family);
    const family_policy = (try readTest(&problems, "{\"policy\":\"family\"}")).?;
    try std.testing.expectEqual(@as(usize, 0), family_policy.base.disallowed.len);
    try std.testing.expect(family_policy.family);
    try std.testing.expect(policy.fails(.Z011) and policy.fails(.P005));
    try std.testing.expect(!policy.fails(.Z012) and !policy.fails(.Z001));
    for (shipped_bans) |rule| {
        try std.testing.expectEqual(.report, policy.base.level(rule));
        try std.testing.expect(!policy.fails(rule));
        try std.testing.expect(family_policy.fails(rule));
    }
    // No ci/preflight.json is every default.
    const none = (try read(&problems, .{ .config = null, .glint = null, .manifest = test_manifest })).?;
    try std.testing.expect(!none.family);
    try std.testing.expectEqualDeep(policy.base.selections, none.base.selections);
}

test "a package's rules join the policy at its weights once the run's table is read, amended by name; a name no rule of the run has is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problems: Problems = .{ .a = arena.allocator() };
    const ban: glint.Rule = @fromBackingInt(@intCast(2000));
    const hygiene: glint.Rule = @fromBackingInt(@intCast(2001));
    const opt_in: glint.Rule = @fromBackingInt(@intCast(2002));
    const table = [_]glint.RuleDefinition{
        .{ .id = ban, .name = "A007", .group = .family_policy, .purpose = "p", .declared = .{ .package = "aegis", .kind = .ban, .reads = .replaces, .default = true, .root = 0 } },
        .{ .id = hygiene, .name = "A004", .group = .family_policy, .purpose = "p", .declared = .{ .package = "aegis", .kind = .hygiene, .reads = .exits, .default = true, .root = 0 } },
        .{ .id = opt_in, .name = "A012", .group = .family_policy, .purpose = "p", .declared = .{ .package = "aegis", .kind = .ban, .reads = .replaces, .default = false, .root = 0 } },
    };
    var policy = (try readTest(&problems,
        \\{"glint":{"rules":[{"id":"A004","level":"gate"}]}}
    )).?;
    try std.testing.expectEqual(@as(usize, 1), policy.pending.len);
    try policy.resolve(&problems, &table, &.{});
    try std.testing.expectEqual(@as(usize, 0), problems.refusals());
    try std.testing.expectEqual(.report, policy.base.level(ban));
    try std.testing.expect(policy.fails(ban));
    try std.testing.expectEqual(.gate, policy.base.level(hygiene));
    try std.testing.expectEqual(.off, policy.base.level(opt_in));
    // The package's rules hold what it ships, as P007, P008 and P009 do.
    try std.testing.expect(policy.shippedBan(ban) and policy.shippedBan(.P007) and !policy.shippedBan(.Z026));
    try std.testing.expectEqual(.off, (try policy.forFile(problems.a, "bench/main.zig")).level(ban));
    var unknown = (try readTest(&problems, "{\"glint\":{\"rules\":[{\"id\":\"A999\",\"level\":\"gate\"}]}}")).?;
    try unknown.resolve(&problems, &table, &.{});
    try std.testing.expectEqual(@as(usize, 1), problems.refusals());
    // Without the family's policy one may be lowered, and each lowered is shown; one raised is no note.
    problems.list.clearRetainingCapacity();
    var lowered = (try readTest(&problems, "{\"glint\":{\"rules\":[{\"id\":\"A007\",\"level\":\"off\"},{\"id\":\"A004\",\"level\":\"gate\"}]}}")).?;
    try lowered.resolve(&problems, &table, &.{});
    try std.testing.expectEqual(.off, lowered.base.level(ban));
    try std.testing.expectEqual(@as(usize, 1), problems.list.items.len);
    try std.testing.expectEqual(Problems.Kind.note, problems.list.items[0].kind);
    try std.testing.expectEqualStrings("glint: A007 is set to off, below its package's default (finding)", problems.list.items[0].message);
    problems.list.clearRetainingCapacity();
    // Under the family's policy a package's rule may only be raised.
    var family_policy = (try readTest(&problems, "{\"policy\":\"family\",\"glint\":{\"rules\":[{\"id\":\"A007\",\"level\":\"off\"}]}}")).?;
    try family_policy.resolve(&problems, &table, &.{});
    try std.testing.expectEqual(@as(usize, 1), problems.refusals());
    try std.testing.expectEqual(Problems.File.config, problems.list.items[0].file);
}

test "the project's compiled rules join the policy as findings, at any level the repository names, over every file it reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problems: Problems = .{ .a = arena.allocator() };
    const own: glint.Rule = @fromBackingInt(@intCast(1000));
    const quiet: glint.Rule = @fromBackingInt(@intCast(1001));
    const compiled = [_]glint.RuleDefinition{
        .{ .id = own, .name = "OWN_RULE", .group = .family_policy, .purpose = "p" },
        .{ .id = quiet, .name = "QUIET_RULE", .group = .family_policy, .purpose = "p" },
    };
    // Under the family's policy too: the floor bounds what a package declares, not the
    // project's own rules.
    var policy = (try readTest(&problems,
        \\{"policy":"family","glint":{"rules":[{"id":"QUIET_RULE","level":"off"}]}}
    )).?;
    try policy.resolve(&problems, &.{}, &compiled);
    try std.testing.expectEqual(@as(usize, 0), problems.refusals());
    try std.testing.expectEqual(.report, policy.base.level(own));
    try std.testing.expect(policy.fails(own));
    try std.testing.expectEqual(.off, policy.base.level(quiet));
    try std.testing.expect(!policy.fails(quiet));
    try std.testing.expect(!policy.shippedBan(own));
    try std.testing.expectEqual(.report, (try policy.forFile(problems.a, "bench/main.zig")).level(own));
    var unknown = (try readTest(&problems, "{\"glint\":{\"rules\":[{\"id\":\"OWN_RULX\",\"level\":\"gate\"}]}}")).?;
    try unknown.resolve(&problems, &.{}, &compiled);
    try std.testing.expectEqual(@as(usize, 1), problems.refusals());
}

test "the project's compiled rules are refused by name where glint would refuse the whole run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problems: Problems = .{ .a = arena.allocator() };
    const none = struct {
        fn check(_: *glint.RuleContext) glint.RuleContext.Error!void {}
    }.check;
    const declared = [_]glint.RuleDefinition{.{ .id = @fromBackingInt(@intCast(2000)), .name = "A007", .group = .family_policy, .purpose = "p", .declared = .{ .package = "aegis", .kind = .ban, .reads = .replaces, .default = true, .root = 0 } }};
    const good = [_]glint.ProjectRule{.{ .definition = .{ .id = @fromBackingInt(@intCast(1000)), .name = "OWN_RULE", .group = .family_policy, .purpose = "p", .version = 1 }, .check = none }};
    try std.testing.expectEqual(@as(usize, 1), (try projectDefinitions(&problems, &good, &declared)).len);
    try std.testing.expectEqual(@as(usize, 0), problems.refusals());
    const bad = [_]glint.ProjectRule{
        .{ .definition = .{ .id = @fromBackingInt(@intCast(999)), .name = "LOW_ID", .group = .family_policy, .purpose = "p" }, .check = none },
        .{ .definition = .{ .id = @fromBackingInt(@intCast(1001)), .name = "Z_FORM", .group = .family_policy, .purpose = "p" }, .check = none },
        .{ .definition = .{ .id = @fromBackingInt(@intCast(1002)), .name = "bad-name", .group = .family_policy, .purpose = "p" }, .check = none },
        .{ .definition = .{ .id = @fromBackingInt(@intCast(1003)), .name = "NO_PURPOSE", .group = .family_policy, .purpose = "" }, .check = none },
        .{ .definition = .{ .id = @fromBackingInt(@intCast(1004)), .name = "NO_VERSION", .group = .family_policy, .purpose = "p", .version = 0 }, .check = none },
        .{ .definition = .{ .id = @fromBackingInt(@intCast(1005)), .name = "LOW_ID", .group = .family_policy, .purpose = "p" }, .check = none },
        .{ .definition = .{ .id = @fromBackingInt(@intCast(2000)), .name = "SAME_ID", .group = .family_policy, .purpose = "p" }, .check = none },
        .{ .definition = .{ .id = @fromBackingInt(@intCast(1006)), .name = "A007", .group = .family_policy, .purpose = "p" }, .check = none },
    };
    _ = try projectDefinitions(&problems, &bad, &declared);
    try std.testing.expectEqual(@as(usize, bad.len), problems.refusals());
    for (problems.list.items) |problem| try std.testing.expectEqual(Problems.File.project_rules, problem.file);
}

test "a repository amends the policy by rule and cannot swap it for another profile" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problems: Problems = .{ .a = arena.allocator() };
    const amended = (try readTest(&problems,
        \\{"glint":{"rules":[{"id":"Z006","level":"gate"},{"id":"Z024","level":"report"},{"id":"Z026","level":"gate"}]}}
    )).?;
    try std.testing.expectEqual(@as(usize, 0), problems.refusals());
    try std.testing.expectEqual(.gate, amended.base.level(.Z006));
    try std.testing.expectEqual(.report, amended.base.level(.Z024));
    try std.testing.expect(amended.fails(.P005) and amended.fails(.Z011));
    try std.testing.expect(amended.base.strict_suppressions);
    for ([_][]const u8{
        // Under the family's policy a repository may only raise a rule: nothing turns one off
        // or lowers it, and `report` on a finding rule, which used to do nothing in silence,
        // fails by name.
        "{\"policy\":\"family\",\"glint\":{\"rules\":[{\"id\":\"P005\",\"level\":\"off\"}]}}",
        "{\"policy\":\"family\",\"glint\":{\"rules\":[{\"id\":\"P006\",\"level\":\"off\"}]}}",
        "{\"policy\":\"family\",\"glint\":{\"rules\":[{\"id\":\"Z026\",\"level\":\"report\"}]}}",
        "{\"policy\":\"family\",\"glint\":{\"rules\":[{\"id\":\"Z011\",\"level\":\"report\"}]}}",
        "{\"glint\":{\"profile\":\"none\"}}",
        "{\"glint\":{\"rule\":[]}}",
        "{\"glint\":{\"rules\":[{\"id\":\"Z999\",\"level\":\"gate\"}]}}",
        "{\"glint\":{\"rules\":[{\"id\":\"Z004\",\"level\":\"gate\"}]}}",
        "{\"glint\":{\"rules\":[{\"id\":\"Z006\",\"level\":\"loud\"}]}}",
        "{\"glint\":{\"rules\":[{\"id\":\"Z006\",\"level\":\"gate\"},{\"id\":\"Z006\",\"level\":\"off\"}]}}",
        "{\"glint\":{\"rules\":[{\"id\":\"P001\",\"level\":\"gate\"}]}}",
        "{\"glint_paths\":[]}",
        "{\"function_exceptions\":{\"src/a.zig:f\":{\"lines\":9,\"reason\":\" \"}}}",
        "{\"function_exceptions\":{\"nocolon\":{\"lines\":9,\"reason\":\"why\"}}}",
        "{\"function_limit\":0}",
        "{\"function_limit\":20.0}",
        "{\"vendored\":{\"src/a.zig\":\"\"}}",
        "{\"vendored\":{\"src/a.zig\":\"upstream, verified\"}}",
        "{\"vendored\":{\"src/a.zig\":{\"upstream\":\"u\",\"verification\":\"v\"}}}",
        "{\"vendored\":{\"src/a.zig\":{\"upstream\":\"u\",\"verification\":\" \",\"sha256\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}}",
        "{\"vendored\":{\"src/a.zig\":{\"upstream\":\"u\",\"verification\":\"v\",\"sha256\":\"aaaa\"}}}",
        "{\"vendored\":{\"src/a.zig\":{\"upstream\":\"u\",\"verification\":\"v\",\"sha256\":\"zzaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}}}",
        // A policy misspelt holds the project to none.
        "{\"policy\":\"famliy\"}",
        "{\"policy\":",
    }) |text| {
        problems.list.clearRetainingCapacity();
        try std.testing.expectEqual(@as(?Policy, null), try readTest(&problems, text));
        try std.testing.expect(problems.refusals() != 0);
    }
}

test "without the family's policy a project lowers a rule, even to off, and the lint shows each one lowered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problems: Problems = .{ .a = arena.allocator() };
    const lowered = (try readTest(&problems,
        \\{"glint":{"rules":[{"id":"P005","level":"off"},{"id":"Z011","level":"report"},{"id":"Z006","level":"gate"}]}}
    )).?;
    try std.testing.expectEqual(@as(usize, 0), problems.refusals());
    try std.testing.expectEqual(.off, lowered.base.level(.P005));
    try std.testing.expect(!lowered.fails(.P005) and !lowered.fails(.Z011));
    try std.testing.expectEqual(.gate, lowered.base.level(.Z006));
    // Two lowered, each shown; the raised one is no note.
    try std.testing.expectEqual(@as(usize, 2), problems.list.items.len);
    // In the default policy's order.
    try std.testing.expectEqualStrings("glint: Z011 is set to report, below preflight's default (finding)", problems.list.items[0].message);
    try std.testing.expectEqualStrings("glint: P005 is set to off, below preflight's default (finding)", problems.list.items[1].message);
    for (problems.list.items) |problem| try std.testing.expectEqual(Problems.Kind.note, problem.kind);
}

test "a file is configured by its path: ceilings, exceptions, vendored forks and test support" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problems: Problems = .{ .a = arena.allocator() };
    const policy = (try readTest(&problems,
        \\{"glint":{"rules":[{"id":"P003","level":"gate"}]},
        \\ "function_limit":100,"function_limits":{"src/fold/*.zig":60,"src/**":90},"vendored":{"src/tls.zig":{"upstream":"std's tls client","verification":"check-tls","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}},
        \\ "test_support":["src/testing/**"],
        \\ "function_exceptions":{"src/big.zig:compress":{"lines":150,"reason":"one asm block"}}}
    )).?;
    const a = problems.a;
    try std.testing.expectEqual(@as(u32, 60), (try policy.forFile(a, "src/fold/crc.zig")).max_function_lines);
    try std.testing.expectEqual(@as(u32, 90), (try policy.forFile(a, "src/other.zig")).max_function_lines);
    try std.testing.expectEqual(@as(u32, 90), (try policy.forFile(a, "src/main.zig")).max_function_lines);
    // Outside the sources the length is not checked, unless a pattern names the path.
    try std.testing.expectEqual(.off, (try policy.forFile(a, "bench/main.zig")).level(.P003));
    try std.testing.expectEqual(.off, (try policy.forFile(a, "build.zig")).level(.P003));
    try std.testing.expectEqual(.gate, (try policy.forFile(a, "src/main.zig")).level(.P003));
    const big = try policy.forFile(a, "src/big.zig");
    try std.testing.expectEqual(@as(usize, 1), big.function_exceptions.len);
    try std.testing.expectEqualStrings("compress", big.function_exceptions[0].function);
    try std.testing.expectEqual(@as(usize, 0), (try policy.forFile(a, "src/other.zig")).function_exceptions.len);
    const forked = try policy.forFile(a, "src/tls.zig");
    try std.testing.expectEqual(.off, forked.level(.P003));
    // A vendored file is exempt from the house style and dead code, which only its upstream
    // edits, not from correctness, and the danger rules run on it: it ships. Its upstream's
    // verification carries their sites while it is the copy.
    try std.testing.expectEqual(.off, forked.level(.D001));
    try std.testing.expectEqual(.off, forked.level(.Z013));
    try std.testing.expectEqual(.off, forked.level(.Z001));
    try std.testing.expectEqual(.report, (try policy.forFile(a, "src/main.zig")).level(.D001));
    try std.testing.expectEqual(.gate, forked.level(.Z026));
    try std.testing.expectEqual(.gate, forked.level(.Z034));
    try std.testing.expectEqual(.gate, forked.level(.Z003));
    try std.testing.expectEqual(.report, forked.level(.P007));
    // The build script ships, and runs in every consumer's build: the danger rules hold it.
    // A tool the package develops with ships nowhere: they leave it out.
    try std.testing.expectEqual(.report, (try policy.forFile(a, "build.zig")).level(.P008));

    try std.testing.expectEqual(.off, (try policy.forFile(a, "bench/main.zig")).level(.P007));
    try std.testing.expectEqual(Policy.Kind.test_file, policy.kind("src/deep/x_test.zig"));
    try std.testing.expectEqual(Policy.Kind.test_file, policy.kind("src/tests.zig"));
    try std.testing.expectEqual(Policy.Kind.support, policy.kind("src/testing/lfs/harness.zig"));
    try std.testing.expectEqual(Policy.Kind.production, policy.kind("src/testing.zig"));
}

test "fix's vendored copies are preflight.json's well-formed entries, before the lint's policy reads it: none from text that is no JSON or holds none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const copies = try vendoredCopies(a,
        \\{"vendored":{"src/tls.zig":{"upstream":"std's tls client","verification":"check-tls","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
        \\ "src/short.zig":{"upstream":"u","verification":"v","sha256":"aa"},
        \\ "src/number.zig":{"upstream":1,"verification":"v","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}}
    );
    try std.testing.expectEqual(@as(usize, 1), copies.len);
    try std.testing.expectEqualStrings("src/tls.zig", copies[0].path);
    try std.testing.expectEqualStrings("check-tls", copies[0].verification);
    try std.testing.expectEqual(@as(u8, 0xaa), copies[0].sha256[31]);
    try std.testing.expectEqual(@as(usize, 0), (try vendoredCopies(a, null)).len);
    try std.testing.expectEqual(@as(usize, 0), (try vendoredCopies(a, "{\"vendored\":")).len);
    try std.testing.expectEqual(@as(usize, 0), (try vendoredCopies(a, "{\"vendored\":[]}")).len);
}

test "the lint reads what ships, the build script, and what the repository keeps code in, outputs, hidden directories and nested builds left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problems: Problems = .{ .a = arena.allocator() };
    const policy = (try readTest(&problems, "{\"glint_paths\":[\"./tools/\", \"bench/sample/keep.zig\"]}")).?;
    // bench/sample is a build of its own; so is src/sub, which ships whole.
    const builds = struct {
        fn nested(_: @This(), directory: []const u8) !bool {
            return std.mem.eql(u8, directory, "bench/sample") or std.mem.eql(u8, directory, "src/sub");
        }
    }{};
    for ([_]struct { []const u8, ?Policy.Scope }{
        .{ "src/a.zig", .ships },      .{ "src/deep/b.zig", .ships },       .{ "build.zig", .ships },
        .{ "src/sub/c.zig", .ships },  .{ "bench/run.zig", .kept },         .{ "ci/layers.zig", .kept },
        .{ "tools/t.zig", .kept },     .{ "bench/sample/keep.zig", .kept }, .{ "bench/sample/other.zig", null },
        .{ "docs/x.zig", null },       .{ "src/note.md", null },            .{ "src/zig-out/y.zig", null },
        .{ ".zig-cache/z.zig", null }, .{ "bench/zig-pkg/q.zig", null },    .{ "srcx/a.zig", null },
    }) |case| try std.testing.expectEqual(case[1], try policy.selects(case[0], builds));
}

test "a manifest's identity is its name and fingerprint, each where it gives one; a file not a manifest has none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const both = (try identity(a, ".{ .name = .pkg, .version = \"0.1.0\", .fingerprint = 0x5e23831cba68ccae, .paths = .{\"\"} }")).?;
    try std.testing.expectEqualStrings("pkg", both.name);
    try std.testing.expectEqual(@as(?u64, 0x5e23831cba68ccae), both.fingerprint);
    const unnamed = (try identity(a, ".{ .version = \"0.1.0\" }")).?;
    try std.testing.expectEqualStrings("", unnamed.name);
    try std.testing.expectEqual(@as(?u64, null), unnamed.fingerprint);
    try std.testing.expectEqual(@as(?Identity, null), try identity(a, ".{ .name = "));
    try std.testing.expectEqual(@as(?Identity, null), try identity(a, "\xff"));
}

test "an input carries its stem, ZON as data, a test's classification and its package" {
    const zig = input("src/deep/b.zig", "x", .support, true, .{ .name = "pkg", .fingerprint = 7 });
    try std.testing.expectEqualStrings("b", zig.stem);
    try std.testing.expect(zig.kind == .zig and zig.selected and zig.classification == .@"test");
    try std.testing.expectEqualStrings("pkg", zig.package);
    try std.testing.expectEqual(@as(?u64, 7), zig.fingerprint);
    const zon = input("build.zig.zon", "", .production, false, .{});
    try std.testing.expect(zon.kind == .zon and !zon.selected and zon.classification == .production);
    try std.testing.expectEqualStrings("build.zig.zon", zon.stem);
}

test "a vendored copy is unchanged only while its bytes are the upstream's file its entry records" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("pub fn f() void {}\n", &digest, .{});
    const entry: Vendored = .{ .path = "src/up.zig", .upstream = "up", .verification = "fuzzed", .sha256 = digest };
    try std.testing.expect(entry.unchanged("pub fn f() void {}\n"));
    try std.testing.expect(!entry.unchanged("pub fn f() void {}\n\n"));
}

test "glint.json's code options join the base and its function-length options are refused, each named against glint.json" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problems: Problems = .{ .a = arena.allocator() };
    const policy = (try read(&problems, .{ .config = "{}", .glint = "{\"max_line_length\":99}", .manifest = test_manifest })).?;
    try std.testing.expectEqual(@as(usize, 99), policy.base.max_line_length);
    try std.testing.expectEqual(@as(?Policy, null), try read(&problems, .{ .config = "{}", .glint = "{\"max_function_lines\":10}", .manifest = test_manifest }));
    try std.testing.expectEqual(Problems.File.glint, problems.list.items[0].file);
    problems.list.clearRetainingCapacity();
    try std.testing.expectEqual(@as(?Policy, null), try read(&problems, .{ .config = "{}", .glint = "{\"fact_budget\":4000000}", .manifest = test_manifest }));
    try std.testing.expectEqual(Problems.File.glint, problems.list.items[0].file);
}

test "the manifest's paths are the danger rules' scope, and a manifest Zig would not read is refused against it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var problems: Problems = .{ .a = arena.allocator() };
    const policy = (try readTest(&problems, "{}")).?;
    try std.testing.expect(policy.ships("src/a.zig") and policy.ships("build.zig") and !policy.ships("srcx/a.zig") and !policy.ships("bench/a.zig"));
    // A path is the directory Zig resolves it to, however the manifest or `sources` writes it.
    const written = (try read(&problems, .{ .config = "{\"sources\":[\"./src/\"]}", .glint = null, .manifest = ".{ .name = .fixture, .version = \"0.0.0\", .paths = .{ \"build.zig\", \"./src\", \"vendor/\" } }\n" })).?;
    for ([_][]const u8{ "src/a.zig", "vendor/deep/x.zig" }) |path| {
        try std.testing.expect(written.ships(path));
        try std.testing.expectEqual(.report, (try written.forFile(problems.a, path)).level(.P007));
    }
    try std.testing.expect(!written.ships("vendored/x.zig") and !written.ships("bench/a.zig"));
    try std.testing.expectEqual(.report, (try written.forFile(problems.a, "src/a.zig")).level(.P003));
    // The package's whole directory, by either name Zig gives it.
    for ([_][]const u8{ "", "." }) |whole| {
        const all = (try read(&problems, .{ .config = "{}", .glint = null, .manifest = try problems.a.print(".{{ .name = .fixture, .version = \"0.0.0\", .paths = .{{\"{s}\"}} }}\n", .{whole}) })).?;
        try std.testing.expect(all.ships("vendor/x.zig") and all.ships("build.zig"));
    }
    for ([_][]const u8{ ".{ .paths = .{ \"src\" }", "\xff", ".{ .name = .x }" }) |manifest| {
        problems.list.clearRetainingCapacity();
        try std.testing.expectEqual(@as(?Policy, null), try read(&problems, .{ .config = "{}", .glint = null, .manifest = manifest }));
        try std.testing.expectEqual(Problems.File.manifest, problems.list.items[0].file);
    }
}
