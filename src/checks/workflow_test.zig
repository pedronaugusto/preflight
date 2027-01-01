//! Hosted setup deadlines and the generated caller's contract.
const std = @import("std");
const seam = @import("input.zig");
const src = @import("source.zig");
const conduit = @import("conduit");
const builtin = @import("builtin");
const root = @import("test_options").root;
/// The Zig the build runs, which these tests run too: a machine need have none on its path.
const zig_exe = @import("test_options").zig;
/// The preflight a hosted run of these tests holds (`-Dci-checks`), which a run of preflight's
/// own build here takes in place of compiling it from cold; null at hand.
const held_checks = @import("test_options").checks;
const matrix = @import("matrix.zig");
const lock = @import("lock.zig");
const policies = @import("../policies.zig");
const heldgit = @import("heldgit.zig");
const data = @import("release/data.zig");

/// The repository's file at `path`.
pub fn read(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.Io.Dir.path.join(a, &.{ root, path }), a, .limited(1024 * 1024));
}

fn job(text: []const u8, name: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var start: ?usize = null;
    var offset: usize = 0;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "  ") and line.len > 2 and line[2] != ' ' and std.mem.endsWith(u8, line, ":")) {
            if (start) |begin| return text[begin..offset];
            if (std.mem.eql(u8, line[2 .. line.len - 1], name)) start = offset;
        }
        offset += line.len + 1;
    }
    return text[start orelse return error.MissingJob ..];
}

/// The first tools attempt's deadline: a build's on a tools-cache miss, a setup's on a hit.
const first_attempt = "${{ steps.setup.outputs.tools-hit == 'true' && 5 || 30 }}";

/// A step's condition that the run is on the default branch: a cache a run saves elsewhere
/// is that branch's alone, which no landing after it restores.
const on_main = "github.ref == format('refs/heads/{0}', github.event.repository.default_branch)";

fn contains(text: []const u8, expected: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, text, expected) != null);
}

test "hosted tool setup retries failures and step timeouts at most three times" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = try read(arena.allocator(), ".github/workflows/zig.yml");
    for ([_][]const u8{ "gate", "master" }) |name| {
        const body = try job(text, name);
        for (1..4) |attempt| {
            const marker = try arena.allocator().print("        id: tools{d}\n", .{attempt});
            const start = std.mem.find(u8, body, marker) orelse return error.MissingSetupAttempt;
            const end = std.mem.findPos(u8, body, start, "      - ") orelse body.len;
            const step = body[start..end];
            // On a tools-cache miss the setup step builds the tools: the first attempt has a
            // build's deadline then, never a setup's.
            try contains(step, if (attempt == 1) "        timeout-minutes: " ++ first_attempt ++ "\n" else "        timeout-minutes: 5\n");
            try contains(step, " prepare\n");
            // The last attempt's failure is the job's, but for Zig master's, which never fails.
            const advisory = std.mem.eql(u8, name, "master");
            try std.testing.expectEqual(attempt < 3 or advisory, std.mem.find(u8, step, "continue-on-error: true") != null);
            if (attempt > 1) {
                try contains(step, try arena.allocator().print("if: ${{{{ !cancelled() && steps.tools{d}.outcome == 'failure' }}}}", .{attempt - 1}));
            } else if (std.mem.eql(u8, name, "gate")) {
                try contains(step, "if: matrix.setup");
            } else try contains(step, "if: steps.setup.outcome == 'success'");
        }
        try std.testing.expect(std.mem.find(u8, body, "id: tools4") == null);
        try contains(body, "      - uses: ./.preflight/.github/actions/setup\n        id: setup\n");
        try contains(body, "PREFLIGHT_PREPARED: 'true'");
        // A cold build of the held git takes longer than tools alone: it has a step and a
        // deadline of its own, once, before the attempts.
        if (std.mem.find(u8, body, "      - name: Hold the package's git\n")) |start| {
            const step = body[start .. std.mem.findPos(u8, body, start + 1, "      - ") orelse body.len];
            try contains(step, "        timeout-minutes: 30\n");
            try contains(step, " --held-git\n");
            try std.testing.expect(start < std.mem.find(u8, body, "id: tools1").?);
        }
    }
}

test "a guest leg's machine is made ready by preflight, one step with room for a slow mirror, from the packages kept by those the runner has, and the probe has no workflow of its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try job(try read(arena.allocator(), ".github/workflows/zig.yml"), "gate");
    const start = std.mem.find(u8, body, "      - name: Make the test machine ready\n") orelse return error.MissingMachine;
    const step = body[start .. std.mem.findPos(u8, body, start + 1, "      - ") orelse body.len];
    try contains(step, "        timeout-minutes: 15\n");
    try contains(step, "        if: matrix.machine != 'none' && ");
    try contains(step, "        run: preflight machine ${{ matrix.machine }}\n");
    try contains(body, "steps.machine.outcome != 'failure'");
    // What the install downloaded is restored before it and, on main, saved after it, before any
    // test: a job that then runs out of its minutes warms the next. By the packages the runner
    // has, which these are the rest of, named before the install adds to them, and with no other
    // runner's to fall back to.
    const named = struct {
        fn of(text: []const u8, name: []const u8) !struct { at: usize, body: []const u8 } {
            const at = std.mem.find(u8, text, name) orelse return error.MissingStep;
            return .{ .at = at, .body = text[at .. std.mem.findPos(u8, text, at + 1, "      - ") orelse text.len] };
        }
    }.of;
    const restore = try named(body, "      - name: Restore the test machine's packages\n");
    const save = try named(body, "      - name: Save the test machine's packages\n");
    const has = try named(body, "      - name: Name the packages the runner has\n");
    try contains(has.body, "        id: machine_has\n");
    try contains(has.body, "        if: matrix.machine != 'none' && ");
    try contains(has.body, "        run: preflight machine ${{ matrix.machine }} --packages\n");
    try std.testing.expect(has.at < restore.at and restore.at < start and start < save.at and save.at < (try named(body, "      - name: Run the gate\n")).at);
    for ([_][]const u8{ restore.body, save.body }) |each| {
        try contains(each, "          path: ${{ runner.temp }}/" ++ @import("machine.zig").packages_directory ++ "/*.deb\n");
        try contains(each, "          key: preflight-machine-r2-${{ matrix.machine }}-${{ runner.arch }}-${{ steps.machine_has.outputs.packages }}\n");
        try contains(each, "steps.machine_has.outcome == 'success'");
        try std.testing.expect(std.mem.find(u8, each, "restore-keys") == null);
    }
    try contains(save.body, "        if: github.ref == format('refs/heads/{0}', github.event.repository.default_branch) && steps.machine.outcome == 'success' && ");
    try contains(save.body, "steps.machine_packages.outputs.cache-hit != 'true'\n");
    // The machine's own tests are in the suite the nightly FreeBSD job runs: nothing else boots it.
    try std.testing.expectError(error.FileNotFound, read(arena.allocator(), ".github/workflows/freebsd-boot.yml"));
}

test "a release run offers its API docs' archive alone, which bay release attaches to the tag's GitHub Release" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try job(try read(arena.allocator(), ".github/workflows/zig.yml"), "gate");
    // bay attaches each `release-<file>` artifact of a release's proving runs as `<file>`, a zip
    // of that one file; the nightly's pages job downloads `api-docs.tar.gz` from the latest release.
    const start = std.mem.find(u8, body, "          name: release-api-docs.tar.gz\n") orelse return error.MissingDocsOffer;
    const from = std.mem.findLast(u8, body[0..start], "      - ") orelse return error.MissingDocsOffer;
    const step = body[from .. std.mem.findPos(u8, body, start, "      - ") orelse body.len];
    // Only where the step wrote docs: a package that exports no module has none to offer, and
    // its release attaches no archive.
    try contains(step, "        if: steps.api_docs.outcome == 'success' && steps.api_docs.outputs.docs == 'true'\n");
    try contains(step, "          path: " ++ released_directory ++ "/.zig-cache/preflight-pages/api-docs.tar.gz\n");
    try contains(step, "          if-no-files-found: error\n");
}

test "a release's data is offered file by file: site.json by the source checks, docs or none, and coverage.json by the nightly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try job(try read(arena.allocator(), ".github/workflows/zig.yml"), "gate");
    // The nightly builds the docs as the release run does, so either run, taken as a release's
    // proof, offers what bay attaches (src/checks/release/data.zig).
    const docs = std.mem.find(u8, body, "      - name: API docs\n") orelse return error.MissingDocsStep;
    const docs_step = body[docs .. std.mem.findPos(u8, body, docs + 1, "      - ") orelse body.len];
    try contains(docs_step, "        if: (inputs.tier == 'release' || inputs.tier == 'nightly') && matrix.step == 'lint' && steps.suite.outcome == 'success'\n");
    for ([_]struct { name: []const u8, @"if": []const u8, missing: []const u8 }{
        // Docs or none: a package that exports no module still says what it is.
        .{ .name = "release-site.json", .@"if" = "steps.api_docs.outcome == 'success'\n", .missing = "error" },
        // Only the nightly's coverage leg measures, and only it writes the file.
        .{ .name = "release-coverage.json", .@"if" = "always() && inputs.package-directory == '' && inputs.tier == 'nightly' && matrix.advisory != true && steps.setup.outcome == 'success'\n", .missing = "ignore" },
    }) |offer| {
        const start = std.mem.find(u8, body, try std.mem.concat(arena.allocator(), u8, &.{ "          name: ", offer.name, "\n" })) orelse return error.MissingDataOffer;
        const from = std.mem.findLast(u8, body[0..start], "      - ") orelse return error.MissingDataOffer;
        const step = body[from .. std.mem.findPos(u8, body, start, "      - ") orelse body.len];
        try contains(step, try std.mem.concat(arena.allocator(), u8, &.{ "        if: ", offer.@"if" }));
        try contains(step, try std.mem.concat(arena.allocator(), u8, &.{ "/.zig-cache/preflight-pages/", offer.name["release-".len..], "\n" }));
        try contains(step, try std.mem.concat(arena.allocator(), u8, &.{ "          if-no-files-found: ", offer.missing, "\n" }));
    }
}

/// The directory a hosted job makes a release's files in: the released package's.
const released_directory = "${{ inputs.package-directory || matrix.directory || inputs.working-directory }}";

test "the files of a release are made in the released package's directory: preflight's site.json is preflight's, by name and version, and no sample's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try job(try read(a, ".github/workflows/zig.yml"), "gate");
    // The docs and site.json are made in the package's own directory and taken from it, its
    // packages fetched first where the setup fetched another's.
    const docs = std.mem.find(u8, body, "      - name: API docs\n") orelse return error.MissingDocsStep;
    try contains(body[docs .. std.mem.findPos(u8, body, docs + 1, "      - ") orelse body.len], "        working-directory: " ++ released_directory ++ "\n");
    try contains(body, "          path: " ++ released_directory ++ "/.zig-cache/preflight-pages/site.json\n");
    const fetch = std.mem.find(u8, body, "      - name: Fetch the released package's dependencies\n        if: inputs.package-directory != '' && ") orelse return error.MissingFetch;
    try std.testing.expect(fetch < docs);
    // preflight 0.24.2's release said preflight_sample 0.0.0: its jobs run in the sample, and
    // its caller names the package they are of.
    const caller = try read(a, ".github/workflows/ci.yml");
    const key = "      package-directory: \"";
    const start = (std.mem.find(u8, caller, key) orelse return error.MissingPackageDirectory) + key.len;
    const directory = caller[start..std.mem.findScalarPos(u8, caller, start, '"').?]; // safe: the caller's line ends its string
    const manifest = try read(a, try std.Io.Dir.path.join(a, &.{ directory, "build.zig.zon" }));
    const config = try src.parseValue(a, try read(a, try std.Io.Dir.path.join(a, &.{ directory, "ci/preflight.json" })));
    const made = try data.site(a, manifest, config, try read(a, try std.Io.Dir.path.join(a, &.{ directory, "CHANGELOG.md" })), &.{}, &.{}, .{ .server = "https://github.com", .repository = "pedronaugusto/preflight", .commit = "abc" });
    const released = try read(a, "build.zig.zon");
    try std.testing.expectEqualStrings("preflight", made.name);
    try contains(released, try a.print("    .version = \"{s}\",\n", .{made.version}));
    try std.testing.expect(made.description != null and made.category != null);
    try std.testing.expectEqualStrings("MIT", made.license);
}

