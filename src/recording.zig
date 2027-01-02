//! A suite compiled apart records its runs, so that the suite's jobs run them with no Zig. The
//! planned compile job (`-Dci-compile-only`) builds every compile the tests reach and runs none;
//! each of its suite's jobs then configured the same build, fetched its packages and compiled
//! Zig's Maker for its machine, all to find each compile in the caches it was handed and run.
//! On Windows the Maker alone missed on each CPU kind the runners span (znver3/4/5,
//! emeraldrapids), 90 to 110 s of every shard, and relic's Windows Debug shard 3/3 met its
//! watchdog for it.
//!
//! A run's command line, its directory and its environment are known only as Zig's Maker runs
//! it (Zig 0.17 runs a build's steps in the Maker, from the configuration the build script
//! wrote, so no step of the script's runs code then): an artifact's path is in the cache, and a
//! file a run reads may be one another step generates. So each run of the tests is recorded by
//! a run of preflight's own program that takes the run's arguments as its own, each copied with
//! its kind (`copy`): the Maker resolves them for it as it would for the run, generating what
//! they name, and the program writes the run, resolved, into the compile's caches
//! (`-Dci-recorded`, under the root they are carried at), one file a run, in the order the
//! build would start them. A suite's job unpacks the caches at the same path and replays the
//! runs (`checks/replay.zig`).
//!
//! The runs replay on the machine the tests are built for, which is not always the one that
//! compiles them: a Mac's suite compiles on Linux (`-Dtarget=aarch64-macos`), and a runner of a
//! kind has another CPU than the compile's (`-Dcpu`, the plan's). A program a run names that its
//! build makes for the build's own machine (`b.graph.host`, relic's `ci-setup`) is made again
//! for the tests' target (`Walk.forMachine`), from the same modules, so every run a job replays
//! names a program every runner of its kind runs. Zig 0.17 has no option that moves the build's
//! host, and the configuring machine's is the only one its script sees.
//!
//! Tests for a target no runner is (`-Dci-vm`) run inside a machine the runner boots: their run
//! is the machine's host side (`preflight-vm`), its kernel and image, then the tests' own command
//! line (`vm.zig`'s `Machine.wrap`). They replay on the runner, its system at its baseline CPU;
//! the tests' programs pass as they are, for the machine. The kernel and image are made by runs
//! the tests' run reads, which the compile job runs, as a generator a compile waits for, so a
//! shard boots what the compile made and makes nothing.
//!
//! A run another run waits for that names an output runs in the compile job too, read or not.
//! Any other run that names an output, captures one or reads a snapshot makes what another step
//! takes: no job but one running the whole graph can run it, so the compile refuses it by name,
//! as it does a run that waits on a step that writes outside the caches (an install).
const std = @import("std");
const Run = std.Build.Step.Run;
const Compile = std.Build.Step.Compile;
const Module = std.Build.Module;
const Tool = @import("tool.zig").Tool;
const dealt = @import("dealt.zig");
const compiling = @import("compiling.zig");
const vm = @import("vm.zig");
const configure = @import("configure.zig");

const format = @import("recorded.zig");
const Spec = format.Spec;
const Role = format.Role;
const fileName = format.fileName;

/// The option of the planned compile job naming where its runs are recorded: `preflight run`'s,
/// from the caches' root (`PREFLIGHT_CACHE_ROOT`).
pub const option = "ci-recorded";

/// The option naming the package's setup step, whose runs the compile job records beside the
/// tests' (a suite's job sets up its tools by replaying them).
pub const setup_option = "ci-recorded-setup";

