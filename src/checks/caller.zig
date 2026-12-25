//! The package's caller: the workflow under `.github/workflows` that `generate` made for
//! it, found from the package's directory, and checked to be what `generate` makes now for
//! the package's pins and configuration. The gate and the lint check it first, so the
//! hosted runs check the package with the preflight it pins and the jobs `ci/workflow.json`
//! declares; `generate` makes it again after a pin moves.
const std = @import("std");
const src = @import("source.zig");
const seam = @import("input.zig");
const actions = @import("actions.zig");
const workflow = @import("workflow.zig");
const matrix = @import("matrix.zig");
const attributes = @import("attributes.zig");
const heldtoolchain = @import("heldtoolchain.zig");
const lock_file = @import("lock.zig");
const plan_file = @import("plan_file.zig");
const held_toolchain = @import("../held/toolchain.zig");

/// What only the package's build says, read by the program that plans (main.zig) from the build in
/// the gate's directory, given whole.
pub const Build = struct {
    /// Fills in the facts of a plan's inputs that are the build's: whether it is fuzzed, and which
    /// targets link a framework.
    facts: *const fn (*src.Context, *matrix.Inputs, []const u8) anyerror!void,
    /// Each option value the build declares and no configuration of `ci/workflow.json` gives it, as
    /// `name=value`.
    options: *const fn (*src.Context, src.Value, []const u8) anyerror![]const []const u8,
};

/// A git command's outcome, its output trimmed.
const Ran = struct { ok: bool, out: []const u8, err: []const u8 };

fn git(c: *src.Context, args: []const []const u8) !Ran {
    const argv = try std.mem.concat(c.a, []const u8, &.{ &.{"git"}, args });
    const result = try seam.run(c.a, c.io, .{ .argv = argv, .cwd = c.childCwd(), .environ_map = c.environ_map }, .line);
    return .{ .ok = result.term == .exited and result.term.exited == 0, .out = std.mem.trim(u8, result.stdout, " \t\r\n"), .err = std.mem.trim(u8, result.stderr, " \t\r\n") };
}

/// `git <args>`, which must succeed; a failure is reported with what git said.
fn must(c: *src.Context, args: []const []const u8) ![]const u8 {
    const ran = try git(c, args);
    if (ran.ok) return ran.out;
    c.fail("gate: git {s}: {s}", .{ try std.mem.join(c.a, " ", args), ran.err });
    return error.CallerRefused;
}

/// The caller generated for this package: its file under the repository's
/// `.github/workflows`, the repository's top, the package's directory in it, the directory
/// its gate runs in, the configuration it was generated from and the directory it was
/// generated for when not the package's.
const Caller = struct { name: []const u8, top: []const u8, directory: []const u8, gate: []const u8 = ".", config: []const u8 = "ci/workflow.json", working_directory: ?[]const u8 = null };

/// A workflow `generate` made: its file's name, what its first line says of it and the
/// directory its gate runs in.
const Generated = struct { name: []const u8, planned: workflow.Planned, gate: []const u8 };