test "the pages job uploads a site only where it assembled one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try job(try read(arena.allocator(), ".github/workflows/pages.yml"), "pages");
    const start = std.mem.find(u8, body, "actions/upload-pages-artifact@") orelse return error.MissingPagesUpload;
    const step = body[start .. std.mem.findPos(u8, body, start, "      - ") orelse body.len];
    // `preflight pages` makes none for a package with no module to document and no coverage yet.
    try contains(step, "        if: steps.site.outputs.site == 'true'\n");
}

test "a run stops before it builds when the package pins another preflight than its caller runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const workflow = try read(arena.allocator(), ".github/workflows/zig.yml");
    // The pin is checked with the Linux toolchain once every runner's is built, and the gate
    // waits for it.
    const body = try job(workflow, "pinned");
    try contains(body, "needs: toolchain");
    const linux = std.mem.find(u8, body, "toolchain: toolchain-${{ inputs.preflight-ref }}-linux") orelse return error.TestExpectedToolchain;
    // A release's run also holds each git pin to a tag (`--release`).
    const check = std.mem.find(u8, body, "preflight pin --ref ${{ inputs.preflight-ref }} ${{ inputs.tier == 'release' && '--release' || '' }}\n") orelse return error.TestExpectedPinCheck;
    try std.testing.expect(linux < check);
    try contains(try job(workflow, "gate"), "needs: [toolchain, pinned]");
}

test "the Zig master leg has bay on the path before its setup fetches through it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try job(try read(arena.allocator(), ".github/workflows/zig.yml"), "master");
    // The setup's fetch configures the package's build, `bay dev` for a
    // package bay develops; without bay it fails to start (`FileNotFound`).
    const bay = std.mem.find(u8, body, "- uses: ./.preflight/.github/actions/prebuilt\n        id: bay\n") orelse return error.TestExpectedBay;
    const setup = std.mem.find(u8, body, "- uses: ./.preflight/.github/actions/setup") orelse return error.TestExpectedSetup;
    try std.testing.expect(bay < setup);
}

/// The one rule of a non-blocking job, Zig master's and a declared advisory job's alike: the job
/// ends "success" whatever its steps did, as a job-level continue-on-error does not in a called
/// workflow, whose run it concludes "failure", which a release refuses. Every step continues on
/// error (`flag`: always, or where the job is advisory) and has a budget, so none stalls into the
/// job's bound; a failing setup skips what needs it; the suite runs on tools that passed; and the
/// shared report, the last step, always names the suite's outcome.
fn nonBlocking(a: std.mem.Allocator, body: []const u8, flag: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, body, "\n    continue-on-error:") == null);
    const continues = try a.print("\n        continue-on-error: {s}\n", .{flag});
    var steps = std.mem.splitSequence(u8, body, "\n      - ");
    _ = steps.next(); // the job's own keys
    var count: usize = 0;
    while (steps.next()) |step| {
        count += 1;
        const continued = std.mem.find(u8, step, continues) != null or std.mem.find(u8, step, "\n        continue-on-error: true\n") != null;
        if (!continued or std.mem.find(u8, step, "\n        timeout-minutes: ") == null) {
            std.debug.print("a step of a non-blocking job can fail it, or stall into its bound:\n{s}\n", .{step});
            return error.TestStepCanFailTheJob;
        }
    }
    try std.testing.expect(count >= 10);
    try contains(body, "steps.setup.outcome == 'success'");
    try contains(body, "steps.tools1.outcome == 'success' || steps.tools2.outcome == 'success' || steps.tools3.outcome == 'success'");
    const report = body[std.mem.find(u8, body, "      - name: Report\n        uses: ./.preflight/.github/actions/advisory-report\n") orelse return error.TestExpectedReport ..];
    try std.testing.expect(std.mem.find(u8, report[1..], "\n      - ") == null);
    try contains(report, "        outcome: ${{ steps.suite.outcome }}\n");
}

test "the Zig master job never fails: every step that can fail continues, a step needing another runs only where it passed, and the report warns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try job(try read(arena.allocator(), ".github/workflows/zig.yml"), "master");
    try nonBlocking(arena.allocator(), body, "true");
    try contains(body, "        if: steps.package.outcome == 'success' && steps.preflight.outcome == 'success' && steps.bay.outcome == 'success' && (steps.master1.outcome == 'success' || steps.master2.outcome == 'success' || steps.master3.outcome == 'success')\n");
    try contains(body, "        if: steps.setup.outcome == 'success'\n");
    try contains(body, "      - name: Report\n        uses: ./.preflight/.github/actions/advisory-report\n        timeout-minutes: 1\n        if: always()\n");
}

test "a declared advisory job is non-blocking by Zig master's rule, and its budgets fit the plan's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try job(try read(a, ".github/workflows/zig.yml"), "gate");
    try nonBlocking(a, body, "${{ matrix.advisory == true }}");
    try contains(body, "      - name: Report\n        uses: ./.preflight/.github/actions/advisory-report\n        if: always() && matrix.advisory == true\n");
    // The run has the plan's run_timeout; the steps that can run on a declared job but it --
    // none a machine's or a named step's, none a declared job never runs, nor one that runs on
    // the outcome of a step those leave out -- total the plan's advisory_overhead_minutes, so
    // the job's bound (run_timeout and that) is never met first.
    try contains(body, "      - name: Run the gate\n        id: suite\n");
    try contains(body, "        timeout-minutes: ${{ matrix.run_timeout || 360 }}\n");
    var total: usize = 0;
    var left_out: std.ArrayList([]const u8) = .empty;
    var steps = std.mem.splitSequence(u8, body, "\n      - ");
    _ = steps.next();
    while (steps.next()) |step| {
        if (std.mem.startsWith(u8, step, "name: Run the gate\n")) continue;
        const after = for (left_out.items) |id| {
            if (std.mem.find(u8, step, try a.print("steps.{s}.", .{id})) != null) break true;
        } else false;
        // A declared job never runs a step whose condition leaves it out; the setup's inputs
        // that name it (`saves`, `machine`) are no condition.
        const condition = if (std.mem.find(u8, step, "\n        if: ")) |at| step[at .. std.mem.findScalarPos(u8, step, at + 1, '\n') orelse step.len] else "";
        if (after or std.mem.find(u8, condition, "matrix.machine ==") != null or std.mem.find(u8, condition, "matrix.machine !=") != null or std.mem.find(u8, step, "matrix.step ==") != null or std.mem.find(u8, step, "if: matrix.operation == 'compile'") != null or std.mem.find(u8, condition, "matrix.advisory != true") != null) {
            if (std.mem.find(u8, step, "\n        id: ")) |at| try left_out.append(a, step[at + 13 .. std.mem.findScalarPos(u8, step, at + 13, '\n') orelse step.len]);
            continue;
        }
        const at = (std.mem.find(u8, step, "\n        timeout-minutes: ") orelse return error.TestExpectedBudget) + 26;
        const value = step[at .. std.mem.findScalarPos(u8, step, at, '\n') orelse step.len];
        total += if (std.mem.eql(u8, value, first_attempt)) 30 else try std.fmt.parseInt(usize, value, 10);
    }
    try std.testing.expectEqual(matrix.advisory_overhead_minutes, total);
}

test "a failing advisory job leaves the run green, its outcome in the summary and a warning on the run" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The report's own script, run as the job runs it, for a suite that failed and one that passed.
    const action = try read(a, ".github/actions/advisory-report/action.yml");
    const begin = (std.mem.find(u8, action, "      run: |\n") orelse return error.TestExpectedScript) + 13;
    var script: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, action[begin..], '\n');
    while (lines.next()) |line| {
        if (line.len != 0 and !std.mem.startsWith(u8, line, "        ")) break;
        try script.appendSlice(a, if (line.len >= 8) line[8..] else line);
        try script.append(a, '\n');
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const summary = try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(std.testing.io, ".", a), "summary.md" });
    for ([_][]const u8{ "failure", "success" }) |outcome| {
        var environ: std.process.Environ.Map = .init(a);
        try environ.put("PATH", "/usr/bin:/bin");
        try environ.put("GITHUB_STEP_SUMMARY", summary);
        try environ.put("TITLE", "git master: head, non-blocking");
        try environ.put("OUTCOME", outcome);
        try environ.put("STEPS", "setup success, tool setup success");
        try environ.put("NOTE", "");
        const ran = try seam.build(a, std.testing.io, .{ .argv = &.{ "/bin/bash", "-c", script.items }, .environ_map = &environ });
        try std.testing.expectEqual(conduit.Term{ .exited = 0 }, ran.term);
        const warned = std.mem.find(u8, ran.stdout, "::warning title=git master%3A head%2C non-blocking::Zig ") != null;
        try std.testing.expectEqual(std.mem.eql(u8, outcome, "failure"), warned);
        if (warned) try contains(ran.stdout, ": the suite did not pass (setup success, tool setup success, suite failure)\n");
    }
    const written = try tmp.dir.readFileAlloc(std.testing.io, "summary.md", a, .limited(4096));
    try contains(written, "git master: head, non-blocking, Zig ");
    try contains(written, ": setup success, tool setup success, suite failure (non-blocking)\n");
    try contains(written, ": setup success, tool setup success, suite success (non-blocking)\n");
}

test "hosted advisory deadlines expire before the job can cancel the run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try job(try read(arena.allocator(), ".github/workflows/zig.yml"), "master");
    // A held git's build (30 minutes) raises the bound by as much, and only for a package
    // that names one.
    try contains(body, "    timeout-minutes: ${{ inputs.held-git != '' && 144 || 114 }}\n");
    var total: usize = 0;
    var steps: usize = 0;
    var deadlines: usize = 0;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "      - ")) steps += 1;
        if (std.mem.startsWith(u8, line, "        timeout-minutes: ")) {
            deadlines += 1;
            const value = line[25..];
            if (std.mem.startsWith(u8, value, "${{")) {
                try std.testing.expectEqualStrings(first_attempt, value);
                total += 30;
            } else total += try std.fmt.parseInt(usize, value, 10);
        }
    }
    try std.testing.expectEqual(steps, deadlines);
    // The held git's 30 minutes apart, the steps fit the bound of a package without one.
    try std.testing.expect(total - 30 < 114);
    try std.testing.expect(total < 144);
    try contains(body, "        if: always()\n");
    try contains(body, "steps.suite.outcome");
    const workflow = try read(arena.allocator(), ".github/workflows/zig.yml");
    for ([_][]const u8{ "toolchain", "pinned", "proof", "runners" }) |name| {
        try std.testing.expect(std.mem.find(u8, try job(workflow, name), "\n    continue-on-error:") == null);
    }
    // The gate's jobs carry no job-level continue-on-error: a declared advisory job's steps
    // continue instead (`nonBlocking`).
    try std.testing.expect(std.mem.find(u8, try job(workflow, "gate"), "\n    continue-on-error:") == null);
    // Publishing the blocking gate's proof never depends on master.
    try contains(try job(workflow, "proof"), "needs: [toolchain, gate, compile, compiled, runners]");
}

test "no workflow or action installs a Zig it names itself: every Zig is the job's, the package's or a verified release a toolchain's name carries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, ".github", .{ .iterate = true });
    defer dir.close(std.testing.io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var read_files: usize = 0;
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".yml")) continue;
        read_files += 1;
        const text = try read(a, try std.Io.Dir.path.join(a, &.{ ".github", entry.path }));
        // A generated caller is `generate`'s: the package's Zig, its manifest's, in its `zig:` and
        // its matrices, which the caller test holds to the manifest and to the plan.
        if (std.mem.startsWith(u8, text, "# Generated by preflight")) continue;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " ");
            if (std.mem.startsWith(u8, trimmed, "#")) continue;
            for (@import("../zig_version.zig").releases) |release| {
                var at: usize = 0;
                while (std.mem.findPos(u8, line, at, release)) |found| : (at = found + release.len) {
                    // A release is named only where a toolchain's name carries it, the Zig it was
                    // built with: `endsWith(…, '-zig-<release>') && '<release>'`, each half.
                    const in_name = found >= "-zig-".len and std.mem.endsWith(u8, line[0..found], "-zig-") and std.mem.startsWith(u8, line[found + release.len ..], "') && '");
                    const in_value = found >= "&& '".len and std.mem.endsWith(u8, line[0..found], "&& '") and std.mem.startsWith(u8, line[found + release.len ..], "'");
                    const named = in_name or in_value;
                    if (!named) {
                        std.debug.print("{s}: names Zig {s} itself: {s}\n", .{ entry.path, release, trimmed });
                        return error.TestUnexpectedResult;
                    }
                }
            }
        }
    }
    try std.testing.expect(read_files > 0);
}