/// Records the runs of `roots` (what a suite's job's `ci-test` runs), under `dir`, by a run of
/// `tool` each that `step` (the compile job's `ci-test`) depends on: those reached through the
/// steps that group others and through runs. A run a compile waits for (a generator) runs in the
/// compile job, as the compile does. `machine` is where the runs replay: null takes the one the
/// build's options name (`machineOf`), which is returned, for the setup step's runs.
pub fn add(b: *std.Build, package: *std.Build, step: *std.Build.Step, roots: []const *std.Build.Step, tool: Tool, dir: []const u8, machine: ?std.Build.ResolvedTarget, kept: ?Kept) ?std.Build.ResolvedTarget {
    var walk: Walk = .{ .b = b, .package = package, .step = step, .tool = tool, .dir = dir, .machine = machine };
    for (roots) |root| switch (root.tag) {
        .top_level, .run => walk.visit(root),
        else => if (!made(root.tag)) walk.refuse(root.name, "is a step of the tests that writes outside the caches it is carried in"),
    };
    if (walk.machine == null) if (machineOf(b, walk.runs.items)) |target| {
        // Tests for a target only a machine runs (`-Dci-vm`) replay on the runner that boots it,
        // the compile's own system and architecture, at its baseline CPU: what the runner runs is
        // the machine's host side, and every runner of the kind has that CPU.
        walk.machine = if (vm.machineFor(target.result, b.graph.host.result) != null) b.resolveTargetQuery(.{
            .cpu_arch = b.graph.host.result.cpu.arch,
            .os_tag = b.graph.host.result.os.tag,
            .abi = b.graph.host.result.abi,
            .cpu_model = .baseline,
        }) else target;
    };
    for (walk.runs.items, 0..) |run, order| {
        if (kept) |share| if (!share.records(if (run.producer) |producer| &producer.step else null)) continue;
        walk.record(run, order);
    }
    return walk.machine;
}

/// A compile job's share of its suite's compiles (`compiling.deal`): it records the runs of its
/// own binaries alone, each under its order among them all, so the jobs' records together are
/// the suite's.
pub const Kept = compiling.Share;

/// The target the tests among `runs` are built for: the one the build was given (`-Dtarget`,
/// `-Dcpu`), as `standardTargetOptions` reads it. Given none, it is the package's default, so that
/// of the first test that is not built for the build's own machine (`b.graph.host`), as the tests
/// of a package's tools are: taken from one of those, the runs would be recorded for the
/// compiling runner's own CPU. Null where no run is a test.
fn machineOf(b: *std.Build, runs: []const *Run) ?std.Build.ResolvedTarget {
    var found: ?std.Build.ResolvedTarget = null;
    for (runs) |run| {
        if (run.stdio != .zig_test) continue;
        const tests = run.producer orelse continue;
        found = tests.root_module.resolved_target.?;
        if (!found.?.query.eql(b.graph.host.query)) break;
    }
    const triple = scalar(b, "target");
    const cpu = scalar(b, "cpu");
    if (found == null or (triple == null and cpu == null)) return found;
    // A target Zig cannot read has failed the build where the package asked for it.
    return b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = triple orelse "native", .cpu_features = cpu }) catch return found);
}

fn scalar(b: *std.Build, name: []const u8) ?[]const u8 {
    const given = b.user_input_options.get(name) orelse return null;
    return if (given == .scalar) given.scalar else null;
}

/// Whether a step of `tag` makes what it makes in the caches, or only checks: the compile job's
/// to run, its products carried with the caches.
fn made(tag: std.Build.Step.Tag) bool {
    return switch (tag) {
        .compile, .write_file, .options, .translate_c, .config_header, .obj_copy, .fmt, .fail, .check_file, .find_program => true,
        .run, .top_level, .install_artifact, .install_dir, .install_file, .update_source_files => false,
    };
}