/// Every workflow under `top`'s `.github/workflows` that is one `generate` made, for any package
/// of the repository, by name.
fn generatedCallers(c: *src.Context, top: []const u8) ![]const Generated {
    var generated: std.ArrayList(Generated) = .empty;
    const folder = try std.Io.Dir.path.join(c.a, &.{ top, ".github", "workflows" });
    var dir = std.Io.Dir.cwd().openDir(c.io, folder, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(c.io);
    var entries = dir.iterate();
    while (try entries.next(c.io)) |entry| {
        if (entry.kind != .file or !(std.mem.endsWith(u8, entry.name, ".yml") or std.mem.endsWith(u8, entry.name, ".yaml"))) continue;
        const text = try seam.document(c.io, dir, entry.name, c.a, .source);
        const planned = workflow.planned(text) orelse continue;
        try generated.append(c.a, .{ .name = try c.a.dupe(u8, entry.name), .planned = planned, .gate = gateOf(text) orelse continue });
    }
    std.mem.sort(Generated, generated.items, {}, struct {
        fn before(_: void, l: Generated, r: Generated) bool {
            return std.mem.lessThan(u8, l.name, r.name);
        }
    }.before);
    return generated.items;
}

/// Whether `each` was planned to run in a directory inside the package at `directory`.
fn plannedFrom(directory: []const u8, each: Generated) bool {
    const elsewhere = each.planned.working_directory orelse return false;
    if (std.mem.eql(u8, directory, ".")) return true;
    return elsewhere.len > directory.len and std.mem.startsWith(u8, elsewhere, directory) and elsewhere[directory.len] == '/';
}

/// Whether `each`, a workflow `generate` made under `top`, is the caller of a package of the
/// repository: its gate runs in a directory planned for it (`--working-directory`), or in one
/// that holds a package. One whose directory was changed by hand is no package's.
fn ofPackage(c: *src.Context, top: []const u8, each: Generated) !bool {
    return each.planned.working_directory != null or try holdsPackage(c, top, each.gate);
}

/// Refuses each workflow under `top`'s `.github/workflows` that calls preflight's or holds a
/// generated caller's first line, and is no package's caller as `generate` makes it: a line it
/// is found by was changed by hand, so nothing would compare the rest of it. Looked for where
/// the package has no caller, which such a file may have been.
fn changedCallers(c: *src.Context, top: []const u8) !void {
    const folder = try std.Io.Dir.path.join(c.a, &.{ top, ".github", "workflows" });
    var dir = std.Io.Dir.cwd().openDir(c.io, folder, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(c.io);
    const before = c.errors;
    var entries = dir.iterate();
    while (try entries.next(c.io)) |entry| {
        if (entry.kind != .file or !(std.mem.endsWith(u8, entry.name, ".yml") or std.mem.endsWith(u8, entry.name, ".yaml"))) continue;
        const text = try seam.document(c.io, dir, entry.name, c.a, .source);
        if (std.mem.find(u8, text, called) == null and std.mem.find(u8, text, own_ref) == null and std.mem.find(u8, text, workflow.header) == null) continue;
        if (workflow.planned(text)) |planned| if (gateOf(text)) |gate| if (try ofPackage(c, top, .{ .name = entry.name, .planned = planned, .gate = gate })) continue;
        c.fail(".github/workflows/{s} runs preflight's jobs and is no caller `generate` makes: its first line, or the directory its gate runs in, is not one `generate` wrote, so what else it holds is checked by nothing; run `{s}`, and remove it if that makes another file", .{ entry.name, c.stepCommand("generate") });
    }
    if (c.errors != before) return error.CallerRefused;
}

/// The directory of the package `each` is the caller of: where its gate runs, or, where that was
/// planned (`--working-directory`), the nearest directory above it that holds a package, or that
/// directory where none above it does and it holds one. Null where neither does.
fn packageOf(c: *src.Context, top: []const u8, each: Generated) !?[]const u8 {
    if (each.planned.working_directory == null) return each.gate;
    var directory = each.gate;
    while (!std.mem.eql(u8, directory, ".")) {
        directory = std.Io.Dir.path.dirnamePosix(directory) orelse ".";
        if (try holdsPackage(c, top, directory)) return directory;
    }
    return if (try holdsPackage(c, top, each.gate)) each.gate else null;
}

/// Whether `each` is planned to run in a directory inside the package at `directory`, and is that
/// package's: one inside a package below it is that package's, which its own `generate` writes.
fn plannedBy(c: *src.Context, top: []const u8, directory: []const u8, each: Generated) !bool {
    if (!plannedFrom(directory, each)) return false;
    return std.mem.eql(u8, try packageOf(c, top, each) orelse return true, directory);
}

fn holdsPackage(c: *src.Context, top: []const u8, directory: []const u8) !bool {
    std.Io.Dir.cwd().access(c.io, try std.Io.Dir.path.join(c.a, &.{ top, directory, "build.zig.zon" }), .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

/// The file the package at `directory`, with no caller whose gate runs in `gate`, has one made
/// in: `ci.yml`, or, where that is another package's caller, a file named for `gate`. One that
/// is another package's caller too is refused by name: nothing writes over a package's caller
/// but its own `generate`.
fn freshName(c: *src.Context, top: []const u8, directory: []const u8, gate: []const u8) ![]const u8 {
    const named = if (std.mem.eql(u8, gate, ".")) try c.a.dupe(u8, "top") else try c.a.dupe(u8, gate);
    for (named) |*byte| switch (byte.*) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.' => {},
        else => byte.* = '-',
    };
    const names = [_][]const u8{ "ci.yml", try c.a.print("ci-{s}.yml", .{named}) };
    const generated = try generatedCallers(c, top);
    next: for (names) |name| {
        for (generated) |each| {
            if (std.mem.eql(u8, each.name, name) and !std.mem.eql(u8, each.gate, gate) and !try plannedBy(c, top, directory, each) and try ofPackage(c, top, each)) continue :next;
        }
        return name;
    }
    c.fail("generate: .github/workflows/{s} and .github/workflows/{s} are each another package's caller: rename one, and generate it again in its package's directory", .{ names[0], names[1] });
    return error.CallerRefused;
}

/// The workflow file under the repository's `.github/workflows` that is this package's
/// caller: the one whose gate runs in `working_directory`, given; else the one whose gate
/// runs in the package's directory; else the one generated workflow planned to run in a
/// directory inside the package, as preflight's own runs in its sample. Null when no
/// workflow is one; more than one fails, naming them.
fn findCaller(c: *src.Context, working_directory: ?[]const u8) !?Caller {
    const top = try must(c, &.{ "rev-parse", "--show-toplevel" });
    const prefix = std.mem.trimEnd(u8, try must(c, &.{ "rev-parse", "--show-prefix" }), "/");
    const directory = if (prefix.len == 0) "." else prefix;
    const generated = try generatedCallers(c, top);
    var found: std.ArrayList(Generated) = .empty;
    for (generated) |each| if (std.mem.eql(u8, each.gate, working_directory orelse directory)) try found.append(c.a, each);
    // A package whose gate runs in a directory of its own, planned so from the package.
    if (found.items.len == 0 and working_directory == null) for (generated) |each| {
        if (try plannedBy(c, top, directory, each)) try found.append(c.a, each);
    };
    if (found.items.len == 1) {
        const one = found.items[0];
        return .{ .name = one.name, .top = top, .directory = directory, .gate = one.gate, .config = one.planned.config, .working_directory = one.planned.working_directory };
    }
    if (found.items.len == 0) return null;
    var callers: std.ArrayList([]const u8) = .empty;
    for (found.items) |each| try callers.append(c.a, each.name);
    c.fail("gate: {s} are each a caller of this package; keep one, or name its directory with --working-directory", .{try std.mem.join(c.a, ", ", callers.items)});
    return error.CallerRefused;
}

/// Every `uses:` in the repository's `.github` (its workflows and its own actions), and in
/// each local action a `./` use reaches wherever it lives, names what it runs by commit: a
/// path in this repository (`./`), or `owner/repo[/path]@<commit>`. A tag or a branch is the
/// other repository's to move, and a run would take what it moved to unseen; the caller pins
/// preflight's workflow by commit, which pins nothing that workflow takes in turn unless it
/// pins it so too. zig.yml checks preflight out at `.preflight`, so a `./.preflight/` use names
/// one of preflight's own actions: in preflight's repository, whose caller runs its own commit,
/// that action is at the top; in any other, the run's `preflight-ref` pins it.
fn pinnedActions(c: *src.Context, top: []const u8) !void {
    var root = std.Io.Dir.cwd().openDir(c.io, top, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer root.close(c.io);
    const before = c.errors;
    // The local actions the files checked use, by their path from the top, to follow, and
    // whether a workflow is preflight's own caller.
    var local: std.array_hash_map.String(void) = .empty;
    var own = false;
    if (root.openDir(c.io, ".github", .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(c.io);
        var walker = try dir.walk(c.a);
        defer walker.deinit();
        while (try walker.next(c.io)) |entry| {
            if (entry.kind != .file or !(std.mem.endsWith(u8, entry.basename, ".yml") or std.mem.endsWith(u8, entry.basename, ".yaml"))) continue;
            try checkUses(c, root, try c.a.print(".github/{s}", .{try repositoryPath(c.a, entry.path)}), &local, &own);
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    // Each local action outside .github, its own `./` uses followed in turn.
    var next: usize = 0;
    while (next < local.count()) : (next += 1) {
        const action = local.keys()[next];
        if (std.mem.startsWith(u8, action, preflight_checkout)) {
            if (own) try local.put(c.a, action[preflight_checkout.len..], {});
            continue;
        }
        if (std.mem.eql(u8, action, ".github") or std.mem.startsWith(u8, action, ".github/")) continue;
        const file = for ([_][]const u8{ "action.yml", "action.yaml" }) |name| {
            // `uses: ./` is the action at the repository's top.
            const candidate = if (action.len == 0) name else try c.a.print("{s}/{s}", .{ action, name });
            if (root.access(c.io, candidate, .{})) |_| break candidate else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
        } else {
            c.fail("gate: `uses: ./{s}` names no action: {s} holds no action.yml", .{ action, if (action.len == 0) "the repository's top" else action });
            continue;
        };
        try checkUses(c, root, file, &local, &own);
    }
    if (c.errors != before) return error.CallerRefused;
}

/// `path`, a walker's path below the repository's top, as the repository and its workflows
/// write one: with `/`, whatever the system's separator.
fn repositoryPath(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    const copy = try a.dupe(u8, path);
    if (std.Io.Dir.path.sep != '/') std.mem.replaceScalar(u8, copy, std.Io.Dir.path.sep, '/');
    return copy;
}

/// Where zig.yml checks preflight out, from the caller's top.
const preflight_checkout = ".preflight/";

/// Checks each `uses:` of the YAML at `path` (from the repository's top), adding the local
/// actions it names to `local`, and setting `own` where it is preflight's own caller.
fn checkUses(c: *src.Context, root: std.Io.Dir, path: []const u8, local: *std.array_hash_map.String(void), own: *bool) !void {
    const text = try seam.document(c.io, root, path, c.a, .source);
    if (std.mem.find(u8, text, own_ref) != null) own.* = true;
    var problem: actions.Problem = .{ .line = 0, .what = "" };
    const used = actions.uses(c.a, text, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable => {
            c.fail("gate: {s}:{d}: {s}; the gate reads each `uses` from the workflow's YAML, and cannot read this one for certain", .{ path, problem.line, problem.what });
            return;
        },
    };
    for (used) |use| {
        if (!pinned(use.value)) c.fail("gate: {s}:{d}: `uses: {s}` names no commit; pin it as `owner/repo@<commit>`, the tag in a comment beside it", .{ path, use.line, use.value });
        if (std.mem.startsWith(u8, use.value, "./")) try local.put(c.a, std.mem.trimEnd(u8, use.value[2..], "/"), {});
    }
}

/// Whether `used` names a fixed revision: a path in this repository, a container image by
/// its digest, or a repository at a full commit id.
fn pinned(used: []const u8) bool {
    if (std.mem.startsWith(u8, used, "./")) return true;
    if (std.mem.startsWith(u8, used, "docker://")) {
        // A digest ends the value: `@sha256:` and exactly 64 lowercase hex digits.
        const at = std.mem.findLast(u8, used, "@sha256:") orelse return false;
        return lowerHex(used[at + "@sha256:".len ..], 64);
    }
    const at = std.mem.findScalarLast(u8, used, '@') orelse return false;
    const commit = used[at + 1 ..];
    return lowerHex(commit, 40) or lowerHex(commit, 64);
}

/// Whether `text` is exactly `len` lowercase hex digits.
fn lowerHex(text: []const u8, len: usize) bool {
    if (text.len != len) return false;
    for (text) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return false;
    return true;
}

test "a workflow's uses names a commit, a path here or an image's digest; a tag or a branch does not" {
    for ([_][]const u8{
        "actions/checkout@11d5960a326750d5838078e36cf38b85af677262",
        "o/r/.github/workflows/zig.yml@11d5960a326750d5838078e36cf38b85af677262",
        "./.github/actions/setup",
        "docker://alpine@sha256:4bcff63911fcb4448bd4fdacec207030997caf25e9bea4045fa6c8c44de311d1",
    }) |used| try std.testing.expect(pinned(used));
    for ([_][]const u8{
        "actions/checkout@v4",
        "mlugg/setup-zig@v2",
        "o/r/.github/workflows/zig.yml@main",
        "actions/checkout@11d5960",
        "actions/checkout@11D5960A326750D5838078E36CF38B85AF677262",
        "docker://alpine:3.20",
        "actions/checkout",
        // A digest that is not the whole rest of the value, or not 64 lowercase hex digits.
        "docker://alpine@sha256:4bcff63911fcb4448bd4fdacec207030997caf25e9bea4045fa6c8c44de311d1:latest",
        "docker://alpine@sha256:4bcff63911fcb4448bd4fdacec207030997caf25e9bea4045fa6c8c44de311d",
        "docker://alpine@sha256:4BCFF63911FCB4448BD4FDACEC207030997CAF25E9BEA4045FA6C8C44DE311D1",
        "docker://alpine@sha256:",
        "docker://alpine@sha256:4bcff63911fcb4448bd4fdacec207030997caf25e9bea4045fa6c8c44de311d1x",
    }) |used| try std.testing.expect(!pinned(used));
}

/// The directory a generated caller's gate runs in, as its `working-directory:` line says.
fn gateOf(text: []const u8) ?[]const u8 {
    const key = "      working-directory: \"";
    const at = std.mem.find(u8, text, key) orelse return null;
    const start = at + key.len;
    const end = std.mem.findScalarPos(u8, text, start, '"') orelse return null;
    return text[start..end];
}

/// What every other package's caller calls, up to its commit.
const called = "pedronaugusto/preflight/.github/workflows/zig.yml@";

/// What preflight's own caller names as the preflight it runs: the commit under test.
const own_ref = "preflight-ref: ${{ github.sha }}\n";

/// What `generate` makes for a package's pins and configuration: its caller, the plan file of
/// the same plan (plan_file.zig), and the lock both are planned with.
const Made = struct { text: []const u8, plan: []const u8, lock: lock_file.Lock };

/// The caller at `path` (from the repository's top), `existing` if there is one, as
/// `generate` makes it now for the package's pins and configuration. With `releases`, where
/// the held toolchain is fetched from, the lock is first brought up to date (`current`):
/// `generate` records it, and every other reader only reads it.
fn generateCaller(c: *src.Context, found: Caller, build: ?Build, path: []const u8, existing: ?[]const u8, own: bool, manifest: []const u8, drops: []const []const u8, releases: ?[]const u8, reported: bool) !Made {
    const given = if (std.mem.eql(u8, found.config, "ci/workflow.json")) null else found.config;
    const label = try workflow.heading(c.a, given, path, found.working_directory, own, c.stepCommand("generate"));
    var inputs = workflow.inputs(c.*, found.config, if (releases == null) .whole else .remade) catch |err| switch (err) {
        // Said where it was read.
        error.InvalidLock, error.InvalidWorkflowConfig => {
            c.errors += 1;
            return error.CallerRefused;
        },
        else => |e| return e,
    };
    // The gate's directory is from the repository's top, which the package may be below.
    const gate = try std.Io.Dir.path.join(c.a, &.{ found.top, found.gate });
    if (build) |reads| try reads.facts(c, &inputs, gate);
    return followed(c, inputs, build, gate, found, own, manifest, label, existing, drops, releases, reported) catch |err| {
        // Said where it failed.
        if (err == error.CheckFailed) return error.CallerRefused;
        const made = if (existing) |text| workflow.made(text) else true;
        if (err == error.UndeclaredCallerJob and !made) {
            c.fail("generate: {s} is not preflight's, and it holds the job {s}; declare in {s} what the package keeps of it, and let it go with `generate -- --drop {s}`", .{ path, workflow.undeclared, found.config, workflow.undeclared });
        } else if (err == error.UndeclaredCallerJob) {
            c.fail("generate: {s} holds the job {s}, which {s} does not declare; declare it in jobs, or let it go with `generate -- --drop {s}`", .{ path, workflow.undeclared, found.config, workflow.undeclared });
        } else if (err == error.UnreadableCaller) {
            c.fail("generate: {s} does not read as YAML, so the jobs it holds cannot be told; mend it, or move it away", .{path});
        } else if (matrix.problem.len != 0) {
            c.fail("{s}: refused: {s}", .{ found.config, matrix.problem });
        } else c.fail("generate: {s} cannot be generated again: {t}", .{ path, err });
        return error.CallerRefused;
    };
}

/// The caller `given` generates; where `releases` is given, with the lock brought up to date first.
fn followed(c: *src.Context, given: matrix.Inputs, build: ?Build, gate: []const u8, found: Caller, own: bool, manifest: []const u8, label: []const u8, existing: ?[]const u8, drops: []const []const u8, releases: ?[]const u8, reported: bool) !Made {
    var inputs = given;
    if (releases) |from| inputs.lock = try current(c, given, build, gate, own, manifest, from);
    const text = try workflow.generate(c.*, inputs, manifest, .{ .gate = found.gate, .package = if (std.mem.eql(u8, found.gate, found.directory)) null else found.directory }, own, label, existing, drops);
    // What each tier asks of the account's runners: `generate`'s to say, not a check's.
    if (reported) for ([_]matrix.Tier{ .ci, .release, .nightly }) |tier| c.report("generate: {s}\n", .{try matrix.report(c.a, inputs.config, tier, try matrix.plan(c.a, inputs, tier))});
    // Each option value a tier's job cannot hold alone, and where it compiles.
    if (reported) for (try matrix.optionsNotes(c.a, inputs.lock)) |note| c.report("generate: {s}\n", .{note});
    return .{ .text = text, .plan = try plan_file.render(c.a, inputs, found.name), .lock = inputs.lock };
}

/// The lock `inputs` holds, brought up to date with the package: the option values its build
/// declares listed, and the held toolchain of the release its manifest pins recorded from
/// `releases`. A build that cannot be configured lists nothing new and is said: the lint, which
/// configures it too, holds the list to it.
fn current(c: *src.Context, inputs: matrix.Inputs, build: ?Build, gate: []const u8, own: bool, manifest: []const u8, releases: []const u8) !lock_file.Lock {
    var planned = inputs;
    if (build) |reads| {
        if (reads.options(c, inputs.config, gate)) |values| {
            planned.lock = try inputs.lock.listing(c.a, values);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => c.report("generate: the build in {s} could not be configured ({t}), so its option values are listed as they were\n", .{ gate, err }),
        }
    }
    const pin: workflow.Pin = if (own) .{ .commit = "" } else try workflow.pinned(c.*, manifest);
    planned.lock.toolchain = try heldtoolchain.sync(c, inputs.lock.toolchain, pin.tag, try workflow.toolchainRunners(c.a, planned), releases);
    return planned.lock;
}

/// `c` reading and writing from `top`, the repository's top opened.
fn atTop(c: *src.Context, top: std.Io.Dir) src.Context {
    var at_top = c.*;
    at_top.dir = .of(top);
    return at_top;
}

/// Refuses a caller or a plan file that is not what `generate` makes for the package's pins and
/// configuration: a release that left it so would have the hosted runs check the package
/// with another preflight than it pins, or other jobs than ci/workflow.json declares.
fn requireCurrentCaller(c: *src.Context, found: Caller, build: ?Build) !void {
    var top = try std.Io.Dir.cwd().openDir(c.io, found.top, .{});
    defer top.close(c.io);
    const at_top = atTop(c, top);
    const path = try c.a.print(".github/workflows/{s}", .{found.name});
    const existing = try at_top.read(path);
    const own = std.mem.find(u8, existing, own_ref) != null;
    const before = c.errors;
    const wanted_now = try generateCaller(c, found, build, path, existing, own, "build.zig.zon", &.{}, null, false);
    if (!std.mem.eql(u8, existing, wanted_now.text))
        c.fail("{s} is not what generate makes for this package's pins and {s}: run `{s}` and commit it", .{ path, found.config, c.stepCommand("generate") });
    // Who reads the plan file at a commit reads what the workflow there runs, or is told wrong.
    const planned: ?[]const u8 = if (try c.exists(plan_file.path)) try c.read(plan_file.path) else null;
    if (if (planned) |text| !std.mem.eql(u8, text, wanted_now.plan) else true)
        c.fail("{s} is {s} what generate makes for this package's {s}: run `{s}` and commit it", .{ plan_file.path, if (planned == null) "missing:" else "not", found.config, c.stepCommand("generate") });
    // The checkout's line endings are generate's too: a repository without the file, or with
    // another, has a Windows checkout write CRLF into what its tests read.
    const held: ?[]const u8 = if (try at_top.exists(attributes.path)) try at_top.read(attributes.path) else null;
    const wanted = try attributesFor(c, at_top, found);
    if (if (held) |text| !std.mem.eql(u8, text, wanted) else true)
        c.fail("{s} is {s} what generate makes for this package's ci/preflight.json (every text file LF, its `binary` files and those of the repository's other packages as bytes, CHANGELOG.md merged as a union): run `{s}` and commit it", .{ attributes.path, if (held == null) "missing:" else "not", c.stepCommand("generate") });
    if (c.errors != before) return error.CallerRefused;
}

/// The `.gitattributes` generate makes for the repository `at_top` reads: `binary` from the
/// ci/preflight.json of each package with a caller, `found`'s among them, by their directories,
/// so every package's `generate` makes the same file. A `binary` the file cannot hold is refused.
fn attributesFor(c: *src.Context, at_top: src.Context, found: Caller) ![]const u8 {
    var directories: std.array_hash_map.String(void) = .empty;
    const own: Generated = .{ .name = found.name, .planned = .{ .config = found.config, .working_directory = found.working_directory }, .gate = found.gate };
    if (try packageOf(c, found.top, own)) |directory| try directories.put(c.a, directory, {});
    for (try generatedCallers(c, found.top)) |each| {
        if (std.mem.eql(u8, each.name, found.name) or !try ofPackage(c, found.top, each)) continue;
        if (try packageOf(c, found.top, each)) |directory| try directories.put(c.a, directory, {});
    }
    const packages = try c.a.alloc(attributes.Held, directories.count());
    for (directories.keys(), packages) |directory, *package| {
        const path = try attributes.Held.declared(c.a, directory);
        package.* = .{ .directory = directory, .binary = src.strings(c.a, src.get(try at_top.options(path), "binary")) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                c.fail("{s}: binary: a list of the patterns of the files the package holds as bytes (`[\"testdata/**\"]`)", .{path});
                return error.CallerRefused;
            },
        } };
    }
    std.mem.sort(attributes.Held, packages, {}, struct {
        fn before(_: void, l: attributes.Held, r: attributes.Held) bool {
            return std.mem.lessThan(u8, l.directory, r.directory);
        }
    }.before);
    var problem: []const u8 = "";
    return attributes.render(c.a, packages, &problem) catch |err| switch (err) {
        error.InvalidBinary => {
            c.fail("{s}", .{problem});
            return error.CallerRefused;
        },
        else => return err,
    };
}

/// Whether the package's jobs are planned from its own directory's ci/workflow.json: true but
/// where its caller plans them in another, as preflight's own runs its sample's. A package with
/// no caller yet, or outside git, is planned from its own, as `generate` would make it.
pub fn plansHere(c: *src.Context) !bool {
    const inside = git(c, &.{ "rev-parse", "--is-inside-work-tree" }) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    if (!inside.ok) return true;
    const found = (findCaller(c, null) catch |err| switch (err) {
        // Reported by the caller's own check.
        error.CallerRefused => return true,
        else => return err,
    }) orelse return true;
    return std.mem.eql(u8, found.gate, found.directory);
}

/// `lint`'s look at the caller, so a stale one fails the local gate and the ci tier, not only
/// a release's gate: in a git work tree, the package's caller, if it has one, is what
/// `generate` makes now for its pins and configuration. A caller generated from another
/// directory for this one (`generate -- --working-directory`, preflight's sample) is that
/// directory's lint's to check, where the configuration it names is read. Outside a work
/// tree no caller is committed, and none is checked. In one, a workflow that calls preflight's and
/// is no caller as `generate` makes it is refused where the package has none, and every workflow and action is read
/// as the gate reads it (`pinnedActions`), so a file GitHub cannot load fails here first.
pub fn lintCaller(c: *src.Context, build: ?Build) !void {
    const inside = git(c, &.{ "rev-parse", "--is-inside-work-tree" }) catch |err| switch (err) {
        // No git to ask: nothing committed to compare.
        error.FileNotFound => return,
        else => return err,
    };
    if (!inside.ok) return;
    // Every workflow and action of the repository, read as the gate reads them: a file GitHub
    // cannot load (a key given twice) fails every job of a run at load, and only the gate read
    // them, on GitHub (preflight a6b784b's setup action, its ci 50159536078).
    pinnedActions(c, try must(c, &.{ "rev-parse", "--show-toplevel" })) catch |err| switch (err) {
        error.CallerRefused => {},
        else => return err,
    };
    const found = (findCaller(c, null) catch |err| switch (err) {
        // Reported where it failed.
        error.CallerRefused => return,
        else => return err,
    }) orelse return changedCallers(c, try must(c, &.{ "rev-parse", "--show-toplevel" })) catch |err| switch (err) {
        error.CallerRefused => return,
        else => return err,
    };
    if (found.working_directory != null and std.mem.eql(u8, found.gate, found.directory)) return;
    requireCurrentCaller(c, found, build) catch |err| switch (err) {
        error.CallerRefused => return,
        else => return err,
    };
}

/// What `generate` is given: where the planned jobs run when not the package's directory,
/// the configuration when not the caller's, whether it is preflight's own caller, the
/// manifest whose preflight pin the caller names, and jobs of the old caller to let go.
pub const Request = struct { working_directory: ?[]const u8 = null, config: ?[]const u8 = null, own: bool = false, manifest: []const u8 = "build.zig.zon", drops: []const []const u8 = &.{}, releases: []const u8 = held_toolchain.releases };

/// `generate`: the package's caller made again where it is, or, when it has none, made at
/// `.github/workflows/ci.yml` at the repository's top, or beside another package's caller there
/// (`freshName`), its jobs run in the package's directory (or the request's), the plan file
/// (plan_file.zig) of what it runs, and the lock beside the configuration brought up to date with
/// them. Writes nothing that is current; returns the caller's path from the top.
pub fn generate(c: *src.Context, request: Request, build: ?Build) ![]const u8 {
    var found = (try findCaller(c, request.working_directory)) orelse fresh: {
        const top = try must(c, &.{ "rev-parse", "--show-toplevel" });
        const prefix = std.mem.trimEnd(u8, try must(c, &.{ "rev-parse", "--show-prefix" }), "/");
        const directory = if (prefix.len == 0) "." else prefix;
        const gate = request.working_directory orelse directory;
        break :fresh Caller{ .name = try freshName(c, top, directory, gate), .top = top, .directory = directory, .gate = gate, .working_directory = request.working_directory };
    };
    if (request.config) |given| found.config = given;
    var top = try std.Io.Dir.cwd().openDir(c.io, found.top, .{});
    defer top.close(c.io);
    const at_top = atTop(c, top);
    const path = try c.a.print(".github/workflows/{s}", .{found.name});
    const existing = if (try at_top.exists(path)) try at_top.read(path) else null;
    const own = request.own or (if (existing) |text| std.mem.find(u8, text, own_ref) != null else false);
    // The repository's .gitattributes beside it, made again where it is not what it should be:
    // one the package wrote itself is replaced only once it holds no rule this one lacks.
    const wanted = try attributesFor(c, at_top, found);
    const held: ?[]const u8 = if (try at_top.exists(attributes.path)) try at_top.read(attributes.path) else null;
    if (held) |old| if (try attributes.dropped(c.a, old, wanted)) |rules| {
        c.fail("generate: {s} is not preflight's, and it holds what generate would drop: {s}; name a pattern of files held as bytes in `binary` in ci/preflight.json, move any other rule to the .gitattributes of a directory below the top, which git reads too, and take each out of this file", .{ attributes.path, rules });
        return error.CallerRefused;
    };
    const made = try generateCaller(c, found, build, path, existing, own, request.manifest, request.drops, request.releases, true);
    if (try lock_file.write(c.*, found.config, made.lock)) c.report("generate: wrote {s}\n", .{try lock_file.path(c.a, found.config)});
    if (if (try c.exists(plan_file.path)) !std.mem.eql(u8, try c.read(plan_file.path), made.plan) else true) {
        try c.directory().createDirPath(c.io, std.Io.Dir.path.dirname(plan_file.path).?); // safe: a path in `ci`
        try c.directory().writeFile(c.io, .{ .sub_path = plan_file.path, .data = made.plan });
        c.report("generate: wrote {s}\n", .{plan_file.path});
    }
    if (if (held) |old| !std.mem.eql(u8, old, wanted) else true) {
        try top.writeFile(c.io, .{ .sub_path = attributes.path, .data = wanted });
        c.report("generate: wrote {s}\n", .{attributes.path});
    }
    if (existing) |old| if (std.mem.eql(u8, old, made.text)) return path;
    try top.createDirPath(c.io, ".github/workflows");
    try workflow.write(at_top, path, made.text);
    c.report("generate: wrote {s}\n", .{path});
    return path;
}

/// `gate`'s look at the caller: the package's caller, if it has one, is what `generate` makes
/// for its pins and configuration. `config` overrides the configuration its first line names.
/// Returns whether it has one; none is in the repository's workflows changed by hand past
/// finding (`changedCallers`).
pub fn currentCaller(c: *src.Context, working_directory: ?[]const u8, config: ?[]const u8, build: ?Build) !bool {
    const top = try must(c, &.{ "rev-parse", "--show-toplevel" });
    try pinnedActions(c, top);
    var found = (try findCaller(c, working_directory)) orelse {
        try changedCallers(c, top);
        return false;
    };
    if (config) |given| found.config = given;
    try requireCurrentCaller(c, found, build);
    return true;
}