/// What preflight's own plan is made from, as `plan` reads it, and the Zig its sample builds with.
pub fn ownInputs(a: std.mem.Allocator) !struct { matrix.Inputs, []const u8 } {
    // The Zig the sample builds with, its manifest's, which the caller hands every job.
    const manifest = try read(a, "sample/build.zig.zon");
    const field = ".minimum_zig_version = \"";
    const at = (std.mem.find(u8, manifest, field) orelse return error.TestExpectedZig) + field.len;
    const zig = manifest[at..][0..std.mem.findScalar(u8, manifest[at..], '"').?];
    return .{
        .{
            .config = try src.parseValue(a, try read(a, "sample/ci/workflow.json")),
            .lock = try lock.parse(a, try read(a, "sample/ci/preflight.lock.json"), .whole),
            // `plan` reads the macOS targets that link a framework from the sample's build (none
            // does), and whether it has the fuzz job's step: it has, as it declares shakedown.
            .facts = .{ .policy = try policies.of(src.get(try src.parseValue(a, try read(a, "sample/ci/preflight.json")), policies.key)), .zig = zig, .fuzzed = true, .sdk_targets = &.{} },
        },
        zig,
    };
}

test "generated caller uses the shared gate and exactly the planned matrices" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const caller = try read(a, ".github/workflows/ci.yml");
    try contains(caller, "uses: ./.github/workflows/zig.yml");
    try contains(caller, "preflight-ref: ${{ github.sha }}");
    try contains(caller, "working-directory: \"sample\"");
    const inputs, const zig = try ownInputs(a);
    try contains(caller, try a.print("      zig: {s}\n", .{zig}));
    try std.testing.expectEqual(@as(usize, 1), (try matrix.plan(a, inputs, .fuzz)).len);
    for (std.enums.values(matrix.Tier)) |tier| {
        const jobs = try matrix.plan(a, inputs, tier);
        // preflight's own release run builds every runner's toolchain, which its release carries.
        const runners = if (tier == .release) try matrix.everyToolchainRunner(a, jobs, zig) else try matrix.toolchainRunners(a, jobs, zig);
        const parts = try matrix.split(a, tier, jobs);
        try contains(caller, try a.print("      {t}-matrix: >-\n        {s}\n      {t}-runners: '{s}'\n", .{ tier, try matrix.include(a, parts.gate), tier, runners }));
        // The sample's suites compile in their own jobs (no `compile_timeout_minutes`): the
        // caller holds no compile matrix, and zig.yml's compile and compiled jobs skip.
        try std.testing.expectEqual(@as(usize, 0), parts.compile.len);
        try std.testing.expect(std.mem.find(u8, caller, try a.print("{t}-compile-matrix", .{tier})) == null);
    }
    try contains(caller, "      held-toolchain: ''\n");
}

test "a landing lints preflight's own sources in a job of their own, and the job that runs its tests compiles no lint root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs, _ = try ownInputs(a);
    var lints: usize = 0;
    var suites: usize = 0;
    // The sample's own jobs run in `sample`; preflight's own build is the repository's root.
    for (try matrix.plan(a, inputs, .ci)) |planned| {
        if (!std.mem.eql(u8, planned.directory, ".")) continue;
        if (std.mem.eql(u8, planned.step, "lint-types")) lints += 1;
        if (!std.mem.eql(u8, planned.step, "verify")) continue;
        suites += 1;
        // `verify` holds the whole lint, whose compiled roots no test filter makes smaller.
        try contains(planned.args, "-Dci-lint=false");
    }
    try std.testing.expectEqual(@as(usize, 1), lints);
    try std.testing.expectEqual(@as(usize, 1), suites);
}

test "under a tag pin the toolchain job fetches the release's toolchain and refuses another, building nothing; preflight's release and nightly runs offer theirs to the release" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const workflow = try read(a, ".github/workflows/zig.yml");
    const built = try job(workflow, "toolchain");
    try contains(workflow, "      held-toolchain:\n");
    try contains(built, "held: ${{ inputs.held-toolchain }}");
    const action = try read(a, ".github/actions/toolchain/action.yml");
    // The pin kind picks the path: a recorded toolchain is fetched by its program, which
    // refuses another hash, and nothing is built, restored, or saved.
    const fetch = std.mem.find(u8, action, "- name: Fetch the toolchain the pinned release carries") orelse return error.TestExpectedFetch;
    const fetch_step = action[fetch..][0 .. std.mem.find(u8, action[fetch + 1 ..], "\n    - ") orelse (action.len - fetch)];
    try contains(fetch_step, "if: inputs.held != ''");
    // It runs on the Zig the runner's name carries, as the release built it, and no other.
    try contains(built, "          version: ${{ endsWith(matrix.runner, '-zig-0.17.0') && '0.17.0' || endsWith(matrix.runner, '-zig-0.17.1') && '0.17.1' }}\n");
    try contains(fetch_step, "zig run .preflight/src/held_fetch.zig -- \"$RUNNER\" .preflight-bin --record \"$HELD\"");
    var steps = std.mem.splitSequence(u8, action, "\n    - ");
    var built_steps: usize = 0;
    while (steps.next()) |step| {
        const builds = std.mem.find(u8, step, "zig build") != null or std.mem.find(u8, step, "actions/cache/") != null;
        if (!builds) continue;
        built_steps += 1;
        try contains(step, "inputs.held == ''");
    }
    try std.testing.expect(built_steps >= 3);
    // preflight's release run packs each runner's toolchain and offers it as
    // `release-toolchain-<runner>.tar.gz`, which bay release attaches as that file. No other
    // tier's offers one: a release's toolchains and the hashes it names are one run's.
    const own = "github.repository == 'pedronaugusto/preflight' && inputs.tier == 'release'";
    try contains(built, try a.print("if: {s}\n", .{own}));
    try contains(built, "zig run .preflight/src/carry.zig -- release .preflight-bin \"$RUNNER\" \"$RUNNER_TEMP\"\n");
    try contains(built, "name: release-toolchain-${{ matrix.runner }}.tar.gz");
    const last = try job(workflow, "runners");
    const hashes = last[std.mem.find(u8, last, "        run: preflight runners\n") orelse return error.MissingRunners ..];
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, hashes, try a.print("        if: {s}\n", .{own})));
    try contains(hashes, "          pattern: release-toolchain-*\n");
    try contains(hashes, "          PREFLIGHT_TOOLCHAINS: ${{ inputs.release-runners }}\n");
    try contains(hashes, "          name: release-" ++ @import("heldtoolchain.zig").hashes_name ++ "\n");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, workflow, "name: release-toolchain-"));
}

test "no release of preflight is proved without its release run, whose toolchains it carries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const own = try read(a, ".github/workflows/ci.yml");
    var others: std.ArrayList(src.Value) = .empty;
    for ([_][]const u8{ "ci", "nightly" }) |tier| try others.appendSlice(a, try jobsOf(a, own, tier));
    // What a job runs, as bay compares one: every key that says what, none that names it.
    const same = struct {
        fn of(one: src.Value, other: src.Value) bool {
            for ([_][]const u8{ "os", "step", "args", "shard", "operation", "zig" }) |name| if (!std.mem.eql(u8, src.get(one, name).string, src.get(other, name).string)) return false;
            return true;
        }
    }.of;
    const alone = for (try jobsOf(a, own, "release")) |one| {
        for (others.items) |other| {
            if (same(one, other)) break;
        } else break true;
    } else false;
    try std.testing.expect(alone);
}

/// The jobs of `tier`'s matrices in a caller.
fn jobsOf(a: std.mem.Allocator, text: []const u8, tier: []const u8) ![]const src.Value {
    var found: std.ArrayList(src.Value) = .empty;
    for ([_][]const u8{ "", "-compiled", "-compile" }) |kind| {
        const lead = try a.print("\n      {s}{s}-matrix: >-\n", .{ tier, kind });
        const at = std.mem.find(u8, text, lead) orelse continue;
        const rest = text[at + lead.len ..];
        const line = std.mem.trim(u8, rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len], " ");
        try found.appendSlice(a, try src.items(src.get(try src.parseValue(a, line), "include")));
    }
    return if (found.items.len == 0) error.MissingJobs else found.items;
}

test "hosted prepare makes one attempt and a prepared gate keeps before-tests without repeating setup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "ci", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/workflow.json", .data = "{\"setup_step\":\"ci-setup\",\"before_tests_step\":\"before\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    b.step("ci-setup", "setup").dependOn(attempt(b, "x"));
        \\    b.step("before", "before tests").dependOn(attempt(b, "b"));
        \\    _ = b.step("probe", "the suite");
        \\}
        \\fn attempt(b: *std.Build, label: []const u8) *std.Build.Step {
        \\    const command = b.addSystemCommand(&.{ b.graph.zig_exe, "run" });
        \\    command.addFileArg(b.path("attempt.zig"));
        \\    command.addArgs(&.{ "--", label });
        \\    command.setCwd(b.path("."));
        \\    command.has_side_effects = true;
        \\    return &command.step;
        \\}
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "attempt.zig", .data =
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
        \\    const file = try std.Io.Dir.cwd().createFile(init.io, "attempts", .{ .truncate = false, .read = true });
        \\    defer file.close(init.io);
        \\    var buffer: [32]u8 = undefined;
        \\    var writer = file.writer(init.io, &buffer);
        \\    writer.pos = (try file.stat(init.io)).size;
        \\    try writer.interface.writeAll(args[1]);
        \\    try writer.interface.flush();
        \\    if (std.mem.eql(u8, args[1], "x")) return error.SetupFailed;
        \\}
        \\
    });
    const build_file = try std.Io.Dir.cwd().realPathFileAlloc(io, try std.Io.Dir.path.join(a, &.{ root, "build.zig" }), a);
    const fixture_root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const repo_arg = try a.print("-Drepo-root={s}", .{fixture_root});
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    // The cache every fixture's build shares (integration.zig), so the gate it builds is not
    // compiled again from nothing; the global cache stays the one the run has.
    try std.Io.Dir.cwd().createDirPath(io, try std.Io.Dir.path.join(a, &.{ root, ".zig-cache", "fixtures" }));
    const cache = try std.Io.Dir.cwd().realPathFileAlloc(io, try std.Io.Dir.path.join(a, &.{ root, ".zig-cache", "fixtures" }), a);
    try env.put("ZIG_LOCAL_CACHE_DIR", cache);
    try env.put("STEP", "probe");
    try env.put("BUILD_ARGS", "");
    try env.put("PREFLIGHT_SETUP", "true");
    try env.put("PREFLIGHT_PREPARED", "true");
    // preflight's build runs the held checks, as a hosted job's does: compiling them from cold
    // in the fixtures' cache was a minute of the shard that ran this.
    const held: []const []const u8 = if (held_checks) |path| &.{try a.print("-Dci-checks={s}", .{path})} else &.{};
    const failed = try seam.build(a, io, .{ .argv = try std.mem.concat(a, []const u8, &.{ &.{ zig_exe, "build", "--build-file", build_file, repo_arg }, held, &.{"prepare"} }), .environ_map = &env });
    try std.testing.expect(failed.term == .exited and failed.term.exited != 0);
    const attempts = tmp.dir.readFileAlloc(io, "attempts", a, .limited(32)) catch |err| {
        std.debug.print("{s}", .{failed.stderr});
        return err;
    };
    try std.testing.expectEqualStrings("x", attempts);
    const prepared = try seam.build(a, io, .{ .argv = try std.mem.concat(a, []const u8, &.{ &.{ zig_exe, "build", "--build-file", build_file, repo_arg }, held, &.{"run"} }), .environ_map = &env });
    if (prepared.term != .exited or prepared.term.exited != 0) std.debug.print("{s}", .{prepared.stderr});
    try std.testing.expect(prepared.term == .exited and prepared.term.exited == 0);
    try std.testing.expectEqualStrings("xb", try tmp.dir.readFileAlloc(io, "attempts", a, .limited(32)));
}