const Walk = struct {
    b: *std.Build,
    /// The package the suite is of: `b` itself, or what its development build builds.
    package: *std.Build,
    step: *std.Build.Step,
    tool: Tool,
    dir: []const u8,
    seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,
    /// The runs, dependencies first: the order the build may start them in.
    runs: std.ArrayList(*Run) = .empty,
    /// The runs another run waits for, which every shard runs (`dealt.zig` deals none).
    needed: std.AutoHashMapUnmanaged(*Run, void) = .empty,
    /// The machine the runs replay on: the tests' target.
    machine: ?std.Build.ResolvedTarget,
    /// Each program made again for `machine` (`forMachine`), by the one the build made.
    remade: std.AutoHashMapUnmanaged(*Compile, *Compile) = .empty,
    /// Each module made again for `machine`, by the one the build made.
    modules: std.AutoHashMapUnmanaged(*Module, *Module) = .empty,

    fn visit(walk: *Walk, step: *std.Build.Step) void {
        const entry = walk.seen.getOrPut(walk.b.allocator, step) catch @panic("OOM");
        if (entry.found_existing) return;
        const run = step.cast(Run);
        for (step.dependencies.items) |child| {
            // A run that names an output (a machine's kernel and image, a check that writes a
            // stamp) runs in the compile job, as a generator a compile waits for does, whether
            // the run that waits for it reads the output or not (`inputs`).
            if (run != null) if (child.cast(Run)) |waited| if (compiling.makes(waited)) continue;
            if (run != null) if (child.cast(Run)) |waited| walk.needed.put(walk.b.allocator, waited, {}) catch @panic("OOM");
            switch (child.tag) {
                .top_level, .run => walk.visit(child),
                // What a group asks for besides its runs is built in the compile job; a step
                // that writes outside the caches (an install) never reaches the suite's jobs.
                else => if (run == null and !made(child.tag)) walk.refuse(child.name, "is a step of the tests that writes outside the caches it is carried in"),
            }
        }
        if (run) |found| walk.runs.append(walk.b.allocator, found) catch @panic("OOM");
    }

    fn refuse(walk: *Walk, name: []const u8, why: []const u8) void {
        walk.step.dependOn(&walk.b.addFail(walk.refusal(name, why)).step);
    }

    /// `refuse`, for what turns on the machine that compiles: another host's build of the same
    /// job may record the run, so the lint counts it only where the job runs (`configure.hostRefusal`).
    fn refuseHere(walk: *Walk, name: []const u8, why: []const u8) void {
        walk.step.dependOn(configure.hostRefusal(walk.b, walk.refusal(name, why)));
    }

    fn refusal(walk: *const Walk, name: []const u8, why: []const u8) []const u8 {
        return walk.b.fmt("{s}: a suite compiled apart replays its runs with no Zig, and this one {s}: run it in a step of its own, outside the tests", .{ name, why });
    }

    fn record(walk: *Walk, run: *Run, order: usize) void {
        const b = walk.b;
        if (run.captured_stdout != null or run.captured_stderr != null) return walk.refuse(run.step.name, "captures its output for another step");
        var spec: Spec = .{ .name = run.step.name, .stdio = undefined, .once = dealt.runsOnce(run) and !walk.needed.contains(run) };
        var exact_out: std.ArrayList([]const u8) = .empty;
        var match_out: std.ArrayList([]const u8) = .empty;
        var exact_err: std.ArrayList([]const u8) = .empty;
        var match_err: std.ArrayList([]const u8) = .empty;
        spec.stdio = switch (run.stdio) {
            .infer_from_args, .inherit => .inherit,
            .zig_test => .zig_test,
            .protocol => return walk.refuse(run.step.name, "speaks Zig's build protocol, which only a build serves"),
            .check => |checks| stdio: {
                for (checks.items) |check| switch (check) {
                    .expect_stdout_exact => |text| exact_out.append(b.allocator, text) catch @panic("OOM"),
                    .expect_stdout_match => |text| match_out.append(b.allocator, text) catch @panic("OOM"),
                    .expect_stderr_exact => |text| exact_err.append(b.allocator, text) catch @panic("OOM"),
                    .expect_stderr_match => |text| match_err.append(b.allocator, text) catch @panic("OOM"),
                    .expect_term => |term| switch (term) {
                        .exited => |code| spec.exit = code,
                        else => return walk.refuse(run.step.name, "expects a signal, which no replay checks"),
                    },
                    .expect_stdout_snapshot, .expect_stderr_snapshot => return walk.refuse(run.step.name, "checks its output against a snapshot another step may update"),
                };
                break :stdio .check;
            },
        };
        spec.stdout_exact = exact_out.items;
        spec.stdout_match = match_out.items;
        spec.stderr_exact = exact_err.items;
        spec.stderr_match = match_err.items;
        if (run.environ_map) |map| walk.environment(&spec, map);

        const recorder = walk.tool.run(b);
        recorder.setName(b.fmt("record {s}", .{run.step.name}));
        recorder.has_side_effects = true;
        recorder.addArgs(&.{ "recorded", "--out", b.pathJoin(&.{ walk.dir, fileName(b.allocator, order) catch @panic("OOM") }) });
        var stdin_file: ?std.Build.LazyPath = null;
        switch (run.stdin) {
            .none => {},
            .bytes => |bytes| spec.stdin = bytes,
            .lazy_path => |path| stdin_file = path,
        }
        var json: std.Io.Writer.Allocating = .init(b.allocator);
        std.json.Stringify.value(spec, .{}, &json.writer) catch @panic("OOM");
        // By file: it holds the run's input and its expected output whole, and a system bounds what
        // an argument is (128 KiB on Linux, 32,767 characters for all of them on Windows).
        recorder.addArg("--spec-file");
        recorder.addFileArg2(b.addWriteFiles().add("spec.json", json.written()), .{ .make_absolute = true });
        recorder.addArg("--");
        // Each argument after `--`, its role ahead of it; first the places the run's paths are
        // in, which the replay has its own of (`checks/roots.zig`).
        recorder.addDirectoryArg2(walk.package.path("."), .{ .prefix = Role.package, .make_absolute = true });
        recorder.addFileArg2(.zig_exe, .{ .prefix = Role.zig, .make_absolute = true });
        recorder.addDirectoryArg2(.zig_lib, .{ .prefix = Role.zig_lib, .make_absolute = true });
        if (stdin_file) |path| walk.packageOf(recorder, path);
        if (run.cwd) |path| walk.packageOf(recorder, path);
        if (stdin_file) |path| recorder.addFileArg2(path, .{ .prefix = Role.stdin, .make_absolute = true });
        if (run.cwd) |cwd| recorder.addDirectoryArg2(cwd, .{ .prefix = Role.cwd, .make_absolute = true });
        // A test binary is given Zig's cache directory as its build gives it (`--cache-dir`).
        if (spec.stdio == .zig_test) recorder.addDirectoryArg2(std.Build.LazyPath.cache_root, .{ .prefix = Role.cache, .make_absolute = true });
        for (run.argv.items) |arg| if (!walk.copy(recorder, run, arg)) return;
        if (run.producer) |producer| for ((walk.forMachine(producer) orelse return).getCompileDependencies(true)) |library| {
            if (library.isDynamicLibrary() and library.rootModuleTarget().os.tag == .windows)
                recorder.addDirectoryArg2(library.getEmittedBinDirectory(), .{ .prefix = Role.libraries, .make_absolute = true });
        };
        walk.inputs(recorder, &run.step);
        walk.step.dependOn(&recorder.step);
    }

    /// `recorder` waits for what `step` waits for, but for the steps that group others (what they
    /// group) and the runs recorded and replayed before it: the compiles, the generated files
    /// and the runs that name an output, which the compile job makes. One the run waits for and
    /// reads nothing of fails that job when it fails, as it fails the build that runs the tests.
    /// A step that writes outside the caches is refused.
    fn inputs(walk: *Walk, recorder: *Run, step: *std.Build.Step) void {
        for (step.dependencies.items) |child| switch (child.tag) {
            .run => if (compiling.makes(child.cast(Run).?)) recorder.step.dependOn(child),
            .top_level => walk.inputs(recorder, child),
            // A program made again for the machine is waited for in its place (`copy`).
            .compile => if (!walk.remade.contains(child.cast(Compile).?)) recorder.step.dependOn(child),
            else => if (made(child.tag)) recorder.step.dependOn(child) else walk.refuse(step.name, "waits on a step that writes outside the caches it is carried in"),
        };
    }

    /// The variables `map`, the run's whole environment, sets or takes out against the
    /// environment the build was configured in: a job starts it in its own.
    fn environment(walk: *Walk, spec: *Spec, map: *const std.process.Environ.Map) void {
        const a = walk.b.allocator;
        const graph = &walk.b.graph.environ_map;
        var set: std.ArrayList([2][]const u8) = .empty;
        var unset: std.ArrayList([]const u8) = .empty;
        for (map.keys(), map.values()) |key, value| {
            const was = graph.get(key);
            if (was == null or !std.mem.eql(u8, was.?, value)) set.append(a, .{ key, value }) catch @panic("OOM");
        }
        for (graph.keys()) |key| if (map.get(key) == null) unset.append(a, key) catch @panic("OOM");
        spec.env = set.items;
        spec.unset = unset.items;
    }

    /// Gives `recorder` the root of the package `path` is in, where that is another than the
    /// suite's: the recording carries it, as a suite's job fetches none.
    fn packageOf(walk: *Walk, recorder: *Run, path: std.Build.LazyPath) void {
        const owner = switch (path) {
            .src_path => |source| source.owner,
            .dependency => |source| source.dependency.builder,
            else => return,
        };
        if (owner == walk.b or owner == walk.package) return;
        recorder.addDirectoryArg2(owner.path("."), .{ .prefix = Role.other_package, .make_absolute = true });
    }

    /// `arg` of `run` as an argument of `recorder`, resolved by the Maker as it is for the run;
    /// false where it cannot be replayed, refused.
    fn copy(walk: *Walk, recorder: *Run, run: *Run, arg: Run.Arg) bool {
        const b = walk.b;
        switch (arg) {
            .lazy_path, .decorated_directory => |given| walk.packageOf(recorder, given.lazy_path),
            else => {},
        }
        switch (arg) {
            .bytes => |text| recorder.addArg(b.fmt("{s}{s}", .{ Role.arg, text })),
            .artifact => |given| recorder.addArtifactArg2(walk.forMachine(given.artifact) orelse return false, .{ .prefix = b.fmt("{s}{d}:{s}", .{ Role.path, given.prefix.len, given.prefix }), .suffix = given.suffix, .make_absolute = true }),
            .lazy_path => |given| recorder.addFileArg2(walk.pathForMachine(run, given.lazy_path) orelse return false, .{ .prefix = b.fmt("{s}{d}:{s}", .{ Role.path, given.prefix.len, given.prefix }), .suffix = given.suffix, .make_absolute = true }),
            .decorated_directory => |given| recorder.addDirectoryArg2(given.lazy_path, .{ .prefix = b.fmt("{s}{d}:{s}", .{ Role.path, given.prefix.len, given.prefix }), .suffix = given.suffix, .make_absolute = true }),
            .file_content => |given| recorder.addFileContentArg2(given.lazy_path, .{ .prefix = b.fmt("{s}{s}", .{ Role.arg, given.prefix }), .suffix = given.suffix }),
            // What follows `--` on the build's command line: a job's build gives none.
            .passthru => {},
            .output_file, .output_file_dep, .output_directory => {
                walk.refuse(run.step.name, "names an output another step reads");
                return false;
            },
            else => {
                walk.refuse(run.step.name, "takes an emulator's toggle, which the build decides as it runs");
                return false;
            },
        }
        return true;
    }

    /// Whether a program built for `target` runs on every machine the runs replay on: the
    /// tests' system and CPU architecture, and no CPU feature the tests' target lacks. The
    /// compile job's own CPU is one of a runner kind's several (znver3, 4 and 5 among hosted
    /// x86_64 runners), so a program built for it (`b.graph.host`) may hold instructions
    /// another runner of the kind lacks; the tests are built for the kind's (`-Dcpu`, the plan's).
    fn onMachine(walk: *const Walk, target: std.Target) bool {
        const machine = walk.machine orelse return true;
        return machine.result.cpu.arch == target.cpu.arch and machine.result.os.tag == target.os.tag and machine.result.cpu.features.isSuperSetOf(target.cpu.features);
    }

    /// Whether a program built for `target` runs inside a machine the runs' runner boots
    /// (`-Dci-vm`: riscv64 Linux under QEMU, x86_64 FreeBSD under KVM), which takes it as it is.
    fn inGuest(walk: *const Walk, target: std.Target) bool {
        const machine = walk.machine orelse return false;
        return vm.machineFor(target, machine.result) != null;
    }

    /// Whether `left` and `right` are one target: system, architecture, CPU and its features.
    fn sameTarget(left: std.Target, right: std.Target) bool {
        return left.cpu.arch == right.cpu.arch and left.os.tag == right.os.tag and left.cpu.model == right.cpu.model and left.cpu.features.eql(right.cpu.features);
    }

    /// `compile`, or where it is built for another machine (the build's own, `b.graph.host`, in a
    /// compile for another), the same program made again for the runs' machine: its modules
    /// copied, each that names a target naming the machine's. Null where it cannot be, refused.
    fn forMachine(walk: *Walk, compile: *Compile) ?*Compile {
        if (walk.onMachine(compile.rootModuleTarget()) or walk.inGuest(compile.rootModuleTarget())) return compile;
        if (walk.remade.get(compile)) |known| return known;
        const b = walk.b;
        if (compile.kind != .exe and compile.kind != .@"test") {
            walk.refuseHere(compile.step.name, "is built for the compiling machine, not the one its run replays on, and only a program or a test is made again for it");
            return null;
        }
        const module = walk.moduleForMachine(compile.step.name, compile.rootModuleTarget(), compile.root_module) orelse return null;
        // A test of the build's own programs (relic's of its `ci-setup`) is one of theirs, under
        // the runner it was given.
        const again = if (compile.kind == .exe)
            b.addExecutable(.{ .name = compile.name, .root_module = module, .use_llvm = compile.use_llvm, .use_lld = compile.use_lld })
        else
            b.addTest(.{ .name = compile.name, .root_module = module, .filters = compile.filters, .test_runner = compile.test_runner, .use_llvm = compile.use_llvm, .use_lld = compile.use_lld });
        walk.remade.put(b.allocator, compile, again) catch @panic("OOM");
        return again;
    }

    /// `module` and what it imports, each that names the program's target (`from`) copied with
    /// the machine's (`forMachine`); a module built for a CPU of its own (a kernel's features)
    /// keeps it. A module that links what another step makes, built for one machine, is refused.
    fn moduleForMachine(walk: *Walk, name: []const u8, from: std.Target, module: *Module) ?*Module {
        if (walk.modules.get(module)) |known| return known;
        const b = walk.b;
        if (module.link_objects.items.len != 0) {
            walk.refuseHere(name, "links objects built for the compiling machine into a program its run replays on another");
            return null;
        }
        const moved = b.allocator.create(Module) catch @panic("OOM");
        moved.* = module.*;
        moved.cached_graph = .{ .modules = &.{}, .names = &.{} };
        if (module.resolved_target) |target| if (sameTarget(target.result, from)) {
            moved.resolved_target = walk.machine;
        };
        moved.import_table = .empty;
        walk.modules.put(b.allocator, module, moved) catch @panic("OOM");
        for (module.import_table.keys(), module.import_table.values()) |imported_name, imported| {
            moved.addImport(imported_name, walk.moduleForMachine(name, from, imported) orelse return null);
        }
        return moved;
    }

    /// `path`, an argument of `run`, or where a program built for another machine makes it,
    /// that program's made again for the machine (`forMachine`). Null where it cannot be, refused.
    fn pathForMachine(walk: *Walk, run: *Run, path: std.Build.LazyPath) ?std.Build.LazyPath {
        const generated = switch (path) {
            .generated => |file| file,
            else => return path,
        };
        const maker = walk.b.graph.generated_files.items[@backingInt(generated.index)];
        const compile = maker.cast(Compile) orelse return path;
        if (walk.onMachine(compile.rootModuleTarget()) or walk.inGuest(compile.rootModuleTarget())) return path;
        const bin = compile.getEmittedBin().generated.index;
        if (generated.index == bin and generated.up == 0 and generated.sub_path.len == 0) {
            const again = walk.forMachine(compile) orelse return null;
            return again.getEmittedBin();
        }
        walk.refuseHere(run.step.name, "names a file other than a program that a compile for the compiling machine makes");
        return null;
    }
};