test "the gate runs the step each planned job names, on the targets it names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try job(try read(arena.allocator(), ".github/workflows/zig.yml"), "gate");
    try contains(body, "STEP: ${{ matrix.step }}");
    try contains(body, "PREFLIGHT_TARGETS: ${{ matrix.targets }}");
    try contains(body, "hardened-fuzz");
    try contains(body, "matrix: ${{ fromJSON(inputs.tier == 'release' && inputs.release-matrix || inputs.tier == 'nightly' && inputs.nightly-matrix || inputs.tier == 'fuzz' && inputs.fuzz-matrix || inputs.ci-matrix) }}");
}

test "one job builds the checks, and the others take them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const workflow = try read(arena.allocator(), ".github/workflows/zig.yml");
    const built = try job(workflow, "toolchain");
    try contains(built, ".github/actions/toolchain");
    // One job per runner the planner listed beside the dispatched tier's matrix, in Zig and
    // not in the workflow's shell: the run waits for the slowest build, not their sum.
    try contains(built, "runner: ${{ fromJSON(inputs.tier == 'release' && inputs.release-runners || inputs.tier == 'nightly' && inputs.nightly-runners || inputs.tier == 'fuzz' && inputs.fuzz-runners || inputs.ci-runners) }}");
    try contains(built, "runner: ${{ matrix.runner }}");
    try std.testing.expect(std.mem.find(u8, built, "jq ") == null);
    // Each runner's build is cached and kept apart, so a release or nightly run of a commit
    // takes what its ci run built.
    const action = try read(arena.allocator(), ".github/actions/toolchain/action.yml");
    try contains(action, "-Dtoolchain-runners=\"$RUNNER\"");
    try contains(action, "key: preflight-toolchain-${{ inputs.preflight-ref }}-${{ inputs.runner }}");
    // Taken from preflight's own run at the commit the name carries, and no other's.
    try contains(action, "        NAME: toolchain-${{ inputs.preflight-ref }}-${{ inputs.runner }}\n        COMMIT: ${{ inputs.preflight-ref }}\n      run: zig run .preflight/src/published_fetch.zig -- \"$NAME\" \"$COMMIT\" .preflight-bin\n");
    try contains(built, "name: toolchain-${{ inputs.preflight-ref }}-${{ matrix.runner }}");
    // The documentation-only filter runs on the Linux build, in the job after them all.
    try contains(try job(workflow, "pinned"), "preflight skip");
    try std.testing.expect(std.mem.find(u8, built, "preflight skip") == null);
    const gate = try job(workflow, "gate");
    // Each gate job takes its own runner's build, which the planner names in its matrix entry.
    try contains(gate, "toolchain: toolchain-${{ inputs.preflight-ref }}-${{ matrix.toolchain }}");
    // A job builds with the Zig its matrix entry names, the package's or a release it declares,
    // and nothing else; the toolchain built for it is built with that Zig, each verified
    // release named.
    try contains(gate, "zig-version: ${{ matrix.zig }}\n");
    for (@import("../zig_version.zig").releases) |release| try contains(try job(workflow, "toolchain"), try arena.allocator().print("endsWith(matrix.runner, '-zig-{s}') && '{s}'", .{ release, release }));
    try contains(gate, "needs:");
    try std.testing.expect(std.mem.find(u8, gate, "build.zig") == null);
    // Zig master builds its own, by the Zig that the checks read.
    try contains(try job(workflow, "master"), "--build-file .preflight/build.zig");
    // It takes the toolchain's bay alone: its setup is handed no prebuilt checks.
    const master = try job(workflow, "master");
    const master_setup = std.mem.find(u8, master, "      - uses: ./.preflight/.github/actions/setup\n") orelse return error.MissingSetup;
    const master_setup_end = std.mem.findPos(u8, master, master_setup + 1, "      - ") orelse master.len;
    try std.testing.expect(std.mem.find(u8, master[master_setup..master_setup_end], "toolchain: ") == null);
}

test "toolchain fuzz artifacts follow the configured shared local cache" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const workflow = try read(arena.allocator(), ".github/workflows/zig.yml");
    const body = try job(workflow, "gate");
    try contains(body, "path: ${{ env.ZIG_LOCAL_CACHE_DIR }}/v");
    try contains(body, "if-no-files-found: error");
}

test "the fuzz job: dispatched alone or in the nightly tier, its corpora cached, its findings and corpora kept, red on a finding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const caller = try read(a, "src/checks/caller.yml");
    try contains(caller, "options: [ci, release, nightly, fuzz]");
    try contains(caller, "fuzz-minutes: ${{ github.event_name == 'workflow_dispatch' && inputs.fuzz-minutes || '' }}");
    const workflow = try read(a, ".github/workflows/zig.yml");
    // A fuzz dispatch for a package with no fuzz job fails at once, saying why.
    try contains(try job(workflow, "tier"), "inputs.tier == 'fuzz' && inputs.fuzz-matrix == '{\"include\":[]}'");
    try contains(try job(workflow, "toolchain"), "contains(fromJSON('[\"ci\",\"release\",\"nightly\",\"fuzz\"]'), inputs.tier)");
    const gate = try job(workflow, "gate");
    try contains(gate, "inputs.tier == 'fuzz' && inputs.fuzz-matrix ||");
    // A dispatch's own minutes: the job holds GitHub's whole limit and the budget ends it.
    try contains(gate, "timeout-minutes: ${{ inputs.tier == 'fuzz' && inputs.fuzz-minutes != '' && 360 || matrix.job_timeout }}");
    try contains(gate, "PREFLIGHT_FUZZ_MINUTES: ${{ inputs.tier == 'fuzz' && inputs.fuzz-minutes || '' }}");
    // The jobs of the package's own folded into a job reach its gate as JSON, empty for none.
    try contains(gate, "PREFLIGHT_THEN: ${{ matrix.then && toJSON(matrix.then) || '' }}");
    // The store is under the caches a compile apart carries, where its compile built the
    // sessions' builds, else the package's .zig-cache; the compile fuzzes nothing.
    const store = "${{ env.PREFLIGHT_CACHE_ROOT || format('{0}/.zig-cache', matrix.directory || inputs.working-directory) }}/preflight-fuzz/*/";
    try contains(gate, "      - name: Restore the fuzz corpora\n        if: matrix.step == 'ci-fuzz' && matrix.operation != 'compile' && ");
    // The corpora come back before the gate and are saved after it, whatever it found.
    const restore = std.mem.find(u8, gate, "- name: Restore the fuzz corpora\n").?;
    const run = std.mem.find(u8, gate, "run: preflight run").?;
    const save = std.mem.find(u8, gate, "- name: Save the fuzz corpora\n").?;
    try std.testing.expect(restore < run and run < save);
    try contains(gate, try a.print("path: {s}cache/f\n", .{store}));
    try contains(gate, "      - name: Save the fuzz corpora\n        if: always() && " ++ on_main ++ " && matrix.step == 'ci-fuzz' && matrix.operation != 'compile'\n");
    // Every step that keeps what a fuzz run made skips the compile of its builds, which fuzzes
    // nothing: an upload of the campaign's report there found no files and failed relic's
    // hardened-fuzz compile, and the suites that took its caches with it.
    var conditions = std.mem.splitSequence(u8, gate, "\n        if: ");
    _ = conditions.next();
    var fuzz_steps: usize = 0;
    while (conditions.next()) |rest| {
        const condition = rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len];
        if (std.mem.find(u8, condition, "matrix.step == 'hardened-fuzz'") == null and std.mem.find(u8, condition, "matrix.step == 'ci-fuzz'") == null) continue;
        fuzz_steps += 1;
        if (std.mem.find(u8, condition, "matrix.operation != 'compile'") == null) std.debug.print("a fuzz run's step that a compile takes too: {s}\n", .{condition});
        try std.testing.expect(std.mem.find(u8, condition, "matrix.operation != 'compile'") != null);
    }
    try std.testing.expect(fuzz_steps >= 4);
    // Findings, their tapes among them, and the corpora, an input that crashed the fuzzer too.
    try contains(gate, try a.print("            {s}findings\n            {s}cache/f\n", .{ store, store }));
    // The fuzz run proves no tier, and a red gate is never a proof: the proof needs the
    // gate's success and is named for the tier and the exact commit.
    const proof = try job(workflow, "proof");
    try contains(proof, "if: always() && (needs.gate.result == 'success' || needs.gate.result == 'skipped' && needs.compile.result == 'success') && needs.runners.result == 'success' && contains(fromJSON('[\"success\",\"skipped\"]'), needs.compile.result) && contains(fromJSON('[\"success\",\"skipped\"]'), needs.compiled.result) && (needs.compile.result == 'skipped') == (needs.compiled.result == 'skipped') && inputs.tier != 'fuzz'\n");
    try contains(proof, "name: preflight-${{ inputs.tier }}-${{ github.sha }}\n");
}

test "the gate is skipped only where its tier's plan leaves it no job and compiles apart, so a run with neither fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const workflow = try read(a, ".github/workflows/zig.yml");
    // What the writer gives a tier with no job in the gate's phase (`matrix.include`).
    const none = try matrix.include(a, &.{});
    try std.testing.expectEqualStrings("{\"include\":[]}", none);
    const gate = try job(workflow, "gate");
    const compile = try job(workflow, "compile");
    for ([_]matrix.Tier{ .release, .nightly }) |tier| try contains(gate, try a.print("inputs.tier == '{t}' && inputs.{t}-compile-matrix != '' && inputs.{t}-matrix == '{s}'", .{ tier, tier, tier, none }));
    // Else the two run on the same conditions: a gate skipped beside a compile that ran had no job.
    for ([_][]const u8{ gate, compile }) |body| {
        try contains(body, "needs: [toolchain, pinned]\n");
        try contains(body, "needs.pinned.outputs.docs-only != 'true' && ");
    }
}

test "a nightly whose jobs passed is judged by the tests they ran, with the plan's own matrices, before its proof is written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const workflow = try read(a, ".github/workflows/zig.yml");
    const body = try job(workflow, "runners");
    const judge = body[std.mem.find(u8, body, "- name: Every test block ran\n") orelse return error.MissingJudge ..];
    try contains(judge, "        working-directory: ${{ inputs.working-directory }}\n");
    try contains(judge, "PREFLIGHT_GATE_MATRIX: ${{ inputs.nightly-matrix }}\n");
    try contains(judge, "PREFLIGHT_COMPILE_MATRIX: ${{ inputs.nightly-compile-matrix }}\n");
    try contains(judge, "PREFLIGHT_COMPILED_MATRIX: ${{ inputs.nightly-compiled-matrix }}\n");
    try contains(judge, "run: preflight ran \"$RUNNER_TEMP/timings\"\n");
    try contains(body, "          pattern: timings-nightly-*\n          path: ${{ runner.temp }}/timings\n");
    try contains(body, "inputs.tier == 'nightly' && (needs.gate.result == 'success' || needs.gate.result == 'skipped' && needs.compile.result == 'success') && contains(fromJSON('[\"success\",\"skipped\"]'), needs.compiled.result)\n");
    // Each job's timings carry that name, whatever its result.
    try contains(try job(workflow, "gate"), "name: timings-${{ inputs.tier }}-${{ matrix.cache_key }}\n");
    try std.testing.expect(std.mem.find(u8, workflow, "\n  runners:\n").? < std.mem.find(u8, workflow, "\n  proof:\n").?);
}

test "the held git's build is cached by its release, the recipe and the machine, restored before the tools and saved after the tests, only where the job builds it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try read(a, ".github/workflows/zig.yml");
    const key = try a.print("key: preflight-git-${{{{ inputs.held-git }}}}-r{d}-${{{{ runner.os }}}}-${{{{ runner.arch }}}}-", .{heldgit.recipe});
    for ([_][]const u8{ "gate", "master" }) |name| {
        const body = try job(text, name);
        const restore = std.mem.find(u8, body, "- name: Restore the held git") orelse return error.MissingRestore;
        const tools = std.mem.find(u8, body, "id: tools1") orelse return error.MissingSetupAttempt;
        const save = std.mem.find(u8, body, "- name: Save the held git") orelse return error.MissingSave;
        try std.testing.expect(restore < tools and tools < save);
        try std.testing.expectEqual(2, std.mem.count(u8, body, key));
        try std.testing.expect(std.mem.find(u8, body[save..], "steps.held_git.outputs.cache-hit != 'true'") != null);
        // The job's git is found first; the store is restored, built and saved only where the
        // runner's own git is older, so a job that runs the runner's saves nothing and warns of
        // nothing.
        const find = std.mem.find(u8, body, "- name: Find the job's git") orelse return error.MissingFind;
        try std.testing.expect(find < restore);
        try contains(body[find..restore], "--find-git");
        const hold = std.mem.find(u8, body, "- name: Hold the package's git") orelse return error.MissingHold;
        for ([_]usize{ restore, hold, save }) |at| {
            const step = body[at .. std.mem.findPos(u8, body, at + 1, "      - ") orelse body.len];
            try contains(step, "steps.find_git.outputs.build == 'true'");
        }
    }
    const setup = try read(a, ".github/actions/setup/action.yml");
    try contains(setup, "PREFLIGHT_GIT_STORE=${RUNNER_TEMP}/preflight-git");
    try std.testing.expect(std.mem.find(u8, setup, "choco") == null);
}

test "a job that makes a machine's image restores the held git's store and saves what it built there, apart from a runner's own build, with no setup of its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // relic's nightly: its riscv64 and FreeBSD compiles, set up for nothing, built
    // each machine's git in every run (9m41s, 5m50s) and never restored the store.
    const body = try job(try read(a, ".github/workflows/zig.yml"), "gate");
    const step = struct {
        fn of(text: []const u8, name: []const u8) ![]const u8 {
            const at = std.mem.find(u8, text, name) orelse return error.MissingStep;
            return text[at .. std.mem.findPos(u8, text, at + 1, "      - ") orelse text.len];
        }
    }.of;
    const restore = try step(body, "- name: Restore the held git");
    const save = try step(body, "- name: Save the held git");
    for ([_][]const u8{ restore, save }) |cache| {
        // Not behind the setup: a compile sets up nothing and still makes the image.
        try contains(cache, "(matrix.setup && steps.find_git.outputs.build == 'true' || matrix.guest_git");
        try contains(cache, "-${{ matrix.machine }}${{ matrix.guest_git && '-guest' || '' }}\n");
    }
    // Saved only where the store was restored, so a job that failed first warns of no path.
    try contains(save, "matrix.guest_git && steps.held_git.outcome == 'success'");
    // The runner's own build is still the setup's alone: the image's is the build's.
    const hold = try step(body, "- name: Hold the package's git");
    try std.testing.expect(std.mem.find(u8, hold, "guest_git") == null);
}

test "every step of a job set up has the job's deadline whole: the setup writes its start and its limit, the job's own, and no step sets either" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // preflight refuses a start without a limit (`watchdog.jobDeadline`), and any step may run
    // it: the release source checks' API docs ran with the start alone.
    const setup = try read(a, ".github/actions/setup/action.yml");
    try contains(setup, "  job-timeout:\n");
    try contains(setup[std.mem.find(u8, setup, "  job-timeout:\n").?..], "    required: true\n");
    try contains(setup, "|| echo \"PREFLIGHT_STARTED=$(date +%s)\" >> \"$GITHUB_ENV\"\n");
    try contains(setup, "        echo \"PREFLIGHT_JOB_TIMEOUT=$JOB_TIMEOUT\" >> \"$GITHUB_ENV\"\n");
    try contains(setup, "        JOB_TIMEOUT: ${{ inputs.job-timeout }}\n");
    const workflow = try read(a, ".github/workflows/zig.yml");
    try std.testing.expect(std.mem.find(u8, workflow, "PREFLIGHT_JOB_TIMEOUT") == null);
    try std.testing.expect(std.mem.find(u8, workflow, "PREFLIGHT_STARTED") == null);
    const limit = struct {
        fn of(body: []const u8) ![]const u8 {
            const key = "\n    timeout-minutes: ";
            const at = (std.mem.find(u8, body, key) orelse return error.TestExpectedTimeout) + key.len;
            return body[at .. std.mem.findScalarPos(u8, body, at, '\n') orelse body.len];
        }
    }.of;
    // Each job that sets up gives it its own limit; the compile and compiled jobs of a suite
    // compiled apart take the gate's steps, so the gate's limit.
    const gate = try job(workflow, "gate");
    for ([_][]const u8{ "gate", "master" }) |name| {
        const body = try job(workflow, name);
        try contains(body, try std.mem.concat(a, u8, &.{ "\n          job-timeout: ", try limit(body), "\n" }));
    }
    for ([_][]const u8{ "compile", "compiled" }) |name| {
        const body = try job(workflow, name);
        try contains(body, "    steps: *gate-steps\n");
        try std.testing.expectEqualStrings(try limit(gate), try limit(body));
    }
}

test "the setup restores the package, product, compile and tool caches, and the gate saves them after its run whatever its outcome, under the same paths and keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const setup = try read(a, ".github/actions/setup/action.yml");
    const save = try read(a, ".github/actions/save/action.yml");
    // The setup only restores: actions/cache's own save runs only where the job passed, so a
    // job that ran out of its minutes cold never warmed the next run.
    try std.testing.expect(std.mem.find(u8, setup, "uses: actions/cache@") == null);
    try std.testing.expectEqual(4, std.mem.count(u8, setup, "uses: actions/cache/restore@"));
    try std.testing.expectEqual(4, std.mem.count(u8, save, "uses: actions/cache/save@"));
    // A cache's version is made from its paths: each is saved under the paths it is restored from.
    for ([_][]const u8{
        "        path: ${{ env.ZIG_GLOBAL_CACHE_DIR }}/p\n",
        "        path: |\n          ${{ env.ZIG_GLOBAL_CACHE_DIR }}/o\n          ${{ env.ZIG_GLOBAL_CACHE_DIR }}/h\n          ${{ env.ZIG_GLOBAL_CACHE_DIR }}/z\n          ${{ env.ZIG_GLOBAL_CACHE_DIR }}/b\n",
        "        path: ${{ runner.temp }}/preflight-tools\n",
        "        path: |\n          ${{ env.ZIG_LOCAL_CACHE_DIR }}/o\n          ${{ env.ZIG_LOCAL_CACHE_DIR }}/h\n          ${{ env.ZIG_LOCAL_CACHE_DIR }}/z\n          ${{ env.ZIG_LOCAL_CACHE_DIR }}/c\n",
    }) |path| {
        try contains(setup, path);
        try contains(save, path);
    }
    // Each is saved under the key the setup restored it by, unless it came back under that
    // key whole, and only where the job made it, which spares a warning for each that is not.
    for ([_][]const u8{ "packages", "products", "tools" }) |name| {
        try contains(setup, try a.print("  {s}-key:\n", .{name}));
        try contains(setup, try a.print("  {s}-hit:\n", .{name}));
        try contains(save, try a.print("        key: ${{{{ inputs.{s}-key }}}}\n", .{name}));
        try contains(save, try a.print("      if: always() && inputs.{s}-hit != 'true' && inputs.{s}-key != '' && steps.made.outputs.{s} == 'true'\n", .{ name, name, name }));
    }
    try contains(setup, "    value: ${{ steps.products.outputs.cache-primary-key }}\n");
    // The packages are one entry for every kind of job on a system, falling back to an earlier
    // pin's, pruned to what the dependency tree names by the fetch, which is given the key a
    // fallback restored them under.
    try contains(setup, "        key: zig-packages-${{ inputs.machine != '' && format('{0}-', inputs.machine) || '' }}${{ runner.os }}-${{ inputs.zig-version == 'master' && 'master' || 'release' }}-${{ hashFiles('**/build.zig.zon') }}\n        restore-keys: |\n          zig-packages-${{ inputs.machine != '' && format('{0}-', inputs.machine) || '' }}${{ runner.os }}-${{ inputs.zig-version == 'master' && 'master' || 'release' }}-\n          zig-packages-${{ runner.os }}-${{ inputs.zig-version == 'master' && 'master' || 'release' }}-\n");
    try contains(setup, "        PREFLIGHT_PACKAGES_RESTORED: ${{ steps.packages.outputs.cache-hit != 'true' && steps.packages.outputs.cache-matched-key || '' }}\n");
    // The fetch knows the job's step, which may hold the lint and so every build the lint configures.
    try contains(setup, "        STEP: ${{ inputs.step }}\n        BUILD_ARGS: ${{ inputs.build-args }}\n");
    // What Zig builds for itself and the package's compile are each kind of job's own, weekly,
    // each machine's, falling back to another machine of the runner's kind: a suite builds for
    // the kind's CPU.
    try contains(setup, "        key: zig-products-${{ runner.os }}-${{ runner.arch }}-${{ inputs.zig-version }}-${{ inputs.build-key }}-${{ steps.global.outputs.week }}-${{ steps.maker.outputs.native }}\n        restore-keys: |\n          zig-products-${{ runner.os }}-${{ runner.arch }}-${{ inputs.zig-version }}-${{ inputs.build-key }}-\n");
    try contains(setup, "        key: zig-compiled-${{ runner.os }}-${{ runner.arch }}-${{ inputs.zig-version }}-${{ inputs.build-key }}-${{ inputs.compile-key }}-${{ steps.global.outputs.week }}-${{ steps.maker.outputs.native }}\n        restore-keys: |\n          zig-compiled-${{ runner.os }}-${{ runner.arch }}-${{ inputs.zig-version }}-${{ inputs.build-key }}-${{ inputs.compile-key }}-\n");
    try contains(setup, "  compiled-key:\n");
    try contains(setup, "  compiled-hit:\n");
    // Whether the setup came cold, for its time (`times.Ran.setup_cache`): its Maker compiled
    // there, and none of the caches it restores back under any key.
    for ([_][]const u8{ "packages", "products", "compiled", "tools" }) |name| try contains(setup, try a.print("steps.{s}.outputs.cache-matched-key == '' && ", .{name}));
    try contains(setup, "steps.maker.outputs.compiled == 'true' && ");
    try contains(try read(a, ".github/workflows/zig.yml"), "          PREFLIGHT_SETUP_CACHE: ${{ steps.setup.outputs.setup-cache }}\n");
    // The compile cache is bounded before its save (`preflight save --compiled`, caches.zig's
    // tests), and only where it did not come back under its own key.
    try contains(save, "        COMPILED: ${{ inputs.compiled-hit != 'true' && inputs.compiled-key || '' }}\n");
    try contains(save, "          preflight save --compiled \"$COMPILED\"\n");
    try contains(save, "      if: always() && steps.made.outputs.compiled == 'true'\n");
    try contains(save, "        key: ${{ inputs.compiled-key }}\n");
    const text = try read(a, ".github/workflows/zig.yml");
    for ([_][]const u8{ "gate", "master" }) |name| {
        const body = try job(text, name);
        const run = std.mem.find(u8, body, "        id: suite\n") orelse return error.MissingRun;
        // A macOS suite's job that took its compile restored none of the caches, and saves none.
        const taken: []const u8 = if (std.mem.eql(u8, name, "gate")) " && (matrix.operation == 'compile' || !matrix.compiled)" else "";
        const step = std.mem.find(u8, body, try std.mem.concat(a, u8, &.{ "      - name: Save the caches\n        if: always() && " ++ on_main ++ " && steps.setup.outcome == 'success'", taken, "\n        uses: ./.preflight/.github/actions/save\n        timeout-minutes: 2\n" })) orelse return error.MissingSave;
        try std.testing.expect(run < step);
        for ([_][]const u8{ "packages", "products", "compiled", "tools" }) |cache| {
            try contains(body[step..], try a.print("          {s}-key: ${{{{ steps.setup.outputs.{s}-key }}}}\n", .{ cache, cache }));
            try contains(body[step..], try a.print("          {s}-hit: ${{{{ steps.setup.outputs.{s}-hit }}}}\n", .{ cache, cache }));
        }
    }
}

test "only a run on main saves a cache: every save in the shared workflow and the Maker's action is the default branch's alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The test machine's packages, the held git and the caches in the gate and the master job, and
    // the fuzz corpora; Zig's Maker.
    const sources = [_]struct { path: []const u8, indent: []const u8, saves: usize }{
        .{ .path = ".github/workflows/zig.yml", .indent = "      ", .saves = 6 },
        .{ .path = ".github/actions/maker/action.yml", .indent = "    ", .saves = 1 },
    };
    for (sources) |source| {
        const text = try read(a, source.path);
        const name = try a.print("{s}- name: ", .{source.indent});
        // Whatever the gate's outcome, or, of the machine's packages, once the machine is ready.
        const always = try a.print("{s}  if: always() && {s} && ", .{ source.indent, on_main });
        const passing = try a.print("{s}  if: {s} && ", .{ source.indent, on_main });
        var saves: usize = 0;
        var at: usize = 0;
        while (std.mem.findPos(u8, text, at, name)) |start| {
            const end = std.mem.findPos(u8, text, start + 1, name) orelse text.len;
            at = start + 1;
            const step = text[start..end];
            const saving = std.mem.find(u8, step, "uses: actions/cache/save@") != null or std.mem.find(u8, step, "uses: ./.preflight/.github/actions/save\n") != null;
            if (!saving) continue;
            saves += 1;
            if (std.mem.find(u8, step, passing) == null) try contains(step, always);
        }
        try std.testing.expectEqual(source.saves, saves);
    }
}

test "the tools are keyed by the package's ci directory alone, and no earlier set is restored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const setup = try read(arena.allocator(), ".github/actions/setup/action.yml");
    const line = "        key: preflight-tools-${{ runner.os }}-${{ runner.arch }}-${{ inputs.zig-version }}-${{ hashFiles(format('{0}/ci/**', inputs.working-directory)) }}\n";
    const key = std.mem.find(u8, setup, line) orelse return error.MissingToolsKey;
    try std.testing.expectEqual(1, std.mem.count(u8, setup, "key: preflight-tools-"));
    const next = std.mem.findPos(u8, setup, key, "    - name: ") orelse setup.len;
    try std.testing.expect(std.mem.find(u8, setup[key..next], "restore-keys") == null);
}

test "every job takes Zig's Maker for its own machine before its first zig build: kept by the machine, else the toolchain's when compiled on the same machine, else compiled in the job and kept on main; no job waits on another for it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zig = try read(a, ".github/workflows/zig.yml");
    const setup = try read(a, ".github/actions/setup/action.yml");
    const action = try read(a, ".github/actions/maker/action.yml");
    // No maker job: a Maker compiled on one machine is of no use on another of the run's CPU
    // models, and every job waited for the maker matrix, its macOS leg queued for its runner
    // (the gate began at 14.2 of 19.7 minutes).
    try std.testing.expectError(error.MissingJob, job(zig, "maker"));
    // The Maker is compiled where it runs: preflight's own release run, the one members' pins
    // name, compiles one on each runner kind and publishes it (the toolchain jobs cross-build on
    // Linux, which can make none for macOS or ARM), and no job needs that
    // one.
    const makers = try job(zig, "makers");
    try contains(makers, "    if: github.repository == 'pedronaugusto/preflight' && inputs.tier == 'release'\n");
    try contains(makers, "        runner: ${{ fromJSON(inputs.release-runners) }}\n");
    try contains(makers, "    runs-on: ${{ startsWith(matrix.runner, 'linux-arm') && 'ubuntu-24.04-arm' || startsWith(matrix.runner, 'macos-intel') && 'macos-26-intel' || startsWith(matrix.runner, 'macos') && 'macos-latest' || startsWith(matrix.runner, 'windows-arm') && 'windows-11-arm' || startsWith(matrix.runner, 'windows') && 'windows-latest' || 'ubuntu-latest' }}\n");
    try contains(makers, "        run: preflight maker carry --into \"$RUNNER_TEMP/zig-maker-carried\"\n");
    // The first under the runner kind's name, which the toolchain carries; the x86_64 Linux
    // copies beside it under `-copy-<n>` (heldtoolchain_test: the six a member keeps by machine).
    try contains(makers, "          name: zig-maker-${{ inputs.preflight-ref }}-${{ matrix.runner }}${{ matrix.copy != 1 && format('-copy-{0}', matrix.copy) || '' }}\n          path: ${{ runner.temp }}/zig-maker-packed/toolchain.tar\n          retention-days: 90\n");
    try std.testing.expect(std.mem.find(u8, zig, "needs: [toolchain, makers") == null and std.mem.find(u8, zig, "makers]") == null);
    // A member's toolchain job joins the published one to the toolchain, before it keeps and
    // packs it, and leaves the toolchain as it is where none is published.
    const toolchain_action = try read(a, ".github/actions/toolchain/action.yml");
    const joined = std.mem.find(u8, toolchain_action, "      run: zig run .preflight/src/published_fetch.zig -- \"$NAME\" \"$COMMIT\" .preflight-bin --keep\n") orelse return error.MissingMakerFetch;
    try contains(toolchain_action, "        NAME: zig-maker-${{ inputs.preflight-ref }}-${{ inputs.runner }}\n        COMMIT: ${{ inputs.preflight-ref }}\n");
    try contains(toolchain_action, "      if: hashFiles('.preflight-bin/*/zig-maker.machine') == ''\n");
    try std.testing.expect(joined < (std.mem.find(u8, toolchain_action, "    - name: Keep the toolchain for the next run of this commit and runner\n") orelse return error.MissingKeep));
    try std.testing.expect(joined < (std.mem.find(u8, toolchain_action, "    - name: Pack the toolchain for the run's jobs\n") orelse return error.MissingPack));
    // No gate job takes a Maker from its run: the setup has no `maker` input.
    try std.testing.expect(std.mem.find(u8, zig, "          maker: zig-maker") == null);
    try std.testing.expect(std.mem.find(u8, action, "artifact") == null);
    try contains(try job(zig, "gate"), "    needs: [toolchain, pinned]\n");
    try contains(try job(zig, "compile"), "    needs: [toolchain, pinned]\n");
    try contains(try job(zig, "compiled"), "    needs: [toolchain, pinned, compile]\n");
    // Every job's setup takes the Maker one way, the maker action, whose every step is
    // preflight's (`preflight maker`, checks/maker.zig).
    try contains(setup, "    - uses: ./.preflight/.github/actions/maker\n      id: maker\n      if: inputs.replay != 'true'\n      with:\n        zig-version: ${{ inputs.zig-version }}\n        toolchain: ${{ inputs.toolchain }}\n");
    try contains(action, "          preflight maker machine\n");
    try contains(action, "      run: preflight maker take --dir .preflight-maker/zig-maker\n");
    try contains(action, "      run: preflight maker compile --dir .preflight-maker/zig-maker\n");
    try contains(setup, "      run: preflight maker place --dir .preflight-maker/zig-maker --into \"$ZIG_GLOBAL_CACHE_DIR\"\n");
    // No shell names the machine or moves the Maker: Zig's account of the machine written into
    // a Git Bash pipe on Windows failed (WriteFailed), and an artifact's own archive keeps no
    // mode.
    for ([_][]const u8{ "zig targets", "cksum", "awk ", "tar -", "cp -R", "chmod" }) |shell| try std.testing.expect(std.mem.find(u8, action, shell) == null);
    for ([_][]const u8{ zig, setup }) |text| try std.testing.expect(std.mem.find(u8, text, "zig targets") == null);
    // The machine's own Maker first, kept by Zig's account of the machine; else the one the
    // toolchain carries, compiled where it was built (a macOS shard that
    // compiled its own ran out of its 7 minutes); else compiled in the job; and kept on main for
    // the next run's jobs on that machine.
    const key = "        key: zig-maker-${{ runner.os }}-${{ runner.arch }}-${{ inputs.zig-version }}-${{ steps.native.outputs.native }}\n";
    const restored = std.mem.find(u8, action, "      uses: actions/cache/restore@") orelse return error.MissingRestore;
    const taken = std.mem.find(u8, action, "    - name: Take the Maker the toolchain carries, when compiled on this machine\n") orelse return error.MissingTake;
    const compiled = std.mem.find(u8, action, "    - name: Compile Zig's Maker for this machine\n") orelse return error.MissingCompile;
    const kept = std.mem.find(u8, action, "      uses: actions/cache/save@") orelse return error.MissingSave;
    try std.testing.expect(restored < taken and taken < compiled and compiled < kept);
    try contains(action, "      if: inputs.zig-version != 'master' && steps.cache.outputs.cache-hit != 'true' && inputs.toolchain != ''\n      shell: bash\n      run: preflight maker take");
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, action, key));
    try contains(action, "      if: inputs.zig-version != 'master' && steps.cache.outputs.cache-hit != 'true' && steps.take.outputs.taken != 'true'\n      shell: bash\n      run: preflight maker compile");
    try contains(action, "      if: always() && " ++ on_main ++ " && (steps.take.outputs.taken == 'true' || steps.compile.outcome == 'success')\n");
    // A failed compile fails its own suites (their unpack's count), not every suite of the run:
    // relic's nightly skipped every suite job for its hardened-fuzz compile's red.
    try contains(try job(zig, "compiled"), "    if: always() && contains(fromJSON('[\"success\",\"failure\"]'), needs.compile.result)\n");
    // The Maker is found before the caches it keys and placed in Zig's global cache before the
    // fetch, the first `zig build`.
    const found = std.mem.find(u8, setup, "    - uses: ./.preflight/.github/actions/maker\n").?;
    try std.testing.expect(found < (std.mem.find(u8, setup, "    - name: Restore what Zig builds for itself\n") orelse return error.MissingProducts));
    const put = std.mem.find(u8, setup, "    - name: Put Zig's Maker in its global cache\n") orelse return error.MissingMaker;
    try std.testing.expect(put < (std.mem.find(u8, setup, "    - name: Fetch what the job's build asks for, with retries\n") orelse return error.MissingFetch));
    // Zig's caches are keyed on the same account of the machine, not on the CPU's name.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, setup, "${{ steps.maker.outputs.native }}"));
    try std.testing.expect(std.mem.find(u8, setup, "outputs.cpu }}") == null);
}

test "a suite job that replays its compile's runs starts no Zig build: no Maker, fetch, configure or cache report, its replay in every later step's environment, and the compile records for it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const setup = try read(a, ".github/actions/setup/action.yml");
    const zig = try read(a, ".github/workflows/zig.yml");
    // relic's Windows shard 2/3: the maker action compiled Zig's Maker for
    // 107 s on a CPU the run's Maker was not built for, and the build met its watchdog.
    for ([_][]const u8{
        "    - uses: ./.preflight/.github/actions/maker\n      id: maker\n",
        "    - name: Put Zig's Maker in its global cache\n",
        "    - name: Fetch what the job's build asks for, with retries\n",
        "    - name: Record cache hits\n",
    }) |step| {
        const at = std.mem.find(u8, setup, step) orelse return error.MissingStep;
        const end = std.mem.findPos(u8, setup, at + step.len, "\n    - ") orelse setup.len;
        if (std.mem.find(u8, setup[at..end], "inputs.replay != 'true'") == null) std.debug.print("a replaying job runs {s}", .{step});
        try std.testing.expect(std.mem.find(u8, setup[at..end], "inputs.replay != 'true'") != null);
    }
    try contains(setup, "        if [ \"$REPLAY\" = true ]; then echo \"PREFLIGHT_REPLAY=true\" >> \"$GITHUB_ENV\"; fi\n");
    try contains(setup, "        REPLAY: ${{ inputs.replay }}\n");
    try contains(zig, "          replay: ${{ matrix.replay == true }}\n");
    try contains(zig, "          PREFLIGHT_RECORD: ${{ matrix.records == true }}\n");
    try contains(zig, "          PREFLIGHT_RECORD_SUITE: ${{ matrix.record_suite }}\n");
}

test "the compile cache is keyed on the planner's compile key, which every gate job passes; the master leg's build key names its one set of arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const setup = try read(a, ".github/actions/setup/action.yml");
    const zig = try read(a, ".github/workflows/zig.yml");
    try contains(setup, "  compile-key:\n");
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, setup, "-${{ inputs.build-key }}-${{ inputs.compile-key }}-"));
    try contains(zig, "          build-key: ${{ matrix.step }}\n          compile-key: ${{ matrix.compile_key }}\n");
    // The one setup the planner does not plan passes no compile key, and its build key is its own.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, zig, "          compile-key: "));
    try contains(try job(zig, "master"), "          build-key: master-linux-debug\n");
    // And the step it runs, whose builds the fetch asks for (`preflight fetch`).
    try contains(zig, "          build-args: ${{ matrix.args }}\n          step: ${{ matrix.step }}\n");
    try contains(try job(zig, "master"), "          step: ci\n");
}

test "the shared workflow and its actions hand every decision to preflight or a `zig run` program: no shell text tool, hash, archiver or chmod in them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zig = try read(a, ".github/workflows/zig.yml");
    const pack = std.mem.find(u8, zig, "      - name: Pack what the compile made\n") orelse return error.MissingPack;
    const pack_end = std.mem.findPos(u8, zig, pack + 1, "      - ") orelse zig.len;
    for ([_][]const u8{ ".github/actions/setup/action.yml", ".github/actions/save/action.yml", ".github/actions/maker/action.yml", ".github/actions/toolchain/action.yml", ".github/actions/prebuilt/action.yml", ".github/workflows/zig.yml" }) |path| {
        const text = try read(a, path);
        if (try shellTool(text)) |found| {
            std.debug.print("{s} runs `{s}`: preflight answers it\n", .{ path, found });
            return error.ShellInAction;
        }
    }
    // The check finds one: the shell the setup ran before.
    try std.testing.expectEqualStrings("cksum", (try shellTool("      run: |\n        # the build arguments\n        echo \"args=$(printf %s \"$BUILD_ARGS\" | cksum | cut -d' ' -f1)\"\n")).?);
    try contains(zig[pack..pack_end], "        run: preflight compiled pack --root \"$PREFLIGHT_CACHE_ROOT\" --out \"$RUNNER_TEMP/${{ matrix.compiled }}.tar\"\n");
    try contains(try read(a, ".github/actions/setup/action.yml"), "      run: preflight compiled unpack --from \"$RUNNER_TEMP/compiled\" --root \"$PREFLIGHT_CACHE_ROOT\" ${COUNT:+--count \"$COUNT\"}\n");
    try contains(try read(a, ".github/actions/setup/action.yml"), "        COUNT: ${{ inputs.compiled-count }}\n");
    try contains(zig, "          compiled-count: ${{ matrix.operation != 'compile' && matrix.compiles || '' }}\n");
}

test "every job takes the toolchain as its tar through the prebuilt action, Zig and preflight's program there before it, and runs the checks from the path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zig = try read(a, ".github/workflows/zig.yml");
    const prebuilt = try read(a, ".github/actions/prebuilt/action.yml");
    try contains(prebuilt, "      run: zig run .preflight/src/carry.zig -- unpack \"$RUNNER_TEMP/toolchain-carried/toolchain.tar\" .preflight-bin --path\n");
    try contains(try read(a, ".github/actions/toolchain/action.yml"), "      run: zig run .preflight/src/carry.zig -- pack .preflight-bin \"$RUNNER_TEMP/toolchain-carried/toolchain.tar\"\n");
    try contains(try job(zig, "toolchain"), "          path: ${{ runner.temp }}/toolchain-carried/toolchain.tar\n");
    // No job downloads the toolchain but through the action, nor names a program by its place.
    try std.testing.expect(std.mem.find(u8, zig, "actions/download-artifact@d3f86a106a0bac45b974a628896c90dbdf5c8093 # v4.3.0\n        with:\n          name: toolchain-") == null);
    try std.testing.expect(std.mem.find(u8, zig, ".preflight-bin/linux/") == null);
    // Each job that takes it has Zig, and preflight's program, before it.
    const pages = try read(a, ".github/workflows/pages.yml");
    for ([_][]const u8{ "pinned", "master", "pages", "runners" }) |name| {
        const body = try job(if (std.mem.eql(u8, name, "pages")) pages else zig, name);
        const at = std.mem.find(u8, body, "      - uses: ./.preflight/.github/actions/prebuilt\n") orelse {
            std.debug.print("{s} takes no toolchain through the prebuilt action\n", .{name});
            return error.MissingPrebuilt;
        };
        try std.testing.expect((std.mem.find(u8, body, "uses: mlugg/setup-zig@") orelse at) < at);
        try std.testing.expect((std.mem.find(u8, body, "          path: .preflight\n") orelse at) < at);
    }
    // The check finds the old way: a download of the toolchain, then a chmod.
    try std.testing.expectEqualStrings("chmod", (try shellTool("      - name: Allow the checks to run\n        run: chmod +x .preflight-bin/linux/*\n")).?);
    try std.testing.expectEqualStrings("unzip", (try shellTool("        if [ -n \"$id\" ] && gh api x > t.zip && unzip -q -o t.zip -d .preflight-bin; then\n")).?);
}

/// Each Zig `text`, a workflow or an action, installs: three tries, each with a limit of its own,
/// the second and third only after the one before failed, the first two continuing. A step that
/// installs Zig any other way is refused; the count is the installs'.
fn zigInstalls(a: std.mem.Allocator, text: []const u8) !usize {
    var installs: usize = 0;
    var tried: usize = 0;
    var ident: []const u8 = "";
    var version: []const u8 = "";
    var steps = std.mem.splitSequence(u8, text, " - ");
    _ = steps.next();
    while (steps.next()) |step| {
        if (std.mem.find(u8, step, "mlugg/setup-zig@") == null) {
            if (tried != 0) return error.MissingTry;
            continue;
        }
        const id = try valueOf(step, "\n        id: ");
        const limit = std.fmt.parseInt(usize, try valueOf(step, "\n        timeout-minutes: "), 10) catch return error.UnboundedInstall;
        const continued = std.mem.find(u8, step, "\n        continue-on-error: true\n") != null;
        tried += 1;
        if (tried == 1) {
            if (!std.mem.endsWith(u8, id, "1")) return error.MissingTry;
            ident = id[0 .. id.len - 1];
            version = try valueOf(step, "\n          version: ");
        }
        if (!std.mem.eql(u8, id, try a.print("{s}{d}", .{ ident, tried }))) return error.MissingTry;
        if (!std.mem.eql(u8, version, try valueOf(step, "\n          version: "))) return error.AnotherZig;
        if (tried > 1 and !std.mem.eql(u8, try valueOf(step, "\n        if: "), try a.print("${{{{ !cancelled() && steps.{s}{d}.outcome == 'failure' }}}}", .{ ident, tried - 1 }))) return error.UnguardedTry;
        // Normal installs end within 40 s on every runner, a cold one included.
        if (limit != @as(usize, if (tried < 3) 1 else 2)) return error.UnboundedInstall;
        if (tried < 3 and !continued) return error.UnguardedTry;
        if (tried == 3) {
            tried = 0;
            installs += 1;
        }
    }
    return if (tried == 0) installs else error.MissingTry;
}

/// What follows `key` on its line of `step`.
fn valueOf(step: []const u8, key: []const u8) ![]const u8 {
    const at = (std.mem.find(u8, step, key) orelse return error.UnboundedInstall) + key.len;
    return step[at .. std.mem.findScalarPos(u8, step, at, '\n') orelse step.len];
}

test "every job installs Zig in three bounded tries before an action of preflight's that runs it, and no action installs it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const workflow = try read(a, ".github/workflows/zig.yml");
    // toolchain, makers, pinned, gate and runners install one each; master the hosted jobs' Zig
    // and Zig master. The compile and compiled jobs take the gate's steps. pages.yml's one job
    // installs its own.
    try std.testing.expectEqual(7, try zigInstalls(a, workflow));
    const pages = try read(a, ".github/workflows/pages.yml");
    try std.testing.expectEqual(1, try zigInstalls(a, pages));
    for ([_][]const u8{ "toolchain", "makers", "pinned", "gate", "master", "pages", "runners" }) |name| {
        const body = try job(if (std.mem.eql(u8, name, "pages")) pages else workflow, name);
        try std.testing.expectEqual(@as(usize, if (std.mem.eql(u8, name, "master")) 2 else 1), try zigInstalls(a, body));
        const installed = std.mem.findLast(u8, body, "        id: zig3\n") orelse return error.MissingZig;
        for ([_][]const u8{ "toolchain", "setup", "prebuilt", "maker" }) |action| {
            if (std.mem.find(u8, body, try a.print("uses: ./.preflight/.github/actions/{s}\n", .{action}))) |at| try std.testing.expect(installed < at);
        }
    }
    const master = try job(workflow, "master");
    try std.testing.expect((std.mem.find(u8, master, "        id: master3\n") orelse return error.MissingZig) < (std.mem.find(u8, master, "        id: setup\n") orelse return error.MissingSetup));
    // An action's step can have no limit, so none installs Zig.
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, ".github/actions", .{ .iterate = true });
    defer dir.close(std.testing.io);
    var entries = dir.iterate();
    var actions_read: usize = 0;
    while (try entries.next(std.testing.io)) |entry| {
        const text = try read(a, try std.Io.Dir.path.join(a, &.{ ".github/actions", entry.name, "action.yml" }));
        try std.testing.expect(std.mem.find(u8, text, "mlugg/setup-zig@") == null);
        actions_read += 1;
    }
    try std.testing.expect(actions_read >= 5);
    // The check refuses each way an install loses its bound.
    const one = "    steps:\n      - uses: mlugg/setup-zig@x\n        with:\n          version: 1\n";
    try std.testing.expectError(error.UnboundedInstall, zigInstalls(a, one));
    const replaced = struct {
        fn replaced(gpa: std.mem.Allocator, text: []const u8, from: []const u8, to: []const u8) ![]const u8 {
            const at = std.mem.find(u8, text, from) orelse return error.MissingText;
            return std.mem.concat(gpa, u8, &.{ text[0..at], to, text[at + from.len ..] });
        }
    }.replaced;
    const body = try job(workflow, "pinned");
    try std.testing.expectError(error.UnboundedInstall, zigInstalls(a, try replaced(a, body, "        timeout-minutes: 1\n", "")));
    try std.testing.expectError(error.UnguardedTry, zigInstalls(a, try replaced(a, body, "        continue-on-error: true\n", "")));
    try std.testing.expectError(error.UnguardedTry, zigInstalls(a, try replaced(a, body, "steps.zig1.outcome == 'failure'", "steps.zig1.outcome == 'success'")));
    try std.testing.expectError(error.MissingTry, zigInstalls(a, try replaced(a, body, "        id: zig2\n", "        id: zig3\n")));
}

test "a ci run dispatched on main runs the whole gate: only a branch other than main filters its paths against main" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const zig = try read(arena.allocator(), ".github/workflows/zig.yml");
    const off_main = "github.ref != format('refs/heads/{0}', github.event.repository.default_branch)";
    const filter = std.mem.find(u8, zig, "      - name: Filter paths and check documentation when it is the only change\n") orelse return error.MissingFilter;
    const end = std.mem.findPos(u8, zig, filter + 1, "      - ") orelse zig.len;
    try contains(zig[filter..end], "        if: github.event_name == 'workflow_dispatch' && inputs.tier == 'ci' && " ++ off_main ++ "\n");
    // The Zig the filter's documentation check runs: the job's, which unpacked its checks first.
    const pinned = try job(zig, "pinned");
    const zig_at = std.mem.find(u8, pinned, "        uses: mlugg/setup-zig@d1434d08867e3ee9daa34448df10607b98908d29 # v2.2.1\n") orelse return error.MissingZig;
    try std.testing.expect(zig_at < (std.mem.find(u8, pinned, "      - name: Filter paths and check documentation when it is the only change\n") orelse return error.MissingFilter));
    // A filter that did not run says nothing of documentation: the gate runs.
    try contains(zig, "    if: needs.pinned.outputs.docs-only != 'true' && ");
}

test "each job of the gate names its token's permissions, and none writes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const workflow = try read(a, ".github/workflows/zig.yml");
    try contains(workflow, "\npermissions: {}\njobs:\n");
    for ([_][]const u8{ "tier", "toolchain", "makers", "pinned", "gate", "master", "proof", "runners" }) |name| try contains(try job(workflow, name), "\n    permissions:");
    try std.testing.expectEqual(0, std.mem.count(u8, workflow, "contents: write"));
    // The heavy legs' Zig master is the nightly tier's.
    try contains(try job(workflow, "master"), "if: inputs.tier == 'nightly'");
}

/// The first shell text tool, hash, archiver or machine probe a line of `text` runs, its
/// comments and descriptions aside: a word of a command, not of prose.
fn shellTool(text: []const u8) !?[]const u8 {
    const tools = [_][]const u8{ "tar", "cksum", "awk", "grep", "sed", "cut", "wc", "du", "find", "tr", "ls", "cp", "rm", "chmod", "lscpu", "sysctl", "unzip", "jq", "apt-get", "apt-cache", "udevadm", "tee" };
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " ");
        if (std.mem.startsWith(u8, trimmed, "#") or std.mem.startsWith(u8, trimmed, "description:")) continue;
        if (std.mem.find(u8, trimmed, "zig targets") != null) return "zig targets";
        if (std.mem.find(u8, trimmed, "/proc/cpuinfo") != null) return "/proc/cpuinfo";
        var words = std.mem.tokenizeAny(u8, trimmed, " \t|;&()$\"'`");
        while (words.next()) |word| for (tools) |tool| if (std.mem.eql(u8, word, tool)) return tool;
    }
    return null;
}

/// The paths of the `path: |` block of the action step `step`, as the action names each.
fn stepPaths(a: std.mem.Allocator, text: []const u8, step: []const u8) ![]const []const u8 {
    const at = std.mem.find(u8, text, try a.print("    - name: {s}\n", .{step})) orelse return error.MissingStep;
    const block = "        path: |\n";
    const start = (std.mem.findPos(u8, text, at, block) orelse return error.MissingPaths) + block.len;
    var paths: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text[start..], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "          ")) break;
        try paths.append(a, std.mem.trim(u8, line, " "));
    }
    return paths.items;
}

test "a compile cache restored as the setup restores it, with what the setup makes, configures again: the same configuration and a new one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const setup = try read(a, ".github/actions/setup/action.yml");
    const save = try read(a, ".github/actions/save/action.yml");
    const local = "${{ env.ZIG_LOCAL_CACHE_DIR }}/";
    const restored = try stepPaths(a, setup, "Restore the package's compile cache");
    try std.testing.expectEqualDeep(restored, try stepPaths(a, save, "Save the package's compile cache"));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/build.zig", .data = "pub fn build(b: *@import(\"std\").Build) void {\n    _ = b.option(u32, \"n\", \"A configuration of its own for each value\");\n}\n" });
    const here = try tmp.dir.realPathFileAlloc(io, ".", a);
    const inherited = try std.testing.environ.createMap(a);
    var env: std.process.Environ.Map = .init(a);
    for ([_][]const u8{ "PATH", "PATHEXT", "SystemRoot" }) |name| if (inherited.get(name)) |value| try env.put(name, value);
    try env.put("HOME", here);
    try env.put("ZIG_GLOBAL_CACHE_DIR", try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_options").zig_global_cache, a));
    const configure = struct {
        fn run(gpa: std.mem.Allocator, environ: *std.process.Environ.Map, dir: []const u8, cache: []const u8, n: []const u8) !void {
            try environ.put("ZIG_LOCAL_CACHE_DIR", try std.Io.Dir.path.join(gpa, &.{ dir, cache }));
            const ran = try std.process.run(gpa, std.testing.io, .{ .argv = &.{ @import("test_options").zig, "build", try gpa.print("-Dn={s}", .{n}) }, .cwd = .{ .path = try std.Io.Dir.path.join(gpa, &.{ dir, "pkg" }) }, .environ_map = environ });
            if (ran.term != .exited or ran.term.exited != 0) {
                std.debug.print("zig build -Dn={s} with the cache {s}: {s}\n", .{ n, cache, ran.stderr });
                return error.ConfigureFailed;
            }
        }
    }.run;
    // A run that made the cache, as a job before it did.
    try configure(a, &env, here, "made", "1");
    // What a later job's setup restores of it, and what the setup makes before Zig runs.
    var names: std.ArrayList([]const u8) = .empty;
    for (restored) |path| {
        try std.testing.expect(std.mem.startsWith(u8, path, local));
        try names.append(a, path[local.len..]);
    }
    const kept = names.items.len;
    const making = "        mkdir -p \"$ZIG_LOCAL_CACHE_DIR/";
    var at: usize = 0;
    while (std.mem.findPos(u8, setup, at, making)) |found| {
        const end = std.mem.findScalarPos(u8, setup, found + making.len, '"') orelse return error.UnclosedPath;
        try names.append(a, setup[found + making.len .. end]);
        at = end;
    }
    // Every directory Zig keeps in the cache is one of them: one a later Zig adds is restored,
    // or made, by choice.
    var made = try tmp.dir.openDir(io, "made", .{ .iterate = true });
    defer made.close(io);
    var entries = made.iterate();
    while (try entries.next(io)) |entry| {
        for (names.items) |name| {
            if (std.mem.eql(u8, name, entry.name)) break;
        } else {
            std.debug.print("Zig keeps {s} in the package's cache, which the setup neither restores nor makes\n", .{entry.name});
            return error.DirectoryNotRestored;
        }
    }
    try tmp.dir.createDirPath(io, "restored");
    for (names.items, 0..) |name, i| {
        const to = try std.Io.Dir.path.join(a, &.{ "restored", name });
        if (i >= kept) {
            try tmp.dir.createDirPath(io, to);
            continue;
        }
        const from = try std.Io.Dir.path.join(a, &.{ "made", name });
        tmp.dir.access(io, from, .{}) catch continue;
        try std.Io.Dir.rename(tmp.dir, from, tmp.dir, to, io);
    }
    // The configuration the cache holds, then one it does not: the second is written to the
    // cache's scratch directory before it is kept.
    try configure(a, &env, here, "restored", "1");
    try configure(a, &env, here, "restored", "2");
}

test "a job with none of preflight's programs fetches what its first build of preflight asks for before it, and no other file builds preflight first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The toolchain job: the same build, argument for argument, under the same condition.
    const toolchain = try read(a, ".github/actions/toolchain/action.yml");
    // Its summary, which the fetch has no use for, is the one word the two do not share.
    const build = try following(toolchain, "run: zig build --summary all ");
    const fetch = try following(toolchain, "run: zig run .preflight/src/packages_fetch.zig -- -- ");
    try std.testing.expectEqualStrings(build, fetch);
    try std.testing.expect(std.mem.find(u8, toolchain, "packages_fetch.zig --").? < std.mem.find(u8, toolchain, "run: zig build ").?);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, toolchain, "run: zig build "));
    try std.testing.expectEqualStrings(try stepCondition(toolchain, "run: zig build "), try stepCondition(toolchain, "run: zig run .preflight/src/packages_fetch.zig"));
    // Before the first `zig build` of the two, which would compile it, the Maker kept for its
    // machine: asked for where the build is, and placed where that looks for it.
    const restore = std.mem.find(u8, toolchain, "    - name: Restore Zig's Maker kept for that machine\n") orelse return error.TestExpectedFind;
    const placed = std.mem.find(u8, toolchain, "      run: zig run .preflight/src/kept_maker.zig -- place .preflight-maker/zig-maker \"$ZIG_GLOBAL_CACHE_DIR\"\n") orelse return error.TestExpectedFind;
    try std.testing.expectEqualStrings(try stepCondition(toolchain, "run: zig build "), try stepCondition(toolchain, "run: zig run .preflight/src/kept_maker.zig -- machine"));
    try std.testing.expect(std.mem.find(u8, toolchain, "run: zig run .preflight/src/kept_maker.zig -- machine").? < restore);
    try std.testing.expect(restore < placed and placed < std.mem.find(u8, toolchain, "packages_fetch.zig --").?);
    // Bounded by the job's limit, which the workflow states once to GitHub and once to it.
    const workflow = try read(a, ".github/workflows/zig.yml");
    const building = try job(workflow, "toolchain");
    try contains(toolchain, "        PREFLIGHT_JOB_TIMEOUT: ${{ inputs.job-timeout }}\n      run: zig run .preflight/src/packages_fetch.zig");
    // The tier's cap, as the planner gives every other job.
    for ([_]matrix.Tier{ .release, .nightly, .fuzz }) |tier| try std.testing.expectEqual(matrix.jobMinutes(.release), matrix.jobMinutes(tier));
    const cap = try a.print("${{{{ inputs.tier == 'ci' && {d} || {d} }}}}", .{ matrix.jobMinutes(.ci), matrix.jobMinutes(.release) });
    for ([_][]const u8{ "    timeout-minutes: ", "          job-timeout: " }) |key| try std.testing.expectEqualStrings(cap, try following(building, key));
    // The Zig master job: the maker action, the setup's first step that builds preflight.
    const maker = try read(a, ".github/actions/maker/action.yml");
    const first = std.mem.find(u8, maker, "          zig build --build-file") orelse return error.TestExpectedFind;
    const fetched = std.mem.find(u8, maker, "          zig run \"$GITHUB_WORKSPACE/.preflight/src/packages_fetch.zig\" -- -- --build-file \"$GITHUB_WORKSPACE/.preflight/build.zig\" -Drepo-root=\"$GITHUB_WORKSPACE\"\n") orelse return error.TestExpectedFind;
    try std.testing.expect(fetched < first);
    const setup = try read(a, ".github/actions/setup/action.yml");
    try std.testing.expect((std.mem.find(u8, setup, "PREFLIGHT_JOB_TIMEOUT=$JOB_TIMEOUT") orelse return error.TestExpectedFind) < (std.mem.find(u8, setup, "uses: ./.preflight/.github/actions/maker") orelse return error.TestExpectedFind));
    try std.testing.expect((std.mem.find(u8, setup, "uses: ./.preflight/.github/actions/maker") orelse return error.TestExpectedFind) < (std.mem.find(u8, setup, "          zig build --build-file") orelse return error.TestExpectedFind));
    // The prebuilt action, the one the other jobs take, builds nothing.
    try std.testing.expect(std.mem.find(u8, try read(a, ".github/actions/prebuilt/action.yml"), "zig build") == null);
    // In the workflow only the master job builds preflight, and after its setup.
    const master = try job(workflow, "master");
    try std.testing.expectEqual(std.mem.count(u8, workflow, "run: zig build --build-file"), std.mem.count(u8, master, "run: zig build --build-file"));
    try std.testing.expect((std.mem.find(u8, master, "uses: ./.preflight/.github/actions/setup") orelse return error.TestExpectedFind) < (std.mem.find(u8, master, "run: zig build --build-file") orelse return error.TestExpectedFind));
}

/// What follows `start` on its line.
fn following(text: []const u8, start: []const u8) ![]const u8 {
    const at = (std.mem.find(u8, text, start) orelse return error.TestExpectedFind) + start.len;
    return text[at..][0 .. std.mem.findScalar(u8, text[at..], '\n') orelse (text.len - at)];
}

/// The `if:` of the step whose command starts with `start`.
fn stepCondition(text: []const u8, start: []const u8) ![]const u8 {
    const at = std.mem.find(u8, text, start) orelse return error.TestExpectedFind;
    const opened = std.mem.findLast(u8, text[0..at], "\n    - ") orelse return error.TestExpectedFind;
    return following(text[opened..at], "      if: ");
}

test "the package root the tests are given is resolved: no `..` that a replayed job, with no `.zig-cache/bay`, could not walk" {
    // bay's development build names preflight's root `<checkout>/.zig-cache/bay/../..`, and relic's
    // arm replay, holding no `.zig-cache/bay`, could not open such a path (FileNotFound).
    var parts = std.mem.tokenizeAny(u8, root, "/\\");
    while (parts.next()) |part| try std.testing.expect(!std.mem.eql(u8, part, ".."));
}

test "the pages job checks out the package's manifest by a pattern anchored at the repository's root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = try job(try read(arena.allocator(), ".github/workflows/pages.yml"), "pages");
    const key = "          sparse-checkout: ";
    const start = std.mem.find(u8, body, key) orelse return error.MissingManifestCheckout;
    const end = std.mem.findScalarPos(u8, body, start, '\n') orelse body.len;
    const pattern = body[start + key.len .. end];
    // git reads a non-cone pattern as .gitignore does: `./build.zig.zon`, which the default
    // directory `.` made, names nothing, and the job found no manifest
    // (`preflight pages` failing FileNotFound). The default directory's pattern is the
    // root's manifest, a subdirectory's that directory's, each anchored.
    try contains(pattern, "inputs.working-directory == '.'");
    try contains(pattern, "&& '/build.zig.zon' ||");
    try contains(pattern, "format('/{0}/build.zig.zon', inputs.working-directory)");
    try std.testing.expect(std.mem.find(u8, pattern, "}}/build.zig.zon") == null);
}
