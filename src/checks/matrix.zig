const std = @import("std");
const src = @import("source.zig");
const strand = @import("strand");
const keys = @import("keys.zig");
const option_values = @import("option_values.zig");
const heldgit = @import("heldgit.zig");
const Lock = @import("lock.zig").Lock;
const family = @import("../family.zig");
const zig_version = @import("../zig_version.zig");
const toolchain_name = @import("../toolchain_name.zig");

/// What the planner reads of the package beside `ci/workflow.json`: each fact is read where it is
/// decided, and none is a key of that file.
pub const Facts = struct {
    /// Whose policy the package keeps: `policy` in the `ci/preflight.json` beside the file.
    policy: family.Policy,
    /// The Zig the package builds with, as its manifest names it (`manifest.buildZig`), or null
    /// where it names none. Every job builds with it, a job that declares another verified
    /// release (`zig`) aside.
    zig: ?[]const u8,
    /// Whether the package has fuzz tests to fuzz: its manifest declares shakedown.
    fuzzed: bool,
    /// The macOS targets whose build links a framework, each configured for itself: only a Mac,
    /// with Apple's SDK, links them, and Zig links any other macOS target on Linux.
    sdk_targets: []const []const u8,
};

/// What a plan is made from: `ci/workflow.json` as the package writes it, `ci/preflight.lock.json`
/// as preflight does (lock.zig), and the facts read beside them.
pub const Inputs = struct {
    config: src.Value,
    lock: Lock = .{},
    facts: Facts,
};

/// The package's Zig: a release preflight verifies.
pub fn packageZig(a: std.mem.Allocator, facts: Facts) ![]const u8 {
    const given = facts.zig orelse {
        problem = "build.zig.zon names no Zig: set .minimum_zig_version (bay builds with exactly it, and so do the hosted jobs)";
        return error.InvalidWorkflowConfig;
    };
    if (!verifiedRelease(given)) {
        problem = try a.print("build.zig.zon names Zig {s}, which is no Zig release preflight verifies ({s})", .{ given, zig_version.supported });
        return error.InvalidWorkflowConfig;
    }
    return given;
}

/// `zig_version.releases` as versions, read as preflight compiles: a release that is no version
/// stops its compile.
const verified_versions = versions: {
    var parsed: [zig_version.releases.len]std.SemanticVersion = undefined;
    for (zig_version.releases, &parsed) |release, *version| {
        version.* = std.SemanticVersion.parse(release) catch @compileError("zig_version.releases names " ++ release ++ ", no version");
    }
    break :versions parsed;
};

/// The Zig a tool's run builds with: the newest verified release of the package's Zig's minor,
/// or null where that is the package's own (or its Zig is a master build). A tool's run (the
/// fuzz campaigns, ThreadSanitizer's run) proves nothing of the oldest Zig the package takes:
/// what it finds is the package's, on any patch of the minor, and its tool is Zig's own, which
/// a patch release fixes. 0.17.0's build runner freed its web server's step names twice under
/// `--fuzz` (lib/compiler/Maker/WebServer.zig), and panicked in some nights' campaigns of
/// every 0.17.0 package (morse's, visor's); 0.17.1 frees them once. The suites, checks,
/// compiles and links keep the package's Zig, which they prove.
pub fn toolZig(a: std.mem.Allocator, facts: Facts) !?[]const u8 {
    const package = try packageZig(a, facts);
    const own = std.SemanticVersion.parse(package) catch return null;
    var newest: ?std.SemanticVersion = null;
    var chosen: ?[]const u8 = null;
    for (zig_version.releases, verified_versions) |release, version| {
        if (version.major != own.major or version.minor != own.minor) continue;
        if (newest) |known| if (version.order(known) != .gt) continue;
        newest = version;
        chosen = release;
    }
    const tool = chosen orelse return null;
    return if (std.mem.eql(u8, tool, package)) null else tool;
}

fn verifiedRelease(text: []const u8) bool {
    const version = std.SemanticVersion.parse(text) catch return false;
    return version.pre == null and version.build == null and zig_version.series(version) != null;
}

pub const hosts = [_][]const u8{ "ubuntu-latest", "macos-latest", "windows-latest" };
/// The `shards` keys of `ci/workflow.json`, in `hosts` order.
const host_names = [_][]const u8{ "linux", "macos", "windows" };
/// The runners on ARM the release tier adds, Linux and Windows on aarch64 (the macOS runner is
/// one already), and their `shards` keys.
pub const arm_hosts = [_][]const u8{ "ubuntu-24.04-arm", "windows-11-arm" };
const arm_host_names = [_][]const u8{ "linux_arm", "windows_arm" };
/// The Intel Mac, x86_64 macOS: macOS 26's Intel image, a standard runner for any repository.
/// GitHub retires the macOS 15 images in 2027 (runner-images#15456); macOS 26 is its newest.
/// Its suites run only for a package that declares the system (`systems`).
pub const intel_mac_host = "macos-26-intel";
/// Its `shards` key.
const intel_mac_name = "macos_intel";
/// The `shards` key of the riscv64 job on its emulated kernel.
const emulated_host_name = "riscv64";
/// The `shards` key of the x86_64 FreeBSD job on its kernel under KVM.
const freebsd_host_name = "freebsd";
/// The `shards` key of the hardened ThreadSanitizer run, several times slower than the suite;
/// the hardened run without it takes the Linux key.
const tsan_name = "tsan";
/// The `shards` key of the release tier's cross job, whose targets it deals into that many jobs.
const cross_name = "cross";
/// Every `shards` key: a host whose suites run in that many jobs.
pub const shard_hosts = host_names ++ arm_host_names ++ .{ emulated_host_name, freebsd_host_name, tsan_name, cross_name, intel_mac_name };
/// Every runner a job may name.
const every_host = hosts ++ arm_hosts ++ .{intel_mac_host};

/// A system a package's suites run on, as `systems` names it (`<arch>-<os>`), and the leg that
/// runs them there (its `shards` key).
pub const System = struct {
    name: []const u8,
    leg: []const u8,
    /// Where its suites run: the hosted runner, or the kernel and the runner it runs on.
    runner: []const u8,
    /// Whether a package that declares no `systems` runs on it: every system but those whose
    /// runners only a package that needs them should take.
    default: bool = true,
};

/// The systems preflight proves a package on, each by its suites on a machine of the system: a
/// hosted runner, or a kernel under QEMU or KVM. `systems` in ci/workflow.json names those the
/// package runs on, and the plan runs its suites on those and no other.
pub const systems = [_]System{
    .{ .name = "x86_64-linux", .leg = host_names[0], .runner = hosts[0] },
    .{ .name = "aarch64-macos", .leg = host_names[1], .runner = hosts[1] },
    .{ .name = "x86_64-windows", .leg = host_names[2], .runner = hosts[2] },
    .{ .name = "aarch64-linux", .leg = arm_host_names[0], .runner = arm_hosts[0] },
    .{ .name = "aarch64-windows", .leg = arm_host_names[1], .runner = arm_hosts[1] },
    .{ .name = "riscv64-linux", .leg = emulated_host_name, .runner = "riscv64 Linux's kernel under QEMU, on " ++ hosts[0] },
    .{ .name = "x86_64-freebsd", .leg = freebsd_host_name, .runner = "FreeBSD's kernel under KVM, on " ++ hosts[0] },
    // A second Mac beside the one every package's suite takes: a package takes it by name.
    .{ .name = "x86_64-macos", .leg = intel_mac_name, .runner = intel_mac_host, .default = false },
};

/// The key of ci/workflow.json that names the systems the package runs on.
pub const systems_key = "systems";

/// Whether the package runs on the system whose leg is `leg` (`systems`), as checked
/// (`validSystems`). The ThreadSanitizer run is Linux's; the cross job, which runs nothing, is
/// every package's.
pub fn supports(config: src.Value, leg: []const u8) bool {
    if (std.mem.eql(u8, leg, tsan_name)) return supports(config, host_names[0]);
    const declared = src.get(config, systems_key);
    for (systems) |system| if (std.mem.eql(u8, system.leg, leg)) {
        if (declared != .array) return system.default;
        for (declared.array) |named| if (named == .string and std.mem.eql(u8, named.string, system.name)) return true;
        return false;
    };
    return true;
}

/// The systems the package runs on, in `systems`' order, each with the runner the package's
/// suites take (`macos_image`).
pub fn supportedSystems(a: std.mem.Allocator, config: src.Value) ![]const System {
    const image = try macosImage(a, config);
    var each: std.ArrayList(System) = .empty;
    for (systems) |system| if (supports(config, system.leg)) {
        var own = system;
        if (image) |label| if (std.mem.eql(u8, system.runner, hosts[1])) {
            own.runner = label;
        };
        try each.append(a, own);
    };
    return each.items;
}

/// The systems the package runs on whose builds the lint still has to configure: not the one of
/// `os` and `arch`, whose own build it reads, and none whose CPU and system one of `triples`,
/// target triples, names already.
pub fn unmapped(a: std.mem.Allocator, config: src.Value, triples: []const []const u8, os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) ![]const System {
    const here = try a.print("{t}-{t}", .{ arch, os });
    var left: std.ArrayList(System) = .empty;
    for (try supportedSystems(a, config)) |system| {
        if (std.mem.eql(u8, system.name, here)) continue;
        const known = for (triples) |triple| {
            const rest = std.mem.cutPrefix(u8, triple, system.name) orelse continue;
            if (rest.len == 0 or rest[0] == '-' or rest[0] == '.') break true;
        } else false;
        if (!known) try left.append(a, system);
    }
    return left.items;
}

/// The systems the package runs on, by name, in `systems`' order.
pub fn supported(a: std.mem.Allocator, config: src.Value) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (systems) |system| if (supports(config, system.leg)) try names.append(a, system.name);
    return names.items;
}

/// What the last refused configuration got wrong, for the command to print beside the error: the
/// planner is a library, and a test that expects the refusal must not see it logged as a failure.
/// It is the planning thread's own, as the refusal is.
pub threadlocal var problem: []const u8 = "";

/// How much of the gate a run executes, and when. The matrix is fixed: each tier's jobs are
/// what this file names, each suite in the jobs `shards` gives its host, every job within its
/// tier's minutes (`jobMinutes`), and each run within the runners the package gives its tier
/// (`at_most`), where it gives a number: a plan past it is refused by name.
pub const Tier = enum {
    /// Every push to a `land/` branch and every pull request, on that exact commit (main takes
    /// only the fast-forwards of green `land/` heads, and runs no ci of its own): the source
    /// checks, the suite in Debug on Linux, macOS and Windows (`suiteMode`), the package's
    /// compile in each configuration and the package's own jobs that name it, each job within ten
    /// minutes. A `land/` branch fast-forwards main only when it is green.
    ci,
    /// The release tier, on a head a release is cut from, by dispatch: the ci tier's jobs with the
    /// macOS and Windows suites in ReleaseSafe in place of Debug (the head's ci run ran Debug on
    /// that commit), the cross job checking every configured target in Debug and ReleaseSmall
    /// and building one per CPU no suite builds, the ReleaseSafe suite on Linux, so ReleaseSafe
    /// on every host, and the ReleaseFast one, the links in one job per system, the hardened
    /// run and the package's own jobs that name it, each job within twenty minutes. A release needs
    /// every job of it green on the head it is cut from, in any run, and no other tier's.
    release,
    /// The heavy legs and the extra runners, nightly: the riscv64 suite on its kernel under QEMU
    /// and the hardened fuzz run, both in ReleaseSafe, FreeBSD's suite under KVM,
    /// ThreadSanitizer, the fuzz job, the coverage job, the ARM runners' suites (`suiteMode`) and
    /// each configured target's on its runner, the package's own jobs that name it and Zig
    /// master, each job within twenty minutes. With them, every suite the release tier runs and
    /// the ci tier does not, as the release run would (the source checks at the release bar, the
    /// ReleaseSafe suites on macOS and Windows, Linux's ReleaseSafe and ReleaseFast suites, the
    /// hardened run, the package's own jobs that name release and not ci), so that a release run
    /// meets no failing test for the first time. The release tier's artifact checks, the cross
    /// job and the links, are its own: each check lives in one tier, and a release runs them
    /// before it is cut.
    nightly,
    /// The fuzz job alone, by dispatch: a session fuzzes a package on GitHub's runners and not on
    /// the machine at hand, for as many minutes as the dispatch says.
    fuzz,
};

/// The minutes a job of `tier` is given, its bound on GitHub. A release or nightly job has
/// twenty, room for a first run on cold caches (Zig's own products and the external tools are
/// keyed by the Zig a job builds with, and a cache GitHub evicted is cold for any): preflight's
/// own macOS suite parts took 13 to 14 minutes so, where a hang is the
/// watchdog's to end, not the job's bound. A dispatched fuzz run's job is the nightly fuzz job,
/// its minutes with it, unless the dispatch names its own (zig.yml's gate).
pub fn jobMinutes(tier: Tier) usize {
    return switch (tier) {
        .ci => 10,
        .release, .nightly, .fuzz => 20,
    };
}

/// The key of ci/workflow.json that says how many runners a run of each tier may hold at once.
const at_most_key = "at_most";

/// The tiers `at_most` bounds. A dispatched fuzz run is one job.
const bounded_tiers = [_]Tier{ .ci, .release, .nightly };

/// The most jobs a run of a tier may hold at once, and the most of them on macOS; null where the
/// package gives none. How many runners an account has, and what else asks for them, is the
/// package's to know: with no number no plan is refused for its size, and GitHub queues what the
/// account cannot run.
pub const AtMost = struct { jobs: ?usize = null, macos: ?usize = null };

/// What `at_most` gives `tier`, checked: `{"release": {"jobs": 14, "macos": 3}}`, each tier and
/// each number optional.
fn atMost(a: std.mem.Allocator, config: src.Value, tier: Tier) !AtMost {
    const declared = src.get(config, at_most_key);
    if (declared == .null_value) return .{};
    if (declared != .object) return invalidAtMost(a, at_most_key);
    for (declared.object) |member| {
        for (bounded_tiers) |known| {
            if (std.mem.eql(u8, member.key, @tagName(known))) break;
        } else return invalidAtMost(a, member.key);
        if (member.value != .object or member.value.object.len == 0) return invalidAtMost(a, member.key);
        for (member.value.object) |number| if (!std.mem.eql(u8, number.key, "jobs") and !std.mem.eql(u8, number.key, "macos")) return invalidAtMost(a, number.key);
    }
    const given = src.get(declared, @tagName(tier));
    return .{ .jobs = try mostOf(a, given, "jobs", 1), .macos = try mostOf(a, given, "macos", 0) };
}

fn mostOf(a: std.mem.Allocator, given: src.Value, name: []const u8, least: usize) !?usize {
    const value = src.get(given, name);
    if (value == .null_value) return null;
    const most = std.math.cast(usize, src.integer(value) orelse return invalidAtMost(a, name)) orelse return invalidAtMost(a, name);
    if (most < least) return invalidAtMost(a, name);
    return most;
}

fn invalidAtMost(a: std.mem.Allocator, name: []const u8) error{ InvalidAtMost, OutOfMemory } {
    problem = try a.print("at_most: `{s}`: the runners a run of each tier may hold at once, by `ci`, `release` and `nightly`, each its `jobs`, from 1, and those on `macos`, from 0 (`{{\"release\": {{\"jobs\": 14, \"macos\": 3}}}}`)", .{name});
    return error.InvalidAtMost;
}

/// The most minutes an advisory job's steps but its run take, as zig.yml's gate job budgets
/// them: the two checkouts, Zig's three tries, the setup, the job's git found and the held git's
/// restore, build and save, the three tools attempts, the caches' save, the report and the
/// tests' timings (workflow_test sums them from the workflow). An advisory job never blocks, so
/// it is not held to its tier's minutes.
pub const advisory_overhead_minutes = 128;

pub const Job = struct {
    os: []const u8,
    name: []const u8,
    /// The tests alone (`ci-test`): the source checks run once, in their own job.
    step: []const u8 = "ci-test",
    args: []const u8 = "",
    /// `i/n` when the job runs one shard of its tests, `i/n@seed` where the lock has a seed they
    /// are dealt by (`shards_seed`); its name has the first alone.
    shard: []const u8 = "",
    setup: bool = false,
    job_timeout: usize = 15,
    cache_key: []const u8 = "",
    /// What the job's compile cache is keyed on (the setup action's compile key, beside its
    /// step): its arguments less those that change only how its steps run (`run_only_flags`),
    /// the targets it builds and its directory. A release run's source checks, which run at the
    /// release bar (`-Dci-release`), compile what a ci run's do, and save the key it restores. The
    /// lint's types half compiles every system's roots at that bar and the everyday systems' below it, so a job
    /// that holds it there has a key of its own.
    /// Null only while `key` hashes the job, so that a job's `cache_key` is as it was.
    compile_key: ?[]const u8 = null,
    /// `compile`: the job compiles a suite job's tests and runs none (`compiledApart`).
    operation: enum { execute, objects, link, compile } = .execute,
    /// A suite compiled apart (`compiledApart`): the artifact of Zig's caches a compile job
    /// (`operation` `compile`) uploads, "compiled-<runner>-<key>-<n>", or the pattern a suite job takes
    /// its compiles by, "compiled-<runner>-<key>-*", and only runs. Null, and absent from the matrix, for
    /// the rest.
    compiled: ?[]const u8 = null,
    /// The compile archives a suite job compiled apart takes by its pattern (`compiled`), its
    /// own compiles' and no other's: its unpack refuses fewer (`preflight compiled unpack
    /// --count`), so a compile that failed fails its own suites by name, and every other suite
    /// of the run takes its own compiles and runs. One failed compile skipped every suite job of
    /// relic's nightly. Null, and absent from the matrix, for the rest.
    compiles: ?usize = null,
    /// A suite job compiled apart that replays its compile's recorded runs, its setup step's and
    /// its tests', with no Zig build, Maker, fetch or configure (`compiledApart`,
    /// `checks/replay.zig`). Null, and absent from the matrix, for a job that builds its step.
    replay: ?bool = null,
    /// A compile job that records its runs for its suite's jobs to replay (`replay`). Null, and
    /// absent from the matrix, for the rest.
    records: ?bool = null,
    /// A recording compile's suite among those its job replays (`PREFLIGHT_RECORD_SUITE`): each
    /// folded leg's place after the job's own, which is 0, under which it records its runs
    /// (`<caches>/preflight-runs/<suite>`), so that the Linux legs' compiles, unpacked into one
    /// job, keep each leg's apart. Null, and absent from the matrix, for the job's own suite.
    record_suite: ?usize = null,
    /// The cross targets a compile job covers, by name, space-separated.
    targets: []const u8 = "",
    /// The cross job's targets it compiles to objects, one per CPU no suite builds, by name,
    /// space-separated; null, and absent from the matrix, for the rest.
    built: ?[]const u8 = null,
    /// Where a declared job builds, relative to the repository; empty is the package.
    directory: []const u8 = "",
    /// The step that sets up a declared job's external tools, when not the package's `setup_step`.
    prepare: []const u8 = "",
    /// A job of the package's own (`jobs`), which runs as declared.
    declared: bool = false,
    /// A declared job whose result the run shows and does not take (`advisory`): the gate runs
    /// it with `continue-on-error`, and its name says `non-blocking`, as Zig master's does, so
    /// the `runners` job names its failure. Null, and so absent from the matrix, for the rest.
    advisory: ?bool = null,
    /// An advisory job's run step's budget: its declared `timeout`. Its job has that and
    /// `advisory_overhead_minutes` more, so a stalled step ends before the job's bound would
    /// cancel it and conclude the run "failure". Null, and absent from the matrix, for the rest.
    run_timeout: ?usize = null,
    /// The machine the job's tests run on (`-Dci-vm`), whose tools the runner installs.
    machine: Machine = .none,
    /// A job that makes its machine's image, and so builds the package's held git for the
    /// machine (`vm.heldGit`): a machine's compile, or its suite where none replays one. The
    /// gate restores and saves the held git's store for it as for a runner's own build: relic's
    /// riscv64 compile built it in every run, 9m41s of its 19 minutes, and FreeBSD's 5m50s,
    /// as a compile sets up nothing and so restored no store. Null, and
    /// absent from the matrix, for the rest, and for every job of a package that holds no git.
    guest_git: ?bool = null,
    /// A job of the package's own that names no runner: the package's on any machine, which
    /// the hosted gate runs on Linux and a gate at hand runs wherever it is.
    any_host: bool = false,
    /// The configured target a test job builds and runs on its runner, when it is not the
    /// runner's own (`ownTargetJobs`); null for the runner's own.
    target: ?[]const u8 = null,
    /// The toolchain the job's runner takes, by its name (`toolchain_names`): the gate downloads
    /// that runner's artifact alone. The caller's matrix sets it (`include`); the plan, whose
    /// jobs are keyed without it, leaves it null.
    toolchain: ?[]const u8 = null,
    /// The Zig the job builds with: the package's (`packageZig`), or the verified release a
    /// job of the package's own declares (`zig`). The gate installs it and takes its runner's
    /// toolchain built with it (`<runner>-zig-<version>`). Null only while the plan reads the
    /// declared jobs, for one that declares none; every planned job names it.
    zig: ?[]const u8 = null,
    /// The jobs of the package's own folded into this one (`within`), each run after its step,
    /// in its directory, on this runner: a small job takes no runner of its own. Null, and
    /// absent from the matrix, for the rest.
    then: ?[]const Folded = null,
    /// The Linux release leg the job's own suite is (`release_legs`' label, `legs_seconds`' key),
    /// or null. The plan's alone: the matrix holds none (`planless`).
    leg: ?[]const u8 = null,
    /// The `shards` entry the job's suite is sized by: its host's key and mode. Null for a job
    /// `shards` does not size. The plan's alone: the matrix holds none (`planless`).
    sharded: ?Sharded = null,
    /// The label of the image the job runs on where the package names one (`macos_image`, or a
    /// job's own in its `os`), `os`
    /// being the runner the plan knows it by. The plan's alone: the matrix holds it as its `os`.
    image: ?[]const u8 = null,

    /// A job of the package's own run inside another (`within`): its build's step and options,
    /// where it builds, and whether it installs its external tools first, by the step `prepare`
    /// where it names one and its directory's `setup_step` where that is null; or a Linux release
    /// leg folded into another's job, named by its label (`leg`, the plan's alone); or a target's
    /// link. `name` is what the job says of it: the package's own job's, or a link's with its
    /// target; its step where that is null. `sharded` is a leg's `shards` entry, as a job's own
    /// (`Job.sharded`), the plan's alone too.
    pub const Folded = struct { directory: []const u8, step: []const u8, args: []const u8 = "", setup: bool = true, prepare: ?[]const u8 = null, name: ?[]const u8 = null, leg: ?[]const u8 = null, sharded: ?Sharded = null };

    /// The runner's label, as the workflow asks for it (`runs-on`).
    pub fn label(job: Job) []const u8 {
        return job.image orelse job.os;
    }

    /// A `shards` entry: the host's key (`shards.<host>`) and the mode its count is given for.
    pub const Sharded = struct { host: []const u8, mode: Mode };
};

/// `job` as the matrix holds it and its cache is keyed: without what only the plan reads (its
/// legs' labels, its `shards` entry), so that naming them changes no caller.
fn planless(a: std.mem.Allocator, job: Job) !Job {
    var plain = job;
    plain.leg = null;
    plain.sharded = null;
    plain.image = null;
    if (job.then) |then| {
        const folded = try a.dupe(Job.Folded, then);
        for (folded) |*each| {
            each.leg = null;
            each.sharded = null;
        }
        plain.then = folded;
    }
    return plain;
}

/// A target no hosted runner is, whose tests run on its own kernel under QEMU.
pub const Machine = enum {
    none,
    /// riscv64 Linux, emulated: `qemu-system-riscv64`.
    riscv64,
    /// x86_64 FreeBSD under KVM: `qemu-system-x86_64` and the runner's /dev/kvm.
    freebsd,
};

/// The options of `ci/workflow.json` (keys.zig). Any other key is refused, so a misspelt one
/// cannot quietly change nothing.
const workflow_options = keys.workflow;

/// The minutes the fuzz job fuzzes for, `fuzz_minutes` in the configuration: `max_fuzz_minutes`
/// unless it says, 0 for no fuzz job and no hardened campaign.
pub fn fuzzMinutes(config: src.Value) !usize {
    const value = src.get(config, "fuzz_minutes");
    if (value == .null_value) return max_fuzz_minutes;
    const minutes = src.integer(value) orelse -1;
    if (minutes < 0 or minutes > max_fuzz_minutes) {
        problem = comptime std.fmt.comptimePrint("fuzz_minutes: a whole number of minutes from 0 (no fuzz job) to {d}, which leaves a nightly job's {d} minutes room for its build; a longer campaign is a dispatched fuzz run's (`fuzz-minutes`)", .{ max_fuzz_minutes, jobMinutes(.nightly) });
        return error.InvalidFuzzMinutes;
    }
    return @intCast(minutes);
}

/// The most minutes the planned fuzz job fuzzes for: ten, which leaves a nightly job's minutes its
/// build and its corpora's save.
pub const max_fuzz_minutes = 10;
/// The most minutes a dispatched fuzz run fuzzes for: GitHub's 360, less the 20 its build and
/// last session are given and 10 to spare.
pub const max_dispatched_fuzz_minutes = 330;

/// Whether the package's nightly fuzzes, in the fuzz job and the hardened campaign alike: it
/// declares shakedown and its `fuzz_minutes` are not 0. One that takes shakedown for its benchmarks
/// alone says 0: its campaign has nothing to fuzz, and leaves no corpora for its job to keep.
fn fuzzes(inputs: Inputs) !bool {
    return try fuzzMinutes(inputs.config) > 0 and inputs.facts.fuzzed;
}

/// The fuzz job: the package's properties under the fuzzer for its minutes (`ci-fuzz`), where
/// the build has the step, which it has when the package declares shakedown, and its minutes
/// are not 0. The nightly tier runs it, and a dispatched fuzz run runs it alone. It shares no
/// job: its corpora are its job's.
fn fuzzJob(a: std.mem.Allocator, inputs: Inputs, tier: Tier) !?Job {
    if (!try fuzzes(inputs)) return null;
    return single(tier, .{
        .os = hosts[0],
        .name = "fuzz",
        .step = "ci-fuzz",
        .args = try a.print("-Dci-lint=false -Dci-bench-smoke=false{s}", .{try buildArgs(a, src.get(inputs.config, "build_args"))}),
        .setup = true,
        .zig = try toolZig(a, inputs.facts),
    });
}

/// The coverage leg (`ci-coverage`): the suite built from the package's sources instrumented
/// with counters, then the package's lines and branches its runs ran, per file
/// (`coverage.zig`). Nightly, one of the Linux release legs (`release_legs`), on the runner
/// the job that holds it holds; its summary is the job's artifact, which the pages job publishes.
fn coverageJob(a: std.mem.Allocator, config: src.Value) !Job {
    return single(.nightly, .{
        .os = hosts[0],
        .name = coverage_leg,
        .step = "ci-coverage",
        .args = try a.print("-Dci-lint=false -Dci-bench-smoke=false{s}", .{try buildArgs(a, src.get(config, "build_args"))}),
        .setup = true,
    });
}

/// The coverage leg's name, before it folds into the Linux release legs' job.
const coverage_leg = "coverage";

fn shardCount(value: src.Value) !usize {
    if (value == .null_value) return 1;
    const count = src.integer(value) orelse return error.InvalidShardCount;
    if (count < 1) return error.InvalidShardCount;
    return std.math.cast(usize, count) orelse error.InvalidShardCount;
}

fn shardName(a: std.mem.Allocator, index: usize, count: usize) ![]const u8 {
    return if (count > 1) a.print("{d}/{d}", .{ index + 1, count }) else "";
}

/// A field left at null is no field, so a job that sets none is written, and keyed, as it
/// was before the field was.
pub const job_json: strand.json.WriteOptions = .{ .nulls = .omit };

/// A declared job's `zig`: a Zig release `zig_version.zig` verifies other than the package's,
/// which a job that names none builds with; null when it names none.
fn declaredZig(a: std.mem.Allocator, name: []const u8, given: src.Value, package: []const u8) !?[]const u8 {
    if (given == .null_value) return null;
    const text = if (given == .string) given.string else {
        problem = try a.print("jobs: {s}: zig is a Zig release, as \"0.17.1\"", .{name});
        return error.InvalidDeclaredJob;
    };
    if (std.mem.eql(u8, text, package)) {
        problem = try a.print("jobs: {s}: Zig {s} is the package's own (build.zig.zon), which every job builds with; leave zig unset", .{ name, text });
        return error.InvalidDeclaredJob;
    }
    if (!verifiedRelease(text)) {
        problem = try a.print("jobs: {s}: zig `{s}` is no Zig release preflight verifies ({s})", .{ name, text, zig_version.supported });
        return error.InvalidDeclaredJob;
    }
    return text;
}

/// A tier's jobs as the caller hands them to zig.yml: the gate's, and the compiles of the suites
/// compiled apart (`compiledApart`) and the jobs that start once every compile has ended, each
/// the matrix of a job of its own, as a job of one matrix cannot wait for another of it.
pub const Split = struct { gate: []const Job, compile: []const Job, compiled: []const Job };

/// `tier`'s jobs by the matrix each is in, by its phase (`phaseOf`).
pub fn split(a: std.mem.Allocator, tier: Tier, jobs: []const Job) !Split {
    var gate: std.ArrayList(Job) = .empty;
    var compile: std.ArrayList(Job) = .empty;
    var compiled: std.ArrayList(Job) = .empty;
    const apart = compilesApart(jobs);
    for (jobs) |job| try (switch (phaseOf(job, tier, apart)) {
        .early => &gate,
        .compile => &compile,
        .late => &compiled,
    }).append(a, job);
    return .{ .gate = gate.items, .compile = compile.items, .compiled = compiled.items };
}

/// When a job of a tier runs: in the gate's phase, from the run's start, with nothing waiting
/// for it (`early`); from the start, with the later jobs waiting for it (`compile`): a compile
/// apart and, in the release and nightly tiers, the checks beside them (`gateCheck`); or once
/// all of those have ended (`late`): the suite jobs that take the compiles and, where the tier
/// compiles apart, its artifact checks.
///
/// The checks are waited for so that they hold no runner beside the suites, which leaves those
/// runners to the suites' shards: with the checks counted beside both phases, relic's release
/// had no room for a third Windows shard, though in no run was a check still running when the
/// suites began. The ci tier's hold theirs: a landing waits for no check before its suites.
const Phase = enum { early, compile, late };

fn phaseOf(job: Job, tier: Tier, apart: bool) Phase {
    if (job.operation == .compile) return .compile;
    if (job.compiled != null or (apart and artifactCheck(job))) return .late;
    if (apart and tier != .ci and gateCheck(job)) return .compile;
    return .early;
}

/// Whether a job is one of the gate's own checks of the sources, which runs no suite of the
/// runner's: the source checks, the documented snippets and the option values.
pub fn gateCheck(job: Job) bool {
    if (job.declared or job.operation != .execute) return false;
    for ([_][]const u8{ "lint", "snippets", "ci-options" }) |step| if (std.mem.eql(u8, job.step, step)) return true;
    return false;
}

/// Whether any of a tier's jobs compiles apart.
fn compilesApart(jobs: []const Job) bool {
    for (jobs) |job| if (job.operation == .compile) return true;
    return false;
}

/// Whether a job checks what the package releases, built from its source alone: the cross job's
/// shards (`objects`) and the links. Neither reads the gate's or a compile's work, so in a tier
/// that compiles apart they start beside the suites, once the compiles have ended, and hold no
/// runner beside the compiles: relic's release held its gate's 3 jobs, its 5 artifact checks
/// and its 9 compiles at once, 17, past the tier's 14.
fn artifactCheck(job: Job) bool {
    return job.operation == .objects or job.operation == .link;
}

/// `jobs` as a hosted caller's matrix.
pub fn include(a: std.mem.Allocator, jobs: []const Job) ![]const u8 {
    const entries = try a.alloc(Job, jobs.len);
    for (entries, jobs) |*each, job| each.* = try matrixEntry(a, job);
    return src.writeJson(a, .{ .include = entries }, job_json);
}

/// `job` as an entry of its matrix, written with `job_json`: naming the toolchain its runner
/// takes, and with none of what is the plan's alone.
pub fn matrixEntry(a: std.mem.Allocator, job: Job) !Job {
    var each = try planless(a, job);
    each.toolchain = try toolchainName(a, each);
    each.os = job.label();
    return each;
}

/// The toolchain's names for the hosted runners (`zig build toolchain`'s), in its order.
pub const toolchain_names = [_]struct { host: []const u8, name: toolchain_name.Runner }{
    .{ .host = hosts[0], .name = .linux },
    .{ .host = arm_hosts[0], .name = .@"linux-arm" },
    .{ .host = hosts[1], .name = .macos },
    .{ .host = hosts[2], .name = .windows },
    .{ .host = arm_hosts[1], .name = .@"windows-arm" },
    .{ .host = intel_mac_host, .name = .@"macos-intel" },
};

/// The toolchain's name for `job`'s runner, which every job's is (`every_host`):
/// `<runner>-zig-<version>`, the runner's toolchain built with the job's Zig (`Job.zig`),
/// which only that Zig builds (`zig build toolchain`).
fn toolchainName(a: std.mem.Allocator, job: Job) error{ UnknownHost, OutOfMemory }![]const u8 {
    for (toolchain_names) |runner| if (std.mem.eql(u8, runner.host, job.os)) return runner.name.label(a, job.zig.?);
    return error.UnknownHost;
}

/// The runners a run of `jobs` takes the toolchain for, as a JSON list in the toolchain's
/// order, which the caller hands the toolchain job's matrix: one job per runner and Zig, so the
/// run waits for the slowest build and not for their sum. Those its jobs run on, each with the
/// Zig its jobs there build with, and Linux with the package's (`package`), where the run's own
/// jobs run. The ci tier has no ARM job, and builds no ARM toolchain.
pub fn toolchainRunners(a: std.mem.Allocator, jobs: []const Job, package: []const u8) ![]const u8 {
    return src.writeJson(a, try toolchainRunnerNames(a, jobs, package, .taken), .{});
}

/// Every runner preflight builds a toolchain for, with every Zig release preflight verifies,
/// as `toolchainRunners` lists them: what preflight's own release run builds, and so the
/// release carries (`held/toolchain.zig`) for a package of either Zig, whether its own jobs
/// take a runner's or only its nightly's do.
pub fn everyToolchainRunner(a: std.mem.Allocator, jobs: []const Job, package: []const u8) ![]const u8 {
    return src.writeJson(a, try toolchainRunnerNames(a, jobs, package, .every), .{});
}

/// The runners a run of `jobs` takes the toolchain for (`.taken`), or every runner with every
/// verified Zig (`.every`), by name (`<runner>-zig-<version>`), in the toolchain's order.
pub fn toolchainRunnerNames(a: std.mem.Allocator, jobs: []const Job, package: []const u8, which: enum { taken, every }) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (toolchain_names, 0..) |runner, index| {
        var zigs: std.ArrayList([]const u8) = .empty;
        if (which == .every) try zigs.appendSlice(a, &zig_version.releases) else if (index == 0) try zigs.append(a, package);
        // Each Zig a job on the runner builds with, once: its own toolchain job.
        for (jobs) |job| if (std.mem.eql(u8, job.os, runner.host)) try zigs.append(a, job.zig orelse package);
        for (zigs.items) |zig| {
            const name = try runner.name.label(a, zig);
            for (names.items) |known| {
                if (std.mem.eql(u8, known, name)) break;
            } else try names.append(a, name);
        }
    }
    return names.items;
}

/// A job's cache scope: everything that changes what it builds and runs.
fn key(a: std.mem.Allocator, job: Job) ![]const u8 {
    var plain = try planless(a, job);
    plain.cache_key = "";
    plain.compile_key = null;
    // How many compiles a suite takes changes what it waits for, not what it builds.
    plain.compiles = null;
    const text = try src.writeJson(a, plain, job_json);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &hash, .{});
    return a.print("{x}", .{hash[0..8]});
}

/// What the release and the nightly tiers' source checks run with: `--release` to their run
/// (build.zig), at which the lint's types half reads every system's code.
const release_flag = "-Dci-release";

/// The build options that change how a build's steps run and nothing it compiles. The release
/// bar's changes what one step compiles, the lint's types half, which `compileKey` asks for by name.
const run_only_flags = [_][]const u8{ release_flag, compile_only_flag };

/// What a compile apart builds with beside its suite job's own arguments (`-Dci-compile-only`,
/// build.zig): it runs none of them.
pub const compile_only_flag = "-Dci-compile-only";

fn runOnly(word: []const u8) bool {
    if (std.mem.startsWith(u8, word, jobs_flag)) return true;
    for (run_only_flags) |flag| {
        if (std.mem.eql(u8, word, flag)) return true;
        if (std.mem.startsWith(u8, word, flag) and word[flag.len] == '=') return true;
    }
    return false;
}

/// A job's compile key (`Job.compile_key`): its arguments less the run-only ones, its targets,
/// its target and its directory, hashed.
fn compileKey(a: std.mem.Allocator, job: Job) ![]const u8 {
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    var words = std.mem.tokenizeAny(u8, job.args, " \t");
    while (words.next()) |word| if (!runOnly(word)) {
        hasher.update(word);
        hasher.update(" ");
    };
    for ([_][]const u8{ job.targets, job.target orelse "", job.directory }) |part| {
        hasher.update("\x00");
        hasher.update(part);
    }
    // Every system's roots, where a leg of the job compiles them. Under one key a run on main kept
    // whichever tier's it saved first, and the release's compiled the other systems' each time.
    for (job.then orelse &.{}) |leg| if (std.mem.eql(u8, leg.step, types_step) and std.mem.find(u8, leg.args, release_flag) != null) hasher.update("\x00every system\x00");
    // The targets a cross compile builds whole, where it has any: hashed only then, so that
    // every other job's key is as it was.
    if (job.built) |built| {
        hasher.update("\x00built\x00");
        hasher.update(built);
    }
    const hash = hasher.finalResult();
    return a.print("{x}", .{hash[0..8]});
}

/// The optimize modes the gate runs, spelled as `-Doptimize` takes them.
pub const Mode = std.lang.Optimize;

/// The mode a runner's suite runs in, where a job of `tier` proves the package runs there.
/// The ci tier's is Debug on every host: a job's shards divide its run between them, never its
/// compile, which each shard does whole, so the ci tier's ten minutes go to the mode that
/// compiles fastest and smallest, and a package whose Debug run is long takes `shards`. relic's
/// quick suite compiled in 1m03 at a 4.35 GB peak in Debug and in 4m02 at 6.9 GB in ReleaseSafe
/// (an M3 Max at -j3), and its macOS and Windows ReleaseSafe jobs were still compiling when ci
/// ended them at ten minutes: macos-latest is a 3-core M1 with 7 GB. Debug's
/// run is the longer, about twice ReleaseSafe's (682 against
/// 308 s on macOS, 411 against 188 on Windows), which shards divide. The release tier runs
/// ReleaseSafe, which keeps every safety check, on every host: macOS's and Windows' suites
/// here, Linux's beside its Debug one (`releaseSuites`), so no mode loses a host, it moves to the
/// tier with the minutes. Elsewhere Linux runs Debug and Windows on aarch64 ReleaseSafe, whose
/// Debug suite ran out at 16 to 18 minutes.
fn suiteMode(host: []const u8, tier: Tier) Mode {
    if (tier == .ci or std.mem.startsWith(u8, host, "ubuntu-")) return .debug;
    return .safe;
}

/// The name a job shows for `mode`.
pub fn title(mode: Mode) []const u8 {
    return switch (mode) {
        .debug => "Debug",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
        .small => "ReleaseSmall",
    };
}

/// How the name of a job whose result the run does not take ends (an `advisory` one's, Zig
/// master's in zig.yml), and no other's: `runners` knows the job by it.
pub const advisory_ending = "non-blocking)";

/// The jobs of `tier`, as the hosted caller's matrix, each as it runs, within the run's bounds
/// (`bounded`). Its Linux legs leave a slower runner room (`Spare`) but where that takes a job more
/// than `at_most` gives the tier.
pub fn plan(a: std.mem.Allocator, inputs: Inputs, tier: Tier) ![]Job {
    const said = problem;
    return dealtFor(a, inputs, tier, .slowest) catch |err| switch (err) {
        error.TooManyJobs => {
            problem = said;
            return dealtFor(a, inputs, tier, .none);
        },
        else => return err,
    };
}

/// The runner the Linux legs that share a job end within it on: the slowest, or one as fast as
/// those that measured them.
const Spare = enum {
    slowest,
    none,

    /// The most measured seconds the legs that share a job of `budget` seconds may take.
    fn most(spare: Spare, budget: u64) u64 {
        return switch (spare) {
            .slowest => withRoom(budget),
            .none => budget,
        };
    }
};

fn dealtFor(a: std.mem.Allocator, inputs: Inputs, tier: Tier, spare: Spare) ![]Job {
    try validate(a, inputs);
    const package = try packageZig(a, inputs.facts);
    var base: std.ArrayList(Job) = .empty;
    if (tier == .fuzz) {
        if (try fuzzJob(a, inputs, tier)) |job| try base.append(a, job);
    } else try tierJobs(a, inputs, tier, &base);
    try addSuiteArgs(a, inputs.config, tier, base.items);
    if (tier != .fuzz) try addNamedSuiteArgs(a, inputs, base.items);
    // The Linux legs fold into the fewest jobs their measured seconds fit in the tier's
    // (`legs_seconds`, in pairs where none are measured), and each link is a job of its own, as
    // the release tier runs and measures them, unless the package declares otherwise
    // (`links_in_one_job`): fixed by the file, from the package's measured jobs, never folded past
    // them to fit the runners. Folded to fit, relic's two Windows links ran 12 minutes each in a job
    // of their own and out of time in one, and four Linux legs in one
    // job ran out of a nightly's twenty minutes cold in chronicle, cloak and bay.
    const together = try linksInOneJob(a, inputs.config);
    var jobs = base;
    if (tier == .release or tier == .nightly) try releaseLegs(a, inputs.lock, tier, spare, &jobs);
    if (together.macos) try foldLinks(a, &jobs, "macOS");
    if (together.windows) try foldLinks(a, &jobs, "Windows");
    try kindCpus(a, inputs, tier, jobs.items);
    if (tier != .fuzz) try compiledApart(a, inputs, tier, &jobs);
    // Every job builds with the package's Zig, as bay builds it on the machine, or the release
    // it declares: a job naming none would take whatever the workflow fell back to.
    for (jobs.items) |*job| {
        if (job.zig == null) job.zig = package;
        job.cache_key = try key(a, job.*);
        job.compile_key = try compileKey(a, job.*);
        if (job.advisory != true and std.mem.endsWith(u8, job.name, advisory_ending)) {
            problem = try a.print("{s}: a job's name ends in `{s}` only where the run does not take its result (`advisory`): name it, or the configuration it is of, otherwise", .{ job.name, advisory_ending });
            return error.AdvisoryJobName;
        }
    }
    if (try macosImage(a, inputs.config)) |image| for (jobs.items) |*job| {
        if (std.mem.eql(u8, job.os, hosts[1]) and job.image == null) job.image = image;
    };
    // After the keys, which it leaves as they were: the store is cached apart from Zig's caches.
    if (src.get(inputs.config, "git") != .null_value) for (jobs.items) |*job| {
        if (job.machine != .none and job.replay != true) job.guest_git = true;
    };
    if (tier != .fuzz) bounded(a, inputs.config, tier, jobs.items) catch |err| {
        if (err == error.TooManyJobs and tier != .ci) problem = try a.print("{s}, or let jobs share a runner: the Linux legs by the seconds `preflight measured` records of them (`legs_seconds`), or a system's links by `links_in_one_job`", .{problem});
        return err;
    };
    // After the keys and the names too, which know a job by its shard alone: a seed changes which
    // of the tests a job runs and nothing it compiles, and a run's times are read by those keys to
    // choose one. Every shard has it from here, in the one text its tests are dealt by.
    const seed = shardsSeed(inputs.lock);
    if (seed != 0) for (jobs.items) |*job| {
        if (job.shard.len != 0) job.shard = try a.print("{s}@{d}", .{ job.shard, seed });
    };
    return jobs.toOwnedSlice(a);
}

/// The links of `system` (`linkJobs`, named "(macOS)" or "(Windows)") as one job, its targets
/// one after another.
fn foldLinks(a: std.mem.Allocator, jobs: *std.ArrayList(Job), system: []const u8) !void {
    var i: usize = 0;
    while (i < jobs.items.len) : (i += 1) {
        if (jobs.items[i].operation != .link) continue;
        const first = &jobs.items[i];
        const name = first.name[0 .. std.mem.findScalarLast(u8, first.name, ')').? + 1];
        if (!std.mem.endsWith(u8, name[0 .. name.len - 1], system)) continue;
        first.name = name;
        var j = i + 1;
        while (j < jobs.items.len) {
            const other = jobs.items[j];
            if (other.operation == .link and std.mem.eql(u8, other.os, first.os) and std.mem.startsWith(u8, other.name, name)) {
                first.targets = try a.print("{s} {s}", .{ first.targets, other.targets });
                // What runs within the folded link's job (`within`) runs within this one.
                if (other.then) |steps| first.then = try std.mem.concat(a, Job.Folded, &.{ first.then orelse &.{}, steps });
                _ = jobs.orderedRemove(j);
            } else j += 1;
        }
    }
}

/// The target a macOS runner's suites build, the runner's own, when they are compiled on Linux.
pub const macos_target = "aarch64-macos";

/// The steps a suite job runs that build the package's tests and run them: those a compile apart
/// serves (`compiledApart`), where `-Dci-compile-only` compiles and runs nothing (build.zig's
/// `testsOnly`; hardened, hardened-tsan and ci-coverage run `ci-test` in a build of their own,
/// which takes the option as every other). The fuzz campaigns' builds compile both ways Zig's
/// `--fuzz` builds a test, plain and instrumented, and fuzz nothing (`hardened.fuzzCompiles`,
/// `budget.compile`): relic's hardened-fuzz compiled its ReleaseSafe suite for the whole of its
/// job, and its deadline came before the fuzzer ran an input.
const compiled_steps = [_][]const u8{ "ci-test", "hardened", "hardened-tsan", "ci-coverage", "hardened-fuzz", "ci-fuzz" };

/// The steps a compile apart's job replays with no Zig (`replay`): the tests, and the hardened,
/// ThreadSanitizer and coverage runs, which build the tests again in a build of their own
/// (`hardened.again`, `preflight coverage`) whose runs the compile records as the tests'. A fuzz
/// campaign or session builds as it runs, its tests the fuzzer's.
pub const replayed_steps = [_][]const u8{ "ci-test", "hardened", "hardened-tsan", "ci-coverage" };

/// Whether a job replays `step`.
pub fn replayedStep(step: []const u8) bool {
    for (replayed_steps) |known| if (std.mem.eql(u8, known, step)) return true;
    return false;
}

/// Whether every leg folded into a job (`then`) is one a replay runs: a step of `replayed_steps`
/// in the job's own directory. A job of the package's own run within it builds.
fn replaysFolded(then: ?[]const Job.Folded) bool {
    for (then orelse &.{}) |leg| if (leg.directory.len != 0 or !replayedStep(leg.step)) return false;
    return true;
}

/// A tier's suites, each compiled in a job of its own and run in jobs that compile nothing. A
/// suite's compile is the most it asks of a runner: relic's whole suite in ReleaseSafe is one
/// LLVM module of about 15 minutes on the hosted Linux runner and 10.3 GB at its peak, past the
/// 7 GB macOS runner, and each shard of a suite compiled it again (relic's release run
/// ran out of time compiling on every host); in the ci tier's Debug each of its
/// Windows shards compiled relic's seven test programs for 3 to 4.7 minutes against a minute
/// of tests, and its third ran out. For each suite job (each
/// host, mode and step; each leg of the Linux legs' job), one compile job builds the job's step
/// with its arguments and `-Dci-compile-only`, running none of it, and hands on Zig's caches
/// (`compiled`); the job builds the same step with the same arguments, finds every compile
/// there, and only runs. A compile job has `compile_timeout_minutes`, the package's, measured;
/// in the ci tier at most the tier's minutes.
///
/// Only a package that sets `compile_timeout_minutes` compiles apart: one whose measured compile
/// outgrows a test job's minutes or its runner's memory (relic). A compile job holds a runner
/// as every other, and a package whose suites compile within their jobs
/// spends none on it.
///
/// Where the compile runs is where its cache is found again. Zig's cache digest takes each
/// input's path as its host writes it, `\` on Windows, so a compile serves only jobs on its own
/// system, at its own paths: each hosted runner of a kind has the same ones. Windows and Linux
/// compile on their own runner. macOS compiles on Linux, for `macos_target` (`-Dtarget`, which
/// its jobs take too), with both caches at one path, as POSIX paths are alike; only where its build links no framework (`Facts.sdk_targets`), as only a Mac has Apple's
/// SDK, else on the Mac.
///
/// Each suite job's build, and each step folded into it, for its runner kind's CPU (`kindCpu`,
/// `-Dcpu`), compiled apart or in its own job, in every tier, so what one runner compiled the
/// next of its kind finds in the caches whatever its model, and a dispatched fuzz run keys its
/// job as the nightly does. A job of the package's own builds as it says, a target's suite for
/// the target's CPU, a machine's for the machine's, and a Mac's compiled apart on Linux for the
/// Mac's target (`compiledApart`).
fn kindCpus(a: std.mem.Allocator, inputs: Inputs, tier: Tier, jobs: []Job) !void {
    const apart = tier != .fuzz and try compileMinutes(a, inputs.config) != null;
    const mac_on_linux = !linksFramework(inputs.facts, macos_target);
    for (jobs) |*job| {
        if (job.declared or job.operation != .execute or job.target != null or job.machine != .none) continue;
        if (!compiledStep(job.step)) continue;
        if (apart and mac_on_linux and std.mem.eql(u8, job.os, hosts[1])) continue;
        job.args = try a.print("{s} -Dcpu={s}", .{ job.args, kindCpu(job.os) });
        if (job.then) |legs| {
            const built = try a.dupe(Job.Folded, legs);
            for (built) |*leg| if (compiledStep(leg.step)) {
                leg.args = try a.print("{s} -Dcpu={s}", .{ leg.args, kindCpu(job.os) });
            };
            job.then = built;
        }
    }
}

/// What a compile builds for is a CPU every runner of the job's kind has (`kindCpu`, `-Dcpu`),
/// not the compile's own: the hosted x86_64 runners are znver3, 4 and 5, graniterapids and
/// emeraldrapids, and a build for the compile's CPU (Zig's native) holds what another lacks, so
/// each of the suite's jobs found nothing compiled for its own and compiled again (relic's
/// Windows shard 2/3 ran past its job), and a replay would run what its CPU
/// cannot. A Mac's compile on Linux names its target, whose CPU is the Mac's baseline. A suite
/// that compiles in its own job builds for its kind's CPU too, so the compile cache one runner
/// saved serves the next of its kind, whatever its model: native, hull's ci Linux job found
/// nothing of main's on a znver4 and compiled its tests for 3m50 of its 7 minutes.
///
/// A job takes its compiles by a pattern: the runner they ran on, its compile key and what it
/// compiles (`compiled`, "compiled-<runner>-<key>-<set>-*", `compiledSet`);
/// each compile's artifact is that and its number, so the Linux legs' job takes each leg's, and
/// no two compiles of a run share a name.
///
/// A suite job that runs `ci-test` replays its compile's runs (`replay`): the compile
/// records each run of the tests as the Maker resolved it, every program and file it names
/// among the caches it carries (`recording.zig`), and the job runs them with no Zig
/// (`checks/replay.zig`). Building the step again cost each job a Zig, its Maker, a fetch and a
/// configure: relic's Windows shard 2/3 compiled Zig's Maker for 107 s on a CPU the run's Maker
/// was not built for and met its watchdog, and its macOS shard 2/2 compiled
/// the programs its tests' run names (`--preflight-env`) for 3.5 minutes. The setup step's runs
/// are replayed too, a Mac's among them: its compile on Linux makes each program its runs name
/// for the Mac (`recording.zig`). The Linux legs' job replays each leg it holds, the hardened
/// and coverage legs' too (`replayed_steps`), each leg's compiles recording under the leg's
/// place in the job (`record_suite`): it built each leg on the compiles it unpacked, and Zig
/// compiled what reached a package's C or assembly sources again, as the job's checkout
/// extracts the packages anew (parley's ReleaseSafe leg, 9 of its 20 minutes).
/// A job holding a step no replay runs (a fuzz campaign, a job of the package's
/// own), a step other than `ci-test` and a package that builds a step before its tests
/// (`before_tests_step`) build as before.
///
/// A suite a runner executes on an ABI not its own (`ownTargetJobs`, `-Dtarget`) compiles apart
/// as the runner's own does, on its own runner: its target names its CPU, the target's baseline,
/// and it replays nothing, its runs built as before.
///
/// A package that compiles apart compiles every suite job's build apart, and a plan where one
/// would still compile in its own job is refused by name: its compile would take the job's
/// minutes from its tests. The package's own jobs (`jobs`) are its to size.
///
/// A machine's suite (`-Dci-vm`: riscv64 Linux under QEMU, x86_64 FreeBSD under KVM) compiles
/// apart whenever it is sharded, or its package compiles apart, minutes or not: each shard compiled the whole suite for the
/// machine again before its first boot (uplink's riscv64 nightly, 418 s of 595 before it, in
/// each of its 4 shards). Its compile, on the Linux runner its shards run
/// on, makes the machine's kernel and image too, set up as they are (`machine`), and each shard
/// boots them and replays its runs (`recording.zig`). It takes no runner kind's CPU: it builds
/// for the machine's target. Its compile wave runs before its shards' as every compile's does,
/// so it holds no more runners at once than the shards did, one job more in all.
fn compiledApart(a: std.mem.Allocator, inputs: Inputs, tier: Tier, jobs: *std.ArrayList(Job)) !void {
    const minutes = try compileMinutes(a, inputs.config);
    const mac_on_linux = !linksFramework(inputs.facts, macos_target);
    const builds_first = src.get(inputs.config, "before_tests_step") == .string;
    var compiles: std.ArrayList(Job) = .empty;
    for (jobs.items) |*job| {
        if (job.declared or job.operation != .execute) continue;
        if (!compiledStep(job.step)) continue;
        // A machine's suite (`-Dci-vm`) compiles apart once it is sharded, whatever the
        // package's compile minutes; a runner's own, only where the package sets them.
        const on_machine = job.machine != .none;
        const apart = minutes != null or (on_machine and job.shard.len != 0);
        const own_target = job.target != null;
        const on_mac = std.mem.eql(u8, job.os, hosts[1]) and !own_target;
        if (!apart) continue;
        // A Mac's suite compiled on Linux names the Mac's target, whose CPU is the Mac's
        // baseline; every other builds for the CPU `kindCpu` gave it (`kindCpus`).
        if (on_mac and mac_on_linux) {
            job.args = try a.print("{s} -Dtarget={s}", .{ job.args, macos_target });
            job.target = macos_target;
        }
        // Where its compiles run, by runner: a key alone is the same on every system for one
        // step and arguments, and a job takes only what its own system's compile made.
        const compiled_on = if (on_mac and mac_on_linux) hosts[0] else job.os;
        if (replayedStep(job.step) and replaysFolded(job.then) and !builds_first and !own_target) job.replay = true;
        var parts: std.ArrayList(Job.Folded) = .empty;
        // Each part's suite among the job's, its own 0 (`record_suite`).
        var suites: std.ArrayList(usize) = .empty;
        // Each suite the job runs, its own and each leg folded into it, that compiles in several
        // jobs (`compile_jobs`, by its runner's key and its mode) is a part of each.
        var whole: std.ArrayList(Job.Folded) = .empty;
        try whole.append(a, .{ .directory = job.directory, .step = job.step, .args = job.args });
        for (job.then orelse &.{}) |leg| if (compiledStep(leg.step)) try whole.append(a, leg);
        var shared = false;
        for (whole.items, 0..) |suite, index| {
            const pieces = try compileJobsOf(a, inputs.config, job.*, suite);
            shared = shared or pieces > 1;
            for (0..pieces) |piece| {
                const share = if (pieces == 1) "" else try a.print(" {s}={d}/{d}", .{ compile_part_flag, piece + 1, pieces });
                try parts.append(a, .{ .directory = suite.directory, .step = suite.step, .args = try a.print("{s}{s}", .{ suite.args, share }) });
                try suites.append(a, index);
            }
        }
        // The compile key leaves the step out, so two suites of one key compile apart under the
        // key and what they compile (`compiledSet`): each compile's artifact is named once in the
        // run, and a suite's pattern takes its own compiles and no other's. strand's fuzz and
        // hardened-tsan (one key) each uploaded `compiled-ubuntu-latest-<key>-1`, the download
        // merged the two into one archive, and each job's unpack found 1 of its 2.
        const pattern = try a.print("compiled-{s}-{s}-{s}", .{ compiled_on, try compileKey(a, job.*), try compiledSet(a, parts.items, job.zig) });
        job.compiled = try a.print("{s}-*", .{pattern});
        var number: usize = 0;
        for (parts.items, suites.items) |part, index| {
            const args = try a.print("{s} {s}=true", .{ part.args, compile_only_flag });
            const record_suite: ?usize = if (job.replay != null and index != 0) index else null;
            const known = for (compiles.items) |*known| {
                if (std.mem.startsWith(u8, known.compiled.?, pattern) and std.mem.eql(u8, known.os, compiled_on) and std.mem.eql(u8, known.step, part.step) and std.mem.eql(u8, known.args, args) and std.mem.eql(u8, known.directory, part.directory) and known.record_suite == record_suite) break known;
            } else null;
            if (known) |compile| {
                if (job.replay != null) compile.records = true;
                continue;
            }
            number += 1;
            var compile = single(tier, .{
                .os = compiled_on,
                .name = if (shared and whole.items.len == 1) try a.print("{s} {d}/{d}", .{ try compileName(a, job.*, part, 1, 1), number, parts.items.len }) else try compileName(a, job.*, part, number, parts.items.len),
                .step = part.step,
                .args = args,
                .directory = part.directory,
                // Its job's Zig: another's caches would serve the job nothing.
                .zig = job.zig,
                .operation = .compile,
                .target = job.target,
                .compiled = try a.print("{s}-{d}", .{ pattern, number }),
                .records = job.replay,
                .record_suite = record_suite,
                // A machine's compile runs what makes its kernel and image (`recording.zig`),
                // which may boot it (its packages installed), so it is set up as its shards are.
                .machine = job.machine,
            });
            // The ci tier holds every job to its minutes, a landing's run, and compiles in Debug,
            // the quick mode: the measured minutes are a release mode's (relic's ReleaseSafe). A
            // machine's compile, which no minutes size, takes its tier's.
            compile.job_timeout = if (minutes) |given| (if (tier == .ci) @min(given, jobMinutes(.ci)) else given) else jobMinutes(tier);
            try compiles.append(a, compile);
        }
    }
    if (minutes != null) try noneCompilesInJob(a, jobs.items);
    for (jobs.items) |*job| if (job.compiled) |pattern| {
        var count: usize = 0;
        for (compiles.items) |compile| if (std.mem.startsWith(u8, compile.compiled.?, pattern[0 .. pattern.len - 1])) {
            count += 1;
        };
        job.compiles = count;
    };
    try jobs.appendSlice(a, compiles.items);
}

/// What a suite job compiles, hashed: each part's directory, step and arguments less the run-only
/// ones, and `zig`, the Zig it builds with where that is not the package's. Jobs that compile the
/// same (a suite's shards) share their compiles; any other two differ.
fn compiledSet(a: std.mem.Allocator, parts: []const Job.Folded, zig: ?[]const u8) ![]const u8 {
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    if (zig) |version| {
        hasher.update(version);
        hasher.update("\x02");
    }
    for (parts) |part| {
        hasher.update(part.directory);
        hasher.update("\x00");
        hasher.update(part.step);
        hasher.update("\x00");
        var words = std.mem.tokenizeAny(u8, part.args, " \t");
        while (words.next()) |word| if (!runOnly(word)) {
            hasher.update(word);
            hasher.update(" ");
        };
        hasher.update("\x01");
    }
    const hash = hasher.finalResult();
    return a.print("{x}", .{hash[0..4]});
}

/// Refuses, by name, a job of a package that compiles apart that would still compile its suite
/// in its own minutes: one that builds a suite's step, or holds one (`then`), and takes no
/// compile's caches. The package's own jobs are its to size.
///
/// A suite run beside its link (`dealLinks`) is none: that link compiled it.
fn noneCompilesInJob(a: std.mem.Allocator, jobs: []const Job) !void {
    for (jobs) |job| {
        if (job.declared or job.operation != .execute or job.compiled != null) continue;
        const legs = job.then orelse &.{};
        const step = if (compiledStep(job.step)) job.step else for (legs, 0..) |leg, at| {
            if (compiledStep(leg.step) and !linkedBefore(legs[0..at], leg)) break leg.step;
        } else continue;
        problem = try a.print("{s}: the job would compile its suite ({s}) in its own minutes, where the package compiles apart (`compile_timeout_minutes`): each job that runs the suite takes its build from a compile job", .{ job.name, step });
        return error.CompiledInJob;
    }
}

/// Whether a step of `before`, earlier in the job, links the build `suite` runs.
fn linkedBefore(before: []const Job.Folded, suite: Job.Folded) bool {
    return for (before) |step| {
        if (std.mem.eql(u8, step.step, "ci-link") and std.mem.endsWith(u8, suite.args, step.args)) break true;
    } else false;
}

/// The CPU every hosted runner of `os`'s kind has: AVX2's x86_64_v3 on the x86_64 runners (the
/// oldest, znver3, has no AVX-512), and the architecture's baseline on the ARM runners and the Mac.
fn kindCpu(os: []const u8) []const u8 {
    return if (std.mem.eql(u8, os, hosts[0]) or std.mem.eql(u8, os, hosts[2])) "x86_64_v3" else "baseline";
}

/// Whether every hosted runner of `os`'s kind has the CPU a `targets` entry names (`cpu`, null
/// where it names none): the kind's own (`kindCpu`) or a level below it. Any other CPU's name,
/// and one with features added, says nothing of the runners.
fn everyRunnerHas(os: []const u8, cpu: src.Value) bool {
    if (cpu != .string) return true;
    const levels = [_][]const u8{ "baseline", "x86_64", "x86_64_v2", "x86_64_v3" };
    const most = kindCpu(os);
    for (levels) |level| {
        if (std.mem.eql(u8, cpu.string, level)) return true;
        if (std.mem.eql(u8, most, level)) return false;
    }
    return false;
}

/// The compile jobs a suite compiles in (`compile_jobs`, by its runner's key and its mode, as
/// `shards`; a machine's suite by the machine's, `riscv64` or `freebsd`; a leg of the Linux legs'
/// job by Linux's and the leg's mode; the ThreadSanitizer run by `tsan`): its binaries dealt among them (`compiling.deal`), as one
/// job's memory or minutes cannot hold them all. relic's two ReleaseSafe suite parts for the Mac
/// peak at 7.4 GB each: both beside its programs are past a 16 GB runner, and one after the
/// other about 21 minutes; its Linux ReleaseFast leg and its riscv64 suite compiled for 16 of
/// their 19 minutes.
fn compileJobsOf(a: std.mem.Allocator, config: src.Value, job: Job, suite: Job.Folded) !usize {
    // The compile job deals the binaries of `ci-test` (build.zig's `testsOnly`): the runner's
    // suite, a leg of the Linux legs' job that runs it, a machine's suite. hardened-tsan's build
    // takes the share with its other options (`hardened.forward`) and deals the step it runs.
    if (std.mem.eql(u8, suite.step, tsan_leg)) return countOf(a, config, "compile_jobs", tsan_name, .debug);
    if (!std.mem.eql(u8, suite.step, "ci-test")) return 1;
    const host = switch (job.machine) {
        .riscv64 => emulated_host_name,
        .freebsd => freebsd_host_name,
        .none => for (every_host, host_names ++ arm_host_names ++ .{intel_mac_name}) |os, name| {
            if (std.mem.eql(u8, os, job.os)) break name;
        } else return 1,
    };
    var mode: Mode = .debug;
    var words = std.mem.tokenizeScalar(u8, suite.args, ' ');
    while (words.next()) |word| if (std.mem.startsWith(u8, word, "-Doptimize=")) {
        mode = std.meta.stringToEnum(Mode, word["-Doptimize=".len..]) orelse mode;
    };
    return countOf(a, config, "compile_jobs", host, mode);
}

/// The option a compile job's build is given its share by (`compileJobsOf`).
pub const compile_part_flag = "-Dci-compile-part";

fn compiledStep(step: []const u8) bool {
    for (compiled_steps) |known| if (std.mem.eql(u8, known, step)) return true;
    return false;
}

/// A compile's job name: its suite job's, `compile` in place of `test`, and the step where the
/// job runs several (the Linux legs').
fn compileName(a: std.mem.Allocator, job: Job, part: Job.Folded, number: usize, parts: usize) ![]const u8 {
    const suite = baseName(job.name);
    const rest = if (std.mem.startsWith(u8, suite, "test ")) suite["test ".len..] else suite;
    if (parts == 1) return a.print("compile {s}", .{rest});
    return a.print("compile {s} {d}/{d} ({s} {s})", .{ rest, number, parts, part.step, std.mem.trim(u8, part.args, " ") });
}

/// The minutes a compile job has: `compile_timeout_minutes`, the package's, set from a measured
/// run's compile with room; at most GitHub's 360. Null where it is unset: the package's suites
/// compile in their own jobs.
pub fn compileMinutes(a: std.mem.Allocator, config: src.Value) !?usize {
    const value = src.get(config, "compile_timeout_minutes");
    if (value == .null_value) return null;
    const minutes = src.integer(value) orelse 0;
    if (minutes < 1 or minutes > 360) {
        problem = try a.print("compile_timeout_minutes: a whole number of minutes from 1 to 360, a compile job's limit, set from a measured run's compile", .{});
        return error.InvalidCompileMinutes;
    }
    return @intCast(minutes);
}

/// The release tier's Linux legs, which the nightly runs too: its ReleaseSafe and ReleaseFast
/// suites and the hardened run, each by its job's name, what the legs' job names it, and the
/// mode of its entry under `shards`, null for one no entry splits, whose key is `host`.
const release_legs = [_]struct { job: []const u8, label: []const u8, mode: ?Mode = null, host: []const u8 = host_names[0], when_measured: bool = false }{
    .{ .job = "test (ubuntu-latest, ReleaseSafe)", .label = "ReleaseSafe", .mode = .safe },
    .{ .job = "test (ubuntu-latest, ReleaseFast)", .label = "ReleaseFast", .mode = .fast },
    .{ .job = "hardened", .label = "hardened", .mode = .debug },
    // The nightly's alone.
    .{ .job = coverage_leg, .label = "coverage" },
    // The nightly's too, and a job of its own but where `legs_seconds` names it.
    .{ .job = tsan_leg, .label = tsan_leg, .mode = .debug, .host = tsan_name, .when_measured = true },
};
const tsan_leg = "hardened-tsan";

/// The seconds a job of `tier` gives its Linux legs, which run one after another: its minutes
/// less what the job spends outside them (`jobOwnSeconds`). A release or nightly job of a
/// package that measured no setup gives 855.
pub fn legsBudget(lock: Lock, tier: Tier) u64 {
    return workSeconds(tier, setupSeconds(lock));
}

/// What one of GitHub's runners takes for the same tests, in hundredths of what another does.
pub const slowest_runner = 145;

/// The seconds measured on any runner that the slowest ends within `budget`.
pub fn withRoom(budget: u64) u64 {
    return budget * 100 / slowest_runner;
}

/// The seconds a job of `tier` gives its work where its steps before its gate take `setup`.
pub fn workSeconds(tier: Tier, setup: u64) u64 {
    return jobMinutes(tier) * 60 -| (setup + save_seconds + build_end_seconds);
}

/// What a job spends outside its work, the legs or option values it holds: its steps before its
/// gate (`setupSeconds`), the 180 s its watchdog leaves the caches' save where the job saves them
/// (`save_seconds`), as every job of a run on the default branch does, a push's or a
/// schedule's, and its build's end after its work (`build_end_seconds`). A plan is the same on
/// every branch, so it holds the default branch's. Sized by hand before it was measured, 180 for
/// an options job from relic's job off the default branch, whose watchdog left 56 s, it let
/// glint's four 285 to 300 s values into a ci job that met its watchdog 277 s into their build.
pub fn jobOwnSeconds(lock: Lock) u64 {
    return setupSeconds(lock) + save_seconds + build_end_seconds;
}

/// A job's steps before its gate, as the package's cold jobs took them (`setup_seconds`, which
/// `preflight measured` writes): checkouts, Zig, the setup action's restores and the Maker's
/// build, and a compile's unpack. Where none is measured, 150: glint's options job
/// took 142 s cold (its Maker, Zig's products, its compile and its tools restored none), relic's
/// nightly legs job 96 s.
pub fn setupSeconds(lock: Lock) u64 {
    const given = src.integer(lock.size(setup_key)) orelse return default_setup_seconds;
    return @intCast(given); // safe: checkSetupSeconds holds it a whole number from 1
}

/// What a job's watchdog leaves the steps after its work where the job saves its caches:
/// watchdog.zig's `after_tests_s`, which the test runner's module holds and the planner does not
/// import (watchdog_test.zig holds the two alike).
pub const save_seconds = 180;

pub const setup_key = "setup_seconds";
pub const default_setup_seconds = 150;
/// A job's build after its last leg or value: relic's options job's 11 s, 15 here.
const build_end_seconds = 15;
/// The most `setup_seconds` may be: a job's steps before its gate past five minutes leave a
/// ci job less than its tests need, whatever they are.
pub const most_setup_seconds = 300;

/// Refuses a `setup_seconds` that is not a whole number of seconds from 1 to 300.
fn checkSetupSeconds(a: std.mem.Allocator, lock: Lock) !void {
    const given = lock.size(setup_key);
    if (given == .null_value) return;
    if (src.integer(given)) |seconds| if (seconds >= 1 and seconds <= most_setup_seconds) return;
    problem = try a.print("setup_seconds: a job's steps before its gate, as its cold jobs measured them (`preflight measured`), a whole number of seconds from 1 to {d}", .{most_setup_seconds});
    return error.InvalidSetupSeconds;
}

pub const seed_key = "shards_seed";

/// The seed every sharded job's tests are dealt by (`shards_seed`, which `preflight measured`
/// writes); 0 where there is none.
pub fn shardsSeed(lock: Lock) u32 {
    return @intCast(src.integer(lock.size(seed_key)) orelse return 0); // safe: checkShardsSeed holds it a whole number from 1 that fits
}

/// Refuses a `shards_seed` that is not a whole number from 1 a shard's text can name.
fn checkShardsSeed(a: std.mem.Allocator, lock: Lock) !void {
    const given = lock.size(seed_key);
    if (given == .null_value) return;
    if (src.integer(given)) |seed| if (seed >= 1 and seed <= std.math.maxInt(u32)) return;
    problem = try a.print("shards_seed: what the shards' tests are dealt by, as `preflight measured` chooses it, a whole number from 1 to {d}", .{std.math.maxInt(u32)});
    return error.InvalidShardsSeed;
}

/// A leg's index in `release_legs` by its label (`legs_seconds`' key), or null.
fn legNamed(label: []const u8) ?usize {
    for (release_legs, 0..) |leg, index| if (std.mem.eql(u8, leg.label, label)) return index;
    return null;
}

/// Refuses a `legs_seconds` that is not an object of the legs' measured seconds, by label
/// (`ReleaseSafe`, `ReleaseFast`, `hardened`, `coverage`, `hardened-tsan`), each a whole number
/// from 1.
fn checkLegsSeconds(a: std.mem.Allocator, lock: Lock) !void {
    const measured = lock.size("legs_seconds");
    if (measured == .null_value) return;
    if (measured == .object) {
        // Every member a leg's whole seconds, or the loop breaks to the refusal.
        for (measured.object) |member| {
            const seconds = src.integer(member.value) orelse break;
            if (seconds < 1 or legNamed(member.key) == null) break;
        } else return;
    }
    problem = try a.print("legs_seconds: an object of each Linux leg's measured seconds, by `ReleaseSafe`, `ReleaseFast`, `hardened`, `coverage` and `hardened-tsan`, each a whole number from 1", .{});
    return error.InvalidLegsSeconds;
}

/// Refuses a `legs_seconds` that names a leg past a job's budget alone, which no job holds, but for
/// one `shards` splits: its shards are its jobs, and what it took whole sizes none of them.
fn checkLegsFit(a: std.mem.Allocator, inputs: Inputs) !void {
    const measured = inputs.lock.size("legs_seconds");
    if (measured != .object) return;
    const most = legsBudget(inputs.lock, .release);
    for (measured.object) |member| {
        const seconds: u64 = @intCast(src.integer(member.value).?); // safe: checkLegsSeconds holds each a whole number from 1
        if (seconds <= most) continue;
        const leg = release_legs[legNamed(member.key).?]; // safe: checkLegsSeconds holds each a leg's label
        if (leg.mode) |mode| if (try shardsOf(a, inputs, leg.host, mode) > 1) continue;
        problem = try a.print("legs_seconds: {s} takes {d} s, past the {d} s a job gives its legs (its {d} minutes less the {d} s it spends outside them): split it with `shards` in ci/workflow.json, and measure a run of its shards", .{ member.key, seconds, most, jobMinutes(.release), jobOwnSeconds(inputs.lock) });
        return error.LegPastEveryJob;
    }
}

/// The measured seconds of the Linux legs `job` holds (`legs_seconds`); 0 for a job of none.
pub fn legsTake(lock: Lock, job: Job) u64 {
    const measured = lock.size("legs_seconds");
    var total = legTakes(measured, job.leg);
    for (job.then orelse &.{}) |each| total += legTakes(measured, each.leg);
    return total;
}

fn legTakes(measured: src.Value, label: ?[]const u8) u64 {
    const seconds = src.integer(src.get(measured, label orelse return 0)) orelse return 0;
    return @intCast(seconds); // safe: checkLegsSeconds holds each a whole number from 1
}

/// The jobs `tier`'s Linux legs fold into, each a list of indices of `release_legs`, in its
/// order; `present` the legs the tier plans as one job each. With the legs' seconds measured
/// (`legs_seconds`), the fewest jobs whose legs `spare`'s runner ends within the tier's budget
/// (`legsBudget`), dealt the longest first, each to the job with the fewest seconds
/// so far, a leg with none measured the mean of those measured. Dealt by the budget whole, legs
/// that took 828 and 852 of its 855 s ran out of time with every test green, in bay's release and
/// uplink's. A leg past that room has a job of its own. With none measured, two jobs of two,
/// ReleaseSafe with hardened and ReleaseFast with coverage, the layout nine of the family's
/// packages fit their nightly in. Fixed by the file, never tuned by a run.
fn legGroups(a: std.mem.Allocator, lock: Lock, tier: Tier, spare: Spare, present: []const usize) ![]const []const usize {
    const measured = lock.size("legs_seconds");
    if (measured != .object) return &.{ &.{ 0, 2 }, &.{ 1, 3 } };
    const labels = try a.alloc([]const u8, present.len);
    for (labels, present) |*label, leg| label.* = release_legs[leg].label;
    const weights = try legWeights(a, labels, measured);
    const room = spare.most(legsBudget(lock, tier));
    // Each leg alone has its job (`checkLegsFit`), so as many jobs as legs always do.
    for (1..@max(1, present.len) + 1) |count| {
        const dealt = try dealLongestFirst(a, labels, weights, count);
        const loads = try a.alloc(u64, count);
        const held = try a.alloc(usize, count);
        @memset(loads, 0);
        @memset(held, 0);
        for (dealt, weights) |job, weight| {
            loads[job] += weight;
            held[job] += 1;
        }
        const fits = for (loads, held) |load, legs| {
            if (legs > 1 and load > room) break false;
        } else true;
        if (!fits) continue;
        const groups = try a.alloc([]const usize, count);
        for (groups, 0..) |*group, job| {
            var legs: std.ArrayList(usize) = .empty;
            for (present, dealt) |leg, each| if (each == job) try legs.append(a, leg);
            group.* = legs.items;
        }
        return groups;
    }
    unreachable;
}

/// Each leg's measured seconds (`legs_seconds`, by label), a leg with none the mean of those
/// measured.
fn legWeights(a: std.mem.Allocator, labels: []const []const u8, measured: src.Value) ![]u64 {
    const weights = try a.alloc(u64, labels.len);
    var known: u64 = 0;
    var total: u64 = 0;
    for (labels, weights) |label, *weight| {
        const given = src.get(measured, label);
        weight.* = 0;
        if (given == .null_value) continue;
        weight.* = @intCast(src.integer(given).?); // safe: checkLegsSeconds holds each a whole number from 1
        known += 1;
        total += weight.*;
    }
    const mean: u64 = if (known == 0) 1 else @max(1, total / known);
    for (weights) |*weight| if (weight.* == 0) {
        weight.* = mean;
    };
    return weights;
}

/// Whether the package publishes a site on GitHub Pages (`"pages": true` in ci/workflow.json):
/// its caller then calls pages.yml after the gate, and grants that job alone Pages' permissions.
/// None by default: a package's releases carry its data (`release/data.zig`) whether or not it
/// publishes a site.
pub fn publishesPages(config: src.Value) !bool {
    const value = src.get(config, "pages");
    if (value == .null_value) return false;
    if (value == .boolean) return value.boolean;
    problem = "pages: true where the package publishes its site on GitHub Pages, false or left out where it does not";
    return error.InvalidPages;
}

/// The image the package's Apple Silicon jobs run on (`macos_image` in ci/workflow.json), by
/// GitHub's label; null for `macos-latest`. A package built against an SDK newer than that image's
/// names one that holds it: `xcode-27`, the macOS 27 image.
fn macosImage(a: std.mem.Allocator, config: src.Value) !?[]const u8 {
    const value = src.get(config, "macos_image");
    if (value == .null_value) return null;
    if (value == .string and runsOn(value.string, .macos, .aarch64)) return value.string;
    problem = try a.print("macos_image: the label of a GitHub image for Apple Silicon, as `xcode-27` or `macos-26`{s}", .{if (value == .string) try a.print("; `{s}` is none", .{value.string}) else ""});
    return error.InvalidMacosImage;
}

/// The systems whose links share one job (`links_in_one_job` in ci/workflow.json, `macos`,
/// `windows`): each target's link is a job of its own otherwise, as a link to a system's SDK runs
/// minutes (relic's Windows links 12 each).
const LinksTogether = struct { macos: bool = false, windows: bool = false };

fn linksInOneJob(a: std.mem.Allocator, config: src.Value) !LinksTogether {
    const value = src.get(config, "links_in_one_job");
    var together: LinksTogether = .{};
    if (value == .null_value) return together;
    if (value == .array) {
        for (value.array) |item| {
            if (item == .string and std.mem.eql(u8, item.string, "macos")) {
                together.macos = true;
            } else if (item == .string and std.mem.eql(u8, item.string, "windows")) {
                together.windows = true;
            } else break;
        } else return together;
    }
    problem = try a.print("links_in_one_job: the systems whose links share one job, of \"macos\" and \"windows\", as [\"macos\"]", .{});
    return error.InvalidLinksInOneJob;
}

/// The steps of the package's own build that `job` runs, each with its options: its own, and
/// each run within it (`Job.then`) in the package's directory. A step in a directory of its own
/// is another build's.
pub fn packageSteps(a: std.mem.Allocator, job: Job) ![]const Job.Folded {
    var steps: std.ArrayList(Job.Folded) = .empty;
    if (job.directory.len == 0) {
        try steps.append(a, .{ .directory = "", .step = job.step, .args = job.args, .setup = job.setup });
        for (job.then orelse &.{}) |each| if (each.directory.len == 0) try steps.append(a, each);
    }
    return steps.toOwnedSlice(a);
}

/// What the job of the release tier's Linux legs is named, before the legs it holds.
pub const release_legs_name = "Linux release legs";

/// The tier's Linux legs (`release_legs`), each one job, folded as `legGroups` groups them for
/// `tier`: each group's first leg's job, then each other's run after it (`Job.then`) in the
/// package's directory with its own options, every one run whatever the others did, the job
/// failing if any did. A group of which the tier plans one leg keeps its job. A leg split into
/// shards keeps its jobs, and is no leg the groups deal. A leg's job's own steps (`within`) go
/// with the leg, after it. The ThreadSanitizer run is a leg only where `legs_seconds` names it and
/// the package's own Zig builds it, as it builds the others of its job.
fn releaseLegs(a: std.mem.Allocator, lock: Lock, tier: Tier, spare: Spare, jobs: *std.ArrayList(Job)) !void {
    var present: std.ArrayList(usize) = .empty;
    for (release_legs, 0..) |leg, index| for (jobs.items) |*job| {
        if (!planLeg(job.*, leg.job)) continue;
        if (leg.when_measured and (job.zig != null or src.get(lock.size("legs_seconds"), leg.label) == .null_value)) break;
        job.leg = leg.label;
        break try present.append(a, index);
    };
    var gone: std.ArrayList(usize) = .empty;
    for (try legGroups(a, lock, tier, spare, present.items)) |group| {
        var held: std.ArrayList(usize) = .empty;
        var labels: std.ArrayList([]const u8) = .empty;
        for (group) |leg| for (jobs.items, 0..) |job, i| {
            if (!planLeg(job, release_legs[leg].job)) continue;
            try held.append(a, i);
            try labels.append(a, release_legs[leg].label);
            break;
        };
        if (held.items.len < 2) continue;
        var legs: std.ArrayList(Job.Folded) = .empty;
        for (held.items[1..]) |i| {
            try legs.append(a, .{ .directory = "", .step = jobs.items[i].step, .args = jobs.items[i].args, .setup = false, .leg = jobs.items[i].leg, .sharded = jobs.items[i].sharded });
            // What runs within the leg's job (`within`) runs within the job that holds the leg,
            // after it: folded in a pair, aegis's contracts-choices (`within` hardened) went
            // with hardened's job and ran in no tier (67c59be).
            try legs.appendSlice(a, jobs.items[i].then orelse &.{});
        }
        const merged = &jobs.items[held.items[0]];
        merged.name = try a.print("{s} ({s})", .{ release_legs_name, try std.mem.join(a, ", ", labels.items) });
        merged.then = try std.mem.concat(a, Job.Folded, &.{ merged.then orelse &.{}, legs.items });
        try gone.appendSlice(a, held.items[1..]);
    }
    // The folded legs' own jobs go, the latest first, so each index still names its job.
    std.mem.sort(usize, gone.items, {}, std.sort.desc(usize));
    for (gone.items) |i| _ = jobs.orderedRemove(i);
}

/// Whether `job` is the plan's own leg named `leg`. A job of the package's own may have a leg's
/// name (`coverage`, `hardened`), and runs as it is declared.
fn planLeg(job: Job, leg: []const u8) bool {
    return !job.declared and std.mem.eql(u8, job.name, leg);
}

/// The tiers `suite_args` may name: those that run the package's suites.
const suite_tiers = [_]Tier{ .ci, .release, .nightly };

/// The legs `suite_args` may name, by their `shards` key: each runner's suites, and the
/// machines' under QEMU and KVM. The hardened runs, ThreadSanitizer's among them, and the
/// cross job build no standard suite.
const suite_legs = host_names ++ arm_host_names ++ .{ emulated_host_name, freebsd_host_name, intel_mac_name };
/// The keys of `compile_jobs`: the suites' legs, and the ThreadSanitizer run's, which builds the
/// tests again in a mode of its own.
const compile_legs = suite_legs ++ .{tsan_name};

/// `suite_args`' arguments for `tier` given to its standard suite jobs (`ci-test`, every
/// host's, mode's and target's; not the source checks, snippets, compiles, links, hardened
/// runs, the fuzz job or the package's own jobs), after a leg's own (`legSuiteArgs`) and
/// `build_args`, whose value of an option they give goes, as a leg's own replace it
/// (`buildArgsUnder`): a package's quick form of its suite in the ci tier, its whole suite
/// everywhere else (relic's `{"ci": ["-Dref-formats=files"]}`). A job's arguments are in its
/// record (`key`), so a suite job given them is a record of its own, and with none declared
/// every job is as before.
fn addSuiteArgs(a: std.mem.Allocator, config: src.Value, tier: Tier, jobs: []Job) !void {
    const declared = src.get(config, "suite_args");
    if (declared == .null_value) return;
    const extra = try buildArgs(a, src.get(declared, @tagName(tier)));
    if (extra.len == 0) return;
    const general = try validatedArgs(a, src.get(config, "build_args"));
    for (jobs) |*job| if (standardSuite(job.*)) {
        var args: std.Io.Writer.Allocating = .init(a);
        var words = std.mem.tokenizeAny(u8, job.args, " \t");
        while (words.next()) |word| {
            const replaced = for (general) |arg| {
                if (std.mem.eql(u8, arg, word)) break gives(extra, optionName(arg));
            } else false;
            if (!replaced) try args.writer.print("{s} ", .{word});
        }
        // An option the job gives of its own, a target's `args`, is the more specific, and stays.
        // Asked of the job's own words alone: two of the tier's of one name are a list's values.
        const own = try a.dupe(u8, args.written());
        var added = std.mem.tokenizeAny(u8, extra, " \t");
        while (added.next()) |arg| if (!gives(own, optionName(arg))) try args.writer.print("{s} ", .{arg});
        job.args = try a.dupe(u8, std.mem.trimEnd(u8, args.written(), " "));
    };
}

/// `suite_args`' arguments for one suite, by its job's name (`test (ubuntu-latest, ReleaseSafe)`),
/// given to each of its jobs, its shards, in every tier it runs in. They are the most specific, so
/// an option they give takes the place of one `build_args`, the tier or the leg gives. The suite's
/// compile and what replays it are made of these jobs (`compiledApart`), so both take them, folded
/// with other legs or not. relic's test past 4 GiB runs in its ReleaseSafe suite so, where a job of
/// its own compiled the suite again for it (312 s of 443). A name no tier
/// has a suite for is refused: a suite renamed or dropped would lose its flags unsaid.
fn addNamedSuiteArgs(a: std.mem.Allocator, inputs: Inputs, jobs: []Job) !void {
    const declared = src.get(inputs.config, "suite_args");
    if (declared != .object) return;
    for (declared.object) |member| {
        if (!namesSuite(member.key)) continue;
        const given = try buildArgs(a, member.value);
        var found = false;
        for (jobs) |*job| if (runsSuite(job.*, member.key)) {
            found = true;
            var args: std.Io.Writer.Allocating = .init(a);
            var words = std.mem.tokenizeAny(u8, job.args, " \t");
            while (words.next()) |word| if (!std.mem.startsWith(u8, word, "-D") or !gives(given, optionName(word))) try args.writer.print("{s} ", .{word});
            job.args = try a.print("{s}{s}", .{ std.mem.trimEnd(u8, args.written(), " "), given });
        };
        if (found) continue;
        var names: std.ArrayList([]const u8) = .empty;
        for (suite_tiers) |other| {
            var planned: std.ArrayList(Job) = .empty;
            try tierJobs(a, inputs, other, &planned);
            for (planned.items) |job| {
                found = found or runsSuite(job, member.key);
                if (!standardSuite(job)) continue;
                const suite = baseName(job.name);
                for (names.items) |known| {
                    if (std.mem.eql(u8, known, suite)) break;
                } else try names.append(a, suite);
            }
        }
        if (found) continue;
        problem = try a.print("suite_args: `{s}` is no suite of the plan: {s}", .{ member.key, try std.mem.join(a, ", ", names.items) });
        return error.InvalidSuiteArgs;
    }
}

/// Whether a key of `suite_args` is a suite's name, and no tier or leg.
fn namesSuite(given: []const u8) bool {
    return std.mem.startsWith(u8, given, "test (");
}

/// Whether `job` is one of the standard suite's (`ci-test`), and none of the package's own.
fn standardSuite(job: Job) bool {
    return !job.declared and std.mem.eql(u8, job.step, "ci-test");
}

/// Whether `job` runs the suite named `suite`, or a shard of it.
fn runsSuite(job: Job, suite: []const u8) bool {
    return standardSuite(job) and std.mem.eql(u8, baseName(job.name), suite);
}

/// A job's name without its shard (`suiteJobs`' " shard i/n"): the suite it runs, by its name. Read
/// from the name alone, as a job's `shard` holds its seed too once it is planned.
pub fn baseName(name: []const u8) []const u8 {
    return name[0 .. std.mem.find(u8, name, " shard ") orelse name.len];
}

/// `suite_args`' arguments for one leg (`suite_legs`, by its `shards` key), which its suite
/// jobs take in every tier, after `build_args`: a leg whose whole suite runs past its jobs where
/// a smaller one proves what the leg is for, as relic's riscv64 suite under QEMU runs its quick
/// suite (`{"riscv64": ["-Dsuite=quick"]}`), in one job where its whole suite ran out of two.
/// Empty for a leg it does not name.
fn legSuiteArgs(a: std.mem.Allocator, config: src.Value, leg: []const u8) ![]const u8 {
    return buildArgs(a, src.get(src.get(config, "suite_args"), leg));
}

/// Whether leg `leg` (`suite_legs`) runs suites in `tier`: the hosted runners' in every tier
/// that runs suites, the ARM runners' and the machines' in the nightly tier alone.
fn legInTier(leg: []const u8, tier: Tier) bool {
    for (host_names) |host| if (std.mem.eql(u8, host, leg)) return true;
    return tier == .nightly;
}

/// `suite_args`, checked: an object of the tiers that run suites, of legs (`suite_legs`) and of
/// suites by name (`addNamedSuiteArgs`, which holds each to the plan's), each an array of `-D` flags, checked as `build_args` is, no option given by both a leg and a
/// tier it runs in, which the leg's jobs there would take twice. relic gives `-Dsuite` both
/// to the ci tier and to riscv64, which runs in the nightly tier alone.
fn validSuiteArgs(a: std.mem.Allocator, config: src.Value) !void {
    const declared = src.get(config, "suite_args");
    if (declared == .null_value) return;
    if (declared != .object) {
        problem = "suite_args: an object of tiers, legs and suites, each an array of -D flags its suite jobs take (`{\"ci\": [\"-Dquick=true\"], \"riscv64\": [\"-Dquick=true\"]}`)";
        return error.InvalidSuiteArgs;
    }
    for (declared.object) |member| {
        const name = member.key;
        const tier = for (suite_tiers) |each| {
            if (std.mem.eql(u8, name, @tagName(each))) break true;
        } else false;
        const leg = for (suite_legs) |each| {
            if (std.mem.eql(u8, name, each)) break true;
        } else false;
        if (!tier and !leg and !namesSuite(name)) {
            problem = try a.print("suite_args: `{s}` is no tier that runs the suites (ci, release, nightly), no leg ({s}) and no suite by its name (`test (ubuntu-latest, ReleaseSafe)`)", .{ name, try std.mem.join(a, ", ", &suite_legs) });
            return error.InvalidSuiteArgs;
        }
        const args = validatedArgs(a, member.value) catch |err| {
            problem = try a.print("suite_args.{s}: an array of -D flags, as build_args", .{name});
            return err;
        };
        if (!leg) continue;
        for (args) |arg| for (suite_tiers) |each| if (legInTier(name, each)) for (try validatedArgs(a, src.get(declared, @tagName(each)))) |other| {
            if (!std.mem.eql(u8, optionName(arg), optionName(other))) continue;
            problem = try a.print("suite_args: `{s}` gives -D{s} and so does `{t}`, a tier {s}'s suites run in, whose jobs would take it twice", .{ name, optionName(arg), each, name });
            return error.InvalidSuiteArgs;
        };
    }
}

/// The option a `-Dname=value` flag gives, `name`.
fn optionName(arg: []const u8) []const u8 {
    const named = arg[2..];
    return named[0 .. std.mem.findScalar(u8, named, '=') orelse named.len];
}

/// Whether `args`, a job's, give the option `name`.
fn gives(args: []const u8, name: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, args, " \t");
    while (words.next()) |word| if (std.mem.startsWith(u8, word, "-D") and std.mem.eql(u8, optionName(word), name)) return true;
    return false;
}

/// `build_args`, less each option `over` gives, the arguments declared for the job itself (its
/// configuration's, its leg's): theirs is the job's value, as Zig reads an option given twice
/// as a list, which one that is no list refuses.
fn buildArgsUnder(a: std.mem.Allocator, config: src.Value, over: []const u8) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    for (try validatedArgs(a, src.get(config, "build_args"))) |arg| if (!gives(over, optionName(arg))) try text.writer.print(" {s}", .{arg});
    return text.toOwnedSlice();
}

/// Whether `nightly_suites` moves the ci tier's suite on `host` (its `shards` key) to the nightly
/// tier: in the mode the ci tier runs, in the host's shards of it, in the nightly's minutes.
fn inNightly(config: src.Value, host: []const u8) bool {
    const declared = src.get(config, "nightly_suites");
    if (declared != .array) return false;
    for (declared.array) |named| if (std.mem.eql(u8, named.string, host)) return true; // safe: validNightlySuites refused any other value
    return false;
}

/// `nightly_suites`, checked: a list of `macos` and `windows`. Linux's suite stays in the ci
/// tier, so a landing always runs the package's tests on one system.
fn validNightlySuites(a: std.mem.Allocator, config: src.Value) !void {
    const declared = src.get(config, "nightly_suites");
    if (declared == .null_value) return;
    if (declared != .array) {
        problem = "nightly_suites: a list of the hosts whose ci suite runs in the nightly tier instead: macos, windows (`[\"windows\"]`)";
        return error.InvalidNightlySuites;
    }
    for (declared.array) |named| {
        const name = if (named == .string) named.string else "";
        for (host_names[1..]) |known| {
            if (std.mem.eql(u8, name, known)) break;
        } else {
            problem = if (std.mem.eql(u8, name, host_names[0]))
                "nightly_suites: `linux` stays in the ci tier, so a landing always runs the package's tests; lower its time with `shards.linux`"
            else
                try a.print("nightly_suites: `{s}` is no host it moves: macos or windows", .{name});
            return error.InvalidNightlySuites;
        }
    }
}

/// The jobs of a tier that runs on its own account: ci, release or nightly.
fn tierJobs(a: std.mem.Allocator, inputs: Inputs, tier: Tier, out: *std.ArrayList(Job)) !void {
    // Under the family's policy the hardened profile is every package's (aegis's design §7), and
    // a package with nothing to fuzz says so in its build's profile. Without it a package runs
    // the profile when it says `"hardened": true`.
    const policy = inputs.facts.policy;
    const profiled = switch (policy) {
        .family => true,
        .adapt => hardened: {
            const given = src.get(inputs.config, "hardened");
            break :hardened given == .boolean and given.boolean;
        },
    };
    // The hardened runs, ThreadSanitizer's and the fuzz campaign among them, are Linux's.
    if (profiled and !supports(inputs.config, host_names[0])) {
        problem = if (policy == .family)
            "systems: the hardened profile, every package's under the family's policy, runs on x86_64 Linux, which `systems` leaves out"
        else
            "systems: `\"hardened\": true` runs on x86_64 Linux, which `systems` leaves out; declare x86_64-linux, or drop the profile";
        return error.InvalidSystems;
    }
    switch (tier) {
        .ci => {
            try ciJobs(a, inputs, out, .ci);
            try ownTargetJobs(a, inputs, out, .ci);
        },
        .release => {
            try ciJobs(a, inputs, out, .release);
            try releaseSuites(a, inputs, out, .release);
            try linkJobs(a, inputs, out);
            try checkSoleTargets(a, inputs.config, out);
            if (profiled) try hardenedJobs(a, inputs, out, .release);
        },
        .nightly => {
            // Each check lives in one tier. The nightly runs every suite the release tier runs
            // and the ci tier does not, as the release run would: the source checks at the
            // release bar, the ReleaseSafe suites on macOS and Windows, Linux's ReleaseSafe and
            // ReleaseFast suites and the safety-on hardened run. ReleaseFast runs on Linux:
            // macOS's three nightly jobs hold one mode's shards, and the one that ships is
            // ReleaseSafe. The release tier's artifact checks, the cross job and the links,
            // run nothing, and are the release run's alone, before every release: run again
            // each night they took the runners its runtime checks need (relic's nightly asked
            // for 27 jobs of 19, its links and cross job among them).
            try out.append(a, try lintJob(a, inputs.config, .nightly, .release));
            try releaseSuites(a, inputs, out, .nightly);
            if (profiled) try hardenedJobs(a, inputs, out, .release);
            for (hosts[1..], host_names[1..]) |host, host_name| if (supports(inputs.config, host_name)) try hostJobs(a, inputs, out, .nightly, host, host_name, &.{suiteMode(host, .release)});
            for (hosts[1..], host_names[1..]) |host, host_name| if (inNightly(inputs.config, host_name)) try hostJobs(a, inputs, out, .nightly, host, host_name, &.{suiteMode(host, .ci)});
            for (arm_hosts, arm_host_names) |host, host_name| if (supports(inputs.config, host_name)) try hostJobs(a, inputs, out, .nightly, host, host_name, &.{suiteMode(host, .nightly)});
            // The Intel Mac's suite, as the ARM runners': an extra runner's, in the nightly
            // tier, for the package that declares the system.
            if (supports(inputs.config, intel_mac_name)) try hostJobs(a, inputs, out, .nightly, intel_mac_host, intel_mac_name, &.{suiteMode(intel_mac_host, .nightly)});
            try ownTargetJobs(a, inputs, out, .nightly);
            if (supports(inputs.config, emulated_host_name)) try emulatedJobs(a, inputs, out);
            if (supports(inputs.config, freebsd_host_name)) try freebsdJobs(a, inputs, out);
            if (profiled) try hardenedJobs(a, inputs, out, .nightly);
            if (try fuzzJob(a, inputs, tier)) |job| try out.append(a, job);
            if (supports(inputs.config, host_names[0])) try out.append(a, try coverageJob(a, inputs.config));
        },
        .fuzz => unreachable,
    }
    try declaredJobs(a, inputs, tier, out);
    // Once the package's own jobs run within the others, whose seconds the links are dealt by.
    if (tier == .release) try dealLinks(a, inputs, out);
}

/// The source checks, each host's suite in its mode for `tier` (`suiteMode`: Debug on every
/// host in the ci tier; macOS's and Windows' in ReleaseSafe in the release tier), the package's
/// compile in each configuration: what every push and pull request runs, and what the release tier runs
/// first, its source checks at the release bar, with the object compile of every configured
/// target (`crossJobs`), the release tier's alone.
fn ciJobs(a: std.mem.Allocator, inputs: Inputs, out: *std.ArrayList(Job), tier: Tier) !void {
    try out.append(a, try lintJob(a, inputs.config, tier, tier));
    try out.append(a, try snippetsJob(a, inputs.config, tier));
    for (hosts, host_names) |host, host_name| {
        if (!supports(inputs.config, host_name)) continue;
        if (tier == .ci and inNightly(inputs.config, host_name)) continue;
        try hostJobs(a, inputs, out, tier, host, host_name, &.{suiteMode(host, tier)});
    }
    try crossJobs(a, inputs, out, tier);
    try configurationJobs(a, inputs.config, out, tier);
    // The compile of each option value (`options`), of a package that lists any, as the lint
    // holds it to (`listsOptions`), runs in jobs of its own (`ci-options`), never beside a job's own
    // work, whose minutes count only that work: beside the Linux suite, glint's four values,
    // 285 to 300 s each at -j1, ran its Debug job out of its ten minutes, and
    // relic's two beside its suite's compile ran out at 7. Unmeasured
    // (null), they compile in one; measured, in the fewest whose parts each fit the
    // tier's job (`optionsTier`), and a value past it alone compiles in the tiers it fits, the
    // tier's jobs told to leave it (`-Dci-options-tier`).
    if (!listsOptions(inputs.lock)) return;
    const deal = try optionsTier(a, inputs.lock, tier);
    const leaving: []const u8 = if (deal.left.len > 0) try a.print(" -D{s}={t}", .{ options_tier_option, tier }) else "";
    if (deal.parts == 1) {
        try out.append(a, single(tier, .{
            .os = hosts[0],
            .name = "options",
            .step = "ci-options",
            .args = try a.print("-Dci-lint=false -Dci-bench-smoke=false{s}", .{leaving}),
            .setup = true,
        }));
        return;
    }
    for (1..deal.parts + 1) |index| try out.append(a, single(tier, .{
        .os = hosts[0],
        .name = try a.print("options ({d}/{d})", .{ index, deal.parts }),
        .step = "ci-options",
        .args = try a.print("-Dci-lint=false -Dci-bench-smoke=false -Dci-options-part={d}/{d}{s}", .{ index, deal.parts, leaving }),
        .setup = true,
    }));
}

/// Whether the package lists option values (`options_seconds`), which the lint holds to every
/// value its build declares (`unlistedOptions`): measured or not, they compile in jobs of their own.
pub fn listsOptions(lock: Lock) bool {
    const listed = lock.size("options_seconds");
    return listed == .object and listed.object.len != 0;
}

/// What the lint refuses of `options_seconds` against `values`, the option values the build
/// declares (`option_values.builds`): each declared value it does not list, which a
/// plan would compile in no job, and each it lists that the build no longer declares or a
/// configuration gives, which no options job compiles. Null where it lists exactly them.
pub fn unlistedOptions(a: std.mem.Allocator, values: []const []const u8, lock: Lock) !?[]const u8 {
    const listed = lock.size("options_seconds");
    var missing: std.ArrayList([]const u8) = .empty;
    for (values) |value| {
        if (listed != .object or !holds(listed, value)) try missing.append(a, value);
    }
    var stale: std.ArrayList([]const u8) = .empty;
    if (listed == .object) for (listed.object) |member| {
        for (values) |value| {
            if (std.mem.eql(u8, value, member.key)) break;
        } else try stale.append(a, member.key);
    };
    if (missing.items.len == 0 and stale.items.len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(a);
    if (missing.items.len != 0) {
        try out.writer.print("options_seconds lists no entry for these option values the build declares, so no job would compile them:", .{});
        for (missing.items) |name| try out.writer.print(" {s}", .{name});
    }
    if (stale.items.len != 0) {
        if (missing.items.len != 0) try out.writer.writeAll("; and ");
        try out.writer.writeAll("options_seconds lists option values the build does not declare or a configuration gives, which no options job compiles:");
        for (stale.items) |name| try out.writer.print(" {s}", .{name});
    }
    return out.written();
}

/// Whether `object` has a member named `name`, null or not.
fn holds(object: src.Value, name: []const u8) bool {
    for (object.object) |member| if (std.mem.eql(u8, member.key, name)) return true;
    return false;
}

/// The seconds a job of `tier` gives the compile of its option values: its minutes less what the
/// job spends outside them (`jobOwnSeconds`). For a package that measured no setup, a ci job
/// gives 255 s and a release job 855.
pub fn optionsBudget(lock: Lock, tier: Tier) u64 {
    return jobMinutes(tier) * 60 - jobOwnSeconds(lock);
}

/// How many values a hosted options job compiles at once: as the cross job's builds share a
/// runner (`crossShares`), its Linux runner of GitHub's 4 cores and 16 GB runs 4 side by side,
/// each at -j1. relic's four longest values started together and took 389 to 436 s each, side by
/// side: their measured seconds are their times so, and a part's time is its
/// values run longest first, each in the first slot free, not their sum.
pub const options_at_once = 4;

/// The tiers whose jobs compile the option values: ci, and the release tier, which runs ci's.
pub const options_tiers = [_]Tier{ .ci, .release };

/// What `tier` plans for the option values (`options_seconds`): `parts` jobs, the fewest whose
/// parts of the measured values each compile within the tier's budget (`optionsBudget`), dealt
/// as each job deals them (`optionPart`), and the values it leaves, `left` (`name=value`),
/// each past that budget alone, which a tier with room compiles. With none measured, one part.
/// Fixed by the file, never tuned by a run.
pub fn optionsTier(a: std.mem.Allocator, lock: Lock, tier: Tier) !struct { parts: usize, left: []const []const u8 } {
    const measured = lock.size("options_seconds");
    if (measured != .object) return .{ .parts = 1, .left = &.{} };
    const budget = optionsBudget(lock, tier);
    var kept: std.ArrayList([]const u8) = .empty;
    var left: std.ArrayList([]const u8) = .empty;
    for (measured.object) |member| {
        // Unmeasured (null), it weighs the mean of those measured (`optionWeights`).
        const seconds: u64 = if (member.value == .null_value) 0 else @intCast(src.integer(member.value).?); // safe: checkOptionsSeconds holds each null or a whole number from 1
        try (if (seconds > budget) &left else &kept).append(a, member.key);
    }
    const weights = try optionWeights(a, kept.items, lock);
    // Each value alone fits, so as many parts as values always do.
    for (1..@max(1, kept.items.len) + 1) |count| {
        const dealt = try dealLongestFirst(a, kept.items, weights, count);
        const within = for (0..count) |index| {
            if (try sideBySide(a, kept.items, weights, dealt, index) > budget) break false;
        } else true;
        if (within) return .{ .parts = count, .left = left.items };
    }
    unreachable;
}

/// The seconds part `index` of `dealt` takes, its values compiled `options_at_once` at a time,
/// the longest first, each in the first slot free.
fn sideBySide(a: std.mem.Allocator, values: []const []const u8, weights: []const u64, dealt: []const usize, index: usize) !u64 {
    var slots: [options_at_once]u64 = @splat(0);
    var order: std.ArrayList(usize) = .empty;
    for (dealt, 0..) |each, at| if (each == index) try order.append(a, at);
    std.mem.sort(usize, order.items, Longest{ .values = values, .weights = weights }, Longest.before);
    for (order.items) |at| {
        const free = std.mem.findMin(u64, &slots);
        slots[free] += weights[at];
    }
    return std.mem.max(u64, &slots);
}

/// Each value's measured seconds (`options_seconds`, by `name=value`), a value with none the mean
/// of those measured, so a new value lands in one part as any other does; with none measured,
/// each weighs alike.
fn optionWeights(a: std.mem.Allocator, values: []const []const u8, lock: Lock) ![]u64 {
    const measured = lock.size("options_seconds");
    const weights = try a.alloc(u64, values.len);
    var known: u64 = 0;
    var total: u64 = 0;
    for (values, weights) |value, *weight| {
        const given = src.get(measured, value);
        weight.* = 0;
        if (given == .null_value) continue;
        weight.* = @intCast(src.integer(given).?); // safe: checkOptionsSeconds holds each a whole number from 1
        known += 1;
        total += weight.*;
    }
    const mean: u64 = if (known == 0) 1 else @max(1, total / known);
    for (weights) |*weight| if (weight.* == 0) {
        weight.* = mean;
    };
    return weights;
}

/// The longest first, equal seconds by name.
const Longest = struct {
    values: []const []const u8,
    weights: []const u64,
    fn before(self: @This(), left: usize, right: usize) bool {
        if (self.weights[left] != self.weights[right]) return self.weights[left] > self.weights[right];
        return std.mem.order(u8, self.values[left], self.values[right]) == .lt;
    }
};

/// Each value's part (from 0) of `count`: the longest first, each to the part with the fewest
/// seconds so far, the first of those on a tie.
fn dealLongestFirst(a: std.mem.Allocator, values: []const []const u8, weights: []const u64, count: usize) ![]usize {
    const order = try a.alloc(usize, values.len);
    for (order, 0..) |*each, at| each.* = at;
    std.mem.sort(usize, order, Longest{ .values = values, .weights = weights }, Longest.before);
    const loads = try a.alloc(u64, count);
    @memset(loads, 0);
    const dealt = try a.alloc(usize, values.len);
    for (order) |at| {
        const lightest = std.mem.findMin(u64, loads);
        dealt[at] = lightest;
        loads[lightest] += weights[at];
    }
    return dealt;
}

/// The values a planned options job of `tier` compiles of `values` (each `name=value`): all but
/// those its plan leaves (`optionsTier`'s `left`), each past the tier's budget alone.
pub fn optionsOfTier(a: std.mem.Allocator, values: []const []const u8, lock: Lock, tier: Tier) ![]const []const u8 {
    const left = (try optionsTier(a, lock, tier)).left;
    var out: std.ArrayList([]const u8) = .empty;
    for (values) |value| {
        for (left) |name| {
            if (std.mem.eql(u8, name, value)) break;
        } else try out.append(a, value);
    }
    return out.items;
}

/// What the plan says of the option values a tier leaves (`optionsTier`): each value, its seconds,
/// the tiers that compile it and the budget it is past, one line each.
pub fn optionsNotes(a: std.mem.Allocator, lock: Lock) ![]const []const u8 {
    var notes: std.ArrayList([]const u8) = .empty;
    const ci = try optionsTier(a, lock, .ci);
    for (ci.left) |name| {
        const seconds = src.integer(src.get(lock.size("options_seconds"), name)).?; // safe: a measured value
        try notes.append(a, try a.print("options: {s} ({d} s) compiles in the release tier alone, past the {d} s a ci job gives its values", .{ name, seconds, optionsBudget(lock, .ci) }));
    }
    return notes.items;
}

/// The option giving a planned options job its tier (`-Dci-options-tier`), whose plan leaves the
/// values past its budget (`optionsOfTier`).
pub const options_tier_option = "ci-options-tier";

/// A planned options job's part of the values: the `index`th (from 1) of `count`, as
/// `-Dci-options-part=index/count` gives it.
pub const OptionsPart = struct {
    index: usize,
    count: usize,

    pub fn parse(text: []const u8) error{InvalidOptionsPart}!OptionsPart {
        const slash = std.mem.findScalar(u8, text, '/') orelse return error.InvalidOptionsPart;
        const index = std.fmt.parseInt(usize, text[0..slash], 10) catch return error.InvalidOptionsPart;
        const count = std.fmt.parseInt(usize, text[slash + 1 ..], 10) catch return error.InvalidOptionsPart;
        if (index < 1 or index > count) return error.InvalidOptionsPart;
        return .{ .index = index, .count = count };
    }
};

/// The values (`option_values.builds`) that `part` compiles: each value in one part,
/// dealt by its measured seconds (the lock's `options_seconds`, by `name=value`), the
/// longest first, each to the part with the fewest seconds so far, the first of those on a tie,
/// equal seconds taken by name. A value with no measured seconds weighs the mean of those
/// measured, so a new value lands in one part as any other does; with none measured, each weighs
/// alike. Fixed by the file, never tuned by a run: each job deals the same parts.
pub fn optionPart(a: std.mem.Allocator, values: []const []const u8, lock: Lock, part: OptionsPart) ![]const []const u8 {
    const weights = try optionWeights(a, values, lock);
    const dealt = try dealLongestFirst(a, values, weights, part.count);
    // The part's values longest first, as its builds start side by side (`sideBySide`).
    const order = try a.alloc(usize, values.len);
    for (order, 0..) |*each, at| each.* = at;
    std.mem.sort(usize, order, Longest{ .values = values, .weights = weights }, Longest.before);
    var out: std.ArrayList([]const u8) = .empty;
    for (order) |at| if (dealt[at] == part.index - 1) try out.append(a, values[at]);
    return out.items;
}

/// Refuses an `options_seconds` that is not an object of whole seconds from 1, each a value's.
fn checkOptionsSeconds(a: std.mem.Allocator, lock: Lock) !void {
    const measured = lock.size("options_seconds");
    if (measured == .null_value) return;
    if (measured == .object) {
        // Every member a value's whole seconds, or the loop breaks to the refusal.
        for (measured.object) |member| {
            if (std.mem.findScalar(u8, member.key, '=') == null) break;
            // Listed, not yet measured.
            if (member.value == .null_value) continue;
            const seconds = src.integer(member.value) orelse break;
            if (seconds < 1) break;
        } else {
            // A value past every tier's budget alone compiles in no job: refused by name.
            const most = optionsBudget(lock, options_tiers[options_tiers.len - 1]);
            for (measured.object) |member| if (member.value != .null_value and @as(u64, @intCast(src.integer(member.value).?)) > most) { // safe: the loop above holds each null or a whole number from 1
                problem = try a.print("options_seconds: {s} takes {d} s, past every tier's options job ({d} s, the release tier's {d} minutes less the {d} s the job spends outside its values): compile it faster, or give it a configuration of its own", .{ member.key, src.integer(member.value).?, most, jobMinutes(.release), jobOwnSeconds(lock) });
                return error.OptionsPastEveryTier;
            };
            return;
        }
    }
    problem = try a.print("options_seconds: an object of each option value's measured seconds, by `name=value`, each a whole number from 1, or null for a value not yet measured", .{});
    return error.InvalidOptionsSeconds;
}

/// `build_args`, checked: the options every job of the package's build takes.
pub fn buildArgList(a: std.mem.Allocator, config: src.Value) ![]const []const u8 {
    return validatedArgs(a, src.get(config, "build_args"));
}

test "listed option values compile in jobs of their own, measured or not, whatever the package compiles in; a package that lists none has no options job" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // glint's: no configuration, nothing compiled apart, and four values of 285 to 300 s at
    // -j1, which ran its Debug suite's job out of its ten minutes beside them.
    const glint_shape =
        \\{"compile_step":"check","hardened":true,"targets":["x86_64-linux-gnu","aarch64-linux-gnu","x86_64-linux-musl","x86_64-windows-gnu","aarch64-windows-gnu","x86_64-macos","aarch64-macos"],
        \\"jobs":[{"name":"soundness","step":"soundness","os":["ubuntu-latest"],"tiers":["nightly"],"shards":3}],
    ;
    // Measured, unmeasured (null), partly measured, a configuration's package, a sharded one and
    // one that compiles apart: the same one job.
    const shapes = [_][]const u8{
        glint_shape ++
            \\"options_seconds":{"soundness-optimize=debug":300,"soundness-optimize=safe":290,"soundness-optimize=fast":285,"soundness-optimize=small":285}}
        ,
        glint_shape ++
            \\"options_seconds":{"soundness-optimize=debug":null,"soundness-optimize=safe":null,"soundness-optimize=fast":null,"soundness-optimize=small":null}}
        ,
        glint_shape ++
            \\"options_seconds":{"soundness-optimize=debug":300,"unit-safe=true":null}}
        ,
        "{\"options_seconds\":{\"x=false\":null},\"configurations\":[{\"name\":\"plain\"},{\"name\":\"other\",\"options\":{\"x\":true}}]}",
        "{\"options_seconds\":{\"x=true\":null},\"shards\":{\"linux\":2}}",
        "{\"options_seconds\":{\"x=true\":null},\"sdk_targets\":[],\"compile_timeout_minutes\":19}",
    };
    for (shapes) |shape| {
        const inputs = try parseJson(a, shape);
        for ([_]Tier{ .ci, .release, .nightly }) |tier| {
            var own: usize = 0;
            for (try plan(a, inputs, tier)) |job| {
                try std.testing.expect(std.mem.find(u8, job.args, "-Dci-options=") == null);
                if (!std.mem.eql(u8, job.name, "options")) continue;
                own += 1;
                try std.testing.expectEqualStrings("ci-options", job.step);
                try std.testing.expectEqualStrings(hosts[0], job.os);
                // A tier that leaves a value past its job tells its build so.
                const leaves = (try optionsTier(a, inputs.lock, tier)).left.len != 0;
                try std.testing.expectEqualStrings(if (leaves) try a.print("-Dci-lint=false -Dci-bench-smoke=false -D{s}={t}", .{ options_tier_option, tier }) else "-Dci-lint=false -Dci-bench-smoke=false", job.args);
            }
            try std.testing.expectEqual(@as(usize, if (tier == .nightly) 0 else 1), own);
        }
    }
    // A package that lists none: no options job.
    for ([_][]const u8{ "{\"options_seconds\":{}}", "{}" }) |shape| for ([_]Tier{ .ci, .release }) |tier| {
        for (try plan(a, try parseJson(a, shape), tier)) |job| try std.testing.expect(!std.mem.startsWith(u8, job.name, "options"));
    };
    try std.testing.expectError(error.InvalidOptionsSeconds, plan(a, try parseJson(a, "{\"options_seconds\":{\"x=true\":true}}"), .ci));
}

test "the lint holds options_seconds to the option values the build declares: each listed, measured or null, and none it does not declare" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const declared: []const []const u8 = &.{ "mode=fast", "mode=small", "http=false" };
    try std.testing.expectEqual(@as(?[]const u8, null), try unlistedOptions(a, declared, (try parseJson(a, "{\"options_seconds\":{\"mode=fast\":40,\"mode=small\":null,\"http=false\":null}}")).lock));
    try std.testing.expectEqual(@as(?[]const u8, null), try unlistedOptions(a, &.{}, (try parseJson(a, "{}")).lock));
    // A new option's values, unlisted, each named.
    const unlisted = (try unlistedOptions(a, declared, (try parseJson(a, "{\"options_seconds\":{\"mode=fast\":40}}")).lock)).?;
    try std.testing.expect(std.mem.startsWith(u8, unlisted, "options_seconds lists no entry for these option values the build declares, so no job would compile them: mode=small http=false"));
    try std.testing.expect(std.mem.find(u8, (try unlistedOptions(a, declared, (try parseJson(a, "{}")).lock)).?, "mode=fast mode=small http=false") != null);
    // One the build no longer declares, or a configuration gives (`option_values.builds` leaves it out).
    const stale = (try unlistedOptions(a, &.{"mode=fast"}, (try parseJson(a, "{\"options_seconds\":{\"mode=fast\":40,\"mode=gone\":12}}")).lock)).?;
    try std.testing.expectEqualStrings("options_seconds lists option values the build does not declare or a configuration gives, which no options job compiles: mode=gone", stale);
}

/// The suites the release tier adds to the ci tier's, which the nightly runs too: the
/// ReleaseSafe suite on each runner whose
/// release-tier suite runs in Debug (Linux; macOS's and Windows' run in ReleaseSafe there, in
/// place of the ci tier's Debug, `suiteMode`), so that a gate at hand on any of them proves its
/// own system in the mode a package releases in, and the
/// ReleaseFast suite on Linux. The release tier adds the links too (`linkJobs`), its own. The
/// nightly's ReleaseFast suite runs each benchmark once (`--smoke`, `-Dci-bench-smoke=true`),
/// compiled as it is built to run: the one optimizing compile of the benchmarks, which
/// outweighed every other object of a target when the cross jobs compiled it for each
/// (168 to 267 s a target, beside 14 to 151 s for its other objects).
/// It is a runtime check of programs no release ships, so it is the nightly's alone, as the
/// release tier's artifact checks are the release's: relic's release ReleaseFast suite took
/// 16.8 of its 19 minutes, its benchmarks' compiles (regressions 4 min, rows 3) beside its
/// 12-minute suite part on four cores.
fn releaseSuites(a: std.mem.Allocator, inputs: Inputs, out: *std.ArrayList(Job), tier: Tier) !void {
    // Linux's ReleaseSafe and ReleaseFast suites, for a package that runs there.
    if (!supports(inputs.config, host_names[0])) return;
    for (hosts, host_names) |host, host_name| if (suiteMode(host, .release) != .safe) try hostJobs(a, inputs, out, .release, host, host_name, &.{.safe});
    const name = try a.print("test ({s}, {s})", .{ hosts[0], title(.fast) });
    const own = try legSuiteArgs(a, inputs.config, host_names[0]);
    const fast: Job = .{
        .os = hosts[0],
        .name = name,
        .args = try a.print("-Doptimize={t} -Dci-lint=false -Dci-bench-smoke={s}{s}{s}", .{ Mode.fast, if (tier == .nightly) "true" else "false", try buildArgsUnder(a, inputs.config, own), own }),
        .setup = true,
    };
    try suiteJobs(a, inputs, out, .release, fast, name, host_names[0], .fast);
}

/// The hardened profile's runs, each the suite as the Linux test jobs run it: the safety-on run
/// in the release tier, and the ThreadSanitizer run and the native fuzz campaign, the heavy ones,
/// in the nightly tier. The fuzz campaign is a job of its own: its corpora are its job's. A
/// package that declares no shakedown has no fuzz tests (`fuzzed`, as `fuzzJob` reads it), and
/// no campaign: shakedown's own nightly ran one every night that found none to fuzz.
fn hardenedJobs(a: std.mem.Allocator, inputs: Inputs, out: *std.ArrayList(Job), tier: Tier) !void {
    const args = try a.print("-Dci-lint=false -Dci-bench-smoke=false{s}", .{try buildArgs(a, src.get(inputs.config, "build_args"))});
    const base: Job = .{ .os = hosts[0], .name = "", .args = args, .setup = true };
    if (tier == .release) {
        var job = base;
        job.step = "hardened";
        try suiteJobs(a, inputs, out, tier, job, "hardened", host_names[0], .debug);
        return;
    }
    // The heavy runs are a tool's (`toolZig`); the release tier's safety-on run is the suite's.
    var tsan = base;
    tsan.zig = try toolZig(a, inputs.facts);
    tsan.step = tsan_leg;
    try suiteJobs(a, inputs, out, tier, tsan, tsan_leg, tsan_name, .debug);
    if (!try fuzzes(inputs)) return;
    // The campaign's build takes the job's options (`hardened.forward`): ReleaseSafe, safety
    // kept, where warp's Debug campaign ran out at 16 to 18 minutes.
    var fuzz = tsan;
    fuzz.name = "hardened-fuzz";
    fuzz.step = "hardened-fuzz";
    fuzz.args = try a.print("-Doptimize={t} {s}", .{ Mode.safe, args });
    try out.append(a, single(tier, fuzz));
}

/// A suite's jobs, as many as `shards` gives its host and mode (`shardsOf`), each running its
/// share (`PREFLIGHT_SHARD`) of `base`, each naming that entry (`Job.sharded`).
fn suiteJobs(a: std.mem.Allocator, inputs: Inputs, out: *std.ArrayList(Job), tier: Tier, base: Job, name: []const u8, host: []const u8, mode: Mode) !void {
    const count = try shardsOf(a, inputs, host, mode);
    for (0..count) |i| {
        const shard = try shardName(a, i, count);
        var job = base;
        job.name = try a.print("{s}{s}{s}", .{ name, if (count > 1) " shard " else "", shard });
        job.shard = shard;
        job.sharded = .{ .host = host, .mode = mode };
        job.job_timeout = jobMinutes(tier);
        try out.append(a, job);
    }
}

/// One job that runs whole, held to its tier's minutes.
fn single(tier: Tier, job: Job) Job {
    var each = job;
    each.job_timeout = jobMinutes(tier);
    return each;
}

/// Refuses a run that holds more jobs, or macOS jobs, at once than the package gives its tier
/// (`at_most`), naming each runner's. The jobs before the matrix (the toolchain's) and after it
/// (the proof, the pages job, the runners') hold a runner only while no job of the matrix does, so
/// none counts, nor does Zig master's beside the nightly.
fn bounded(a: std.mem.Allocator, config: src.Value, tier: Tier, jobs: []const Job) !void {
    const most = try atMost(a, config, tier);
    const all = heldAtOnce(tier, jobs, null);
    const macos = heldAtOnce(tier, jobs, .macos);
    if (most.jobs) |given| if (all > given) {
        problem = try a.print("the {t} tier asks for {d} jobs at once ({s}), more than the {d} `at_most` gives it; lower a host's `shards`, move a job of the package's own to another tier, or raise `at_most.{t}.jobs`", .{ tier, all, try eachHost(a, jobs), given, tier });
        return error.TooManyJobs;
    };
    if (most.macos) |given| if (macos > given) {
        problem = try a.print("the {t} tier asks for {d} macOS jobs at once, more than the {d} `at_most` gives it; lower `shards.macos`, move a macOS job of the package's own to another tier, or raise `at_most.{t}.macos`", .{ tier, macos, given, tier });
        return error.TooManyJobs;
    };
}

/// The runners a tier's jobs hold at once, on runners of system `system` (every Mac, Apple
/// silicon's and Intel's, is a macOS runner) or on every one, by phase (`phaseOf`): the jobs
/// that start once every compile has ended (zig.yml's `compiled`), the suites and the artifact
/// checks, replace what they wait for (its `compile`), the compiles and the checks beside them,
/// and not the gate's jobs, which nothing makes end first: one that outlasts the compiles holds
/// its runner beside the later phase. So the gate's jobs and the more of the two phases beside them.
pub fn heldAtOnce(tier: Tier, jobs: []const Job, system: ?std.Target.Os.Tag) usize {
    const apart = compilesApart(jobs);
    var early: usize = 0;
    var compiles: usize = 0;
    var late: usize = 0;
    for (jobs) |job| {
        if (system) |tag| if ((runnerSystem(job.os) orelse continue).os != tag) continue;
        switch (phaseOf(job, tier, apart)) {
            .early => early += 1,
            .compile => compiles += 1,
            .late => late += 1,
        }
    }
    return early + @max(compiles, late);
}

fn hostCount(jobs: []const Job, host: []const u8) usize {
    var count: usize = 0;
    for (jobs) |job| if (std.mem.eql(u8, job.os, host)) {
        count += 1;
    };
    return count;
}

/// Each runner's jobs, "ubuntu-latest 7, macos-latest 2", the runners `jobs` takes alone.
fn eachHost(a: std.mem.Allocator, jobs: []const Job) ![]const u8 {
    var each: std.Io.Writer.Allocating = .init(a);
    for (every_host) |host| {
        const count = hostCount(jobs, host);
        if (count != 0) try each.writer.print("{s}{s} {d}", .{ if (each.written().len == 0) "" else ", ", host, count });
    }
    return each.written();
}

/// What a tier's plan asks of the account's runners, beside what the package gives the tier
/// (`at_most`) where it does, as `plan` and `generate` print it: "release: 13 jobs at once of 14
/// (ubuntu-latest 8, ...), 2 of 3 on macOS, 4 of them compiles".
pub fn report(a: std.mem.Allocator, config: src.Value, tier: Tier, jobs: []const Job) ![]const u8 {
    const most = try atMost(a, config, tier);
    var compiles: usize = 0;
    for (jobs) |job| if (job.operation == .compile) {
        compiles += 1;
    };
    return a.print("{t}: {d} jobs at once{s} ({s}), {d}{s} on macOS, {d} of them compiles", .{ tier, heldAtOnce(tier, jobs, null), try ofMost(a, most.jobs), try eachHost(a, jobs), heldAtOnce(tier, jobs, .macos), try ofMost(a, most.macos), compiles });
}

fn ofMost(a: std.mem.Allocator, most: ?usize) ![]const u8 {
    return if (most) |given| a.print(" of {d}", .{given}) else "";
}

/// The package's own jobs, `jobs` in `ci/workflow.json`: each a build step run on the
/// hosts and in the tiers it names (Linux, and the ci and release tiers, unless it says),
/// with the gate's setup, caches and toolchain, so a run waits for it like any other job
/// of the gate.
///
///     {"name": "conformance", "step": "test", "directory": "conformance",
///      "os": ["ubuntu-latest", "macos-latest"], "tiers": ["ci", "release"],
///      "args": ["-Dsuite=full"], "setup": true, "timeout": 10, "shards": 2}
///
/// `shards` splits a test step over that many jobs per host, as the hosts' own test jobs are
/// split: each runs the share `PREFLIGHT_SHARD` names, by its tests' names. `timeout` is at
/// most the minutes of each tier it runs in (its own, when shorter).
fn declaredJobs(a: std.mem.Allocator, inputs: Inputs, tier: Tier, out: *std.ArrayList(Job)) !void {
    const declared = src.get(inputs.config, "jobs");
    if (declared == .null_value) return;
    if (declared != .array) return refusedJob(a, "", "an array of the package's own jobs, each an object", .{});
    var names: std.ArrayList([]const u8) = .empty;
    // The jobs run inside another (`within`), folded once every job of the tier is planned.
    var folding: std.ArrayList(Folding) = .empty;
    for (declared.array, 1..) |entry, number| {
        const nth = try a.print("number {d}", .{number});
        if (entry != .object) return refusedJob(a, nth, "an object, with a `name` and a `step`", .{});
        const name = try field(a, entry, nth, "name", null);
        for (entry.object) |member| {
            for (job_keys) |known| {
                if (std.mem.eql(u8, member.key, known)) break;
            } else return refusedJob(a, name, "`{s}` is no key of a job: {s}", .{ member.key, comptime commaListed(&job_keys) });
        }
        const step = try field(a, entry, name, "step", null);
        for (names.items) |known| if (std.mem.eql(u8, known, name)) {
            problem = try a.print("jobs: {s}: two jobs have that name", .{name});
            return error.DuplicateDeclaredJob;
        };
        try names.append(a, name);
        const directory = try field(a, entry, name, "directory", "");
        if (directory.len != 0 and !belowRoot(directory)) return refusedJob(a, name, "directory `{s}` is no directory below the package's, written with `/`", .{directory});
        const marked = src.get(entry, "advisory");
        if (marked != .null_value and marked != .boolean) {
            problem = try a.print("jobs: {s}: advisory is true or false", .{name});
            return error.InvalidDeclaredJob;
        }
        const advisory = marked == .boolean and marked.boolean;
        const zig = try declaredZig(a, name, src.get(entry, "zig"), try packageZig(a, inputs.facts));
        const within = try withinOf(a, entry, name, advisory or zig != null);
        const tiers = try tiersNamed(a, entry, name);
        const wanted = runsIn(tiers, tier, within != null);
        const setup = src.get(entry, "setup");
        if (setup != .null_value and setup != .boolean and setup != .string) return refusedJob(a, name, "setup is true, false or the step that prepares the job", .{});
        const count = shardCount(src.get(entry, "shards")) catch return refusedJob(a, name, "shards is a whole number of jobs from 1", .{});
        const given = src.get(entry, "timeout");
        const minutes_declared = src.integer(given);
        if (given != .null_value and (minutes_declared == null or minutes_declared.? < 1 or minutes_declared.? > 360)) {
            problem = try a.print("jobs: {s}: timeout is a whole number of minutes from 1 to 360", .{name});
            return error.InvalidJobTimeout;
        }
        const declared_timeout: ?usize = if (minutes_declared) |m| @intCast(m) else null;
        // An advisory job's run is held to its own timeout, its tier's minutes unless it says.
        const advisory_timeout = declared_timeout orelse jobMinutes(tier);
        if (advisory and advisory_timeout + advisory_overhead_minutes > 360) {
            problem = try a.print("jobs: {s}: an advisory job's timeout is at most {d} minutes, which leaves its other steps' {d} within GitHub's 360", .{ name, 360 - advisory_overhead_minutes, advisory_overhead_minutes });
            return error.InvalidDeclaredJob;
        }
        if (!advisory) if (declared_timeout) |minutes_given| for (tiers) |each| if (minutes_given > jobMinutes(each)) {
            problem = try a.print("jobs: {s}: its timeout, {d} minutes, is more than a {t} job's {d}: raise its shards, or name another tier", .{ name, minutes_given, each, jobMinutes(each) });
            return error.InvalidJobTimeout;
        };
        const hosted = src.get(entry, "os");
        const runs_on: []const src.Value = if (hosted == .null_value) &.{.{ .string = hosts[0] }} else if (hosted == .array and hosted.array.len != 0) hosted.array else return refusedJob(a, name, "os is an array of the runners it runs on, of {s}", .{comptime commaListed(&every_host)});
        for (runs_on) |runner| {
            const label = if (runner == .string) runner.string else "";
            const os = runnerOf(label) orelse return refusedJob(a, name, "os: `{s}` is no runner of the plan's, nor another image of one's system: {s}", .{ label, comptime commaListed(&every_host) });
            const image: ?[]const u8 = if (std.mem.eql(u8, os, label)) null else label;
            if (image != null and within != null) return refusedJob(a, name, "os: a job run `within` another runs on that job's image: `{s}`, not `{s}`", .{ os, label });
            if (!wanted) continue;
            if (within) |into| {
                const folded: Job.Folded = .{ .directory = directory, .step = step, .args = std.mem.trimStart(u8, try declaredArgs(a, src.get(entry, "args")), " "), .setup = setup != .boolean or setup.boolean, .prepare = if (setup == .string) setup.string else null, .name = name };
                try folding.append(a, .{ .name = name, .into = into, .os = os, .folded = folded });
                continue;
            }
            const hosted_name = if (runs_on.len > 1) try a.print("{s} ({s})", .{ name, label }) else name;
            for (0..count) |i| {
                const shard = try shardName(a, i, count);
                const named = if (count > 1) try a.print("{s} shard {s}", .{ hosted_name, shard }) else hosted_name;
                const job: Job = .{
                    .os = os,
                    .image = image,
                    .name = if (advisory) try a.print("{s} (" ++ advisory_ending, .{named}) else named,
                    .advisory = if (advisory) true else null,
                    .step = step,
                    .args = std.mem.trimStart(u8, try declaredArgs(a, src.get(entry, "args")), " "),
                    .shard = shard,
                    .setup = setup != .boolean or setup.boolean,
                    .prepare = if (setup == .string) setup.string else "",
                    .job_timeout = if (advisory) advisory_timeout + advisory_overhead_minutes else @min(declared_timeout orelse jobMinutes(tier), jobMinutes(tier)),
                    .run_timeout = if (advisory) advisory_timeout else null,
                    .directory = directory,
                    .declared = true,
                    .any_host = hosted == .null_value,
                    .zig = zig,
                };
                try out.append(a, job);
            }
        }
    }
    try foldWithin(a, tier, out.items, folding.items);
}

/// The tiers `entry`, a declared job, names: ci and release where it names none.
fn tiersNamed(a: std.mem.Allocator, entry: src.Value, name: []const u8) ![]const Tier {
    const tiers = src.get(entry, "tiers");
    if (tiers == .null_value) return &.{ .ci, .release };
    if (tiers != .array or tiers.array.len == 0) return refusedJob(a, name, "tiers is an array of ci, release and nightly, as [\"ci\"]", .{});
    const named = try a.alloc(Tier, tiers.array.len);
    for (named, tiers.array) |*each, item| {
        const text = if (item == .string) item.string else "";
        each.* = std.meta.stringToEnum(Tier, text) orelse .fuzz;
        // The fuzz tier is the fuzz job's alone.
        if (each.* == .fuzz) {
            problem = try a.print("jobs: {s}: `{s}` is no tier a job of the package's own runs in: ci, release or nightly", .{ name, text });
            return error.InvalidDeclaredJob;
        }
    }
    return named;
}

/// Whether a job that names `tiers` runs in `tier`. A release-only job runs nightly too: a release
/// run meets nothing for the first time. One `folded` into another runs in the tiers it names alone.
fn runsIn(tiers: []const Tier, tier: Tier, folded: bool) bool {
    if (std.mem.findScalar(Tier, tiers, tier) != null) return true;
    return tier == .nightly and !folded and std.mem.findScalar(Tier, tiers, .release) != null and std.mem.findScalar(Tier, tiers, .ci) == null;
}

const job_keys = [_][]const u8{ "name", "step", "os", "tiers", "args", "directory", "setup", "timeout", "shards", "advisory", "zig", "within" };

/// `names`, with a comma between each two.
fn commaListed(comptime names: []const []const u8) []const u8 {
    comptime var text: []const u8 = "";
    inline for (names, 0..) |name, i| text = text ++ (if (i == 0) "" else ", ") ++ name;
    return text;
}

/// Refuses the declared job `name`, `jobs` whole where it is empty, by what it takes there.
fn refusedJob(a: std.mem.Allocator, name: []const u8, comptime takes: []const u8, args: anytype) error{ OutOfMemory, InvalidDeclaredJob } {
    const said = a.print(takes, args) catch return error.OutOfMemory;
    problem = a.print("jobs: {s}{s}{s}", .{ name, if (name.len == 0) "" else ": ", said }) catch return error.OutOfMemory;
    return error.InvalidDeclaredJob;
}

/// A job of the package's own to run inside another (`within`): its name, the job it names, the
/// runner it is declared for, and what it runs there.
const Folding = struct { name: []const u8, into: []const u8, os: []const u8, folded: Job.Folded };

/// Folds each of `folding` into the job of `jobs` it names on its runner, as a step of it; one
/// that names no job of `tier` there is refused by name.
fn foldWithin(a: std.mem.Allocator, tier: Tier, jobs: []Job, folding: []const Folding) !void {
    for (folding) |fold| {
        const into = for (jobs) |*job| {
            if (std.mem.eql(u8, job.name, fold.into) and std.mem.eql(u8, job.os, fold.os)) break job;
        } else {
            problem = try a.print("jobs: {s}: `within` names `{s}`, which is no job of the {t} tier on {s}", .{ fold.name, fold.into, tier, fold.os });
            return error.InvalidDeclaredJob;
        };
        into.then = try std.mem.concat(a, Job.Folded, &.{ into.then orelse &.{}, &.{fold.folded} });
    }
}

/// The job a declared job runs inside (`within`, that job's name), as a step of it on its runner,
/// or null: such a job has no shards, timeout, Zig or advisory result (`own`) of its own.
fn withinOf(a: std.mem.Allocator, entry: src.Value, name: []const u8, own: bool) !?[]const u8 {
    if (src.get(entry, "within") == .null_value) return null;
    const within = try field(a, entry, name, "within", null);
    if (own or src.get(entry, "shards") != .null_value or src.get(entry, "timeout") != .null_value) {
        problem = try a.print("jobs: {s}: a job run `within` another is a step of it, with no shards, timeout, zig or advisory of its own", .{name});
        return error.InvalidDeclaredJob;
    }
    return within;
}

/// The string `name` of the declared job `entry`, which refusals name `job`: `fallback` when
/// absent; refused when it is required (null fallback), empty, or holds a space or control byte.
fn field(a: std.mem.Allocator, entry: src.Value, job: []const u8, name: []const u8, fallback: ?[]const u8) ![]const u8 {
    const value = src.get(entry, name);
    if (value == .null_value) return fallback orelse refusedJob(a, job, "it has no `{s}`", .{name});
    // A name, and `within`, which names a job, may hold spaces.
    const spaced = std.mem.eql(u8, name, "name") or std.mem.eql(u8, name, "within");
    const fits = value == .string and value.string.len != 0 and for (value.string) |byte| {
        if (byte < 32 or byte == 127 or (byte == ' ' and !spaced)) break false;
    } else true;
    if (!fits) return refusedJob(a, job, "`{s}` is a text, not empty and with no {s}", .{ name, if (spaced) "control character" else "space or control character" });
    return value.string;
}

/// Whether `path` names a directory below the repository root, or it, written with `/`.
fn belowRoot(path: []const u8) bool {
    if (std.mem.eql(u8, path, ".")) return true;
    if (std.Io.Dir.path.isAbsolute(path) or std.mem.findScalar(u8, path, '\\') != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".git")) return false;
    }
    return true;
}

/// The package's own compile (`compile_step`, `check` by default) in each configuration
/// `configurations` declares, by its name: a configuration's options reach the package's
/// tests, helpers and benchmarks only in a build of the package given them, so each is
/// compiled once, as the consumer check builds a consumer in each. The build checks each
/// entry against the options it declares; here each is read as the job's arguments.
fn configurationJobs(a: std.mem.Allocator, config: src.Value, out: *std.ArrayList(Job), tier: Tier) !void {
    const declared = src.get(config, "configurations");
    if (declared == .null_value) return;
    if (declared != .array or declared.array.len == 0) return error.InvalidConfigurations;
    const compile = try src.string(src.get(config, "compile_step"), "check");
    for (declared.array, 0..) |entry, index| {
        const name = src.get(entry, "name");
        if (name != .string or name.string.len == 0) return error.InvalidConfigurations;
        for (name.string) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') {
            problem = name.string;
            return error.InvalidConfigurations;
        };
        // One name, one job and one consumer's directory, which macOS and Windows read without case.
        for (declared.array[0..index]) |earlier| if (std.ascii.eqlIgnoreCase(src.get(earlier, "name").string, name.string)) { // safe: each earlier one was checked a string
            problem = try a.print("configurations: `{s}` has the name of an earlier one, case apart", .{name.string});
            return error.InvalidConfigurations;
        };
        var args: std.Io.Writer.Allocating = .init(a);
        const options = src.get(entry, "options");
        if (options != .null_value and options != .object) return error.InvalidConfigurations;
        if (options == .object) for (options.object) |member| {
            const option = member.key;
            switch (member.value) {
                .boolean => |flag| try args.writer.print(" -D{s}={}", .{ option, flag }),
                .number => try args.writer.print(" -D{s}={d}", .{ option, src.integer(member.value) orelse return error.InvalidConfigurations }),
                .string => |text| {
                    // The job's arguments are split at whitespace.
                    if (text.len == 0 or std.mem.findAny(u8, text, " \t\r\n") != null) return error.InvalidConfigurations;
                    try args.writer.print(" -D{s}={s}", .{ option, text });
                },
                else => return error.InvalidConfigurations,
            }
        };
        try out.append(a, single(tier, .{
            .os = hosts[0],
            .name = try a.print("{s} ({s})", .{ compile, name.string }),
            .step = compile,
            .args = std.mem.trimStart(u8, try a.print("-Dci-lint=false{s}{s}", .{ args.written(), try buildArgsUnder(a, config, args.written()) }), " "),
        }));
    }
}

/// The test jobs of one host: each mode's suite, in the jobs `shards.<host>` gives it.
fn hostJobs(a: std.mem.Allocator, inputs: Inputs, out: *std.ArrayList(Job), tier: Tier, host: []const u8, host_name: []const u8, modes: []const Mode) !void {
    const own = try legSuiteArgs(a, inputs.config, host_name);
    for (modes) |mode| {
        const name = try a.print("test ({s}, {s})", .{ host, title(mode) });
        const base: Job = .{
            .os = host,
            .name = name,
            .args = try a.print("-Doptimize={t} -Dci-lint=false{s}{s}", .{ mode, try buildArgsUnder(a, inputs.config, own), own }),
            .setup = true,
        };
        try suiteJobs(a, inputs, out, tier, base, name, host_name, mode);
    }
}

/// The ReleaseSafe suite on riscv64 Linux, which no hosted runner is: built for it on the Linux
/// runner, static with musl, and run on a riscv64 Linux kernel QEMU emulates (`-Dci-vm`), so
/// that what a kernel does (reaping, pidfds, io_uring, file maps) is a kernel's, not a
/// user-mode emulator's. Emulated, a suite takes several times as long as on a runner:
/// `shards.riscv64` splits it, and it runs in ReleaseSafe, safety kept, where warp's and
/// xenoglyph's Debug suites ran out at 16 to 18 minutes.
fn emulatedJobs(a: std.mem.Allocator, inputs: Inputs, out: *std.ArrayList(Job)) !void {
    const name = "test (riscv64-linux on its kernel under QEMU, ReleaseSafe)";
    const own = try legSuiteArgs(a, inputs.config, emulated_host_name);
    const base: Job = .{
        .os = hosts[0],
        .name = name,
        .args = try a.print("-Doptimize=safe -Dci-lint=false -Dtarget=riscv64-linux-musl -Dci-vm{s}{s}", .{ try buildArgsUnder(a, inputs.config, own), own }),
        .setup = true,
        .machine = .riscv64,
    };
    try suiteJobs(a, inputs, out, .nightly, base, name, emulated_host_name, .safe);
}

/// The jobs a host's suite in `mode` runs in: `shards.<host>`, a count for every mode, or the
/// counts by mode's name (`{"Debug": 2}`), one job for a mode it leaves out: what the package
/// chose in `ci/workflow.json`, or else what was measured (the lock's), or one. A mode's suite takes its own time (warp's Windows Debug 411 s, its
/// ReleaseSafe 188 s), so its jobs are its own. The cross job's builds have no one mode
/// (`mode` null): its count is a number.
pub fn shardsOf(a: std.mem.Allocator, inputs: Inputs, host: []const u8, mode: ?Mode) !usize {
    const chosen = src.get(src.get(inputs.config, "shards"), host) != .null_value;
    return countOf(a, if (chosen) inputs.config else inputs.lock.measured, "shards", host, mode);
}

/// A count `field` gives a host and mode, as `shards` does (`shardsOf`): one for every mode, or
/// the counts by mode's name, 1 where it says none.
fn countOf(a: std.mem.Allocator, config: src.Value, comptime section: []const u8, host: []const u8, mode: ?Mode) !usize {
    const value = src.get(src.get(config, section), host);
    if (value == .object) {
        for (value.object) |member| {
            for (std.enums.values(Mode)) |known| {
                if (std.mem.eql(u8, member.key, title(known))) break;
            } else {
                problem = try a.print(section ++ ".{s}: `{s}` is no mode: Debug, ReleaseSafe, ReleaseFast or ReleaseSmall", .{ host, member.key });
                return error.InvalidShardCount;
            }
        }
        const which = mode orelse {
            problem = try a.print(section ++ ".{s}: a number of jobs; its builds have no one mode", .{host});
            return error.InvalidShardCount;
        };
        return shardCount(src.get(value, title(which))) catch {
            problem = try a.print(section ++ ".{s}.{s}: a number of jobs, at least 1", .{ host, title(which) });
            return error.InvalidShardCount;
        };
    }
    return shardCount(value) catch {
        problem = try a.print(section ++ ".{s}: a number of jobs, at least 1, or the number by mode ({{\"Debug\": 2}})", .{host});
        return error.InvalidShardCount;
    };
}

/// The Debug suite on x86_64 FreeBSD, which no hosted runner is: built for it on the Linux
/// runner and run on FreeBSD's own kernel under KVM (`-Dci-vm`), so that what a package
/// claims of FreeBSD (kqueue, its sockets and kernel TLS) has a kernel's evidence, not a
/// cross-compile's.
fn freebsdJobs(a: std.mem.Allocator, inputs: Inputs, out: *std.ArrayList(Job)) !void {
    const name = "test (x86_64-freebsd on its kernel under KVM, Debug)";
    const own = try legSuiteArgs(a, inputs.config, freebsd_host_name);
    const base: Job = .{
        .os = hosts[0],
        .name = name,
        .args = try a.print("-Doptimize=debug -Dci-lint=false -Dtarget=x86_64-freebsd -Dci-vm{s}{s}", .{ try buildArgsUnder(a, inputs.config, own), own }),
        .setup = true,
        .machine = .freebsd,
    };
    try suiteJobs(a, inputs, out, .nightly, base, name, freebsd_host_name, .debug);
}

/// The hosted runners by the system and architecture each one is, and its `shards` key.
const Runner = struct { os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch, host: []const u8, name: []const u8 };
const runners = [_]Runner{
    .{ .os = .linux, .arch = .x86_64, .host = hosts[0], .name = host_names[0] },
    .{ .os = .macos, .arch = .aarch64, .host = hosts[1], .name = host_names[1] },
    .{ .os = .windows, .arch = .x86_64, .host = hosts[2], .name = host_names[2] },
    .{ .os = .linux, .arch = .aarch64, .host = arm_hosts[0], .name = arm_host_names[0] },
    .{ .os = .windows, .arch = .aarch64, .host = arm_hosts[1], .name = arm_host_names[1] },
    .{ .os = .macos, .arch = .x86_64, .host = intel_mac_host, .name = intel_mac_name },
};

/// The system and CPU of the hosted runner labelled `host`: those of `runners`, and any other of
/// GitHub's labels by their naming, `ubuntu-`, `macos-` and `windows-` on x86_64, or aarch64
/// where the label ends in `-arm`, and macOS's on aarch64 but for its Intel images (`macos-13`,
/// the `-intel` and `-large` labels). Null for a label of none of those systems.
pub fn runnerSystem(host: []const u8) ?struct { os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch } {
    for (runners) |runner| if (std.mem.eql(u8, runner.host, host)) return .{ .os = runner.os, .arch = runner.arch };
    const os: std.Target.Os.Tag = if (std.mem.startsWith(u8, host, "ubuntu-"))
        .linux
    else if (std.mem.startsWith(u8, host, "macos-") or std.mem.startsWith(u8, host, "xcode-"))
        .macos
    else if (std.mem.startsWith(u8, host, "windows-"))
        .windows
    else
        return null;
    const intel_mac = std.mem.eql(u8, host, "macos-13") or std.mem.endsWith(u8, host, "-intel") or std.mem.endsWith(u8, host, "-large");
    const arm = std.mem.endsWith(u8, host, "-arm") or (os == .macos and !intel_mac);
    return .{ .os = os, .arch = if (arm) .aarch64 else .x86_64 };
}

/// The runner the plan knows the hosted runner `label` by: itself, or the one of its system and CPU
/// where it is another image of those (`macos-15`). Null for a label of no system the plan has.
fn runnerOf(label: []const u8) ?[]const u8 {
    const system = runnerSystem(label) orelse return null;
    return for (runners) |runner| {
        if (runner.os == system.os and runner.arch == system.arch) break runner.host;
    } else null;
}

/// Whether the hosted runner `os` is a machine of system `tag` on CPU `arch`.
pub fn runsOn(os: []const u8, tag: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) bool {
    const system = runnerSystem(os) orelse return false;
    return system.os == tag and system.arch == arch;
}

/// `options`, those of a job on the hosted runner `os`, as a machine of CPU `arch` configures
/// the job's build to read it (the lint's `hostedRefusals`): without a `-Dcpu` that comes with
/// no `-Dtarget` where the runner is of another architecture. It names a CPU of the runner's,
/// the plan's floor for a suite compiled apart (`kindCpu`), and Zig refuses a build given one
/// its architecture has none of (`unknown CPU: "x86_64_v3"` on an aarch64 Mac).
pub fn optionsOn(a: std.mem.Allocator, options: []const []const u8, os: []const u8, arch: std.Target.Cpu.Arch) ![]const []const u8 {
    const foreign = if (runnerSystem(os)) |system| system.arch != arch else false;
    const targeted = for (options) |option| {
        if (std.mem.startsWith(u8, option, "-Dtarget=")) break true;
    } else false;
    if (!foreign or targeted) return options;
    var kept: std.ArrayList([]const u8) = .empty;
    for (options) |option| if (!std.mem.startsWith(u8, option, "-Dcpu=")) try kept.append(a, option);
    return kept.items;
}

test "a job of the package's own on another image of a system is planned as that system's, beside the usual one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const jobs = try plan(a, try parseJson(a, "{\"macos_image\":\"macos-26\",\"jobs\":[{\"name\":\"walls\",\"step\":\"check\",\"os\":[\"macos-latest\",\"macos-15\"],\"tiers\":[\"nightly\"]}]}"), .nightly);
    var keys_seen: [2][]const u8 = undefined;
    for ([_][2][]const u8{ .{ "walls (macos-latest)", "macos-26" }, .{ "walls (macos-15)", "macos-15" } }, &keys_seen) |want, *seen| {
        const job = for (jobs) |job| {
            if (std.mem.eql(u8, job.name, want[0])) break job;
        } else return error.TestUnexpectedResult;
        // A Mac to the plan, which its toolchain and the Macs' count at once go by.
        try std.testing.expectEqualStrings(hosts[1], job.os);
        try std.testing.expectEqualStrings(want[1], (try matrixEntry(a, job)).os);
        seen.* = job.cache_key;
    }
    try std.testing.expect(!std.mem.eql(u8, keys_seen[0], keys_seen[1]));
    try std.testing.expectError(error.InvalidDeclaredJob, plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"os\":[\"macos-15\"],\"within\":\"macOS\"}]}"), .ci));
    try std.testing.expectStringStartsWith(problem, "jobs: x: os: a job run `within` another runs on that job's image: `macos-latest`");
}

test "the image a package names is the runner of each of its Apple Silicon jobs, and of nothing else in the plan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "\"systems\":[\"x86_64-linux\",\"aarch64-macos\",\"x86_64-macos\",\"x86_64-windows\"],\"targets\":[\"aarch64-macos\"],\"jobs\":[{\"name\":\"on a Mac\",\"step\":\"check\",\"os\":[\"macos-latest\"],\"tiers\":[\"nightly\"]}]";
    const named = try parseJson(a, "{" ++ body ++ ",\"macos_image\":\"xcode-27\"}");
    const usual = try parseJson(a, "{" ++ body ++ "}");
    var macs: usize = 0;
    for ([_]Tier{ .ci, .release, .nightly }) |tier| {
        const with = try plan(a, named, tier);
        const without = try plan(a, usual, tier);
        try std.testing.expectEqual(heldAtOnce(tier, without, .macos), heldAtOnce(tier, with, .macos));
        for (with, without) |given, was| {
            const mac = std.mem.eql(u8, was.os, hosts[1]);
            macs += @intFromBool(mac);
            // The same job, its caches' key and its toolchain with it, on another image.
            var entry = try matrixEntry(a, given);
            try std.testing.expectEqualStrings(if (mac) "xcode-27" else was.os, entry.os);
            entry.os = was.os;
            try std.testing.expectEqualDeep(try matrixEntry(a, was), entry);
        }
    }
    try std.testing.expect(macs > 3);
    // A release's data names it too.
    for (try supportedSystems(a, named.config), try supportedSystems(a, usual.config)) |given, was| try std.testing.expectEqualStrings(if (std.mem.eql(u8, was.runner, hosts[1])) "xcode-27" else was.runner, given.runner);
    // No image of a Mac, and one of an Intel Mac, which the package's own leg runs on.
    for ([_][]const u8{ "\"ubuntu-latest\"", "\"macos-26-intel\"", "27", "\"\"" }) |value| {
        try std.testing.expectError(error.InvalidMacosImage, plan(a, try parseJson(a, try a.print("{{\"macos_image\":{s}}}", .{value})), .ci));
        try std.testing.expect(std.mem.startsWith(u8, problem, "macos_image: the label of a GitHub image for Apple Silicon"));
    }
}

test "a job's CPU is its runner's: a machine of another architecture reads the job's build without it, and keeps one given with a target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try parseJson(a, "{\"targets\":[\"x86_64-windows-gnu\"],\"sdk_targets\":[],\"compile_timeout_minutes\":19}");
    var dropped: usize = 0;
    for (std.enums.values(Tier)) |tier| for (try plan(a, config, tier)) |job| {
        var options: std.ArrayList([]const u8) = .empty;
        var words = std.mem.tokenizeScalar(u8, job.args, ' ');
        while (words.next()) |word| try options.append(a, word);
        for ([_]std.Target.Cpu.Arch{ .aarch64, .x86_64 }) |arch| {
            const read = try optionsOn(a, options.items, job.os, arch);
            const given = std.mem.count(u8, job.args, "-Dcpu=");
            const floor = given == 1 and job.target == null and std.mem.find(u8, job.args, "-Dtarget=") == null;
            if (floor and runnerSystem(job.os).?.arch != arch) {
                dropped += 1;
                try std.testing.expectEqual(options.items.len - 1, read.len);
                for (read) |option| try std.testing.expect(!std.mem.startsWith(u8, option, "-Dcpu="));
            } else try std.testing.expectEqual(options.items.len, read.len);
        }
    };
    try std.testing.expect(dropped > 0);
    const named: []const []const u8 = &.{ "-Dtarget=x86_64-linux-gnu", "-Dcpu=x86_64_v3" };
    try std.testing.expectEqual(named.len, (try optionsOn(a, named, hosts[0], .aarch64)).len);
}

test "a host refusal counts against the jobs of runners of the machine's own system and CPU, not another CPU's" {
    // The FreeBSD machine runs under KVM on ubuntu-latest, x86_64: an aarch64 Linux host's
    // build refuses it, and the lint there reads none of that job's refusals.
    try std.testing.expect(runsOn("ubuntu-latest", .linux, .x86_64));
    try std.testing.expect(!runsOn("ubuntu-latest", .linux, .aarch64));
    try std.testing.expect(runsOn("ubuntu-24.04-arm", .linux, .aarch64));
    try std.testing.expect(!runsOn("ubuntu-24.04-arm", .linux, .x86_64));
    try std.testing.expect(runsOn("macos-latest", .macos, .aarch64));
    try std.testing.expect(!runsOn("windows-11-arm", .windows, .x86_64));
    try std.testing.expect(!runsOn("macos-latest", .linux, .aarch64));
    try std.testing.expect(!runsOn("self-hosted", .linux, .x86_64));
}

test "a hosted runner's label names its system and CPU, so an x86_64 runner is not an aarch64 machine of the same system" {
    const Case = struct { host: []const u8, os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch };
    for ([_]Case{
        .{ .host = "ubuntu-latest", .os = .linux, .arch = .x86_64 },
        .{ .host = "ubuntu-22.04", .os = .linux, .arch = .x86_64 },
        .{ .host = "ubuntu-24.04-arm", .os = .linux, .arch = .aarch64 },
        .{ .host = "ubuntu-22.04-arm", .os = .linux, .arch = .aarch64 },
        .{ .host = "macos-latest", .os = .macos, .arch = .aarch64 },
        .{ .host = "macos-15", .os = .macos, .arch = .aarch64 },
        .{ .host = "macos-13", .os = .macos, .arch = .x86_64 },
        .{ .host = "macos-15-intel", .os = .macos, .arch = .x86_64 },
        .{ .host = "macos-14-large", .os = .macos, .arch = .x86_64 },
        .{ .host = "windows-latest", .os = .windows, .arch = .x86_64 },
        .{ .host = "windows-11-arm", .os = .windows, .arch = .aarch64 },
    }) |case| {
        const system = runnerSystem(case.host).?;
        try std.testing.expectEqual(case.os, system.os);
        try std.testing.expectEqual(case.arch, system.arch);
    }
    try std.testing.expectEqual(null, runnerSystem("self-hosted"));
}

/// The suite of each configured target a hosted runner executes as it is, but whose
/// ABI is not the runner's own: msvc on the Windows runners, musl on the Linux ones. Built
/// and run there (`-Dtarget`), in the runner's shards, so a target a package ships on is a
/// suite's evidence, not only a link's. The runner's own ABI (gnu, and macOS's one) is its
/// test jobs'. Any host compiles such a target, so its Debug suite is the nightly tier's, as the
/// ARM runners' are. One that a single system builds (`builtOn`) has no other compile before a
/// release: its suites are that system's, Debug in the ci tier (the nightly's where the runner's
/// own is, `nightly_suites`) and ReleaseSafe in the nightly. The Debug suite's first job then links
/// the target's benchmarks and helpers, its tests' objects made already.
fn ownTargetJobs(a: std.mem.Allocator, inputs: Inputs, out: *std.ArrayList(Job), tier: Tier) !void {
    const targets = try src.items(src.get(inputs.config, "targets"));
    for (targets, 0..) |target, index| {
        const runner = (try ownRunner(target)) orelse continue;
        // A target of a system the package does not run on is compiled (the cross job), not run.
        if (!supports(inputs.config, runner.name)) continue;
        const sole = builtOn(target) != null;
        const late = inNightly(inputs.config, runner.name);
        for ([_]Mode{ .debug, .safe }) |mode| {
            const planned: Tier = if (mode == .debug and sole and !late) .ci else .nightly;
            if (planned != tier or (mode == .safe and !sole)) continue;
            var options: std.Io.Writer.Allocating = .init(a);
            defer options.deinit();
            for (try crossOptions(a, inputs.config, target)) |arg| try options.writer.print(" {s}", .{arg});
            const suite = try a.print("test ({s} on {s}, {s})", .{ try targetLabel(a, targets, index), runner.host, title(mode) });
            const base: Job = .{
                .os = runner.host,
                .name = suite,
                .args = try a.print("-Doptimize={t}{s}", .{ mode, options.written() }),
                .setup = true,
                .target = try targetName(target),
            };
            const first = out.items.len;
            try suiteJobs(a, inputs, out, tier, base, suite, runner.name, mode);
            if (sole and mode == .debug) out.items[first].then = try std.mem.concat(a, Job.Folded, &.{ out.items[first].then orelse &.{}, &.{.{ .directory = "", .step = "ci-link", .args = base.args, .setup = false, .name = try a.print(link_prefix ++ "{s}", .{try targetLabel(a, targets, index)}) }} });
        }
    }
}

/// The hosted runner that runs `target`'s suite in jobs of the target's own (`ownTargetJobs`):
/// one that executes it as it is, on an ABI not the runner's own, or, for one a single system
/// builds, that system's where it executes it, on any ABI: the runner's own jobs pass none of the
/// entry's options. Null where there is none, and for an entry whose `cpu` is past what every
/// runner of the kind has (`everyRunnerHas`): its suite would end in an illegal instruction on the
/// nights its job drew an older machine, so the release tier's check and link are its evidence.
fn ownRunner(target: src.Value) !?Runner {
    const query = std.Target.Query.parse(.{ .arch_os_abi = try targetName(target) }) catch return error.InvalidCrossTarget;
    const sole = builtOn(target);
    if (sole == null and (query.abi orelse .gnu) == .gnu) return null;
    for (runners) |runner| if (query.os_tag == runner.os and query.cpu_arch == runner.arch) {
        if (!everyRunnerHas(runner.host, src.get(target, "cpu"))) return null;
        if (sole) |system| return if (std.mem.eql(u8, system.runner, runner.host)) runner else null;
        return if (runner.os == .macos) null else runner;
    };
    return null;
}

/// The release tier's check and link of each target one system alone builds (`builtOn`), which
/// the cross job and the links leave out: run within that system's first test job, after its
/// suite, or in a job of their own where the tier has none there (the ARM runners', the Intel
/// Mac's). The checks, in Debug and in ReleaseSmall as the cross job's, are Zig's analysis alone,
/// which reaches each public module's whole API. The link compiles the target's tests, benchmarks
/// and helpers and its C and assembly sources: its suites are the ci tier's and the nightly's
/// (`ownTargetJobs`), which a release does not wait for.
fn checkSoleTargets(a: std.mem.Allocator, config: src.Value, jobs: *std.ArrayList(Job)) !void {
    const targets = try src.items(src.get(config, "targets"));
    for (targets, 0..) |target, index| {
        const system = builtOn(target) orelse continue;
        const options = try std.mem.join(a, " ", try crossOptions(a, config, target));
        const label = try targetLabel(a, targets, index);
        const all = [_]Job.Folded{
            .{ .directory = "", .step = "ci-link", .args = options, .setup = false, .name = try a.print(link_prefix ++ "{s}", .{label}) },
            .{ .directory = "", .step = "ci-check", .args = try a.print("{s} -Dci-semantic=true -Dci-sources=false -Doptimize=debug", .{options}), .setup = false, .name = try a.print("check {s}", .{label}) },
            .{ .directory = "", .step = "ci-check", .args = try a.print("{s} -Dci-semantic=true -Dci-sources=false -Doptimize=small", .{options}), .setup = false, .name = try a.print("check ReleaseSmall {s}", .{label}) },
        };
        for (jobs.items) |*job| {
            if (!std.mem.eql(u8, job.os, system.runner) or !std.mem.eql(u8, job.step, "ci-test") or job.operation != .execute) continue;
            job.then = try std.mem.concat(a, Job.Folded, &.{ job.then orelse &.{}, &all });
            break;
        } else try jobs.append(a, single(.release, .{
            .os = system.runner,
            .name = try a.print("check and link {s}", .{label}),
            .step = all[0].step,
            .args = all[0].args,
            .setup = true,
            .then = try a.dupe(Job.Folded, all[1..]),
        }));
    }
}

/// The source checks: format, structure, the code rules but glint's, layout, the hosted jobs'
/// configures and the package's own checks (`lint -Dci-lint=false`, the lint's source
/// half). Nothing in them runs a test, so they need neither the external tools nor a test
/// build. The lint's other half, glint over the types its compiled roots give it, is
/// `typesLeg`, in another job: relic's whole lint ran cold past a ci job's ten minutes
/// (compiled roots 146 s, glint 45 s, the hosted configures 81 s). The release
/// bar (`-Dci-release`) fails on every finding of a rule a package declares; under the family's
/// policy a landing's does too, and without it a landing prints those its profile reports.
/// In the nightly, which plans no snippets job, the source checks hold the types leg.
fn lintJob(a: std.mem.Allocator, config: src.Value, tier: Tier, bar: Tier) !Job {
    var job = single(tier, .{
        .os = hosts[0],
        .name = "source checks",
        .step = "lint",
        .args = try a.print("-Dci-lint=false{s}{s}", .{ if (bar == .release) " " ++ release_flag else "", try buildArgs(a, src.get(config, "build_args")) }),
    });
    if (tier == .nightly) job.then = try a.dupe(Job.Folded, &.{try typesLeg(a, config, bar)});
    return job;
}

/// The step of the lint's types half.
const types_step = "lint-types";

/// The lint's types half (`lint-types`: the compiled roots and glint over them, the everyday systems' in
/// the ci tier and every system's the package names in the others), at the bar of the source checks beside it. A leg of the snippets job, the one job
/// of every ci and release plan with minutes to spare (relic's ran 137 s cold of ten).
fn typesLeg(a: std.mem.Allocator, config: src.Value, bar: Tier) !Job.Folded {
    return .{
        .directory = "",
        .step = types_step,
        .args = std.mem.trimStart(u8, try a.print("{s}{s}", .{ if (bar == .release) " " ++ release_flag else "", try buildArgs(a, src.get(config, "build_args")) }), " "),
        .setup = false,
    };
}

/// The documented snippets, a leg of their own: a red lint, or one that refuses its
/// configuration, never hides a broken snippet. The lint's types half runs after them
/// (`typesLeg`), whatever they did.
fn snippetsJob(a: std.mem.Allocator, config: src.Value, tier: Tier) !Job {
    var job = single(tier, .{
        .os = hosts[0],
        .name = "documented snippets",
        .step = "snippets",
        .args = std.mem.trimStart(u8, try buildArgs(a, src.get(config, "build_args")), " "),
    });
    job.then = try a.dupe(Job.Folded, &.{try typesLeg(a, config, tier)});
    return job;
}

/// The key of a `targets` entry that names the one system that builds it.
pub const built_on_key = "built_on";

/// The system that alone builds `target` (`built_on`, a name of `systems` a hosted runner is), as
/// only it holds what the build needs: x86_64-windows-msvc's C needs the Windows SDK. Null for a
/// target any host builds. The cross job, `zig build check` and the lint leave such a target out
/// on another system; its suite runs on its own (`ownTargetJobs`), and the release tier checks
/// and links it there (`checkSoleTargets`).
pub fn builtOn(target: src.Value) ?System {
    const named = src.get(target, built_on_key);
    if (named != .string) return null;
    return for (systems) |system| {
        if (std.mem.eql(u8, system.name, named.string) and runnerSystem(system.runner) != null) break system;
    } else null;
}

/// What a build of `target` that failed on `host` is told of it, where its ABI is MSVC's, `host`
/// is no Windows and the entry names no system that builds it: the C it compiles, if any, finds
/// no header of the Windows SDK there, which the compiler's error names no way out of. Null for
/// every other target.
pub fn sdkElsewhere(a: std.mem.Allocator, target: src.Value, host: std.Target.Os.Tag) !?[]const u8 {
    if (host == .windows or builtOn(target) != null) return null;
    const name = try targetName(target);
    const query = std.Target.Query.parse(.{ .arch_os_abi = name }) catch return null;
    if ((query.os_tag orelse return null) != .windows or (query.abi orelse return null) != .msvc) return null;
    const system = if (query.cpu_arch == .aarch64) "aarch64-windows" else "x86_64-windows";
    return try a.print("{s}: C for it needs the Windows SDK, which a Windows machine alone holds; where the package compiles C, name that system in ci/workflow.json's targets: {{\"target\": \"{s}\", \"{s}\": \"{s}\"}}", .{ name, name, built_on_key, system });
}

test "a failed build of an MSVC target is told of built_on where the Windows SDK is not, and no other is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try src.parseValue(a, "[\"x86_64-windows-msvc\",{\"target\":\"aarch64-windows-msvc\",\"args\":[\"-Dx=true\"]},{\"target\":\"x86_64-windows-msvc\",\"built_on\":\"x86_64-windows\"},\"x86_64-windows-gnu\",\"x86_64-linux-musl\"]");
    const targets = try src.items(config);
    for ([_][]const u8{ "{\"target\": \"x86_64-windows-msvc\", \"built_on\": \"x86_64-windows\"}", "{\"target\": \"aarch64-windows-msvc\", \"built_on\": \"aarch64-windows\"}" }, targets[0..2]) |wanted, target| {
        try std.testing.expect(std.mem.endsWith(u8, (try sdkElsewhere(a, target, .linux)).?, wanted));
        try std.testing.expectEqual(@as(?[]const u8, null), try sdkElsewhere(a, target, .windows));
    }
    for (targets[2..]) |target| try std.testing.expectEqual(@as(?[]const u8, null), try sdkElsewhere(a, target, .linux));
}

/// The entry of `targets` a step given `args` builds for, where one system alone builds it
/// (`builtOn`), or null. Of several entries of its triple, the step's is the one whose options
/// (`crossOptions`) it lacks the fewest of and, of those, has the most of.
pub fn soleTarget(a: std.mem.Allocator, config: src.Value, args: []const u8) !?src.Value {
    var found: ?struct { target: src.Value, lacks: usize, has: usize } = null;
    for (try src.items(src.get(config, "targets"))) |target| {
        if (!hasWord(args, try a.print("-Dtarget={s}", .{try targetName(target)}))) continue;
        var lacks: usize = 0;
        var has: usize = 0;
        for (try crossOptions(a, config, target)) |option| if (hasWord(args, option)) {
            has += 1;
        } else {
            lacks += 1;
        };
        if (found) |best| if (lacks > best.lacks or (lacks == best.lacks and has <= best.has)) continue;
        found = .{ .target = target, .lacks = lacks, .has = has };
    }
    const best = found orelse return null;
    return if (builtOn(best.target) != null) best.target else null;
}

/// Whether `option` is one of the words of `args`.
fn hasWord(args: []const u8, option: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, args, " \t");
    while (words.next()) |word| if (std.mem.eql(u8, word, option)) return true;
    return false;
}

/// Refuses a key of a `targets` entry that is none of its own, and a `built_on` that names no
/// hosted runner's system or one the package does not run on.
fn validTarget(a: std.mem.Allocator, config: src.Value, target: src.Value) !void {
    if (target != .object) return;
    const name = try targetName(target);
    for (target.object) |member| for ([_][]const u8{ "target", "cpu", "args", built_on_key }) |known| {
        if (std.mem.eql(u8, member.key, known)) break;
    } else {
        problem = try a.print("targets: {s}: `{s}` is no key of a target: target, cpu, args or built_on", .{ name, member.key });
        return error.InvalidCrossTarget;
    };
    const given = src.get(target, built_on_key);
    if (given == .null_value) return;
    const system = builtOn(target) orelse {
        var names: std.ArrayList([]const u8) = .empty;
        for (systems) |each| if (runnerSystem(each.runner) != null) try names.append(a, each.name);
        problem = try a.print("targets: {s}: built_on names the one system that builds it, one of {s}", .{ name, try std.mem.join(a, ", ", names.items) });
        return error.InvalidCrossTarget;
    };
    if (supports(config, system.leg)) return;
    problem = try a.print("targets: {s}: built_on names {s}, which `systems` leaves out, so no job would build it", .{ name, system.name });
    return error.InvalidCrossTarget;
}

/// The target a `targets` entry names: a triple, or an object's `target`.
pub fn targetName(target: src.Value) src.TypeError![]const u8 {
    return if (target == .string) target.string else try src.string(src.get(target, "target"), "");
}

/// What a planned job names the entry at `index` of `targets` by: its triple, and for each entry
/// after the first of one triple, with another CPU or other arguments, its place among them too
/// (`x86_64-linux-musl#2`), so that every entry has a name of its own.
pub fn targetLabel(a: std.mem.Allocator, targets: []const src.Value, index: usize) ![]const u8 {
    const name = try targetName(targets[index]);
    var place: usize = 1;
    for (targets[0..index]) |earlier| if (std.mem.eql(u8, try targetName(earlier), name)) {
        place += 1;
    };
    return if (place == 1) name else try a.print("{s}#{d}", .{ name, place });
}

/// The entry of `targets` a planned job names by `label` (`targetLabel`), or null.
pub fn labelledTarget(a: std.mem.Allocator, targets: []const src.Value, label: []const u8) !?src.Value {
    for (targets, 0..) |target, index| if (std.mem.eql(u8, try targetLabel(a, targets, index), label)) return target;
    return null;
}

/// The release tier's one cross job, on Linux: every configured target of `all` checked by
/// Zig's analysis alone (`-Dci-semantic`, `-fno-emit-bin`), in Debug and in ReleaseSmall, and
/// one target of each CPU no suite of the tier builds compiled to objects (`built`), in Debug.
/// Analysis catches what a target's or a mode's branches hold (a Windows-only and a
/// ReleaseSmall-only error alike, on Zig 0.17.0) but no instruction: inline assembly
/// compiles only in a build for its CPU, the suites' and the job's own. A target's C and
/// assembly sources compile once, in its Debug check (`objects.zig`). Full LLVM
/// builds of each target outran the job (warp's nine at 5.6 min a target, 17 min in),
/// their objects thrown away. A tag cannot skip it. The ci tier has none: its
/// suites compile the package for each system a landing can break. `out` holds the tier's jobs
/// planned so far, its suites among them.
///
/// `shards.cross` deals the targets into that many jobs, each target's builds in one, by what
/// they weigh (`crossWeight`): the heaviest target first, each to the job that weighs least so
/// far, the first of those; each job names its targets in the configuration's order. One job
/// runs its builds as many at once as the runner holds, its builds to objects first
/// (main.zig's crossCompile), and a package with more than its minutes hold takes shards:
/// warp's nine targets, one built to objects, outran one job's 17 minutes,
/// and dealt by their count of builds the job with that build outran them again.
fn crossJobs(a: std.mem.Allocator, inputs: Inputs, out: *std.ArrayList(Job), tier: Tier) !void {
    const all = try src.items(src.get(inputs.config, "targets"));
    if (tier != .release or all.len == 0) return;
    // The targets Linux builds: one that a single system does is checked there (`checkSoleTargets`).
    var crossed: usize = 0;
    for (all) |target| crossed += @intFromBool(builtOn(target) == null);
    if (crossed == 0) return;
    const count = try shardsOf(a, inputs, cross_name, null);
    if (count > crossed) {
        problem = try a.print("shards.cross: {d} jobs for {d} targets; each job takes a target's builds whole", .{ count, crossed });
        return error.InvalidShardCount;
    }
    const Target = struct { name: []const u8, builds_object: bool, weight: usize, share: usize = 0 };
    var targets: std.ArrayList(Target) = .empty;
    var arches: std.ArrayList(std.Target.Cpu.Arch) = .empty;
    for (all, 0..) |target, index| {
        if (builtOn(target) != null) continue;
        const name = try targetName(target);
        const query = std.Target.Query.parse(.{ .arch_os_abi = name }) catch return error.InvalidCrossTarget;
        const builds_object = if (query.cpu_arch) |arch| builds: {
            if (std.mem.findScalar(std.Target.Cpu.Arch, arches.items, arch) != null or suiteBuilds(arch, out.items)) break :builds false;
            try arches.append(a, arch);
            break :builds true;
        } else false;
        try targets.append(a, .{ .name = try targetLabel(a, all, index), .builds_object = builds_object, .weight = crossWeight(builds_object) });
    }
    // The heaviest first, equals in the configuration's order.
    const order = try a.alloc(usize, targets.items.len);
    for (order, 0..) |*slot, index| slot.* = index;
    const Heavier = struct {
        fn first(of: []const Target, x: usize, y: usize) bool {
            if (of[x].weight != of[y].weight) return of[x].weight > of[y].weight;
            return x < y;
        }
    };
    std.mem.sort(usize, order, targets.items, Heavier.first);
    const weights = try a.alloc(usize, count);
    @memset(weights, 0);
    for (order) |index| {
        const lightest = std.mem.findMin(usize, weights);
        targets.items[index].share = lightest;
        weights[lightest] += targets.items[index].weight;
    }
    for (0..count) |share| {
        var names: std.ArrayList(u8) = .empty;
        var built: std.ArrayList(u8) = .empty;
        for (targets.items) |target| if (target.share == share) {
            if (names.items.len > 0) try names.append(a, ' ');
            try names.appendSlice(a, target.name);
            if (target.builds_object) {
                if (built.items.len > 0) try built.append(a, ' ');
                try built.appendSlice(a, target.name);
            }
        };
        try out.append(a, single(tier, .{
            .os = hosts[0],
            .name = try a.print("Cross compile{s}{s}", .{ if (count > 1) " shard " else "", try shardName(a, share, count) }),
            .step = "preflight-cross-release",
            .operation = .objects,
            .targets = names.items,
            .built = if (built.items.len == 0) null else built.items,
        }));
    }
}

/// The builds the cross job runs of each target it checks: Debug and ReleaseSmall (main.zig's
/// `cross_checks`), beside one to objects for each CPU it compiles.
pub const cross_checks_per_target: usize = 2;

/// What a build to objects weighs against a check, as the planner deals targets: a check is
/// Zig's analysis alone, a build to objects its code generation too, through LLVM for the CPUs
/// it builds (no suite runs on powerpc64 or riscv64). Measured: powerpc64-linux-musl's compile
/// took 9m14s at -j1, its two checks 2m26s and 2m44s, the job's other checks 3m8s to 4m10s
/// four at once.
pub const cross_object_weight: usize = 4;

/// A target's weight in the cross job, in checks: its checks, and its build to objects where
/// it has one.
pub fn crossWeight(builds_object: bool) usize {
    return cross_checks_per_target + if (builds_object) cross_object_weight else 0;
}

/// The CPU each runner's suites build for: the runner's own, which a build with no `-Dtarget`
/// takes.
const suite_arches = [_]struct { host: []const u8, arch: std.Target.Cpu.Arch }{
    .{ .host = hosts[0], .arch = .x86_64 },
    .{ .host = hosts[1], .arch = .aarch64 },
    .{ .host = hosts[2], .arch = .x86_64 },
    .{ .host = arm_hosts[0], .arch = .aarch64 },
    .{ .host = arm_hosts[1], .arch = .aarch64 },
};

/// Whether a suite among `jobs` compiles for `arch`: a test job with no target of its own
/// (`-Dtarget`) on a runner of that CPU.
fn suiteBuilds(arch: std.Target.Cpu.Arch, jobs: []const Job) bool {
    for (jobs) |job| {
        if (job.operation != .execute or job.declared or job.machine != .none) continue;
        if (!std.mem.eql(u8, job.step, "ci-test") or std.mem.find(u8, job.args, "-Dtarget=") != null) continue;
        for (suite_arches) |own| {
            if (std.mem.eql(u8, job.os, own.host) and own.arch == arch) return true;
        }
    }
    return false;
}

/// Which of `targets` a developer's `check` compiles to objects, the others by Zig's analysis
/// alone: the first of each CPU but `own`, the machine's, whose code its own tests compile. So
/// each CPU's inline assembly and code generation meets one build here, as in the cross job
/// (`crossJobs`). One that names no CPU is the machine's own.
pub fn deskObjects(a: std.mem.Allocator, targets: []const src.Value, own: std.Target.Cpu.Arch) ![]const bool {
    const objects = try a.alloc(bool, targets.len);
    var arches: std.ArrayList(std.Target.Cpu.Arch) = .empty;
    try arches.append(a, own);
    for (targets, objects) |target, *object| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = try targetName(target) }) catch return error.InvalidCrossTarget;
        const arch = query.cpu_arch orelse own;
        object.* = std.mem.findScalar(std.Target.Cpu.Arch, arches.items, arch) == null;
        if (object.*) try arches.append(a, arch);
    }
    return objects;
}

/// The memory a cross build at `-j1` may hold, its whole tree: Zig's build runner runs a step on
/// the thread that finds its one job taken, so two compiles at most. warp's heaviest,
/// aarch64-linux-gnu's Debug objects, held 2.0 GB in one compile and 3 GiB in its tree (its build
/// runner, bay, its compiles).
pub const cross_compile_memory: u64 = 3 << 30;

/// How the cross job shares its runner's `cores` and `memory` (null where it is unread) among
/// its `builds`: as many compiles at once as the cores, and as `cross_compile_memory` fits in
/// the memory, at least one; as many builds at once as those, never more than the builds, each
/// given an equal share of them as its `-j`, at least one. The builds at once times each one's
/// jobs never pass the cores, nor the compiles the memory holds. A runner of GitHub's 4 cores
/// and 16 GB runs 4 at once.
pub fn crossShares(cores: u32, memory: ?u64, builds: usize) struct { at_once: u32, jobs: u32 } {
    const compiles = crossCompiles(cores, memory);
    const at_once: u32 = @max(1, @min(compiles, std.math.cast(u32, builds) orelse compiles));
    return .{ .at_once = at_once, .jobs = @max(1, compiles / at_once) };
}

/// The compiles a runner's `cores` and `memory` (null where it is unread) hold at once.
pub fn crossCompiles(cores: u32, memory: ?u64) u32 {
    const held = if (memory) |bytes| std.math.cast(u32, bytes / cross_compile_memory) orelse cores else cores;
    return @max(1, @min(cores, held));
}

/// The `-j` of each of the cross job's builds, of the `compiles` its runner holds at once, where it
/// builds `objects` targets to objects beside `checks`. The builds to objects share what their
/// weight is of the whole (`cross_object_weight`), and the checks the rest, so both end together: at
/// `-j1` the one build to objects beside a few checks ran on long after them, on one core of
/// four (strand's x86-linux-musl, 700 s of CPU time where a check takes 120). At least one each,
/// and the checks are never left without; beside many checks its share is one job, as theirs.
pub fn crossDeal(compiles: u32, objects: usize, checks: usize) struct { object: u32, check: u32 } {
    if (objects == 0 or checks == 0) {
        const jobs = compiles / @max(1, @min(compiles, objects + checks));
        return .{ .object = jobs, .check = jobs };
    }
    if (compiles == 1) return .{ .object = 1, .check = 1 };
    const weight = objects * cross_object_weight;
    const share = std.math.clamp((2 * compiles * weight + weight + checks) / (2 * (weight + checks)), 1, compiles - 1);
    const object: u32 = @intCast(@max(1, share / objects)); // safe: at most `compiles`
    const left: usize = compiles - @min(compiles - 1, object * objects);
    return .{ .object = object, .check = @intCast(@max(1, left / @min(left, checks))) }; // safe: at most `compiles`
}

/// The targets a cross-compile job may name: the configured ones, and
/// the macOS and Windows targets, which `zig build check` compiles on any host; one that a single
/// system builds (`builtOn`) it leaves out on another.
pub fn fastTargets(a: std.mem.Allocator, config: src.Value) ![]src.Value {
    try validateConfig(a, config);
    var targets: std.ArrayList(src.Value) = .empty;
    try targets.appendSlice(a, try src.items(src.get(config, "targets")));
    for ([_][]const u8{ "aarch64-macos", "x86_64-windows-gnu" }) |native| {
        var found = false;
        for (targets.items) |target| {
            if (std.mem.eql(u8, try targetName(target), native)) found = true;
        }
        if (!found) try targets.append(a, .{ .string = native });
    }
    return targets.items;
}

/// Refuses what a plan is not made from: a configuration that says what the file does not hold or
/// a fact decides, and settings the facts make no use of.
fn validate(a: std.mem.Allocator, inputs: Inputs) !void {
    try validateConfig(a, inputs.config);
    try checkLock(a, inputs.lock);
    try checkLegsFit(a, inputs);
    const hardened = src.get(inputs.config, "hardened");
    if (hardened != .null_value and inputs.facts.policy == .family) {
        problem = "hardened: every package's under `\"policy\": \"family\"` (ci/preflight.json), so it is not set here; drop it";
        return error.InvalidHardenedProfile;
    }
    if (hardened != .null_value and hardened != .boolean) {
        problem = "hardened: true where the package runs the hardened profile, false or left out where it does not";
        return error.InvalidHardenedProfile;
    }
    if (!supports(inputs.config, host_names[0]) and try fuzzes(inputs)) {
        problem = "systems: the fuzz job runs on x86_64 Linux, which `systems` leaves out; declare x86_64-linux, or set `fuzz_minutes` to 0";
        return error.InvalidSystems;
    }
}

/// Refuses a lock whose sizes no plan can be made by: `setup_seconds`, `legs_seconds`,
/// `steps_seconds`, `options_seconds`, `shards` or `shards_seed` of another form than `preflight measured` writes,
/// or an option value past every job alone.
pub fn checkLock(a: std.mem.Allocator, lock: Lock) !void {
    try checkSetupSeconds(a, lock);
    try checkShardsSeed(a, lock);
    try checkLegsSeconds(a, lock);
    try checkStepsSeconds(a, lock);
    try checkOptionsSeconds(a, lock);
    try checkShards(a, lock.measured);
}

/// Refuses a `shards` of `given`, `ci/workflow.json` or a lock's sizes, that is not a count, or the
/// counts by mode, for each host it names.
fn checkShards(a: std.mem.Allocator, given: src.Value) !void {
    const shards = src.get(given, "shards");
    if (shards != .null_value and shards != .object) return error.InvalidShardCount;
    for (shard_hosts) |host| {
        if (std.mem.eql(u8, host, cross_name)) {
            _ = try countOf(a, given, "shards", host, null);
        } else for (std.enums.values(Mode)) |mode| {
            _ = try countOf(a, given, "shards", host, mode);
        }
    }
    if (shards == .object) for (shards.object) |member| {
        const host = member.key;
        for (shard_hosts) |known| {
            if (std.mem.eql(u8, known, host)) break;
        } else {
            problem = try a.print("shards: `{s}` is no host", .{host});
            return error.InvalidShardCount;
        }
    };
}

/// Refuses a `ci/workflow.json` that holds a key it does not, or a setting that says nothing it can.
fn validateConfig(a: std.mem.Allocator, config: src.Value) !void {
    if (config != .object) return error.InvalidWorkflowConfig;
    _ = heldgit.parse(config) catch |err| {
        problem = heldgit.problem;
        return err;
    };
    for (config.object) |member| {
        const name = member.key;
        for (workflow_options) |known| {
            if (std.mem.eql(u8, name, known)) break;
        } else {
            problem = try a.print("`{s}` is not a key of this file{s}", .{ name, try keys.hint(a, .workflow, name) });
            return error.UnknownWorkflowOption;
        }
    }
    _ = try fuzzMinutes(config);
    _ = try compileMinutes(a, config);
    _ = try linksInOneJob(a, config);
    _ = try publishesPages(config);
    _ = option_values.Asked.read(a, config) catch |err| {
        if (err == error.InvalidOptionValues) problem = option_values.problem;
        return err;
    };
    for (bounded_tiers) |tier| _ = try atMost(a, config, tier);
    for ([_][]const u8{ "compile_step", "setup_step", "before_tests_step" }) |name| {
        const value = src.get(config, name);
        if (value != .null_value and (value != .string or value.string.len == 0 or std.mem.findAny(u8, value.string, " \t\r\n") != null)) return error.InvalidWorkflowStep;
    }
    try validSystems(a, config);
    const targets = src.get(config, "targets");
    if (targets != .null_value and targets != .array) return error.InvalidCrossTargets;
    for (try src.items(targets)) |target| {
        _ = try crossOptions(a, config, target);
        try validTarget(a, config, target);
    }
    _ = try validatedArgs(a, src.get(config, "build_args"));
    try validSuiteArgs(a, config);
    try validNightlySuites(a, config);
    try checkShards(a, config);
    // The compile jobs of a runner's suite, by its host and mode, as its shards.
    const compile_jobs = src.get(config, "compile_jobs");
    if (compile_jobs != .null_value) {
        if (compile_jobs != .object) {
            problem = "compile_jobs: the compile jobs of a runner's suite, by host, a number or the number by mode ({\"macos\": {\"ReleaseSafe\": 2}})";
            return error.InvalidShardCount;
        }
        for (compile_jobs.object) |member| {
            for (compile_legs) |known| {
                if (std.mem.eql(u8, known, member.key)) break;
            } else {
                problem = try a.print("compile_jobs: `{s}` is no runner's host nor machine, nor the ThreadSanitizer run: {s}", .{ member.key, try std.mem.join(a, ", ", &compile_legs) });
                return error.InvalidShardCount;
            }
            for (std.enums.values(Mode)) |mode| _ = try countOf(a, config, "compile_jobs", member.key, mode);
        }
    }
}

/// `systems`, checked: a list of the systems preflight proves (`systems`), each once, at least one
/// whose suite a landing runs (x86_64 Linux's, or macOS's or Windows' where `nightly_suites`
/// leaves it in the ci tier); and nothing else of the configuration names a leg of a system it
/// leaves out, which no job would read.
fn validSystems(a: std.mem.Allocator, config: src.Value) !void {
    const declared = src.get(config, systems_key);
    if (declared != .null_value) {
        const known = try knownSystems(a);
        if (declared != .array or declared.array.len == 0) {
            problem = try a.print("systems: a list of the systems the package runs on, each of {s} (`[\"x86_64-linux\", \"aarch64-macos\"]`)", .{known});
            return error.InvalidSystems;
        }
        for (declared.array, 0..) |named, index| {
            const name = if (named == .string) named.string else "";
            for (systems) |system| {
                if (std.mem.eql(u8, system.name, name)) break;
            } else {
                problem = try a.print("systems: `{s}` is no system preflight runs a suite on: {s}; a target the package only compiles for is `targets`'", .{ name, known });
                return error.InvalidSystems;
            }
            for (declared.array[0..index]) |earlier| if (std.mem.eql(u8, earlier.string, name)) { // safe: each earlier one was checked a string
                problem = try a.print("systems: `{s}` is named twice", .{name});
                return error.InvalidSystems;
            };
        }
        for (host_names) |landed| {
            if (supports(config, landed) and !inNightly(config, landed)) break;
        } else {
            problem = "systems: a landing runs the package's suite on x86_64-linux, aarch64-macos or x86_64-windows, and `systems` (or `nightly_suites`) leaves none of them in the ci tier";
            return error.InvalidSystems;
        }
    }
    // A leg of a system left out, named elsewhere: settings no job reads.
    for ([_][]const u8{ "shards", "compile_jobs", "suite_args" }) |section| {
        const value = src.get(config, section);
        if (value != .object) continue;
        for (value.object) |member| if (!supports(config, member.key)) {
            problem = try a.print("{s}.{s}: a leg of a system `systems` leaves out, which no job runs; drop it", .{ section, member.key });
            return error.InvalidSystems;
        };
    }
    const moved = src.get(config, "nightly_suites");
    if (moved == .array) for (moved.array) |named| if (named == .string and !supports(config, named.string)) {
        problem = try a.print("nightly_suites: `{s}` is a system `systems` leaves out, which no job runs; drop it", .{named.string});
        return error.InvalidSystems;
    };
}

/// The systems' names, for a message: "x86_64-linux, ... or x86_64-macos".
fn knownSystems(a: std.mem.Allocator) ![]const u8 {
    var names: [systems.len][]const u8 = undefined;
    for (systems, &names) |system, *name| name.* = system.name;
    return a.print("{s} or {s}", .{ try std.mem.join(a, ", ", names[0 .. names.len - 1]), names[names.len - 1] });
}

/// The release tier's links that take jobs of their own, macOS's and Windows'. The tier links
/// every configured target no suite of it links
/// (`releaseSuiteLinks`), as a release waits for no other tier. One the ci tier or the nightly
/// runs the suite of is linked here too: aarch64-linux-gnu and x86_64-linux-musl were left to the
/// nightly, and so tagged with no link on the tagged commit. Those that need a system's SDK or
/// linker are one job per target: Windows' on the Windows runner, and macOS's on a Mac when one
/// of them links a framework, else on Linux (Zig links any other macOS program there with the
/// libSystem it ships). One job held a system's links one after another, and relic's two Windows
/// links outran it (9m03 for the first, the second cut 6m30 in). Every
/// other target Zig ships a libc for (`shipsLibc`) is linked on Linux within jobs the tier has
/// there (`dealLinks`), so that no plan holds a job for them: relic's and aegis's release
/// runs hold the fourteen jobs a release may. The cross job names those Zig ships no libc for
/// (`unlinked`).
fn linkJobs(a: std.mem.Allocator, inputs: Inputs, out: *std.ArrayList(Job)) !void {
    var windows: std.ArrayList([]const u8) = .empty;
    var macos: std.ArrayList([]const u8) = .empty;
    var framework = false;
    const targets = try src.items(src.get(inputs.config, "targets"));
    for (targets, 0..) |target, index| {
        // One system's alone is linked there (`checkSoleTargets`).
        if (builtOn(target) != null) continue;
        const name = try targetName(target);
        _ = try crossOptions(a, inputs.config, target);
        const query = std.Target.Query.parse(.{ .arch_os_abi = name }) catch return error.InvalidCrossTarget;
        switch (query.os_tag orelse return error.InvalidCrossTarget) {
            .macos => {
                framework = framework or linksFramework(inputs.facts, name);
                try macos.append(a, try targetLabel(a, targets, index));
            },
            .windows => try windows.append(a, try targetLabel(a, targets, index)),
            else => {},
        }
    }
    try linkEach(a, out, hosts[2], "SDK link (Windows)", windows.items);
    try linkEach(a, out, if (framework) hosts[1] else hosts[0], if (framework) "SDK link (macOS)" else "link (macOS)", macos.items);
}

/// The steps of the release's Linux jobs that take links whatever is measured (`linkHolders`): the
/// documented snippets and the source checks, which end first of a release's jobs. Of 16
/// packages' release runs of 2026-12 none spent more than 4.0 minutes in either on warm caches,
/// where the Linux legs took up to 14.9 and the cross job up to 15.
const linking_steps = [_][]const u8{ "snippets", "lint" };

/// The lock's seconds of each step of the release's Linux jobs that hold links, by its name
/// (`stepName`).
pub const steps_key = "steps_seconds";

/// What a link's step is named by, before its target's label: a red one reads
/// `link x86_64-linux-musl`.
const link_prefix = "link ";

/// A target linked on Linux, by its place in `targets`: its link's step, and its suite's where that
/// job runs it too (`runsWhereLinked`).
const LinkedHere = struct { link: Job.Folded, suite: ?Job.Folded };

/// The targets the release tier links on Linux in steps of its jobs there (`linkJobs`), in the
/// order of `targets`.
fn linkedHere(a: std.mem.Allocator, config: src.Value) ![]const LinkedHere {
    var here: std.ArrayList(LinkedHere) = .empty;
    const targets = try src.items(src.get(config, "targets"));
    for (targets, 0..) |target, index| {
        if (builtOn(target) != null) continue;
        const query = std.Target.Query.parse(.{ .arch_os_abi = try targetName(target) }) catch return error.InvalidCrossTarget;
        switch (query.os_tag orelse return error.InvalidCrossTarget) {
            .macos, .windows => continue,
            else => if (try releaseSuiteLinks(config, target) or !try shipsLibc(target)) continue,
        }
        const label = try targetLabel(a, targets, index);
        const options = try std.mem.join(a, " ", try crossOptions(a, config, target));
        try here.append(a, .{
            .link = .{ .directory = "", .step = "ci-link", .args = options, .setup = false, .name = try a.print(link_prefix ++ "{s}", .{label}) },
            .suite = if (try runsWhereLinked(target)) .{ .directory = "", .step = "ci-test", .args = try a.print("-Doptimize=debug {s}", .{options}), .setup = false, .name = try a.print("test {s}", .{label}) } else null,
        });
    }
    return here.items;
}

/// A job of the release that takes links: its place among the tier's, the seconds its steps take,
/// a step not measured as `StepWeights` weighs it, and those of them that were measured.
const LinkHolder = struct { job: usize, load: u64, known: u64, takes: std.ArrayList(usize) = .empty };

/// What the steps of the jobs that hold links weigh: each its measured seconds (`steps_key`), one
/// with none the mean of those measured. With none measured, each weighs what it takes in links
/// (`links_of_types`, `links_of_suite`), a step of the package's own (`within`) one, and the source
/// checks and the snippets nothing.
const StepWeights = struct {
    /// The lint's types half and the suite of a target that runs where it is linked, in links:
    /// cloak's release took 317 s in the first and 498 s of the second, not done, where a link
    /// took about 60.
    const links_of_types = 5;
    const links_of_suite = 8;

    measured: src.Value,
    mean: ?u64,

    fn init(measured: src.Value, names: []const []const u8) StepWeights {
        var known: u64 = 0;
        var total: u64 = 0;
        for (names) |name| if (seconds(measured, name)) |took| {
            known += 1;
            total += took;
        };
        return .{ .measured = measured, .mean = if (known == 0) null else @max(1, total / known) };
    }

    fn seconds(measured: src.Value, name: []const u8) ?u64 {
        return @intCast(src.integer(src.get(measured, name)) orelse return null); // safe: checkStepsSeconds holds each a whole number from 1
    }

    /// Adds the step `name` to `holder`, one of `links` links where nothing is measured.
    fn add(weights: StepWeights, holder: *LinkHolder, name: []const u8, links: u64) void {
        if (seconds(weights.measured, name)) |took| {
            holder.known += took;
            holder.load += took;
        } else holder.load += weights.mean orelse links;
    }

    /// What a step folded into a job before any link is dealt weighs, in links.
    fn linksOf(folded: Job.Folded) u64 {
        if (folded.name != null) return 1;
        return if (std.mem.eql(u8, folded.step, types_step)) links_of_types else 0;
    }
};

/// What the step at `place` of `job` is named by: the job's own, 0, by the job, and each folded
/// into it, from 1, by its own name or else its step.
fn stepName(job: Job, place: usize) []const u8 {
    if (place == 0) return job.name;
    const folded = job.then.?[place - 1]; // safe: `place` is one of the job's steps
    return folded.name orelse folded.step;
}

/// How many steps `job` runs: its own, at place 0, and those folded after it.
pub fn stepCount(job: Job) usize {
    return 1 + if (job.then) |folded| folded.len else 0;
}

/// The name the lock gives the seconds of the step at `place` of `job` by (`steps_key`), in a
/// release that deals links; null for a step they are not dealt by. An options job's own step is
/// sized by its values (`options_seconds`).
pub fn measuredStep(job: Job, place: usize) ?[]const u8 {
    if (job.declared or !std.mem.eql(u8, job.os, hosts[0])) return null;
    for (linking_steps) |step| {
        if (std.mem.eql(u8, job.step, step)) return stepName(job, place);
    }
    return if (std.mem.eql(u8, job.step, "ci-options") and place != 0) stepName(job, place) else null;
}

/// Whether a job of `jobs`, a release's, holds a link dealt to it (`dealLinks`).
pub fn dealsLinks(jobs: []const Job) bool {
    for (jobs) |job| for (job.then orelse &.{}, 1..) |folded, place| {
        if (std.mem.eql(u8, folded.step, "ci-link") and measuredStep(job, place) != null) return true;
    };
    return false;
}

/// The jobs of `jobs`, a release's, that take links, in the order that settles a tie: the
/// two of `linking_steps`, and, once a link is measured, each options job, where its values are too
/// (`options_seconds`): it compiles on Linux with the package's tools, and what it holds is known.
/// The Debug suite's job is none: where the suite compiles apart, it replays it and builds nothing.
fn linkHolders(a: std.mem.Allocator, lock: Lock, jobs: []const Job, weights: StepWeights, timed: bool) ![]LinkHolder {
    var holders: std.ArrayList(LinkHolder) = .empty;
    for (linking_steps) |step| for (jobs, 0..) |job, at| {
        if (job.declared or !std.mem.eql(u8, job.step, step) or !std.mem.eql(u8, job.os, hosts[0])) continue;
        var holder: LinkHolder = .{ .job = at, .load = 0, .known = 0 };
        weights.add(&holder, stepName(job, 0), 0);
        for (job.then orelse &.{}, 1..) |folded, place| weights.add(&holder, stepName(job, place), StepWeights.linksOf(folded));
        try holders.append(a, holder);
        break;
    };
    if (!timed) return holders.items;
    const parts = try optionsParts(a, lock, .release) orelse return holders.items;
    var part: usize = 0;
    for (jobs, 0..) |job, at| {
        if (job.declared or !std.mem.eql(u8, job.step, "ci-options") or part == parts.len) continue;
        var holder: LinkHolder = .{ .job = at, .load = parts[part].load, .known = parts[part].known };
        for (job.then orelse &.{}, 1..) |folded, place| weights.add(&holder, stepName(job, place), StepWeights.linksOf(folded));
        try holders.append(a, holder);
        part += 1;
    }
    return holders.items;
}

/// The seconds an options job compiles its values in, a value not measured weighing the mean
/// (`optionWeights`), and those its measured values alone take.
const OptionsPartSeconds = struct { load: u64, known: u64 };

/// Each options job's of `tier`, in the jobs' order; null where no value is measured.
fn optionsParts(a: std.mem.Allocator, lock: Lock, tier: Tier) !?[]const OptionsPartSeconds {
    const measured = lock.size("options_seconds");
    if (measured != .object) return null;
    const deal = try optionsTier(a, lock, tier);
    var values: std.ArrayList([]const u8) = .empty;
    var any = false;
    for (measured.object) |member| {
        for (deal.left) |left| {
            if (std.mem.eql(u8, left, member.key)) break;
        } else {
            any = any or member.value != .null_value;
            try values.append(a, member.key);
        }
    }
    if (!any) return null;
    const weights = try optionWeights(a, values.items, lock);
    const dealt = try dealLongestFirst(a, values.items, weights, deal.parts);
    const known = try a.dupe(u64, weights);
    for (known, values.items) |*took, value| if (src.get(measured, value) == .null_value) {
        took.* = 0;
    };
    const parts = try a.alloc(OptionsPartSeconds, deal.parts);
    for (parts, 0..) |*part, index| part.* = .{ .load = try sideBySide(a, values.items, weights, dealt, index), .known = try sideBySide(a, values.items, known, dealt, index) };
    return parts;
}

/// Links each target of `linkedHere` in a step of its own of the release's Linux jobs that take
/// them (`linkHolders`), so that a red one reads by its target and hides no other: each step of a
/// job runs whatever those before it did (`foldedSteps`, src/main.zig). Dealt once every job of
/// the tier is planned and the package's own run `within` others are folded: the longest first,
/// each to the job whose steps so far take the least, what the job already holds counted, the
/// first of those on a tie (`StepWeights`). A target's suite runs in the job that links it, after
/// that job's links, so no test's failure hides one. A plan with no such job links them in one of
/// their own. Refused where the measured seconds of a job's steps are past what a release job
/// gives its work (`legsBudget`). Fixed by the file, never tuned by a run.
fn dealLinks(a: std.mem.Allocator, inputs: Inputs, jobs: *std.ArrayList(Job)) !void {
    const links = try linkedHere(a, inputs.config);
    if (links.len == 0) return;
    const measured = inputs.lock.size(steps_key);
    var names: std.ArrayList([]const u8) = .empty;
    var timed = false;
    for (links) |each| {
        timed = timed or StepWeights.seconds(measured, each.link.name.?) != null;
        try names.append(a, each.link.name.?);
        if (each.suite) |suite| try names.append(a, suite.name.?);
    }
    for (jobs.items) |job| for (0..stepCount(job)) |place| {
        if (measuredStep(job, place)) |name| try names.append(a, name);
    };
    const weights: StepWeights = .init(measured, names.items);
    const holders = try linkHolders(a, inputs.lock, jobs.items, weights, timed);
    if (holders.len == 0) return linkAlone(a, links, jobs);

    const own = try a.alloc(LinkHolder, links.len);
    const order = try a.alloc(usize, links.len);
    for (own, order, links, 0..) |*weight, *each, link, at| {
        weight.* = .{ .job = at, .load = 0, .known = 0 };
        weights.add(weight, link.link.name.?, 1);
        if (link.suite) |suite| weights.add(weight, suite.name.?, StepWeights.links_of_suite);
        each.* = at;
    }
    std.mem.sort(usize, order, own, struct {
        fn before(of: []const LinkHolder, left: usize, right: usize) bool {
            return of[left].load > of[right].load;
        }
    }.before);
    for (order) |at| {
        var lightest = &holders[0];
        for (holders[1..]) |*holder| if (holder.load < lightest.load) {
            lightest = holder;
        };
        lightest.load += own[at].load;
        lightest.known += own[at].known;
        try lightest.takes.append(a, at);
    }
    for (holders) |*holder| {
        const job = &jobs.items[holder.job];
        std.mem.sort(usize, holder.takes.items, {}, std.sort.asc(usize));
        var steps: std.ArrayList(Job.Folded) = .empty;
        try steps.appendSlice(a, job.then orelse &.{});
        for (holder.takes.items, 0..) |at, turn| {
            var link = links[at].link;
            // The package's external tools are installed once, before the job's first link.
            link.setup = turn == 0 and !job.setup;
            try steps.append(a, link);
        }
        for (holder.takes.items) |at| if (links[at].suite) |suite| try steps.append(a, suite);
        if (holder.takes.items.len != 0) job.then = steps.items;
        try fitsItsSteps(a, inputs.lock, job.*, holder.known);
    }
}

/// Refuses `job`, one that takes links, where the measured seconds of its steps, `known`, are past
/// what a release job gives its work, naming each.
fn fitsItsSteps(a: std.mem.Allocator, lock: Lock, job: Job, known: u64) !void {
    const budget = legsBudget(lock, .release);
    if (known <= budget) return;
    var steps: std.ArrayList([]const u8) = .empty;
    for (0..stepCount(job)) |place| {
        const name = measuredStep(job, place) orelse {
            try steps.append(a, "its option values");
            continue;
        };
        if (StepWeights.seconds(lock.size(steps_key), name)) |took| try steps.append(a, try a.print("{s} {d} s", .{ name, took }));
    }
    problem = try a.print("{s}: {s}: {s}: {d} s measured in all, past the {d} s a release job gives its steps (its {d} minutes less the {d} s it spends outside them), with the links dealt to the jobs that hold the least: run a job of the package's own `within` another, or make the longest step shorter, and measure a run of it", .{ steps_key, job.name, try std.mem.join(a, ", ", steps.items), known, budget, jobMinutes(.release), jobOwnSeconds(lock) });
    return error.LinksPastTheirJob;
}

/// The links of a plan with no job that takes them: one of their own on Linux, each target's still
/// a run of its own there (`linkTargets`, src/main.zig), and the suites after them.
fn linkAlone(a: std.mem.Allocator, links: []const LinkedHere, jobs: *std.ArrayList(Job)) !void {
    var labels: std.ArrayList([]const u8) = .empty;
    var suites: std.ArrayList(Job.Folded) = .empty;
    for (links) |each| {
        try labels.append(a, each.link.name.?[link_prefix.len..]);
        if (each.suite) |suite| try suites.append(a, suite);
    }
    try linkEach(a, jobs, hosts[0], "link (Linux)", &.{try std.mem.join(a, " ", labels.items)});
    if (suites.items.len != 0) jobs.items[jobs.items.len - 1].then = suites.items;
}

/// Refuses a `steps_seconds` that is not an object of measured seconds, each a whole number from 1.
fn checkStepsSeconds(a: std.mem.Allocator, lock: Lock) !void {
    const measured = lock.size(steps_key);
    if (measured == .null_value) return;
    if (measured == .object) for (measured.object) |member| {
        if ((src.integer(member.value) orelse 0) < 1) break;
    } else return;
    problem = try a.print("{s}: an object of the measured seconds of each step of the release's Linux jobs that hold links, by its name, each a whole number from 1", .{steps_key});
    return error.InvalidStepsSeconds;
}

/// Whether a suite of the release tier links `target`, neither a Mac's nor Windows', as the entry
/// has it: the x86_64 Linux runner's, which passes none of an entry's options and so links only
/// one that has none, on the runner's own ABI, naming no version of its system or of glibc.
fn releaseSuiteLinks(config: src.Value, target: src.Value) !bool {
    if (src.get(target, "cpu") != .null_value or (try src.items(src.get(target, "args"))).len != 0) return false;
    const query = std.Target.Query.parse(.{ .arch_os_abi = try targetName(target) }) catch return error.InvalidCrossTarget;
    if (query.glibc_version != null or query.os_version_min != null or query.os_version_max != null) return false;
    return query.os_tag == .linux and query.cpu_arch == .x86_64 and (query.abi orelse .gnu) == .gnu and supports(config, host_names[0]);
}

/// Whether the job that links `target` runs its suite too: 32-bit x86 Linux on musl, whose static
/// programs the x86_64 Linux runner executes as they are, where glibc's want a loader it has not.
/// No runner is of that CPU, so no other job runs it. One that names a CPU is linked alone.
fn runsWhereLinked(target: src.Value) !bool {
    if (builtOn(target) != null or src.get(target, "cpu") != .null_value) return false;
    const query = std.Target.Query.parse(.{ .arch_os_abi = try targetName(target) }) catch return error.InvalidCrossTarget;
    return query.cpu_arch == .x86 and query.os_tag == .linux and query.abi == .musl;
}

/// Whether Zig ships the libc a program for `target` links, by its CPU, system and ABI: where it
/// does not, or the target has no system, no runner links the package's tests for it.
fn shipsLibc(target: src.Value) !bool {
    const query = std.Target.Query.parse(.{ .arch_os_abi = try targetName(target) }) catch return error.InvalidCrossTarget;
    const arch = query.cpu_arch orelse return error.InvalidCrossTarget;
    const os = query.os_tag orelse return error.InvalidCrossTarget;
    const abi = query.abi orelse std.Target.Abi.default(arch, os);
    const range = os.defaultVersionRange(arch, abi);
    return std.zig.target.canBuildLibC(&.{ .cpu = .baseline(arch, range), .os = range, .abi = abi, .ofmt = .default(os, arch), .dynamic_linker = .none });
}

/// Whether no job of the release tier links the package's programs for `target`, one Zig ships no
/// libc for: that tier's cross job, which compiles it, says so.
pub fn unlinked(config: src.Value, target: src.Value) !bool {
    if (builtOn(target) != null) return false;
    const query = std.Target.Query.parse(.{ .arch_os_abi = try targetName(target) }) catch return error.InvalidCrossTarget;
    return switch (query.os_tag orelse return error.InvalidCrossTarget) {
        .macos, .windows => false,
        else => !try releaseSuiteLinks(config, target) and !try shipsLibc(target),
    };
}

/// A job for each of `targets` on `host`, named `name` and, where there are several, its target.
fn linkEach(a: std.mem.Allocator, out: *std.ArrayList(Job), host: []const u8, name: []const u8, targets: []const []const u8) !void {
    for (targets) |target| try out.append(a, single(.release, .{
        .os = host,
        .name = if (targets.len == 1) name else try a.print("{s} {s}", .{ name, target }),
        .step = "preflight-link",
        .targets = target,
        .setup = true,
        .operation = .link,
    }));
}

/// Whether the build for the macOS target `name` links a framework (`Facts.sdk_targets`).
fn linksFramework(facts: Facts, name: []const u8) bool {
    for (facts.sdk_targets) |target| if (std.mem.eql(u8, target, name)) return true;
    return false;
}

fn validatedArgs(a: std.mem.Allocator, value: src.Value) ![]const []const u8 {
    if (value == .null_value) return &.{};
    if (value != .array) return error.InvalidBuildArgs;
    const args = try src.strings(a, value);
    for (args) |arg| {
        if (!std.mem.startsWith(u8, arg, "-D") or std.mem.startsWith(u8, arg, "-Dtarget=") or std.mem.startsWith(u8, arg, "-Dcpu=")) return error.InvalidBuildArgs;
        for (arg) |byte| if (std.ascii.isWhitespace(byte) or byte < 32) return error.InvalidBuildArgs;
    }
    return args;
}

/// A declared job's `args`: `-D` flags as `buildArgs` reads them, and the `-j<N>` its build runs
/// with, for a job whose long runs are more than Zig's default (the machine's cores less one)
/// holds at once: a step that becomes ready with none free runs on the thread that readied it,
/// and whatever else that thread would start waits for its end.
fn declaredArgs(a: std.mem.Allocator, value: src.Value) ![]const u8 {
    if (value != .array) return buildArgs(a, value);
    var flags: std.ArrayList(src.Value) = .empty;
    var jobs: ?[]const u8 = null;
    for (value.array) |arg| {
        const count = if (arg == .string) std.mem.cutPrefix(u8, arg.string, jobs_flag) else null;
        if (count) |text| {
            if (jobs != null or (std.fmt.parseUnsigned(u32, text, 10) catch 0) == 0) {
                problem = try a.print("jobs: `{s}` in a job's args: the build's jobs are given once, as -j<N>, at least 1", .{arg.string});
                return error.InvalidBuildArgs;
            }
            jobs = arg.string;
        } else try flags.append(a, arg);
    }
    const given = try buildArgs(a, .{ .array = flags.items });
    return if (jobs) |flag| a.print("{s} {s}", .{ given, flag }) else given;
}

/// How many steps a build runs at once, Zig's flag: it changes nothing that is compiled.
const jobs_flag = "-j";

fn buildArgs(a: std.mem.Allocator, value: src.Value) ![]const u8 {
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    for (try validatedArgs(a, value)) |arg| try text.writer.print(" {s}", .{arg});
    return text.toOwnedSlice();
}

/// What the package's build is given to make the objects of `target` in `optimize` (`debug`, or
/// `small` for the release tier's ReleaseSmall compile): its `step`, `ci-check` in every plan.
pub fn crossArgs(a: std.mem.Allocator, config: src.Value, target: src.Value, step: []const u8, optimize: []const u8) ![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(a, step);
    try args.appendSlice(a, try crossOptions(a, config, target));
    try args.append(a, try a.print("-Doptimize={s}", .{optimize}));
    return args.toOwnedSlice(a);
}

/// The build options that make a build target `target`: lint off, the target
/// and CPU, and the caller's flags, the target's own `args` over `build_args`.
pub fn crossOptions(a: std.mem.Allocator, config: src.Value, target: src.Value) ![]const []const u8 {
    const name = try targetName(target);
    if (name.len == 0) return error.InvalidCrossTarget;
    const cpu = src.get(target, "cpu");
    _ = std.Target.Query.parse(.{ .arch_os_abi = name, .cpu_features = if (cpu == .string) cpu.string else null }) catch return error.InvalidCrossTarget;
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(a, "-Dci-lint=false");
    try args.append(a, try a.print("-Dtarget={s}", .{name}));
    if (cpu != .null_value and cpu != .string) return error.InvalidCrossCpu;
    if (cpu == .string) {
        if (cpu.string.len == 0) return error.InvalidCrossCpu;
        for (cpu.string) |byte| if (std.ascii.isWhitespace(byte) or byte < 32) return error.InvalidCrossCpu;
        try args.append(a, try a.print("-Dcpu={s}", .{cpu.string}));
    }
    const own = try validatedArgs(a, src.get(target, "args"));
    for (try validatedArgs(a, src.get(config, "build_args"))) |arg| {
        for (own) |given| {
            if (std.mem.eql(u8, optionName(given), optionName(arg))) break;
        } else try args.append(a, arg);
    }
    try args.appendSlice(a, own);
    return args.toOwnedSlice(a);
}

/// The inputs of a plan as one JSON object, for the tests and the benchmark: its `policy`, `zig`,
/// `fuzzed` and `sdk_targets` are the facts (`Facts`), its `setup_seconds`, `legs_seconds`,
/// `steps_seconds` and `options_seconds` the lock's sizes, and the rest is `ci/workflow.json`. A test that names no
/// Zig has the oldest verified release, and one that names no `sdk_targets` a build that links a
/// framework for every macOS target.
pub fn parseJson(a: std.mem.Allocator, text: []const u8) !Inputs {
    const given = try src.parseValue(a, text);
    var inputs: Inputs = .{ .config = given, .facts = .{ .policy = .adapt, .zig = zig_version.releases[0], .fuzzed = false, .sdk_targets = &.{} } };
    if (given != .object) return inputs;
    inputs.facts.policy = try family.of(src.get(given, family.key));
    if (src.get(given, "zig") != .null_value) inputs.facts.zig = try src.string(src.get(given, "zig"), "");
    inputs.facts.fuzzed = src.get(given, "fuzzed") == .boolean and src.get(given, "fuzzed").boolean;
    if (src.get(given, "sdk_targets") != .null_value) {
        inputs.facts.sdk_targets = try src.strings(a, src.get(given, "sdk_targets"));
    } else {
        var linking: std.ArrayList([]const u8) = .empty;
        try linking.append(a, macos_target);
        const targets = src.get(given, "targets");
        if (targets == .array) for (targets.array) |target| try linking.append(a, try targetName(target));
        inputs.facts.sdk_targets = linking.items;
    }
    for ([_][]const u8{ setup_key, "legs_seconds", steps_key, "options_seconds", seed_key }) |size| {
        inputs.lock = try inputs.lock.with(a, size, src.get(given, size));
        inputs.config = try src.without(a, inputs.config, size);
    }
    for ([_][]const u8{ family.key, "zig", "fuzzed", "sdk_targets" }) |fact| inputs.config = try src.without(a, inputs.config, fact);
    return inputs;
}

/// The names of `jobs` without their shards, each once, sorted.
fn baseNames(a: std.mem.Allocator, jobs: []const Job) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (jobs) |job| {
        const name = baseName(job.name);
        for (out.items) |seen| {
            if (std.mem.eql(u8, seen, name)) break;
        } else try out.append(a, name);
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn before(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.before);
    return out.items;
}

/// Linux's ReleaseFast suite, a job of its own or a step folded into the legs' job, is the one
/// suite that smoke-runs the benchmarks; no other step does.
fn expectSmokeInLegs(jobs: []const Job) !void {
    var smoked: usize = 0;
    for (jobs) |job| {
        if (std.mem.find(u8, job.args, "-Dci-bench-smoke=true") != null) {
            try std.testing.expectEqualStrings(release_legs[1].job, baseName(job.name));
            try std.testing.expect(std.mem.startsWith(u8, job.args, "-Doptimize=fast "));
            smoked += 1;
        }
        if (job.then) |folded| for (folded) |step| if (std.mem.find(u8, step.args, "-Dci-bench-smoke=true") != null) {
            try std.testing.expect(std.mem.startsWith(u8, job.name, release_legs_name));
            try std.testing.expect(std.mem.startsWith(u8, step.args, "-Doptimize=fast "));
            smoked += 1;
        };
    }
    try std.testing.expectEqual(@as(usize, 1), smoked);
}

/// Whether one of `jobs` runs `step`, as its own or a step folded into it.
fn runsStep(jobs: []const Job, step: []const u8) bool {
    for (jobs) |job| {
        if (std.mem.eql(u8, job.step, step)) return true;
        if (job.then) |folded| for (folded) |each| if (std.mem.eql(u8, each.step, step)) return true;
    }
    return false;
}

fn expectNames(a: std.mem.Allocator, jobs: []const Job, want: []const []const u8) !void {
    const sorted = try a.dupe([]const u8, want);
    std.mem.sort([]const u8, sorted, {}, struct {
        fn before(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.before);
    const got = try baseNames(a, jobs);
    try std.testing.expectEqual(sorted.len, got.len);
    for (sorted, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "each tier compiles the option values in the fewest jobs whose parts fit its job, run side by side, and a value past a tier's job alone in the tiers it fits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Eight values of 250 s, four at a time: one job takes 500 s, past ci's 255 and within the
    // release tier's 855, so ci deals them into two jobs of 250 s and the release tier into one.
    var eight: std.ArrayList(u8) = .empty;
    try eight.appendSlice(a, "{\"sdk_targets\":[],\"options_seconds\":{");
    for (0..8) |at| try eight.print(a, "{s}\"mode=m{d}\":250", .{ if (at == 0) "" else ",", at });
    try eight.appendSlice(a, "}}");
    const even = try parseJson(a, eight.items);
    for ([_]Tier{ .ci, .release }, [_]usize{ 2, 1 }) |tier, parts| {
        try std.testing.expectEqual(parts, (try optionsTier(a, even.lock, tier)).parts);
        var found: usize = 0;
        for (try plan(a, even, tier)) |job| {
            if (!std.mem.startsWith(u8, job.name, "options")) continue;
            found += 1;
            try std.testing.expectEqualStrings("ci-options", job.step);
            try std.testing.expect(std.mem.find(u8, job.args, options_tier_option) == null);
            if (parts == 1) {
                try std.testing.expectEqualStrings("options", job.name);
                try std.testing.expect(std.mem.find(u8, job.args, "-Dci-options-part") == null);
            } else {
                try std.testing.expectEqualStrings(try a.print("options ({d}/{d})", .{ found, parts }), job.name);
                try std.testing.expect(std.mem.endsWith(u8, job.args, try a.print("-Dci-options-part={d}/{d}", .{ found, parts })));
            }
        }
        try std.testing.expectEqual(parts, found);
    }
    try std.testing.expectEqual(@as(usize, 0), (try optionsNotes(a, even.lock)).len);
    // relic's six values, each its seconds side by side: the four longest are
    // past ci's 255 alone, and ci compiles the other two in one job, which tells its build to
    // leave the four; the release tier compiles all six in one, 437 s.
    const relic = try parseJson(a,
        \\{"sdk_targets":[],"compile_timeout_minutes":19,"options_seconds":{"ref-formats=files":433,"large-objects=false":436,"ref-formats=reftable":389,"large-objects=true":389,"ref-formats=whole":47,"ref-formats=both":48}}
    );
    const ci = try optionsTier(a, relic.lock, .ci);
    try std.testing.expectEqual(@as(usize, 1), ci.parts);
    try std.testing.expectEqual(@as(usize, 4), ci.left.len);
    try std.testing.expectEqualStrings("ref-formats=files", ci.left[0]);
    try std.testing.expectEqualStrings("large-objects=false", ci.left[1]);
    const release = try optionsTier(a, relic.lock, .release);
    try std.testing.expectEqual(@as(usize, 1), release.parts);
    try std.testing.expectEqual(@as(usize, 0), release.left.len);
    for ([_]Tier{ .ci, .release }) |tier| {
        var found: usize = 0;
        for (try plan(a, relic, tier)) |job| if (std.mem.eql(u8, job.name, "options")) {
            found += 1;
            const tier_arg = try a.print("-D{s}={t}", .{ options_tier_option, tier });
            try std.testing.expectEqual(tier == .ci, std.mem.endsWith(u8, job.args, tier_arg));
        };
        try std.testing.expectEqual(@as(usize, 1), found);
    }
    const values: []const []const u8 = &.{ "ref-formats=files", "ref-formats=reftable", "ref-formats=whole", "ref-formats=both", "large-objects=true", "large-objects=false" };
    const in_ci = try optionsOfTier(a, values, relic.lock, .ci);
    try std.testing.expectEqual(@as(usize, 2), in_ci.len);
    for (in_ci) |value| try std.testing.expect(std.mem.eql(u8, value, "ref-formats=whole") or std.mem.eql(u8, value, "ref-formats=both"));
    try std.testing.expectEqual(values.len, (try optionsOfTier(a, values, relic.lock, .release)).len);
    const notes = try optionsNotes(a, relic.lock);
    try std.testing.expectEqual(@as(usize, 4), notes.len);
    try std.testing.expectEqualStrings("options: large-objects=false (436 s) compiles in the release tier alone, past the 255 s a ci job gives its values", notes[1]);
    // Each part of two: the longest first, each to the part with fewer seconds, equal seconds by
    // name, 436 + 389 + 47 = 872 against 433 + 389 + 48 = 870; each part longest first, as its
    // builds start side by side.
    const first = try optionPart(a, values, relic.lock, .{ .index = 1, .count = 2 });
    const second = try optionPart(a, values, relic.lock, .{ .index = 2, .count = 2 });
    try std.testing.expectEqual(@as(usize, 3), first.len);
    try std.testing.expectEqualStrings("large-objects=false", first[0]);
    try std.testing.expectEqualStrings("ref-formats=reftable", first[1]);
    try std.testing.expectEqualStrings("ref-formats=whole", first[2]);
    try std.testing.expectEqual(@as(usize, 3), second.len);
    try std.testing.expectEqualStrings("ref-formats=files", second[0]);
    try std.testing.expectEqualStrings("large-objects=true", second[1]);
    try std.testing.expectEqualStrings("ref-formats=both", second[2]);
    // A value no one measured, as a new option's, weighs the mean and lands in one part alone.
    const grown = try std.mem.concat(a, []const u8, &.{ values, &.{"new=true"} });
    var holding: usize = 0;
    for (1..3) |index| {
        const part = try optionPart(a, grown, relic.lock, .{ .index = index, .count = 2 });
        for (part) |value| if (std.mem.eql(u8, value, "new=true")) {
            holding += 1;
        };
    }
    try std.testing.expectEqual(@as(usize, 1), holding);
    // One part of one is every value; with none measured, each part as many as the others, and
    // each tier one part that leaves none.
    try std.testing.expectEqual(values.len, (try optionPart(a, values, relic.lock, .{ .index = 1, .count = 1 })).len);
    const unmeasured = try parseJson(a, "{}");
    for (1..4) |index| try std.testing.expectEqual(@as(usize, 2), (try optionPart(a, values, unmeasured.lock, .{ .index = index, .count = 3 })).len);
    for ([_]Tier{ .ci, .release }) |tier| {
        const deal = try optionsTier(a, unmeasured.lock, tier);
        try std.testing.expectEqual(@as(usize, 1), deal.parts);
        try std.testing.expectEqual(@as(usize, 0), deal.left.len);
    }
    try std.testing.expectEqual(OptionsPart{ .index = 2, .count = 3 }, try OptionsPart.parse("2/3"));
    for ([_][]const u8{ "0/2", "3/2", "2", "a/2" }) |text| try std.testing.expectError(error.InvalidOptionsPart, OptionsPart.parse(text));
    for ([_][]const u8{ "[]", "{\"x=y\":0}", "{\"x\":3}", "{\"x=y\":\"3\"}" }) |seconds| try std.testing.expectError(error.InvalidOptionsSeconds, plan(a, try parseJson(a, try a.print("{{\"options_seconds\":{s}}}", .{seconds})), .ci));
    // A value past every tier's job alone, the release tier's 855 s, is refused by name.
    try std.testing.expectError(error.OptionsPastEveryTier, plan(a, try parseJson(a, "{\"options_seconds\":{\"slow=true\":856,\"fast=true\":3}}"), .ci));
    try std.testing.expect(std.mem.startsWith(u8, problem, "options_seconds: slow=true takes 856 s, past every tier's options job (855 s"));
    _ = try plan(a, try parseJson(a, "{\"options_seconds\":{\"slow=true\":855}}"), .release);
    // glint's ten values: its four 285 to 300 s compile in the release
    // tier alone, where a ci job's 255 s holds none of them beside its setup and its save.
    const glint = try parseJson(a,
        \\{"sdk_targets":[],"options_seconds":{"soundness-optimize=debug":300,"soundness-optimize=fast":290,"soundness-optimize=safe":285,"soundness-optimize=small":285,"unit-safe=false":19,"unit-shared=false":16,"unit-proof=true":13,"unit-safe=true":1,"unit-shared=true":1,"unit-proof=false":1}}
    );
    try std.testing.expectEqual(@as(usize, 4), (try optionsTier(a, glint.lock, .ci)).left.len);
    try std.testing.expectEqual(@as(usize, 0), (try optionsTier(a, glint.lock, .release)).left.len);
}

test "a count chosen in ci/workflow.json is the plan's, and one measured is where none is chosen" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var inputs = try parseJson(a, "{\"shards\":{\"linux\":2}}");
    inputs.lock = try inputs.lock.with(a, "shards", try src.parseValue(a, "{\"linux\":3,\"windows\":{\"ReleaseSafe\":2}}"));
    try std.testing.expectEqual(2, try shardsOf(a, inputs, "linux", .debug));
    try std.testing.expectEqual(2, try shardsOf(a, inputs, "windows", .safe));
    try std.testing.expectEqual(1, try shardsOf(a, inputs, "windows", .debug));
    try std.testing.expectEqual(1, try shardsOf(a, inputs, "macos", .safe));
    try std.testing.expectEqual(2, jobsNamed(try plan(a, inputs, .nightly), "test (windows-latest, ReleaseSafe)"));
    // The lock's are held to the same form.
    inputs.lock = try inputs.lock.with(a, "shards", try src.parseValue(a, "{\"solaris\":2}"));
    try std.testing.expectError(error.InvalidShardCount, plan(a, inputs, .ci));
}

/// How many of `jobs` are named `name` less their shard.
fn jobsNamed(jobs: []const Job, name: []const u8) usize {
    var n: usize = 0;
    for (jobs) |job| n += @intFromBool(std.mem.eql(u8, baseName(job.name), name));
    return n;
}

test "every job of a tier ends within its minutes: ten in ci, twenty in release and nightly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a, "{\"policy\":\"family\",\"fuzzed\":true,\"targets\":[\"aarch64-linux-gnu\",\"x86_64-windows-msvc\",\"x86_64-linux-musl\"],\"configurations\":[{\"name\":\"plain\"}],\"jobs\":[{\"name\":\"own\",\"step\":\"own\",\"tiers\":[\"ci\",\"release\",\"nightly\"]}]}");
    for ([_]Tier{ .ci, .release, .nightly, .fuzz }) |tier| {
        for (try plan(a, inputs, tier)) |job| try std.testing.expectEqual(jobMinutes(tier), job.job_timeout);
    }
    try std.testing.expectEqual(@as(usize, 10), jobMinutes(.ci));
    try std.testing.expectEqual(@as(usize, 20), jobMinutes(.release));
    try std.testing.expectEqual(@as(usize, 20), jobMinutes(.nightly));
    // No job passes a test timeout: the watchdog bounds each test.
    for (try plan(a, inputs, .release)) |job| try std.testing.expect(std.mem.find(u8, job.args, "test-timeout") == null);
}

test "each tier runs the lint's two halves once each, at its bar: the source half in the source checks, the types half after the snippets, or in the nightly after the source checks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a, "{\"targets\":[\"aarch64-linux-gnu\"],\"build_args\":[\"-Dx=1\"]}");
    for ([_]Tier{ .ci, .release, .nightly }) |tier| {
        const bar = if (tier == .ci) "" else " -Dci-release";
        var sources: usize = 0;
        var types: usize = 0;
        for (try plan(a, inputs, tier)) |job| {
            if (std.mem.eql(u8, job.step, "lint")) {
                sources += 1;
                try std.testing.expectEqualStrings("source checks", job.name);
                try std.testing.expectEqualStrings(try a.print("-Dci-lint=false{s} -Dx=1", .{bar}), job.args);
            }
            for (job.then orelse &.{}) |leg| if (std.mem.eql(u8, leg.step, "lint-types")) {
                types += 1;
                try std.testing.expectEqualStrings(if (tier == .nightly) "source checks" else "documented snippets", job.name);
                try std.testing.expectEqualStrings(std.mem.trimStart(u8, try a.print("{s} -Dx=1", .{bar}), " "), leg.args);
                try std.testing.expectEqualStrings("", leg.directory);
                try std.testing.expect(!leg.setup);
            };
        }
        try std.testing.expectEqual(@as(usize, 1), sources);
        try std.testing.expectEqual(@as(usize, 1), types);
    }
}

test "the ci tier is the source checks, the suite in Debug on every host, the configurations, and no cross compile" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a, "{\"targets\":[\"aarch64-linux-gnu\"],\"hardened\":true,\"fuzzed\":true,\"configurations\":[{\"name\":\"plain\"}]}");
    const jobs = try plan(a, inputs, .ci);
    try expectNames(a, jobs, &.{ "source checks", "documented snippets", "test (ubuntu-latest, Debug)", "test (macos-latest, Debug)", "test (windows-latest, Debug)", "check (plain)" });
    for (jobs) |job| {
        if (std.mem.startsWith(u8, job.name, "test (")) {
            try std.testing.expectEqualStrings("ci-test", job.step);
            try std.testing.expectEqualStrings(try a.print("-Doptimize=debug -Dci-lint=false -Dcpu={s}", .{kindCpu(job.os)}), job.args);
            try std.testing.expect(job.operation == .execute);
        }
        // The targets' objects, SDK links, benchmarks, the hardened runs and the fuzz job are the other tiers'.
        try std.testing.expect(!std.mem.startsWith(u8, job.step, "hardened"));
        try std.testing.expect(!std.mem.eql(u8, job.step, "ci-link"));
        try std.testing.expect(!std.mem.eql(u8, job.step, "ci-fuzz"));
        try std.testing.expect(job.operation != .objects);
        try std.testing.expect(job.machine == .none);
        // The source checks job owns lint; no other job repeats it.
        if (!std.mem.eql(u8, job.step, "lint") and job.setup) try std.testing.expect(std.mem.find(u8, job.args, "-Dci-lint=false") != null);
    }
    for (jobs, 0..) |x, i| for (jobs[i + 1 ..]) |y| try std.testing.expect(!std.mem.eql(u8, x.cache_key, y.cache_key));
    // The ci tier's Linux Debug and the release tier's are one suite, as one job runs it.
    for (try plan(a, inputs, .release)) |job| if (std.mem.eql(u8, baseName(job.name), "test (ubuntu-latest, Debug)")) {
        try std.testing.expectEqualStrings(jobs[2].args, job.args);
    };
}

test "a generated ci tier runs its suite in Debug on every host, and the release tier in ReleaseSafe on every host" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // relic's shards: two macOS jobs and three Windows ones, each tier within its runners.
    const inputs = try parseJson(a, "{\"shards\":{\"macos\":2,\"windows\":3},\"policy\":\"family\"}");
    for ([_]Tier{ .ci, .release }) |tier| {
        const jobs = try plan(a, inputs, tier);
        for (hosts) |host| {
            var debug: usize = 0;
            var safe: usize = 0;
            for (jobs) |job| {
                if (!std.mem.eql(u8, job.os, host) or !std.mem.eql(u8, job.step, "ci-test") or job.declared) continue;
                if (std.mem.find(u8, job.args, "-Dtarget=") != null) continue;
                if (std.mem.find(u8, job.args, "-Doptimize=debug ") != null) debug += 1;
                if (std.mem.find(u8, job.args, "-Doptimize=safe ") != null) safe += 1;
            }
            switch (tier) {
                // Debug alone, on every host: the mode that compiles fastest and smallest.
                .ci => {
                    try std.testing.expect(debug >= 1);
                    try std.testing.expectEqual(@as(usize, 0), safe);
                },
                // ReleaseSafe on every host; Linux keeps its Debug suite beside it, and macOS's
                // and Windows' ReleaseSafe take the place of the ci tier's Debug.
                .release => {
                    try std.testing.expect(safe >= 1);
                    try std.testing.expectEqual(@as(usize, if (std.mem.eql(u8, host, hosts[0])) 1 else 0), debug);
                },
                else => unreachable,
            }
        }
    }
    const ci = try plan(a, inputs, .ci);
    try std.testing.expectEqual(@as(usize, 2), jobsNamed(ci, "test (macos-latest, Debug)"));
    try std.testing.expectEqual(@as(usize, 3), jobsNamed(ci, "test (windows-latest, Debug)"));
    const release = try plan(a, inputs, .release);
    try std.testing.expectEqual(@as(usize, 2), jobsNamed(release, "test (macos-latest, ReleaseSafe)"));
    try std.testing.expectEqual(@as(usize, 3), jobsNamed(release, "test (windows-latest, ReleaseSafe)"));
}

test "the release tier is the ci tier's jobs, ReleaseSafe on Linux too, ReleaseFast on Linux, the cross job, the links and the hardened run, and none of the heavy legs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each leg a job, to name them all.
    const inputs = try parseJson(a, "{\"targets\":[\"aarch64-linux-gnu\",\"x86_64-windows-gnu\"],\"sdk_targets\":[],\"policy\":\"family\",\"fuzzed\":true,\"legs_seconds\":{\"ReleaseSafe\":500,\"ReleaseFast\":500,\"hardened\":500,\"coverage\":500}}");
    const jobs = try plan(a, inputs, .release);
    try expectNames(a, jobs, &.{
        "source checks",                      "documented snippets",
        "test (ubuntu-latest, Debug)",        "test (macos-latest, ReleaseSafe)",
        "test (windows-latest, ReleaseSafe)", "Cross compile",
        "SDK link (Windows)",
        // Linux's ReleaseSafe and ReleaseFast suites and, under the family's policy, where the
        // hardened profile is every package's, its safety-on run: a job each, as the tier has the
        // runners for them.
                        "test (ubuntu-latest, ReleaseSafe)",
        "test (ubuntu-latest, ReleaseFast)",  "hardened",
    });
    try std.testing.expectEqual(@as(usize, 10), jobs.len);
    for (jobs) |job| try std.testing.expect(job.machine == .none);
    const cross = for (jobs) |job| {
        if (std.mem.eql(u8, job.name, "Cross compile")) break job;
    } else return error.NoCrossJob;
    // The release cross job checks each target in Debug and ReleaseSmall (main.zig's
    // crossCompile), and builds none: the suites build x86_64 and aarch64.
    try std.testing.expectEqualStrings("preflight-cross-release", cross.step);
    try std.testing.expectEqualStrings("aarch64-linux-gnu x86_64-windows-gnu", cross.targets);
    try std.testing.expect(cross.built == null);
    // The benchmarks' smoke run is a runtime check of programs no release ships: the release
    // tier has none, and its ReleaseFast suite compiles no benchmark.
    for (jobs) |job| {
        try std.testing.expect(std.mem.find(u8, job.args, "-Dci-bench-smoke=true") == null);
        if (job.then) |folded| for (folded) |step| try std.testing.expect(std.mem.find(u8, step.args, "-Dci-bench-smoke=true") == null);
    }
    // The nightly's Linux ReleaseFast suite runs each once, as it is built to run; every other
    // suite leaves their smoke run to it.
    try expectSmokeInLegs(try plan(a, inputs, .nightly));
    // Its source checks hold the release bar.
    for (jobs) |job| if (std.mem.eql(u8, job.step, "lint")) try std.testing.expect(std.mem.find(u8, job.args, "-Dci-release") != null);
}

test "the toolchain is built for the runners a tier's jobs run on, and Linux, one job each, and each job takes its runner's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("[\"linux-zig-0.17.0\"]", try toolchainRunners(a, &.{}, "0.17.0"));
    try std.testing.expectEqualStrings("[\"linux-zig-0.17.0\",\"macos-zig-0.17.0\",\"windows-arm-zig-0.17.0\"]", try toolchainRunners(a, &.{
        .{ .os = arm_hosts[1], .name = "on Windows ARM" },
        .{ .os = hosts[1], .name = "on macOS" },
        .{ .os = hosts[1], .name = "on macOS again" },
    }, "0.17.0"));
    const inputs = try parseJson(a, "{\"targets\":[\"aarch64-linux-gnu\",\"x86_64-linux-musl\"],\"policy\":\"family\",\"fuzzed\":true}");
    // The ci tier runs nothing on ARM, so its run builds no ARM toolchain; the nightly takes all.
    try std.testing.expect(std.mem.find(u8, try toolchainRunners(a, try plan(a, inputs, .ci), "0.17.0"), "arm") == null);
    // The nightly's fuzz campaigns and ThreadSanitizer run take 0.17.1's (`toolZig`).
    try std.testing.expectEqualStrings("[\"linux-zig-0.17.0\",\"linux-zig-0.17.1\",\"linux-arm-zig-0.17.0\",\"macos-zig-0.17.0\",\"windows-zig-0.17.0\",\"windows-arm-zig-0.17.0\"]", try toolchainRunners(a, try plan(a, inputs, .nightly), "0.17.0"));
    // Each job of the caller's matrix names its runner's toolchain, which the gate downloads.
    const written = try include(a, try plan(a, inputs, .nightly));
    try std.testing.expect(std.mem.find(u8, written, "\"os\":\"windows-11-arm\"") != null);
    try std.testing.expect(std.mem.find(u8, written, "\"toolchain\":\"windows-arm-zig-0.17.0\"") != null);
    for (try plan(a, inputs, .nightly)) |job| try std.testing.expect(job.toolchain == null);
}

test "the nightly tier is the heavy legs: the release suites on macOS and Windows, the ARM runners, riscv64 and FreeBSD on their kernels, ThreadSanitizer, the fuzz runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each leg a job, to name them all.
    const inputs = try parseJson(a, "{\"targets\":[\"aarch64-linux-gnu\",\"x86_64-linux-musl\"],\"policy\":\"family\",\"fuzzed\":true,\"legs_seconds\":{\"ReleaseSafe\":500,\"ReleaseFast\":500,\"hardened\":500,\"coverage\":500}}");
    const jobs = try plan(a, inputs, .nightly);
    try expectNames(a, jobs, &.{
        "source checks",
        "test (ubuntu-latest, ReleaseSafe)",
        "test (ubuntu-latest, ReleaseFast)",
        "hardened",
        "coverage",
        "test (macos-latest, ReleaseSafe)",
        "test (windows-latest, ReleaseSafe)",
        "test (ubuntu-24.04-arm, Debug)",
        "test (windows-11-arm, ReleaseSafe)",
        "test (x86_64-linux-musl on ubuntu-latest, Debug)",
        "test (riscv64-linux on its kernel under QEMU, ReleaseSafe)",
        "test (x86_64-freebsd on its kernel under KVM, Debug)",
        "hardened-tsan",
        "hardened-fuzz",
        "fuzz",
    });
    // The emulated suite, windows-11-arm's and the fuzz campaign run in ReleaseSafe.
    for (jobs) |job| if (std.mem.eql(u8, job.name, "hardened-fuzz") or std.mem.eql(u8, job.os, arm_hosts[1])) {
        try std.testing.expect(std.mem.startsWith(u8, job.args, "-Doptimize=safe "));
    };
    for (jobs) |job| switch (job.machine) {
        .none => {},
        .riscv64 => try std.testing.expect(std.mem.find(u8, job.args, "-Doptimize=safe -Dci-lint=false -Dtarget=riscv64-linux-musl -Dci-vm") != null),
        .freebsd => {
            try std.testing.expectEqualStrings(hosts[0], job.os);
            try std.testing.expect(std.mem.find(u8, job.args, "-Doptimize=debug -Dci-lint=false -Dtarget=x86_64-freebsd -Dci-vm") != null);
        },
    };
}

test "a suite is compiled once a mode in a job of its own, on its own system or, for a Mac without a framework, on Linux, and its jobs take that compile and run, in every tier but fuzz" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a, "{\"targets\":[\"x86_64-windows-gnu\"],\"sdk_targets\":[],\"shards\":{\"macos\":2,\"windows\":2},\"compile_timeout_minutes\":19}");
    for ([_]Tier{ .ci, .release, .nightly }) |tier| {
        const jobs = try plan(a, inputs, tier);
        var compiles: usize = 0;
        var runs: usize = 0;
        var windows_runs: usize = 0;
        for (jobs) |job| if (job.operation == .compile) {
            compiles += 1;
            // The step and arguments of a job it serves, running none of it, in its own minutes.
            try std.testing.expect(compiledStep(job.step));
            try std.testing.expect(std.mem.endsWith(u8, job.args, " " ++ compile_only_flag ++ "=true"));
            try std.testing.expect(std.mem.startsWith(u8, job.name, "compile "));
            // The ci tier's within its minutes, a Debug compile.
            try std.testing.expectEqual(@as(usize, if (tier == .ci) jobMinutes(.ci) else 19), job.job_timeout);
            // A Mac's on Linux, built for the Mac; every other on its own system.
            if (job.target) |target| {
                try std.testing.expectEqualStrings(macos_target, target);
                try std.testing.expectEqualStrings(hosts[0], job.os);
            }
        };
        for (jobs) |job| if (job.compiled) |pattern| if (job.operation != .compile) {
            runs += 1;
            if (std.mem.eql(u8, job.os, hosts[2])) windows_runs += 1;
            try std.testing.expectEqual(jobMinutes(tier), job.job_timeout);
            const compiled_on = if (std.mem.eql(u8, job.os, hosts[1])) hosts[0] else job.os;
            try std.testing.expect(std.mem.startsWith(u8, pattern, try a.print("compiled-{s}-{s}-", .{ compiled_on, job.compile_key.? })));
            try std.testing.expect(std.mem.endsWith(u8, pattern, "-*"));
            // Each step it runs has its compile: the same step and arguments but the one, keyed
            // as the job, on the system whose cache it can use.
            var steps: std.ArrayList(Job.Folded) = .empty;
            try steps.append(a, .{ .directory = job.directory, .step = job.step, .args = job.args });
            for (job.then orelse &.{}) |leg| if (compiledStep(leg.step)) try steps.append(a, leg);
            for (steps.items) |part| {
                const compile = for (jobs) |other| {
                    if (other.operation == .compile and std.mem.startsWith(u8, other.compiled.?, pattern[0 .. pattern.len - 1]) and std.mem.eql(u8, other.step, part.step) and std.mem.eql(u8, other.args, try a.print("{s} {s}=true", .{ part.args, compile_only_flag }))) break other;
                } else return error.TestExpectedCompile;
                try std.testing.expectEqualStrings(compiled_on, compile.os);
                try std.testing.expect(!std.mem.eql(u8, compile.cache_key, job.cache_key));
            }
            if (std.mem.eql(u8, job.os, hosts[1])) {
                try std.testing.expectEqualStrings(macos_target, job.target.?);
                try std.testing.expect(std.mem.endsWith(u8, job.args, " -Dtarget=" ++ macos_target));
            }
        };
        // Two Windows shards of its one mode, Debug in the ci tier and ReleaseSafe else, and their
        // one compile, on Windows.
        try std.testing.expectEqual(@as(usize, 2), windows_runs);
        var windows_compiles: usize = 0;
        for (jobs) |job| if (job.operation == .compile and std.mem.eql(u8, job.os, hosts[2])) {
            windows_compiles += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), windows_compiles);
        // Each Linux leg, a job of its own or folded into one, is compiled.
        if (tier != .ci) {
            var legs: usize = 0;
            for (jobs) |job| {
                const leg = std.mem.startsWith(u8, job.name, release_legs_name) or for (release_legs[0..3]) |each| {
                    if (std.mem.eql(u8, baseName(job.name), each.job)) break true;
                } else false;
                if (!leg or job.operation != .execute) continue;
                legs += 1;
                try std.testing.expect(job.compiled != null);
            }
            try std.testing.expect(legs > 0);
        }
        // The gate's matrix holds neither; each has its own, and the artifact checks start with
        // the suites, once the compiles have ended, and in the tiers no landing waits for the
        // gate's own checks, too.
        const parts = try split(a, tier, jobs);
        var checks: usize = 0;
        for (jobs) |job| if (gateCheck(job)) {
            checks += 1;
        };
        try std.testing.expect(checks > 0);
        try std.testing.expectEqual(compiles + if (tier == .ci) 0 else checks, parts.compile.len);
        for (parts.gate) |job| try std.testing.expect(tier == .ci or !gateCheck(job));
        var artifacts: usize = 0;
        for (jobs) |job| if (artifactCheck(job)) {
            artifacts += 1;
        };
        try std.testing.expectEqual(runs + artifacts, parts.compiled.len);
        for (parts.gate) |job| try std.testing.expect(job.compiled == null and !artifactCheck(job));
        try std.testing.expect(std.mem.find(u8, try include(a, parts.gate), "\"compiled\"") == null);
        // The runners held at once, the compiles among them; the plan says so.
        try std.testing.expect(std.mem.find(u8, try report(a, inputs.config, tier, jobs), try a.print("{t}: {d} jobs at once (", .{ tier, heldAtOnce(tier, jobs, null) })) != null);
    }
    // A Mac whose build links a framework, or whose build was not read, compiles on the Mac.
    for ([_][]const u8{ "{\"sdk_targets\":[\"" ++ macos_target ++ "\"],\"compile_timeout_minutes\":19}", "{\"compile_timeout_minutes\":19}" }) |json| {
        for (try plan(a, try parseJson(a, json), .release)) |job| if (std.mem.eql(u8, job.os, hosts[1])) {
            try std.testing.expect(job.target == null);
        };
    }
    // A compile's minutes are the package's, measured, within GitHub's.
    for ([_][]const u8{ "0", "361", "\"15\"" }) |minutes| {
        try std.testing.expectError(error.InvalidCompileMinutes, plan(a, try parseJson(a, try a.print("{{\"compile_timeout_minutes\":{s}}}", .{minutes})), .release));
    }
    // Without the key, no compile apart: every suite compiles in its own jobs, a Mac's on the Mac.
    try std.testing.expectEqual(@as(?usize, null), try compileMinutes(a, (try parseJson(a, "{}")).config));
    for ([_]Tier{ .ci, .release, .nightly }) |tier| {
        for (try plan(a, try parseJson(a, "{\"targets\":[\"x86_64-windows-gnu\"],\"sdk_targets\":[],\"shards\":{\"macos\":2}}"), tier)) |job| {
            try std.testing.expect(job.operation != .compile);
            try std.testing.expect(job.compiled == null);
            if (std.mem.eql(u8, job.os, hosts[1])) try std.testing.expect(job.target == null);
        }
    }
}

/// Whether `name` is a Linux release leg's job, its own or the job the legs fold into.
fn isLeg(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, release_legs_name)) return true;
    for (release_legs) |leg| if (std.mem.eql(u8, baseName(name), leg.job)) return true;
    return false;
}

/// How many of `jobs` hold a Linux release leg folded into another's (`releaseLegs`).
fn foldedLegs(jobs: []const Job) usize {
    var found: usize = 0;
    for (jobs) |job| if (std.mem.startsWith(u8, job.name, release_legs_name)) {
        found += 1;
    };
    return found;
}

test "every compile's archive is named once in a run, and each suite job takes its own compiles and no other's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // strand's nightly: its ci/workflow.json at b88660d, first (`fuzzed` is what
    // `plan` reads from its manifest), whose fuzz and hardened-tsan suites, of one compile key,
    // each uploaded `compiled-ubuntu-latest-<key>-1`; the download merged them, and each job's
    // unpack found 1 of its 2. The same with its release legs apart, where the hardened and
    // coverage suites take the key too: four suites of one key. relic's layout and compile_jobs,
    // and the sample's, the same way.
    const layouts = [_][]const u8{
        \\{"legs_seconds":{"ReleaseSafe":60,"ReleaseFast":60,"hardened":60,"coverage":60},"links_in_one_job":["macos"],"compile_step":"check","compile_timeout_minutes":19,"compile_jobs":{"riscv64":{"ReleaseSafe":2}},
        \\"targets":["x86_64-linux-gnu","aarch64-linux-gnu","x86_64-linux-musl","x86_64-windows-gnu","aarch64-windows-gnu","x86_64-macos","aarch64-macos"],"hardened":true,"fuzzed":true}
        ,
        \\{"legs_seconds":{"ReleaseSafe":500,"ReleaseFast":500,"hardened":500,"coverage":500},"links_in_one_job":["macos"],"compile_step":"check","compile_timeout_minutes":19,"compile_jobs":{"riscv64":{"ReleaseSafe":2}},
        \\"targets":["x86_64-linux-gnu","aarch64-linux-gnu","x86_64-linux-musl","x86_64-windows-gnu","aarch64-windows-gnu","x86_64-macos","aarch64-macos"],"hardened":true,"fuzzed":true}
        ,
        \\{"targets":["x86_64-linux-musl"],"sdk_targets":[],"compile_timeout_minutes":19,"hardened":true,"fuzzed":true,"legs_seconds":{"ReleaseSafe":60,"ReleaseFast":60,"hardened":60,"coverage":60},"shards":{"macos":2,"windows":2}}
        ,
        \\{"sdk_targets":[],"compile_timeout_minutes":19,"hardened":true,"fuzzed":true,"compile_jobs":{"linux":{"ReleaseFast":2},"macos":{"ReleaseSafe":2}}}
    };
    // The most suites of different steps one compile key held on one runner, in any plan.
    var most_sharing: usize = 0;
    for (layouts) |layout| for ([_]Tier{ .ci, .release, .nightly }) |tier| {
        const jobs = try plan(a, try parseJson(a, layout), tier);
        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (jobs) |job| if (job.operation == .compile) {
            const seen = try names.getOrPut(a, job.compiled.?);
            if (seen.found_existing) std.debug.print("two compiles upload {s}\n", .{job.compiled.?});
            try std.testing.expect(!seen.found_existing);
        };
        for (jobs) |job| if (job.compiled) |pattern| if (job.operation != .compile) {
            // What the job compiles: its own step and each leg's that compiles.
            var steps: std.ArrayList([]const u8) = .empty;
            try steps.append(a, job.step);
            for (job.then orelse &.{}) |leg| if (compiledStep(leg.step)) try steps.append(a, leg.step);
            var taken: usize = 0;
            for (jobs) |compile| if (compile.operation == .compile and std.mem.startsWith(u8, compile.compiled.?, pattern[0 .. pattern.len - 1])) {
                taken += 1;
                for (steps.items) |step| {
                    if (std.mem.eql(u8, step, compile.step)) break;
                } else return error.TestUnexpectedCompile;
            };
            try std.testing.expectEqual(job.compiles.?, taken);
            var sharing: std.StringHashMapUnmanaged(void) = .empty;
            for (jobs) |other| if (other.operation != .compile and other.compiled != null and std.mem.eql(u8, other.os, job.os) and std.mem.eql(u8, other.compile_key.?, job.compile_key.?)) {
                try sharing.put(a, other.step, {});
            };
            most_sharing = @max(most_sharing, sharing.count());
        };
    };
    // The case itself, past two: strand's suites of one compile key, four with its legs apart,
    // each with its own compiles.
    try std.testing.expect(most_sharing >= 3);
}

test "a job run within another runs in the job that holds it once the legs or links share jobs, and in the tiers it names alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // aegis's: contracts-choices within hardened, which the default pairs fold beside the
    // ReleaseSafe suite, and a release-only ThreadSanitizer within the ReleaseFast suite, a job the
    // nightly runs too (67c59be: the first ran in no tier, the second in the nightly).
    const inputs = try parseJson(a,
        \\{"hardened":true,"targets":["x86_64-windows-gnu","aarch64-windows-gnu"],"sdk_targets":[],"links_in_one_job":["windows"],"jobs":[
        \\ {"name":"Contracts (choices)","step":"contracts-choices","tiers":["release"],"setup":false,"within":"hardened"},
        \\ {"name":"ThreadSanitizer","step":"test","args":["-Dthread-sanitizer=true"],"tiers":["release"],"within":"test (ubuntu-latest, ReleaseFast)"},
        \\ {"name":"both","step":"both-check","tiers":["release","nightly"],"within":"hardened"},
        \\ {"name":"linked","step":"linked-check","os":["windows-latest"],"tiers":["release"],"within":"SDK link (Windows) aarch64-windows-gnu"}]}
    );
    const Placed = struct { job: []const u8, after: ?[]const u8 };
    const placed = struct {
        fn of(jobs: []const Job, step: []const u8) ?Placed {
            for (jobs) |job| for (job.then orelse &.{}, 0..) |leg, i| if (std.mem.eql(u8, leg.step, step)) {
                return .{ .job = job.name, .after = if (i == 0) null else job.then.?[i - 1].step };
            };
            return null;
        }
    }.of;
    const release = try plan(a, inputs, .release);
    // In the ReleaseSafe legs' job, after hardened, its leg.
    const choices = placed(release, "contracts-choices") orelse return error.TestExpectedPlaced;
    try std.testing.expectEqualStrings(release_legs_name ++ " (ReleaseSafe, hardened)", choices.job);
    try std.testing.expectEqualStrings("hardened", choices.after.?);
    try std.testing.expect(placed(release, "both-check") != null);
    try std.testing.expect(placed(release, "test") != null);
    // In the one job the Windows links share.
    const linked = placed(release, "linked-check") orelse return error.TestExpectedPlaced;
    try std.testing.expectEqualStrings("SDK link (Windows)", linked.job);
    // The nightly runs the release legs but not the release-only checks within them.
    const nightly = try plan(a, inputs, .nightly);
    try std.testing.expect(placed(nightly, "contracts-choices") == null);
    try std.testing.expect(placed(nightly, "test") == null);
    try std.testing.expect(placed(nightly, "both-check") != null);
}

test "a job of the package's own runs as declared whatever its name, a Linux leg's among them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a,
        \\{"zig":"0.17.1","jobs":[
        \\ {"name":"coverage","step":"own-coverage","directory":"tools","os":["macos-latest"],"setup":"cov-setup","tiers":["release","nightly"],"timeout":9},
        \\ {"name":"hardened","step":"own-hardened","tiers":["release","nightly"],"zig":"0.17.0"}]}
    );
    for ([_]Tier{ .release, .nightly }) |tier| {
        var found: usize = 0;
        for (try plan(a, inputs, tier)) |job| {
            for (job.then orelse &.{}) |leg| try std.testing.expect(!std.mem.startsWith(u8, leg.step, "own-"));
            if (!job.declared) continue;
            found += 1;
            try std.testing.expect(job.then == null);
            if (std.mem.eql(u8, job.name, "coverage")) {
                try std.testing.expectEqualStrings("own-coverage", job.step);
                try std.testing.expectEqualStrings(hosts[1], job.os);
                try std.testing.expectEqualStrings("tools", job.directory);
                try std.testing.expectEqualStrings("cov-setup", job.prepare);
                try std.testing.expectEqual(@as(usize, 9), job.job_timeout);
            } else {
                try std.testing.expectEqualStrings("hardened", job.name);
                try std.testing.expectEqualStrings("own-hardened", job.step);
                try std.testing.expectEqualStrings("0.17.0", job.zig.?);
            }
        }
        try std.testing.expectEqual(@as(usize, 2), found);
    }
    // The nightly's own coverage leg still folds beside the ReleaseFast suite.
    try std.testing.expect(runsStep(try plan(a, inputs, .nightly), "ci-coverage"));
}

test "the Linux legs fold into the fewest jobs their measured seconds fit in each tier, in pairs where none are measured; links_in_one_job lays out the links; a plan past the runners is refused by name, never folded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // relic's legs, a nightly's one job of four: ReleaseSafe 199 s,
    // ReleaseFast 190, hardened 288, and coverage cut at the deadline after 243, past 247. A job
    // gives its legs 855 s where the package measured no setup, which the slowest runner ends
    // where another took 589: the release tier's three, 677, take two jobs, and so do the nightly's
    // four, 927, dealt the longest first: hardened with ReleaseFast, coverage with ReleaseSafe.
    const relic = try parseJson(a, "{\"hardened\":true,\"legs_seconds\":{\"ReleaseSafe\":199,\"ReleaseFast\":190,\"hardened\":288,\"coverage\":250}}");
    const release = try plan(a, relic, .release);
    try std.testing.expectEqual(@as(usize, 1), foldedLegs(release));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(release, release_legs_name ++ " (ReleaseSafe, ReleaseFast)"));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(release, "hardened"));
    // Three legs that took 852 s in one job, and ran out of its time on another runner, take two;
    // three of 352 take one.
    for ([_][3]u32{ .{ 338, 407, 107 }, .{ 139, 170, 43 } }, [_][]const u8{ " (ReleaseSafe, hardened)", " (ReleaseSafe, ReleaseFast, hardened)" }) |took, held| {
        const legs = try plan(a, try parseJson(a, try a.print("{{\"hardened\":true,\"legs_seconds\":{{\"ReleaseSafe\":{d},\"ReleaseFast\":{d},\"hardened\":{d}}}}}", .{ took[0], took[1], took[2] })), .release);
        try std.testing.expectEqual(@as(usize, 1), foldedLegs(legs));
        try std.testing.expectEqual(@as(usize, 1), jobsNamed(legs, try std.mem.concat(a, u8, &.{ release_legs_name, held })));
    }
    // One past that room alone has a job of its own.
    const alone = try parseJson(a, "{\"hardened\":true,\"legs_seconds\":{\"ReleaseSafe\":516,\"ReleaseFast\":647,\"hardened\":60}}");
    for (try plan(a, alone, .release)) |job| if (job.leg) |label| {
        try std.testing.expectEqual(@as(u64, if (std.mem.eql(u8, label, "ReleaseFast")) 647 else 576), legsTake(alone.lock, job));
    };
    const nightly = try plan(a, relic, .nightly);
    try std.testing.expectEqual(@as(usize, 2), foldedLegs(nightly));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(nightly, release_legs_name ++ " (ReleaseFast, hardened)"));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(nightly, release_legs_name ++ " (ReleaseSafe, coverage)"));
    try std.testing.expectEqual(@as(u64, 855), legsBudget(relic.lock, .nightly));
    // Its measured setup, 96 s, leaves its legs 909; one past five minutes is refused.
    try std.testing.expectEqual(@as(u64, 909), legsBudget(try relic.lock.with(a, setup_key, .{ .number = "96" }), .nightly));
    var long = relic;
    long.lock = try relic.lock.with(a, setup_key, .{ .number = "301" });
    try std.testing.expectError(error.InvalidSetupSeconds, plan(a, long, .ci));
    // As is a shards' seed of any form but a whole number a shard's text can name.
    for ([_]src.Value{ .{ .number = "0" }, .{ .number = "-1" }, .{ .number = "1.5" }, .{ .number = "4294967296" }, .{ .string = "17" } }) |seed| {
        long.lock = try relic.lock.with(a, seed_key, seed);
        try std.testing.expectError(error.InvalidShardsSeed, plan(a, long, .ci));
        try std.testing.expect(std.mem.startsWith(u8, problem, "shards_seed: "));
    }
    // Two legs past half a job's budget each take a job of their own; a leg with no seconds
    // weighs the mean of those measured.
    const halves = try plan(a, try parseJson(a, "{\"hardened\":true,\"legs_seconds\":{\"ReleaseSafe\":500,\"ReleaseFast\":500,\"hardened\":500,\"coverage\":500}}"), .nightly);
    try std.testing.expectEqual(@as(usize, 0), foldedLegs(halves));
    for (release_legs) |leg| try std.testing.expectEqual(@as(usize, 1), jobsNamed(halves, leg.job));
    const partial = try plan(a, try parseJson(a, "{\"hardened\":true,\"legs_seconds\":{\"ReleaseSafe\":600,\"ReleaseFast\":600}}"), .release);
    try std.testing.expectEqual(@as(usize, 0), foldedLegs(partial));
    // With none measured, two pairs, an optimized suite beside a lighter run each.
    const pairs = try plan(a, try parseJson(a, "{\"hardened\":true}"), .nightly);
    try std.testing.expectEqual(@as(usize, 2), foldedLegs(pairs));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(pairs, release_legs_name ++ " (ReleaseSafe, hardened)"));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(pairs, release_legs_name ++ " (ReleaseFast, coverage)"));
    for (pairs) |job| if (std.mem.startsWith(u8, job.name, release_legs_name)) try std.testing.expectEqual(@as(usize, 1), job.then.?.len);
    for ([_]Tier{ .release, .nightly }, [_]usize{ 2, 3 }) |tier, folded| {
        const one = try plan(a, try parseJson(a, "{\"hardened\":true,\"legs_seconds\":{\"ReleaseSafe\":60,\"ReleaseFast\":60,\"hardened\":60,\"coverage\":60}}"), tier);
        try std.testing.expectEqual(@as(usize, 1), foldedLegs(one));
        for (one) |job| if (std.mem.startsWith(u8, job.name, release_legs_name)) try std.testing.expectEqual(folded, job.then.?.len);
    }
    // The ThreadSanitizer run shares the legs' jobs where its seconds are given, and is dealt with
    // them. relic's five take a job each with room for a slower runner, and three where `at_most`
    // has room for no more. It keeps a job of
    // its own where its seconds are not given, where its shards are its jobs, and where the
    // package's Zig is not the newest patch, with which it is built (`toolZig`).
    const five = "\"zig\":\"0.17.1\",\"hardened\":true,\"legs_seconds\":{\"ReleaseSafe\":545,\"ReleaseFast\":265,\"hardened\":505,\"coverage\":380,\"hardened-tsan\":330}";
    var grown = try parseJson(a, "{" ++ five ++ "}");
    grown.lock = try grown.lock.with(a, setup_key, .{ .number = "164" });
    const roomy = try plan(a, grown, .nightly);
    try std.testing.expectEqual(@as(usize, 0), foldedLegs(roomy));
    grown = try parseJson(a, try a.print("{{{s},\"at_most\":{{\"nightly\":{{\"jobs\":{d}}},\"release\":{{\"jobs\":{d}}}}}}}", .{ five, heldAtOnce(.nightly, roomy, null) - 2, heldAtOnce(.release, try plan(a, grown, .release), null) - 1 }));
    grown.lock = try grown.lock.with(a, setup_key, .{ .number = "164" });
    const dealt = try plan(a, grown, .nightly);
    try std.testing.expectEqual(@as(usize, 0), jobsNamed(dealt, tsan_leg));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(dealt, "test (ubuntu-latest, ReleaseSafe)"));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(dealt, release_legs_name ++ " (ReleaseFast, hardened)"));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(dealt, release_legs_name ++ " (coverage, hardened-tsan)"));
    const tagged = try plan(a, grown, .release);
    try std.testing.expectEqual(@as(usize, 0), jobsNamed(tagged, tsan_leg));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(tagged, release_legs_name ++ " (ReleaseFast, hardened)"));
    const sharded = try plan(a, try parseJson(a, "{" ++ five ++ ",\"shards\":{\"tsan\":2}}"), .nightly);
    try std.testing.expectEqual(@as(usize, 2), jobsNamed(sharded, tsan_leg));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(nightly, tsan_leg));
    // Apart, it takes one job more than the four other legs' three.
    var older = try parseJson(a, try a.print("{{{s},\"at_most\":{{\"nightly\":{{\"jobs\":{d}}}}}}}", .{ five, heldAtOnce(.nightly, roomy, null) - 1 }));
    older.lock = try older.lock.with(a, setup_key, .{ .number = "164" });
    try std.testing.expectEqual(@as(usize, 0), jobsNamed(try plan(a, older, .nightly), tsan_leg));
    older.facts.zig = "0.17.0";
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(try plan(a, older, .nightly), tsan_leg));
    // A leg past a job's budget alone, an unknown leg, a number that is no whole second from 1:
    // refused by name.
    try std.testing.expectError(error.LegPastEveryJob, plan(a, try parseJson(a, "{\"legs_seconds\":{\"hardened\":856}}"), .nightly));
    try std.testing.expect(std.mem.find(u8, problem, "legs_seconds: hardened takes 856 s, past the 855 s") != null);
    try std.testing.expectStringEndsWith(problem, "split it with `shards` in ci/workflow.json, and measure a run of its shards");
    // Split so, it is no leg of the plan, whatever it once took whole; another mode's count splits it not.
    const past = "\"hardened\":true,\"legs_seconds\":{\"ReleaseSafe\":856}";
    try std.testing.expectError(error.LegPastEveryJob, plan(a, try parseJson(a, "{" ++ past ++ ",\"shards\":{\"linux\":{\"ReleaseFast\":2}}}"), .release));
    const parted = try plan(a, try parseJson(a, "{" ++ past ++ ",\"shards\":{\"linux\":{\"ReleaseSafe\":2}}}"), .release);
    try std.testing.expectEqual(@as(usize, 2), jobsNamed(parted, "test (ubuntu-latest, ReleaseSafe)"));
    for ([_][]const u8{ "{\"ReleaseSmall\":60}", "{\"hardened\":0}", "{\"hardened\":\"60\"}", "[60]", "\"pairs\"" }) |value| {
        try std.testing.expectError(error.InvalidLegsSeconds, plan(a, try parseJson(a, try a.print("{{\"legs_seconds\":{s}}}", .{value})), .nightly));
    }
    // The layout the file once named is no key of it.
    try std.testing.expectError(error.UnknownWorkflowOption, plan(a, try parseJson(a, "{\"release_legs\":\"one\"}"), .nightly));
    // Each target's link a job in the release tier, its own, unless its system's links are
    // declared to share one.
    const targets = "\"targets\":[\"x86_64-windows-gnu\",\"aarch64-windows-gnu\",\"x86_64-macos\",\"aarch64-macos\"],\"sdk_targets\":[]";
    for ([_][]const u8{ "", ",\"links_in_one_job\":[\"windows\"]", ",\"links_in_one_job\":[\"macos\",\"windows\"]" }, [_][2]usize{ .{ 2, 2 }, .{ 1, 2 }, .{ 1, 1 } }) |declared, want| {
        var got: [2]usize = .{ 0, 0 };
        for (try plan(a, try parseJson(a, try a.print("{{{s}{s}}}", .{ targets, declared })), .release)) |job| if (job.operation == .link) {
            got[@intFromBool(!std.mem.eql(u8, job.os, hosts[2]))] += 1;
        };
        try std.testing.expectEqual(want, got);
    }
    // warp's plan with 16 riscv64 shards, past the runners given the nightly, is refused, naming what
    // folds the legs and what folds the links, never folded.
    const crowded =
        \\{"compile_step":"check","targets":["x86_64-linux-gnu","aarch64-linux-gnu","x86_64-linux-musl","x86_64-windows-gnu","aarch64-windows-gnu","x86_64-macos","aarch64-macos","x86_64-freebsd","powerpc64-linux-musl"],
        \\"hardened":true,"shards":{"windows":{"Debug":2},"macos":{"Debug":2},"riscv64":16,"cross":2}}
    ;
    try std.testing.expectError(error.TooManyJobs, plan(a, try allowed(a, try parseJson(a, crowded), .nightly, 19, 3), .nightly));
    try std.testing.expect(std.mem.find(u8, problem, "the Linux legs by the seconds `preflight measured` records of them (`legs_seconds`), or a system's links by `links_in_one_job`") != null);
    // Any other value is refused by name.
    for ([_][]const u8{ "\"windows\"", "[\"linux\"]", "[1]" }) |value| {
        try std.testing.expectError(error.InvalidLinksInOneJob, plan(a, try parseJson(a, try a.print("{{\"links_in_one_job\":{s}}}", .{value})), .release));
    }
}

test "a package that compiles apart takes every suite job's build from a compile job, its fuzz runs, its machines' and its targets' suites too, and a job left compiling its suite is refused by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a,
        \\{"targets":["x86_64-linux-musl"],"sdk_targets":[],"compile_timeout_minutes":19,"hardened":true,"fuzzed":true,
        \\"legs_seconds":{"ReleaseSafe":60,"ReleaseFast":60,"hardened":60,"coverage":60},"shards":{"macos":1,"windows":1}}
    );
    // relic's nightly: hardened-fuzz compiled its ReleaseSafe suite in its own job and
    // ran out before its first input; the fuzz job, the machines' suites in one job and the musl
    // suite compiled in theirs.
    const nightly = try plan(a, inputs, .nightly);
    var seen: std.ArrayList([]const u8) = .empty;
    for (nightly) |job| {
        if (job.declared or job.operation != .execute or !compiledStep(job.step)) continue;
        if (job.compiled == null) std.debug.print("compiles in its job: {s}\n", .{job.name});
        try std.testing.expect(job.compiled != null);
        try seen.append(a, job.name);
    }
    for ([_][]const u8{ "hardened-fuzz", "fuzz", "hardened-tsan", "test (x86_64-linux-musl on ubuntu-latest, Debug)" }) |name| {
        for (seen.items) |job| {
            if (std.mem.eql(u8, job, name)) break;
        } else return error.TestExpectedCompiledApart;
    }
    var machines: usize = 0;
    for (nightly) |job| {
        if (job.machine != .none and job.operation == .execute) {
            machines += 1;
            try std.testing.expect(job.compiled != null);
            try std.testing.expectEqual(@as(usize, 0), job.shard.len);
        }
        // The fuzz runs' compiles build their campaigns' builds, compiling only; the musl
        // suite's builds for its target's CPU, on its own runner, and replays nothing.
        if (job.operation == .compile and (std.mem.eql(u8, job.step, "hardened-fuzz") or std.mem.eql(u8, job.step, "ci-fuzz"))) {
            try std.testing.expect(std.mem.endsWith(u8, job.args, compile_only_flag ++ "=true"));
            try std.testing.expectEqualStrings(hosts[0], job.os);
        }
        if (std.mem.eql(u8, job.name, "test (x86_64-linux-musl on ubuntu-latest, Debug)")) {
            try std.testing.expect(std.mem.find(u8, job.args, "-Dcpu=") == null);
            try std.testing.expect(job.replay == null);
        }
    }
    try std.testing.expect(machines >= 1);
    // A job left compiling its suite, as one holding a suite's step after its own, is refused
    // by its name.
    const left: []const Job = &.{.{ .os = hosts[0], .name = "source checks", .step = "lint", .args = "", .then = &.{.{ .directory = "", .step = "hardened-fuzz", .args = "" }} }};
    try std.testing.expectError(error.CompiledInJob, noneCompilesInJob(a, left));
    try std.testing.expect(std.mem.startsWith(u8, problem, "source checks: the job would compile its suite (hardened-fuzz) in its own minutes"));
}

test "compile_jobs compiles a runner's suite in that many jobs, each with its share, the suite's jobs taking them all, within the tier's runners or refused by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // relic's two ReleaseSafe suite parts for the Mac, 7.4 GB each at their peak: past a 16 GB
    // runner together beside its programs, about 21 minutes one after the other.
    const shape = "{\"sdk_targets\":[],\"compile_timeout_minutes\":19,\"legs_seconds\":{\"ReleaseSafe\":60,\"ReleaseFast\":60,\"hardened\":60,\"coverage\":60},\"shards\":{\"macos\":2},\"compile_jobs\":{\"macos\":{\"ReleaseSafe\":2},\"windows\":{\"ReleaseSafe\":COUNT}}}";
    const nightly = try plan(a, try parseJson(a, try std.mem.replaceOwned(u8, a, shape, "COUNT", "2")), .nightly);
    for ([_][]const u8{ hosts[1], hosts[2] }) |host| {
        const suite = try a.print("({s}, ReleaseSafe)", .{host});
        var parts: usize = 0;
        for (nightly) |job| if (job.operation == .compile and std.mem.find(u8, job.name, suite) != null) {
            parts += 1;
            try std.testing.expectEqualStrings(try a.print("compile {s} {d}/2", .{ suite, parts }), job.name);
            try std.testing.expect(std.mem.find(u8, job.args, try a.print("{s}={d}/2 ", .{ compile_part_flag, parts })) != null);
        };
        try std.testing.expectEqual(@as(usize, 2), parts);
        // Each of the suite's jobs takes both compiles' caches, and gives no share itself.
        for (nightly) |job| if (job.operation == .execute and std.mem.eql(u8, baseName(job.name), try a.print("test {s}", .{suite}))) {
            try std.testing.expect(std.mem.find(u8, job.args, compile_part_flag) == null);
            for (nightly) |compile| if (compile.operation == .compile and std.mem.find(u8, compile.name, suite) != null) {
                try std.testing.expect(std.mem.startsWith(u8, compile.compiled.?, job.compiled.?[0 .. job.compiled.?.len - 1]));
            };
        };
    }
    // Debug, which it leaves out, compiles in one job.
    for (try plan(a, try parseJson(a, try std.mem.replaceOwned(u8, a, shape, "COUNT", "2")), .ci)) |job| {
        try std.testing.expect(std.mem.find(u8, job.args, compile_part_flag) == null);
    }
    // More compile jobs than the package gives the tier are refused by name.
    try std.testing.expectError(error.TooManyJobs, plan(a, try allowed(a, try parseJson(a, try std.mem.replaceOwned(u8, a, shape, "COUNT", "16")), .nightly, 19, 3), .nightly));
    try std.testing.expect(std.mem.startsWith(u8, problem, "the nightly tier asks for "));
    // A host that runs no suite, or a mode that is none, is refused by name.
    try std.testing.expectError(error.InvalidShardCount, plan(a, try parseJson(a, "{\"compile_jobs\":{\"cross\":2}}"), .nightly));
    try std.testing.expectEqualStrings("compile_jobs: `cross` is no runner's host nor machine, nor the ThreadSanitizer run: linux, macos, windows, linux_arm, windows_arm, riscv64, freebsd, macos_intel, tsan", problem);
    try std.testing.expectError(error.InvalidShardCount, plan(a, try parseJson(a, "{\"compile_jobs\":{\"macos\":{\"Safe\":2}}}"), .nightly));
    try std.testing.expect(std.mem.startsWith(u8, problem, "compile_jobs.macos: `Safe` is no mode"));
}

test "compile_jobs divides the ThreadSanitizer run's compile by `tsan`, and the run takes every share's caches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nightly = try plan(a, try parseJson(a, "{\"hardened\":true,\"compile_timeout_minutes\":19,\"compile_jobs\":{\"tsan\":2}}"), .nightly);
    const run = for (nightly) |job| {
        if (job.operation == .execute and std.mem.eql(u8, job.step, tsan_leg)) break job;
    } else return error.TestExpectedJob;
    try std.testing.expectEqual(@as(?usize, 2), run.compiles);
    try std.testing.expect(std.mem.find(u8, run.args, compile_part_flag) == null);
    var parts: usize = 0;
    for (nightly) |job| if (job.operation == .compile and std.mem.find(u8, job.args, compile_part_flag) != null) {
        parts += 1;
        try std.testing.expectEqualStrings(tsan_leg, job.step);
        try std.testing.expect(std.mem.find(u8, job.args, try a.print("{s}={d}/2 ", .{ compile_part_flag, parts })) != null);
        try std.testing.expect(std.mem.startsWith(u8, job.compiled.?, run.compiled.?[0 .. run.compiled.?.len - 1]));
    };
    try std.testing.expectEqual(@as(usize, 2), parts);
}

test "each suite job compiled apart takes its own compiles and no other's, so a compile that fails fails its own suites alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // relic's nightly: its hardened-fuzz compile failed, and every suite job of the
    // run was skipped, each waiting on every compile.
    const inputs = try parseJson(a,
        \\{"targets":["x86_64-linux-musl"],"sdk_targets":[],"compile_timeout_minutes":19,"legs_seconds":{"ReleaseSafe":60,"ReleaseFast":60,"hardened":60,"coverage":60},"hardened":true,"fuzzed":true,
        \\"shards":{"macos":2,"windows":2,"riscv64":2},"compile_jobs":{"macos":{"ReleaseSafe":2}}}
    );
    for ([_]Tier{ .ci, .release, .nightly }) |tier| {
        const jobs = try plan(a, inputs, tier);
        for (jobs) |*failed| {
            if (failed.operation != .compile) continue;
            // Were this compile to fail, the suites short of an archive are those that take it,
            // and every other suite job finds all of its own.
            for (jobs) |job| {
                if (job.operation == .compile or job.compiled == null) continue;
                const prefix = job.compiled.?[0 .. job.compiled.?.len - 1];
                var found: usize = 0;
                for (jobs) |*compile| if (compile.operation == .compile and compile != failed and std.mem.startsWith(u8, compile.compiled.?, prefix)) {
                    found += 1;
                };
                const takes_it = std.mem.startsWith(u8, failed.compiled.?, prefix);
                try std.testing.expectEqual(job.compiles.? - @intFromBool(takes_it), found);
                try std.testing.expect(job.compiles.? >= 1);
            }
        }
        // Written into the matrix, for the job's unpack.
        try std.testing.expect(std.mem.find(u8, try include(a, jobs), "\"compiles\":") != null);
    }
}

test "compile_jobs splits a leg of the Linux legs' job by Linux's key and the leg's mode, and a machine's suite by the machine's, as it does a runner's suite" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // relic's form: its Linux ReleaseFast leg and its riscv64 suite compiled for 16 of their 19
    // minutes, the Mac's two ReleaseSafe parts past one runner's memory.
    const inputs = try parseJson(a,
        \\{"sdk_targets":[],"compile_timeout_minutes":19,"legs_seconds":{"ReleaseSafe":60,"ReleaseFast":60,"hardened":60,"coverage":60},"hardened":true,"shards":{"macos":2,"riscv64":2},
        \\"compile_jobs":{"linux":{"ReleaseFast":2},"macos":{"ReleaseSafe":2},"riscv64":{"ReleaseSafe":2}}}
    );
    const nightly = try plan(a, inputs, .nightly);
    var fast: usize = 0;
    var safe_leg: usize = 0;
    var riscv64: usize = 0;
    for (nightly) |job| {
        if (job.operation != .compile) continue;
        const share = std.mem.find(u8, job.args, compile_part_flag) != null;
        if (std.mem.startsWith(u8, job.name, "compile " ++ release_legs_name)) {
            if (std.mem.find(u8, job.args, "-Doptimize=fast") != null) {
                fast += 1;
                try std.testing.expect(std.mem.find(u8, job.args, try a.print("{s}={d}/2 ", .{ compile_part_flag, fast })) != null);
            } else {
                // The legs it names no count for compile in one job each.
                try std.testing.expect(!share);
                if (std.mem.find(u8, job.args, "-Doptimize=safe") != null and std.mem.eql(u8, job.step, "ci-test")) safe_leg += 1;
            }
        }
        if (job.machine == .riscv64) {
            riscv64 += 1;
            try std.testing.expect(std.mem.find(u8, job.args, try a.print("{s}={d}/2 ", .{ compile_part_flag, riscv64 })) != null);
            try std.testing.expectEqualStrings(try a.print("compile (riscv64-linux on its kernel under QEMU, ReleaseSafe) {d}/2", .{riscv64}), job.name);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), fast);
    try std.testing.expectEqual(@as(usize, 1), safe_leg);
    try std.testing.expectEqual(@as(usize, 2), riscv64);
    // The legs' job and each riscv64 shard take every compile of theirs, both shares.
    for (nightly) |job| if (job.operation == .execute and job.compiled != null and (job.machine == .riscv64 or std.mem.startsWith(u8, job.name, release_legs_name))) {
        var taken: usize = 0;
        for (nightly) |compile| if (compile.operation == .compile and std.mem.startsWith(u8, compile.compiled.?, job.compiled.?[0 .. job.compiled.?.len - 1])) {
            taken += 1;
        };
        try std.testing.expectEqual(job.compiles.?, taken);
        try std.testing.expect(taken >= 2);
    };
}

test "warp's macOS links share a job, as it declares; its release runs its Linux legs in pairs and each Windows link a job, and its nightly, the release's artifact checks gone, fits with its four riscv64 shards" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // warp's ci/workflow.json, with the shards of its re-pin onto X: run one after another, its
    // Linux legs took 4.5 minutes each and the job ran out 17 minutes in, in hardened.
    const shape =
        \\{"compile_step":"check","targets":["x86_64-linux-gnu","aarch64-linux-gnu","x86_64-linux-musl","x86_64-windows-gnu","aarch64-windows-gnu","x86_64-macos","aarch64-macos","x86_64-freebsd","powerpc64-linux-musl"],
        \\"hardened":true,"shards":{"windows":{"Debug":2},"macos":{"Debug":2},"riscv64":4,"cross":2},"links_in_one_job":["macos"],
        \\"jobs":[{"name":"sizes","step":"check-sizes","tiers":["ci","release"],"setup":false}]
    ;
    const inputs = try parseJson(a, shape ++ "}");
    const release = try plan(a, inputs, .release);
    // ReleaseSafe beside hardened, and ReleaseFast alone, as the release tier runs no coverage.
    try std.testing.expectEqual(@as(usize, 1), foldedLegs(release));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(release, release_legs_name ++ " (ReleaseSafe, hardened)"));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(release, release_legs[1].job));
    // Its macOS links share one job: a link to macOS is seconds on Linux. Its Windows links,
    // which link with the Windows SDK on the slowest runner the plan holds, stay a job each.
    for (release) |job| if (job.operation == .link) try std.testing.expectEqual(std.mem.eql(u8, job.os, hosts[2]), std.mem.findScalar(u8, job.targets, ' ') == null);
    // Its other targets link within the short Linux job that holds no types half of the lint, which
    // weighs more than the four of them where nothing is measured: no job is added.
    for (linking_steps, [_]usize{ 0, 4 }) |step, wanted| for (release) |job| if (std.mem.eql(u8, job.step, step)) {
        var links: usize = 0;
        for (job.then.?) |each| links += @intFromBool(std.mem.eql(u8, each.step, "ci-link"));
        try std.testing.expectEqual(wanted, links);
    };
    _ = try plan(a, try allowed(a, inputs, .ci, 8, 2), .ci);
    _ = try plan(a, try allowed(a, inputs, .release, 14, 3), .release);
    // Its nightly, its legs in pairs, ran 22 jobs of 19 with the release's cross jobs and links,
    // refused; without them it fits with its four riscv64 shards.
    const nightly = try plan(a, try allowed(a, inputs, .nightly, 19, 3), .nightly);
    for (nightly) |job| try std.testing.expect(job.operation != .link and job.operation != .objects);
}

test "a machine's sharded suite compiles once, for the machine, and its shards boot and replay it, holding no more runners at once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // uplink's riscv64 nightly: 4 shards, each of which compiled the whole suite for 418 s
    // before its first boot; FreeBSD in one job, which compiles as before.
    for ([_]usize{ 1, 4 }) |riscv64| {
        const inputs = try parseJson(a, try a.print(
            \\{{"compile_step":"check","targets":["x86_64-linux-gnu"],"shards":{{"riscv64":{d}}}}}
        , .{riscv64}));
        const jobs = try plan(a, inputs, .nightly);
        var compiles: usize = 0;
        var shards: usize = 0;
        for (jobs) |job| {
            // No job but a machine's is compiled apart: the package sets no compile minutes.
            if (job.machine == .none) {
                try std.testing.expectEqual(@as(?[]const u8, null), job.compiled);
                continue;
            }
            // Never a runner kind's CPU on the machine's target.
            try std.testing.expect(std.mem.find(u8, job.args, "-Dcpu=") == null);
            if (job.machine == .freebsd or riscv64 == 1) {
                try std.testing.expectEqual(@as(?[]const u8, null), job.compiled);
                try std.testing.expect(job.operation == .execute);
                continue;
            }
            try std.testing.expect(std.mem.find(u8, job.args, "-Dtarget=riscv64-linux-musl -Dci-vm") != null);
            try std.testing.expectEqualStrings(hosts[0], job.os);
            if (job.operation == .compile) {
                compiles += 1;
                // Set up as its shards are: it runs what makes the machine's image.
                try std.testing.expect(job.machine == .riscv64);
                try std.testing.expectEqual(@as(?bool, true), job.records);
                try std.testing.expectEqual(jobMinutes(.nightly), job.job_timeout);
            } else {
                shards += 1;
                try std.testing.expectEqual(@as(?bool, true), job.replay);
                try std.testing.expect(job.compiled != null);
            }
        }
        try std.testing.expectEqual(@as(usize, if (riscv64 == 4) 1 else 0), compiles);
        try std.testing.expectEqual(@as(usize, if (riscv64 == 4) 4 else 0), shards);
        // The compile's wave runs before its shards', and the source checks with it: fewer
        // runners at once than its jobs by both.
        const waited: usize = if (compiles == 0) 0 else compiles + 1;
        try std.testing.expectEqual(jobs.len - waited, heldAtOnce(.nightly, jobs, null));
    }
}

test "a job that makes a machine's image builds the machine's held git, and says so, so the gate keeps its store: a machine's compile and its suite where none replays one, not a replaying shard" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // relic's nightly: its riscv64 compile built riscv64's git in 9m41s, FreeBSD's
    // compile FreeBSD's in 5m50s, every run, where no compile restored the store.
    const git =
        \\"git":{"version":"2.56.1","sha256":"0000000000000000000000000000000000000000000000000000000000000000","windows":{"x86_64":"0000000000000000000000000000000000000000000000000000000000000000","aarch64":"0000000000000000000000000000000000000000000000000000000000000000"}},
    ;
    for ([_][]const u8{ git, "" }) |held| {
        const inputs = try parseJson(a, try a.print(
            \\{{{s}"compile_step":"check","targets":["x86_64-linux-gnu"],"shards":{{"riscv64":4}}}}
        , .{held}));
        const jobs = try plan(a, inputs, .nightly);
        var guests: usize = 0;
        for (jobs) |job| {
            const builds = job.machine != .none and job.replay != true;
            if (held.len != 0 and builds) {
                guests += 1;
                try std.testing.expectEqual(@as(?bool, true), job.guest_git);
            } else try std.testing.expectEqual(@as(?bool, null), job.guest_git);
        }
        // riscv64's compile, and FreeBSD's suite in its one job; never riscv64's four shards.
        try std.testing.expectEqual(@as(usize, if (held.len != 0) 2 else 0), guests);
    }
    // The field is the matrix's alone: every job's cache key is as it was without it.
    const with = try plan(a, try parseJson(a, "{" ++ git ++
        \\"compile_step":"check","targets":["x86_64-linux-gnu"],"shards":{"riscv64":4}}
    ), .nightly);
    const without = try plan(a, try parseJson(a,
        \\{"compile_step":"check","targets":["x86_64-linux-gnu"],"shards":{"riscv64":4}}
    ), .nightly);
    try std.testing.expectEqual(without.len, with.len);
    for (with, without) |held, plain| try std.testing.expectEqualStrings(plain.cache_key, held.cache_key);
}

test "the runner kind's CPU is only a suite's: what a package releases, its cross objects, links and own steps, keeps the CPU it names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // relic's shape, a release target whose CPU the package names, and a step of its own that
    // builds what people download.
    const inputs = try parseJson(a,
        \\{"compile_step":"install","targets":["x86_64-linux-gnu",{"target":"x86_64-linux-musl","cpu":"znver4"},"x86_64-windows-gnu","x86_64-macos","aarch64-macos"],
        \\"setup_step":"ci-setup","hardened":true,"sdk_targets":[],"compile_timeout_minutes":19,"legs_seconds":{"ReleaseSafe":60,"ReleaseFast":60,"hardened":60,"coverage":60},"links_in_one_job":["macos"],
        \\"shards":{"linux":1,"macos":1,"windows":1,"linux_arm":1,"windows_arm":1,"tsan":1},
        \\"jobs":[{"name":"release binaries","step":"dist","args":["-Doptimize=fast"],"tiers":["release","nightly"]}]}
    );
    for ([_]Tier{ .ci, .release, .nightly }) |tier| {
        const jobs = try plan(a, inputs, tier);
        var floors: usize = 0;
        var dists: usize = 0;
        var crosses: usize = 0;
        for (jobs) |job| {
            if (job.operation == .objects) crosses += 1;
            var parts: std.ArrayList(Job.Folded) = .empty;
            try parts.append(a, .{ .directory = job.directory, .step = job.step, .args = job.args });
            for (job.then orelse &.{}) |leg| try parts.append(a, leg);
            for (parts.items) |part| {
                const given = std.mem.count(u8, part.args, "-Dcpu=");
                // Only a suite compiled apart on its own system, never a cross object, a link,
                // a target's or a machine's job or a step of the package's own.
                const suite = job.operation != .objects and job.operation != .link and compiledStep(part.step) and job.compiled != null and job.target == null and job.machine == .none;
                if (std.mem.eql(u8, part.step, "dist")) dists += 1;
                if (!suite) {
                    // None, or the one the package names for its target: its own target's suite,
                    // and its link, a step of another job.
                    if (given != 0) {
                        try std.testing.expectEqual(@as(usize, 1), given);
                        try std.testing.expect((job.target != null or std.mem.eql(u8, part.step, "ci-link")) and std.mem.find(u8, part.args, "-Dcpu=znver4") != null);
                    }
                    continue;
                }
                try std.testing.expectEqual(@as(usize, 1), given);
                try std.testing.expect(std.mem.find(u8, part.args, try a.print(" -Dcpu={s}", .{kindCpu(job.os)})) != null);
                floors += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, @intFromBool(tier != .ci)), dists);
        // The cross job, which builds the release targets' objects, runs in the release tier alone.
        try std.testing.expectEqual(tier == .release, crosses > 0);
        try std.testing.expect(floors > 0);
    }
    // Each release target builds as the package names it: its own CPU where it gives one, else
    // none, so Zig's default for the target, never a runner kind's.
    for (src.get(inputs.config, "targets").array) |target| {
        const options = try crossOptions(a, inputs.config, target);
        const named = target == .object;
        var cpus: usize = 0;
        for (options) |option| if (std.mem.startsWith(u8, option, "-Dcpu=")) {
            cpus += 1;
            try std.testing.expectEqualStrings("-Dcpu=znver4", option);
        };
        try std.testing.expectEqual(@as(usize, @intFromBool(named)), cpus);
    }
}

test "a suite that compiles in its own job builds for its runner kind's CPU too, so a runner of another model finds its kind's compiles in the caches; a target's, a machine's and a job of the package's own keep theirs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // hull's shape: no compile minutes, so every suite compiles in its own job. Its ci Linux job
    // on a znver4 found nothing of an emeraldrapids run's and compiled for 3m50.
    const inputs = try parseJson(a,
        \\{"targets":["x86_64-linux-gnu","x86_64-linux-musl","x86_64-windows-gnu","aarch64-macos"],"sdk_targets":[],"hardened":true,"fuzzed":true,
        \\"shards":{"windows":2,"riscv64":2},"jobs":[{"name":"sizes","step":"check-sizes","args":["-Dsizes=true"]}]}
    );
    for ([_]Tier{ .ci, .release, .nightly }) |tier| {
        var pinned: usize = 0;
        for (try plan(a, inputs, tier)) |job| {
            var parts: std.ArrayList(Job.Folded) = .empty;
            try parts.append(a, .{ .directory = job.directory, .step = job.step, .args = job.args });
            for (job.then orelse &.{}) |leg| try parts.append(a, leg);
            for (parts.items) |part| {
                const given = std.mem.count(u8, part.args, "-Dcpu=");
                const suite = !job.declared and job.operation == .execute and compiledStep(part.step) and job.target == null and job.machine == .none;
                if (!suite) {
                    // A target's suite builds for the target's CPU, a machine's for the
                    // machine's, and the package's own job as it says.
                    if (job.operation != .compile) try std.testing.expectEqual(@as(usize, 0), given);
                    continue;
                }
                try std.testing.expectEqual(@as(?[]const u8, null), job.compiled);
                try std.testing.expectEqual(@as(usize, 1), given);
                try std.testing.expect(std.mem.find(u8, part.args, try a.print(" -Dcpu={s}", .{kindCpu(job.os)})) != null);
                pinned += 1;
            }
        }
        // The ci tier's three systems' Debug suites, Windows' in two shards, at least.
        try std.testing.expect(pinned >= 4);
    }
}

test "relic compiled apart fits its ci, release and nightly runs in their shares of the runners" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // relic's ci/workflow.json (32d26677) but its held git, with its compile's minutes: its
    // ReleaseSafe suite is one LLVM module of about 15 minutes hosted.
    // Two Windows shards, not its three: its ci's options compile in a job of their own, as its
    // Linux suite's first job is its compile, and take the eighth runner.
    const inputs = try parseJson(a,
        \\{"compile_step":"check","targets":["x86_64-linux-gnu","aarch64-linux-gnu","x86_64-linux-musl","x86_64-windows-gnu","aarch64-windows-gnu","x86_64-macos","aarch64-macos"],
        \\"setup_step":"ci-setup","hardened":true,"sdk_targets":[],"compile_timeout_minutes":19,"legs_seconds":{"ReleaseSafe":60,"ReleaseFast":60,"hardened":60,"coverage":60},"links_in_one_job":["macos"],
        \\"shards":{"linux":1,"macos":2,"windows":2,"linux_arm":1,"windows_arm":1,"tsan":1},
        \\"suite_args":{"ci":["-Dref-formats=files","-Dsuite=quick"]},
        \\"jobs":[{"name":"Objects past 4 GiB (Linux)","step":"test","args":["-Doptimize=safe","-Dci-lint=false","-Dlarge-objects=true","-Dtest-filter=GiB"],"tiers":["nightly"],"timeout":20}]}
    );
    for ([_]Tier{ .ci, .release, .nightly }) |tier| {
        const jobs = try plan(a, inputs, tier);
        var compiles: usize = 0;
        for (jobs) |job| if (job.operation == .compile) {
            compiles += 1;
            try std.testing.expectEqual(@as(usize, if (tier == .ci) jobMinutes(.ci) else 19), job.job_timeout);
            // No compile on a Mac: relic links no framework for it.
            try std.testing.expect(!std.mem.eql(u8, job.os, hosts[1]));
        };
        try std.testing.expect(compiles > 0);
        // Each Windows link its own job, as two in one outran it:
        // relic compiles apart, so its legs, which then only run, share one job as
        // their seconds fit (`legs_seconds`), and its macOS links one job (`links_in_one_job`), as it declares. The
        // links are the release tier's alone.
        var links: usize = 0;
        for (jobs) |job| if (job.operation == .link) {
            links += 1;
            try std.testing.expectEqual(std.mem.eql(u8, job.os, hosts[2]), std.mem.findScalar(u8, job.targets, ' ') == null);
        };
        try std.testing.expectEqual(@as(usize, if (tier == .release) 3 else 0), links);
        const share: [2]usize = switch (tier) {
            .ci => .{ 8, 2 },
            .release => .{ 14, 3 },
            else => .{ 19, 3 },
        };
        try std.testing.expect(heldAtOnce(tier, jobs, null) <= share[0]);
        try std.testing.expect(heldAtOnce(tier, jobs, .macos) <= share[1]);
        // Each suite job that runs `ci-test` or another replayed step (hardened-tsan) replays its
        // compile's runs, the Mac's too, with no build (Windows shard 2/3
        // compiled Zig's Maker for 107 s and met its watchdog), and each compile serving one
        // records them; the Linux legs' job replays each leg, whose compiles record under the
        // leg's place in the job (parley's nightly built three of its leg's binaries
        // again, 9 of its 20 minutes).
        var replays: usize = 0;
        var tsan_replayed = false;
        var legs_replayed: usize = 0;
        for (jobs) |job| if (job.compiled != null and job.operation != .compile) {
            // A suite on a target the runner runs on an ABI not its own builds as before.
            const own_target = job.target != null and !std.mem.eql(u8, job.os, hosts[1]);
            const replayed = replayedStep(job.step) and replaysFolded(job.then) and !own_target;
            try std.testing.expectEqual(@as(?bool, if (replayed) true else null), job.replay);
            if (replayed) replays += 1;
            if (replayed and std.mem.eql(u8, job.step, "hardened-tsan")) tsan_replayed = true;
            var served: usize = 0;
            var suites: std.AutoHashMapUnmanaged(usize, void) = .empty;
            for (jobs) |other| if (other.operation == .compile and std.mem.startsWith(u8, other.compiled.?, job.compiled.?[0 .. job.compiled.?.len - 1])) {
                served += 1;
                if (replayed) try std.testing.expectEqual(@as(?bool, true), other.records);
                if (!replayed) try std.testing.expectEqual(@as(?usize, null), other.record_suite);
                try suites.put(a, other.record_suite orelse 0, {});
                // A leg's compile records under its place: its step and arguments are the leg's.
                if (other.record_suite) |suite| {
                    const leg = job.then.?[suite - 1];
                    try std.testing.expectEqualStrings(leg.step, other.step);
                    try std.testing.expect(std.mem.startsWith(u8, other.args, leg.args));
                }
            };
            try std.testing.expect(served > 0);
            if (replayed and job.then != null) {
                legs_replayed += 1;
                // Every suite of the job, its own and each leg, has its recording.
                try std.testing.expectEqual(job.then.?.len + 1, suites.count());
            }
        };
        if (tier != .ci) try std.testing.expect(legs_replayed > 0);
        try std.testing.expectEqual(tier == .nightly, tsan_replayed);
        // Every compile on its own system builds for its runner kind's CPU, the Mac's on Linux
        // for the Mac's target, a machine's for the machine's.
        for (jobs) |job| if (job.operation == .compile) {
            const cpu = if (job.target != null or job.machine != .none) "" else try a.print(" -Dcpu={s}", .{kindCpu(job.os)});
            if (cpu.len != 0) try std.testing.expect(std.mem.find(u8, job.args, cpu) != null);
            if (job.target != null) try std.testing.expect(std.mem.find(u8, job.args, " -Dcpu=") == null);
        };
        // The ci tier: Windows' two Debug shards, the Mac's two and Linux's one, every one
        // replaying, within the tier's eight jobs.
        if (tier == .ci) try std.testing.expectEqual(@as(usize, 5), replays);
        try std.testing.expect(std.mem.find(u8, try include(a, jobs), "\"replay\":true") != null);
    }
    // A package that builds a step before its tests replays none.
    const first = try parseJson(a, "{\"sdk_targets\":[],\"compile_timeout_minutes\":19,\"before_tests_step\":\"generate\",\"shards\":{\"windows\":3}}");
    for (try plan(a, first, .ci)) |job| {
        try std.testing.expectEqual(@as(?bool, null), job.replay);
        try std.testing.expectEqual(@as(?bool, null), job.records);
    }
}

test "every suite the release tier runs and the ci tier does not runs nightly too, as the release run would; its artifact checks, the cross job and the links, are the release tier's alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a, "{\"targets\":[\"x86_64-windows-gnu\",\"aarch64-macos\",\"powerpc64-linux-musl\"],\"policy\":\"family\",\"jobs\":[{\"name\":\"report formats\",\"step\":\"check-reports\",\"tiers\":[\"release\"]},{\"name\":\"sizes\",\"step\":\"check-sizes\"}]}");
    const ci = try plan(a, inputs, .ci);
    const release = try plan(a, inputs, .release);
    const nightly = try plan(a, inputs, .nightly);
    var artifacts: usize = 0;
    for (release) |job| {
        const in_ci = for (ci) |other| {
            if (std.mem.eql(u8, other.name, job.name) and std.mem.eql(u8, other.args, job.args)) break true;
        } else false;
        if (in_ci) continue;
        // A Linux release leg the nightly folded runs in its folded job.
        const in_nightly = for (nightly) |other| {
            if (std.mem.eql(u8, other.name, job.name) and std.mem.eql(u8, other.args, job.args) and std.mem.eql(u8, other.step, job.step)) break true;
            if (isLeg(job.name) and std.mem.startsWith(u8, other.name, release_legs_name)) break true;
        } else false;
        // The release's artifacts, which run nothing, are checked once, before every release.
        const artifact = job.operation == .link or job.operation == .objects;
        if (artifact) artifacts += 1;
        if (in_nightly == artifact) std.debug.print("the release tier's {s} {s} the nightly\n", .{ job.name, if (artifact) "runs in" else "runs in no job of" });
        try std.testing.expectEqual(!artifact, in_nightly);
    }
    // The cross job and a link of each system; the target no suite runs is linked within another
    // job, a step of its own.
    try std.testing.expectEqual(@as(usize, 3), artifacts);
    var linked: usize = 0;
    for (release) |job| for (job.then orelse &.{}) |folded| {
        linked += @intFromBool(std.mem.eql(u8, folded.step, "ci-link"));
    };
    try std.testing.expectEqual(@as(usize, 1), linked);
    // The release bar's source checks, the release suites and the package's job that names
    // release alone, among them; no cross job and no link.
    for ([_][]const u8{ "source checks", "test (ubuntu-latest, ReleaseSafe)", coverage_leg, "report formats" }) |name| {
        for (nightly) |job| {
            if (std.mem.eql(u8, job.name, name) or (isLeg(name) and std.mem.startsWith(u8, job.name, release_legs_name))) break;
        } else {
            std.debug.print("no nightly job {s}\n", .{name});
            return error.TestExpectedNightlyJob;
        }
    }
    for (nightly) |job| {
        try std.testing.expect(job.operation != .link and job.operation != .objects);
        for (job.then orelse &.{}) |folded| try std.testing.expect(!std.mem.eql(u8, folded.step, "ci-link"));
        // A job of the package's own that the ci tier runs stays out of the nightly.
        try std.testing.expect(!std.mem.eql(u8, job.name, "sizes"));
    }
}

test "nightly_suites moves a host's ci suite to the nightly tier, whole, and the nightly's caps still refuse it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "\"shards\":{\"windows\":{\"Debug\":2}},\"suite_args\":{\"ci\":[\"-Dquick=true\"]}";
    const plain = try parseJson(a, "{" ++ base ++ "}");
    const moved = try parseJson(a, "{" ++ base ++ ",\"nightly_suites\":[\"windows\"]}");
    const suite = struct {
        fn jobs(all: []const Job, prefix: []const u8) usize {
            var count: usize = 0;
            for (all) |job| count += @intFromBool(std.mem.startsWith(u8, job.name, prefix));
            return count;
        }
    }.jobs;
    const debug = "test (windows-latest, Debug) shard ";
    // The ci tier loses the suite's two shards and nothing else, the nightly gains them.
    const ci = try plan(a, moved, .ci);
    try std.testing.expectEqual(2, suite(try plan(a, plain, .ci), debug));
    try std.testing.expectEqual((try plan(a, plain, .ci)).len - 2, ci.len);
    for (ci) |job| try std.testing.expect(!std.mem.startsWith(u8, job.os, "windows-"));
    const nightly = try plan(a, moved, .nightly);
    try std.testing.expectEqual(0, suite(try plan(a, plain, .nightly), debug));
    try std.testing.expectEqual(2, suite(nightly, debug));
    try std.testing.expectEqual((try plan(a, plain, .nightly)).len + 2, nightly.len);
    // It runs there in the nightly's minutes, with the nightly's `suite_args`, not ci's.
    for (nightly) |job| if (std.mem.startsWith(u8, job.name, debug)) {
        try std.testing.expectEqualStrings("windows-latest", job.os);
        try std.testing.expectEqual(jobMinutes(.nightly), job.job_timeout);
        try std.testing.expect(std.mem.find(u8, job.args, "-Doptimize=debug") != null);
        try std.testing.expect(std.mem.find(u8, job.args, "-Dquick") == null);
    };
    // The release tier runs no Debug suite on that host either way.
    try std.testing.expectEqualStrings(try include(a, try plan(a, plain, .release)), try include(a, try plan(a, moved, .release)));
    // What the nightly is given holds with the suite in it: three macOS jobs, ReleaseSafe's shards and Debug's.
    _ = try plan(a, try allowed(a, try parseJson(a, "{\"shards\":{\"macos\":{\"ReleaseSafe\":2}},\"nightly_suites\":[\"macos\"]}"), .nightly, 19, 3), .nightly);
    try std.testing.expectError(error.TooManyJobs, plan(a, try allowed(a, try parseJson(a, "{\"shards\":{\"macos\":2},\"nightly_suites\":[\"macos\"]}"), .nightly, 19, 3), .nightly));
    try std.testing.expect(std.mem.find(u8, problem, "the nightly tier asks for 4 macOS jobs at once, more than the 3") != null);
    // Linux's suite is what a landing always runs; any other value is refused by name.
    try std.testing.expectError(error.InvalidNightlySuites, plan(a, try parseJson(a, "{\"nightly_suites\":[\"linux\"]}"), .ci));
    try std.testing.expect(std.mem.find(u8, problem, "`linux` stays in the ci tier") != null);
    try std.testing.expectError(error.InvalidNightlySuites, plan(a, try parseJson(a, "{\"nightly_suites\":[\"windows_arm\"]}"), .ci));
    try std.testing.expect(std.mem.find(u8, problem, "`windows_arm` is no host it moves") != null);
    for ([_][]const u8{ "\"windows\"", "[1]" }) |value| {
        try std.testing.expectError(error.InvalidNightlySuites, plan(a, try parseJson(a, try a.print("{{\"nightly_suites\":{s}}}", .{value})), .nightly));
    }
}

test "a tier that compiles apart runs its checks beside its compiles and its artifact checks beside its suites, once those have ended: relic's release has room for a third Windows shard in its fourteen runners, and none were the checks counted beside both" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // relic's release as its sizing asks: its compiles split in two on the Mac,
    // Linux's ReleaseFast and Windows' ReleaseSafe, and its cross job in two shards, beside its
    // three links (the Mac's in one job, as it declares) and its options job.
    const inputs = try parseJson(a,
        \\{"compile_step":"check","targets":["x86_64-linux-gnu","aarch64-linux-gnu","x86_64-linux-musl","x86_64-windows-gnu","aarch64-windows-gnu","x86_64-macos","aarch64-macos"],
        \\"setup_step":"ci-setup","hardened":true,"sdk_targets":[],"compile_timeout_minutes":19,"legs_seconds":{"ReleaseSafe":60,"ReleaseFast":60,"hardened":60,"coverage":60},"links_in_one_job":["macos"],
        \\"options_seconds":{"x=true":60},
        \\"shards":{"linux":1,"macos":2,"windows":3,"linux_arm":1,"windows_arm":1,"tsan":1,"cross":2},
        \\"compile_jobs":{"macos":{"ReleaseSafe":2},"linux":{"ReleaseFast":2},"windows":{"ReleaseSafe":2}}}
    );
    const jobs = plan(a, inputs, .release) catch |err| {
        std.debug.print("{s}\n", .{problem});
        return err;
    };
    var checks: usize = 0;
    var compiles: usize = 0;
    var artifacts: usize = 0;
    var suites: usize = 0;
    for (jobs) |job| {
        if (job.operation == .compile) {
            compiles += 1;
        } else if (gateCheck(job)) {
            checks += 1;
        } else if (artifactCheck(job)) {
            artifacts += 1;
        } else {
            try std.testing.expect(job.compiled != null);
            suites += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 3), checks);
    try std.testing.expect(artifacts > 0 and compiles > 0);
    // The checks counted beside both phases: past the fourteen.
    try std.testing.expect(checks + @max(compiles, artifacts + suites) > 14);
    // The suites waiting for them: within it, and the plan says so.
    try std.testing.expectEqual(@max(checks + compiles, artifacts + suites), heldAtOnce(.release, jobs, null));
    _ = try plan(a, try allowed(a, inputs, .release, 14, 3), .release);
    const parts = try split(a, .release, jobs);
    // Nothing of such a tier is left in the gate's phase.
    try std.testing.expectEqual(@as(usize, 0), parts.gate.len);
    try std.testing.expectEqual(checks + compiles, parts.compile.len);
    // A landing's tier keeps its checks beside both, as its suites wait for none.
    const landing = try split(a, .ci, try plan(a, inputs, .ci));
    try std.testing.expect(landing.gate.len > 0 and landing.compile.len > 0);
    for (landing.compile) |job| try std.testing.expect(job.operation == .compile);
    var late: usize = 0;
    for (parts.compiled) |job| if (artifactCheck(job)) {
        late += 1;
    };
    try std.testing.expectEqual(artifacts, late);
    // A tier that compiles nothing apart runs its artifact checks in the gate's phase, as before,
    // each held beside the rest.
    const whole = try plan(a, try parseJson(a,
        \\{"targets":["x86_64-linux-gnu","x86_64-windows-gnu","aarch64-macos"],"shards":{"cross":2}}
    ), .release);
    const unsplit = try split(a, .release, whole);
    try std.testing.expectEqual(@as(usize, 0), unsplit.compile.len + unsplit.compiled.len);
    var checked: usize = 0;
    for (unsplit.gate) |job| if (artifactCheck(job)) {
        checked += 1;
    };
    try std.testing.expect(checked > 0);
    try std.testing.expectEqual(whole.len, heldAtOnce(.release, whole, null));
}

/// `inputs`, its `tier` given `jobs` runners at once, `macos` of them Macs (`at_most`).
fn allowed(a: std.mem.Allocator, inputs: Inputs, tier: Tier, jobs: usize, macos: usize) !Inputs {
    var bound = inputs;
    bound.config = try src.with(a, inputs.config, at_most_key, try src.parseValue(a, try a.print("{{\"{t}\":{{\"jobs\":{d},\"macos\":{d}}}}}", .{ tier, jobs, macos })));
    return bound;
}

test "a tier is held to the runners at_most gives it, its macOS jobs too, refused by name; given none, no plan is refused for its size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    problem = "";
    const Case = struct { tier: Tier, jobs: usize, macos: usize, fits: []const u8, past: []const u8, said: []const u8 };
    for ([_]Case{
        // The ci tier: the source checks, the snippets, macOS, Windows and Linux's shards.
        .{ .tier = .ci, .jobs = 8, .macos = 2, .fits = "{\"shards\":{\"linux\":4}}", .past = "{\"shards\":{\"linux\":5}}", .said = "the ci tier asks for 9 jobs at once (ubuntu-latest 7, macos-latest 1, windows-latest 1), more than the 8 `at_most` gives it" },
        .{ .tier = .ci, .jobs = 8, .macos = 2, .fits = "{\"shards\":{\"macos\":2}}", .past = "{\"shards\":{\"macos\":3}}", .said = "the ci tier asks for 3 macOS jobs at once, more than the 2 `at_most` gives it" },
        // The release tier: Linux's Debug, ReleaseSafe and ReleaseFast each take its shards;
        // macOS runs its ReleaseSafe suite once, in place of the ci tier's Debug one.
        .{ .tier = .release, .jobs = 14, .macos = 3, .fits = "{\"shards\":{\"linux\":3}}", .past = "{\"shards\":{\"linux\":4}}", .said = "raise `at_most.release.jobs`" },
        .{ .tier = .release, .jobs = 14, .macos = 3, .fits = "{\"shards\":{\"macos\":3}}", .past = "{\"shards\":{\"macos\":4}}", .said = "raise `at_most.release.macos`" },
        // The nightly tier: the release tier's own jobs (the release bar's source checks, and
        // Linux's legs in two jobs of two) take three of its runners, the source checks' theirs
        // before the machine's shards take it.
        .{ .tier = .nightly, .jobs = 19, .macos = 3, .fits = "{\"shards\":{\"riscv64\":12}}", .past = "{\"shards\":{\"riscv64\":13}}", .said = ", or let jobs share a runner: the Linux legs by the seconds `preflight measured` records of them (`legs_seconds`), or a system's links by `links_in_one_job`" },
        .{ .tier = .nightly, .jobs = 19, .macos = 3, .fits = "{\"shards\":{\"macos\":3}}", .past = "{\"shards\":{\"macos\":4}}", .said = "the nightly tier asks for 4 macOS jobs at once, more than the 3 `at_most` gives it" },
        // A compile apart holds a runner as every job, its wave counted before its shards': with
        // its legs in one job, as such a package declares, the riscv64 machine's 13 shards fit
        // with their compile and the source checks before them, and 14 are refused by name.
        .{ .tier = .nightly, .jobs = 19, .macos = 3, .fits = "{\"sdk_targets\":[],\"compile_timeout_minutes\":19,\"legs_seconds\":{\"ReleaseSafe\":60,\"ReleaseFast\":60,\"hardened\":60,\"coverage\":60},\"shards\":{\"riscv64\":13}}", .past = "{\"sdk_targets\":[],\"compile_timeout_minutes\":19,\"legs_seconds\":{\"ReleaseSafe\":60,\"ReleaseFast\":60,\"hardened\":60,\"coverage\":60},\"shards\":{\"riscv64\":14}}", .said = "the nightly tier asks for " },
    }) |case| {
        errdefer std.debug.print("{t}, {s}: {s}\n", .{ case.tier, case.past, problem });
        const fitting = try allowed(a, try parseJson(a, case.fits), case.tier, case.jobs, case.macos);
        const jobs = try plan(a, fitting, case.tier);
        try std.testing.expect(std.mem.find(u8, try report(a, fitting.config, case.tier, jobs), try a.print(" jobs at once of {d} (", .{case.jobs})) != null);
        const past = try parseJson(a, case.past);
        try std.testing.expectError(error.TooManyJobs, plan(a, try allowed(a, past, case.tier, case.jobs, case.macos), case.tier));
        try std.testing.expect(std.mem.find(u8, problem, case.said) != null);
        // With no number, or another tier's alone, it is planned.
        _ = try plan(a, past, case.tier);
        _ = try plan(a, try allowed(a, past, if (case.tier == .ci) .release else .ci, 1, 0), case.tier);
    }
    // Either number alone bounds, and one past every account's is a number as any other.
    var macs = try parseJson(a, "{\"shards\":{\"macos\":3},\"at_most\":{\"ci\":{\"macos\":2}}}");
    try std.testing.expectError(error.TooManyJobs, plan(a, macs, .ci));
    macs = try allowed(a, macs, .ci, 400, 3);
    _ = try plan(a, macs, .ci);
    // Anything else is refused by name, in whichever tier is planned.
    for ([_][]const u8{ "8", "[]", "{\"fuzz\":{\"jobs\":1}}", "{\"ci\":8}", "{\"ci\":{}}", "{\"ci\":{\"job\":8}}", "{\"ci\":{\"jobs\":0}}", "{\"ci\":{\"jobs\":-1}}", "{\"ci\":{\"macos\":\"2\"}}", "{\"nightly\":{\"jobs\":0}}" }) |value| {
        try std.testing.expectError(error.InvalidAtMost, plan(a, try parseJson(a, try a.print("{{\"at_most\":{s}}}", .{value})), .ci));
        try std.testing.expect(std.mem.startsWith(u8, problem, "at_most: `"));
    }
}

test "a host's suites run in the jobs `shards` gives it, and a floor or cap object is refused by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const jobs = try plan(a, try parseJson(a, "{\"shards\":{\"windows\":3}}"), .release);
    try std.testing.expectEqual(@as(usize, 0), jobsNamed(jobs, "test (windows-latest, Debug)"));
    try std.testing.expectEqual(@as(usize, 3), jobsNamed(jobs, "test (windows-latest, ReleaseSafe)"));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(jobs, "test (ubuntu-latest, Debug)"));
    for (jobs) |job| if (std.mem.eql(u8, baseName(job.name), "test (windows-latest, ReleaseSafe)")) {
        try std.testing.expectEqualStrings(job.name, try a.print("test (windows-latest, ReleaseSafe) shard {s}", .{job.shard}));
    };
    problem = "";
    try std.testing.expectError(error.InvalidShardCount, plan(a, try parseJson(a, "{\"shards\":{\"windows\":{\"max\":4}}}"), .ci));
    try std.testing.expect(std.mem.find(u8, problem, "shards.windows: `max` is no mode") != null);
    for ([_][]const u8{ "{\"shards\":{\"windows\":0}}", "{\"shards\":{\"plan9\":2}}", "{\"shards\":2}", "{\"shards\":{\"windows\":{\"Debug\":0}}}" }) |text| {
        try std.testing.expectError(error.InvalidShardCount, plan(a, try parseJson(a, text), .ci));
    }
}

test "a host's shards are counted by mode where the package names one: its slow Debug suite in more jobs, the other modes in theirs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // warp's Windows Debug suite (411 s against ReleaseSafe's 188) outran a cold ci job; two
    // jobs for every mode put its nightly past its 19 jobs.
    const inputs = try parseJson(a, "{\"shards\":{\"windows\":{\"Debug\":2},\"macos\":{\"Debug\":2,\"ReleaseSafe\":1}}}");
    const ci = try plan(a, inputs, .ci);
    try std.testing.expectEqual(@as(usize, 2), jobsNamed(ci, "test (windows-latest, Debug)"));
    try std.testing.expectEqual(@as(usize, 2), jobsNamed(ci, "test (macos-latest, Debug)"));
    for ([_]Tier{ .release, .nightly }) |tier| {
        const jobs = try plan(a, inputs, tier);
        try std.testing.expectEqual(@as(usize, 1), jobsNamed(jobs, "test (windows-latest, ReleaseSafe)"));
        try std.testing.expectEqual(@as(usize, 1), jobsNamed(jobs, "test (macos-latest, ReleaseSafe)"));
    }
    // The plain number still counts every mode's jobs.
    try std.testing.expectEqual(@as(usize, 2), jobsNamed(try plan(a, try parseJson(a, "{\"shards\":{\"windows\":2}}"), .nightly), "test (windows-latest, ReleaseSafe)"));
    // The cross job's builds have no one mode: its count is a number.
    problem = "";
    try std.testing.expectError(error.InvalidShardCount, plan(a, try parseJson(a, "{\"targets\":[\"x86_64-macos\"],\"shards\":{\"cross\":{\"Debug\":2}}}"), .release));
    try std.testing.expect(std.mem.find(u8, problem, "shards.cross: a number of jobs; its builds have no one mode") != null);
}
test "the cross bundle retains every target, CPU and caller compile step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a,
        \\{"compile_step":"install","targets":["x86_64-macos",{"target":"aarch64-linux-gnu","cpu":"cortex_a72"}]}
    );
    var bundles: usize = 0;
    for (try plan(a, inputs, .release)) |job| if (std.mem.eql(u8, job.step, "preflight-cross-release")) {
        bundles += 1;
        try std.testing.expectEqualStrings("x86_64-macos aarch64-linux-gnu", job.targets);
    };
    try std.testing.expectEqual(@as(usize, 1), bundles);
    const targets = try src.items(src.get(inputs.config, "targets"));
    const first = try crossArgs(a, inputs.config, targets[0], "ci-check", "debug");
    const second = try crossArgs(a, inputs.config, targets[1], "ci-check", "small");
    try std.testing.expectEqualStrings("ci-check", first[0]);
    try std.testing.expectEqualStrings("-Dtarget=x86_64-macos", first[2]);
    try std.testing.expectEqualStrings("ci-check", second[0]);
    try std.testing.expectEqualStrings("-Dtarget=aarch64-linux-gnu", second[2]);
    try std.testing.expectEqualStrings("-Dcpu=cortex_a72", second[3]);
    try std.testing.expectError(error.InvalidCrossTarget, crossArgs(a, inputs.config, .null_value, "ci-check", "debug"));
}

test "each entry of one triple is a target of its own: checked, linked and run with its own CPU and arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a,
        \\{"sdk_targets":[],"targets":[
        \\"x86_64-linux-musl",{"target":"x86_64-linux-musl","cpu":"znver4","args":["-Dsimd=true"]},
        \\"x86_64-windows-gnu",{"target":"x86_64-windows-gnu","args":["-Dconsole=true"]},{"target":"x86_64-windows-gnu","cpu":"znver4"}]}
    );
    const targets = try src.items(src.get(inputs.config, "targets"));
    const compiled = try fastTargets(a, inputs.config);
    var cross: std.ArrayList([]const u8) = .empty;
    var linked: std.ArrayList([]const u8) = .empty;
    const release = try plan(a, inputs, .release);
    for (release) |job| {
        const into = switch (job.operation) {
            .objects => &cross,
            .link => &linked,
            else => continue,
        };
        // As main.zig's crossCompile and linkTargets take each target the job names.
        var labels = std.mem.tokenizeScalar(u8, job.targets, ' ');
        while (labels.next()) |label| {
            const target = (try labelledTarget(a, compiled, label)) orelse return error.TestExpectedTarget;
            try into.append(a, try std.mem.join(a, " ", try crossOptions(a, inputs.config, target)));
        }
    }
    try std.testing.expectEqual(targets.len, cross.items.len);
    for (targets, cross.items) |target, options| try std.testing.expectEqualStrings(try std.mem.join(a, " ", try crossOptions(a, inputs.config, target)), options);
    try std.testing.expectEqual(@as(usize, 3), linked.items.len);
    for (targets[2..], linked.items) |target, options| try std.testing.expectEqualStrings(try std.mem.join(a, " ", try crossOptions(a, inputs.config, target)), options);
    // The first entry of a triple keeps its name, and no two jobs of a run share one.
    try std.testing.expectEqualStrings("x86_64-linux-musl", try targetLabel(a, targets, 0));
    try std.testing.expectEqualStrings("x86_64-linux-musl#2", try targetLabel(a, targets, 1));
    try std.testing.expectEqualStrings("x86_64-windows-gnu#3", try targetLabel(a, targets, 4));
    try std.testing.expect(try labelledTarget(a, targets, "x86_64-linux-musl#3") == null);
    const nightly = try plan(a, inputs, .nightly);
    for ([_][]const Job{ release, nightly }) |jobs| for (jobs, 0..) |job, i| for (jobs[i + 1 ..]) |other| {
        try std.testing.expect(!std.mem.eql(u8, job.name, other.name));
    };
    // A CPU some runners of the kind lack is linked and checked, never run; the triple alone runs.
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(nightly, "test (x86_64-linux-musl on ubuntu-latest, Debug)"));
    for (nightly) |job| try std.testing.expect(std.mem.find(u8, job.args, "-Dcpu=znver4") == null);
}

test "a target's suite runs for the CPU its entry names where every runner of the kind has it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { target: []const u8, cpu: []const u8, runs: bool };
    for ([_]Case{
        .{ .target = "x86_64-linux-musl", .cpu = "baseline", .runs = true },
        .{ .target = "x86_64-linux-musl", .cpu = "x86_64_v2", .runs = true },
        .{ .target = "x86_64-linux-musl", .cpu = "x86_64_v3", .runs = true },
        .{ .target = "x86_64-linux-musl", .cpu = "x86_64_v4", .runs = false },
        .{ .target = "x86_64-windows-msvc", .cpu = "znver4", .runs = false },
        .{ .target = "aarch64-linux-musl", .cpu = "baseline", .runs = true },
        .{ .target = "aarch64-linux-musl", .cpu = "neoverse_n2", .runs = false },
    }) |case| {
        const inputs = try parseJson(a, try a.print("{{\"targets\":[{{\"target\":\"{s}\",\"cpu\":\"{s}\"}}]}}", .{ case.target, case.cpu }));
        var suites: usize = 0;
        for (try plan(a, inputs, .nightly)) |job| suites += @intFromBool(std.mem.eql(u8, job.step, "ci-test") and std.mem.find(u8, job.args, try a.print("-Dcpu={s}", .{case.cpu})) != null and job.target != null);
        std.testing.expectEqual(@as(usize, @intFromBool(case.runs)), @min(suites, 1)) catch |err| {
            std.debug.print("{s} for {s}\n", .{ case.target, case.cpu });
            return err;
        };
    }
}

test "a cross-compile job names the configured targets and the macOS and Windows ones, each with its own arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a,
        \\{"compile_step":"install","targets":[{"target":"aarch64-linux-gnu","cpu":"cortex_a72"}]}
    );
    const targets = try fastTargets(a, inputs.config);
    try std.testing.expectEqual(@as(usize, 3), targets.len);
    const args = try crossArgs(a, inputs.config, targets[0], "ci-check", "debug");
    try std.testing.expectEqualStrings("ci-check", args[0]);
    try std.testing.expectEqualStrings("-Dcpu=cortex_a72", args[3]);
    try std.testing.expectEqualStrings("-Doptimize=debug", args[4]);
    const small = try crossArgs(a, inputs.config, targets[0], "ci-check", "small");
    try std.testing.expectEqualStrings("-Doptimize=small", small[4]);
}

test "the release tier's one cross job checks every target and builds one per CPU no suite of the tier builds; the ci tier none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var jobs: std.ArrayList(Job) = .empty;
    // warp's targets.
    const triples = "[\"x86_64-linux-gnu\",\"aarch64-linux-gnu\",\"x86_64-linux-musl\",\"x86_64-windows-gnu\",\"aarch64-windows-gnu\",\"x86_64-macos\",\"aarch64-macos\",\"x86_64-freebsd\",\"powerpc64-linux-musl\",{\"target\":\"riscv64-linux-musl\",\"cpu\":\"baseline_rv64\"},\"powerpc64-linux-gnu\"]";
    const inputs = try parseJson(a, "{\"targets\":" ++ triples ++ "}");
    // The ci tier: none.
    try crossJobs(a, inputs, &jobs, .ci);
    try std.testing.expectEqual(@as(usize, 0), jobs.items.len);
    // The release tier, its suites planned on Linux, macOS and Windows (x86_64 and aarch64):
    // every target checked, and one target of each other CPU built, the first configured.
    for (hosts, host_names) |host, host_name| try hostJobs(a, inputs, &jobs, .release, host, host_name, &.{suiteMode(host, .release)});
    const suites = jobs.items.len;
    try crossJobs(a, inputs, &jobs, .release);
    try std.testing.expectEqual(suites + 1, jobs.items.len);
    const cross = jobs.items[suites];
    try std.testing.expectEqualStrings("Cross compile", cross.name);
    try std.testing.expectEqualStrings("preflight-cross-release", cross.step);
    try std.testing.expectEqualStrings(hosts[0], cross.os);
    try std.testing.expectEqual(jobMinutes(.release), cross.job_timeout);
    try std.testing.expectEqualStrings("x86_64-linux-gnu aarch64-linux-gnu x86_64-linux-musl x86_64-windows-gnu aarch64-windows-gnu x86_64-macos aarch64-macos x86_64-freebsd powerpc64-linux-musl riscv64-linux-musl powerpc64-linux-gnu", cross.targets);
    try std.testing.expectEqualStrings("powerpc64-linux-musl riscv64-linux-musl", cross.built.?);
    // With no suite planned, each CPU's first target is built.
    var bare: std.ArrayList(Job) = .empty;
    try crossJobs(a, inputs, &bare, .release);
    try std.testing.expectEqualStrings("x86_64-linux-gnu aarch64-linux-gnu powerpc64-linux-musl riscv64-linux-musl", bare.items[0].built.?);
    // A job of the package's own, or one with a target of its own, is no suite of the runner's.
    bare.clearRetainingCapacity();
    try bare.append(a, .{ .os = hosts[0], .name = "own", .declared = true });
    try bare.append(a, .{ .os = hosts[0], .name = "musl", .args = "-Doptimize=debug -Dtarget=x86_64-linux-musl" });
    const linux = try parseJson(a, "{\"targets\":[\"x86_64-linux-gnu\"]}");
    try crossJobs(a, linux, &bare, .release);
    try std.testing.expectEqualStrings("x86_64-linux-gnu", bare.items[2].targets);
    try std.testing.expectEqualStrings("x86_64-linux-gnu", bare.items[2].built.?);
    // Every CPU a suite's: every target checked, none built; no target, no job.
    jobs.clearRetainingCapacity();
    for (hosts, host_names) |host, host_name| try hostJobs(a, inputs, &jobs, .release, host, host_name, &.{suiteMode(host, .release)});
    const native_only = try parseJson(a, "{\"targets\":[\"x86_64-linux-gnu\",\"aarch64-macos\",\"x86_64-windows-gnu\"]}");
    try crossJobs(a, native_only, &jobs, .release);
    try std.testing.expectEqualStrings("x86_64-linux-gnu aarch64-macos x86_64-windows-gnu", jobs.items[suites].targets);
    try std.testing.expect(jobs.items[suites].built == null);
    for (jobs.items[suites..]) |*job| job.zig = "0.17.0";
    try std.testing.expect(std.mem.find(u8, try include(a, jobs.items[suites..]), "\"built\"") == null);
    try crossJobs(a, try parseJson(a, "{\"targets\":[]}"), &jobs, .release);
    try std.testing.expectEqual(suites + 1, jobs.items.len);
    // `cross_jobs` is no key: refused by name, as any key the file does not hold.
    try std.testing.expectError(error.UnknownWorkflowOption, validate(a, try parseJson(a, "{\"cross_jobs\":2,\"targets\":[\"aarch64-linux-gnu\"]}")));
    try std.testing.expect(std.mem.find(u8, problem, "`cross_jobs`") != null);
}

test "shards.cross deals the cross job's targets into that many jobs, each target's builds in one, by what they weigh" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // warp's nine targets, powerpc64-linux-musl built to objects: dealt by their count of
    // builds, its job took four more targets and outran its minutes.
    const triples = "[\"x86_64-linux-gnu\",\"aarch64-linux-gnu\",\"x86_64-linux-musl\",\"x86_64-windows-gnu\",\"aarch64-windows-gnu\",\"x86_64-macos\",\"aarch64-macos\",\"x86_64-freebsd\",\"powerpc64-linux-musl\"]";
    // The cross job is the release tier's alone: the nightly has none, sharded or not.
    for ([_][]const u8{ "", ",\"shards\":{\"cross\":2}" }) |more| {
        for (try plan(a, try parseJson(a, try std.mem.concat(a, u8, &.{ "{\"targets\":", triples, more, "}" })), .nightly)) |job| {
            try std.testing.expect(job.operation != .objects);
        }
    }
    for ([_]Tier{.release}) |tier| {
        // The tier's one job, unsharded.
        const one = try plan(a, try parseJson(a, "{\"targets\":" ++ triples ++ "}"), tier);
        const whole = for (one) |job| {
            if (job.operation == .objects) break job;
        } else return error.TestExpectedCrossJob;
        try std.testing.expectEqualStrings("Cross compile", whole.name);
        // Objects only for the CPU no suite builds.
        try std.testing.expectEqualStrings("powerpc64-linux-musl", whole.built.?);
        const jobs = try plan(a, try parseJson(a, "{\"targets\":" ++ triples ++ ",\"shards\":{\"cross\":2}}"), tier);
        var names: std.ArrayList([]const u8) = .empty;
        var built: std.ArrayList([]const u8) = .empty;
        var weights: [2]usize = .{ 0, 0 };
        var shards: [2]Job = undefined;
        var shard: usize = 0;
        for (jobs) |job| if (job.operation == .objects) {
            try std.testing.expectEqualStrings(try a.print("Cross compile shard {d}/2", .{shard + 1}), job.name);
            try std.testing.expectEqualStrings("preflight-cross-release", job.step);
            var each = std.mem.tokenizeScalar(u8, job.targets, ' ');
            while (each.next()) |name| {
                try names.append(a, name);
                weights[shard] += crossWeight(false);
            }
            if (job.built) |objects| {
                var it = std.mem.tokenizeScalar(u8, objects, ' ');
                while (it.next()) |name| {
                    // A target built is one its job checks.
                    try std.testing.expect(std.mem.find(u8, job.targets, name) != null);
                    try built.append(a, name);
                    weights[shard] += cross_object_weight;
                }
            }
            shards[shard] = job;
            shard += 1;
        };
        try std.testing.expectEqual(@as(usize, 2), shard);
        // Every target in one job, once; the objects the one job built, built still.
        try std.testing.expectEqual(@as(usize, 9), names.items.len);
        for (names.items, 0..) |name, i| {
            try std.testing.expect(std.mem.find(u8, whole.targets, name) != null);
            for (names.items[i + 1 ..]) |other| try std.testing.expect(!std.mem.eql(u8, name, other));
        }
        for (built.items) |name| try std.testing.expect(std.mem.find(u8, whole.built.?, name) != null);
        try std.testing.expectEqual(std.mem.count(u8, whole.built.?, " ") + 1, built.items.len);
        // The heaviest target first, then each to the lighter job: the build to objects and
        // three targets in one (12 checks' weight), the other five in the other (10).
        try std.testing.expectEqualStrings("x86_64-windows-gnu x86_64-macos x86_64-freebsd powerpc64-linux-musl", shards[0].targets);
        try std.testing.expectEqualStrings("powerpc64-linux-musl", shards[0].built.?);
        try std.testing.expectEqualStrings("x86_64-linux-gnu aarch64-linux-gnu x86_64-linux-musl aarch64-windows-gnu aarch64-macos", shards[1].targets);
        try std.testing.expect(shards[1].built == null);
        try std.testing.expectEqual([2]usize{ 12, 10 }, weights);
    }
    // A job takes a target whole: no more jobs than targets.
    problem = "";
    try std.testing.expectError(error.InvalidShardCount, plan(a, try parseJson(a, "{\"targets\":[\"x86_64-freebsd\"],\"shards\":{\"cross\":2}}"), .release));
    try std.testing.expect(std.mem.find(u8, problem, "shards.cross: 2 jobs for 1 targets") != null);
    try std.testing.expectError(error.InvalidShardCount, plan(a, try parseJson(a, "{\"targets\":[\"x86_64-freebsd\"],\"shards\":{\"cross\":0}}"), .release));
}

test "a developer's check compiles to objects the first target of each CPU its own tests leave out, and analyzes the others" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try src.parseValue(a,
        \\{"targets": ["x86_64-linux-gnu", {"target": "aarch64-linux-gnu", "cpu": "baseline"}, "x86_64-macos", "riscv64-linux-musl", "aarch64-macos", "riscv64-freebsd"]}
    );
    const targets = try fastTargets(a, config);
    try std.testing.expectEqualSlices(bool, &.{ true, false, false, true, false, false, false }, try deskObjects(a, targets, .aarch64));
    try std.testing.expectEqualSlices(bool, &.{ false, true, false, true, false, false, false }, try deskObjects(a, targets, .x86_64));
    try std.testing.expectEqualSlices(bool, &.{}, try deskObjects(a, &.{}, .x86_64));
}

test "the cross job shares its runner's cores and memory among its builds: never more at once than the cores, the memory's compiles or the builds, and their jobs never past either" {
    const gib: u64 = 1 << 30;
    // GitHub's 4 cores and 16 GB (15.6 GiB of it the system's to give).
    try std.testing.expectEqual(@as(u32, 4), crossShares(4, 15 * gib + gib / 2, 12).at_once);
    try std.testing.expectEqual(@as(u32, 1), crossShares(4, 15 * gib + gib / 2, 12).jobs);
    try std.testing.expectEqual(@as(u32, 2), crossShares(4, null, 2).at_once);
    try std.testing.expectEqual(@as(u32, 2), crossShares(4, null, 2).jobs);
    try std.testing.expectEqual(@as(u32, 1), crossShares(1, null, 10).at_once);
    // 8 GiB holds two compiles: two builds at -j1, or one at -j2, on 4 cores.
    try std.testing.expectEqual(@as(u32, 2), crossShares(4, 8 * gib, 12).at_once);
    try std.testing.expectEqual(@as(u32, 1), crossShares(4, 8 * gib, 12).jobs);
    try std.testing.expectEqual(@as(u32, 2), crossShares(4, 8 * gib, 1).jobs);
    // Memory for no compile still runs one.
    try std.testing.expectEqual(@as(u32, 1), crossShares(4, gib, 12).at_once);
    for (1..65) |c| for (0..101) |builds| for ([_]?u64{ null, 0, gib, 3 * gib, 8 * gib, 16 * gib, 64 * gib, std.math.maxInt(u64) }) |memory| {
        const cores: u32 = @intCast(c);
        const compiles: u32 = @max(1, @min(cores, if (memory) |m| std.math.cast(u32, m / cross_compile_memory) orelse cores else cores));
        const shares = crossShares(cores, memory, builds);
        try std.testing.expect(shares.at_once >= 1 and shares.jobs >= 1);
        try std.testing.expect(shares.at_once <= @max(builds, 1));
        try std.testing.expect(shares.at_once * shares.jobs <= compiles);
        // The compiles go unused only where the builds are fewer, or do not divide them.
        try std.testing.expect(shares.at_once == compiles or shares.at_once == builds or builds == 0);
    };
}

test "the cross job's builds to objects take the cores its checks leave them: more beside few checks, one job beside many, and none past the runner's" {
    for ([_]struct { compiles: u32, objects: usize, checks: usize, object: u32, check: u32 }{
        // One target, and three, beside the CPU's own; then a package's whole list.
        .{ .compiles = 4, .objects = 1, .checks = 2, .object = 3, .check = 1 },
        .{ .compiles = 4, .objects = 1, .checks = 6, .object = 2, .check = 1 },
        .{ .compiles = 4, .objects = 1, .checks = 16, .object = 1, .check = 1 },
        .{ .compiles = 4, .objects = 2, .checks = 4, .object = 1, .check = 1 },
        .{ .compiles = 4, .objects = 0, .checks = 2, .object = 2, .check = 2 },
        .{ .compiles = 4, .objects = 0, .checks = 12, .object = 1, .check = 1 },
        .{ .compiles = 1, .objects = 1, .checks = 2, .object = 1, .check = 1 },
    }) |case| {
        const jobs = crossDeal(case.compiles, case.objects, case.checks);
        try std.testing.expectEqual(case.object, jobs.object);
        try std.testing.expectEqual(case.check, jobs.check);
    }
    for (1..65) |compiles| for (0..8) |objects| for (0..60) |checks| {
        const jobs = crossDeal(@intCast(compiles), objects, checks);
        try std.testing.expect(jobs.object >= 1 and jobs.object <= compiles and jobs.check >= 1 and jobs.check <= compiles);
        // A check always runs beside one build to objects, where the runner holds two compiles.
        if (objects != 0 and checks != 0 and compiles > 1) try std.testing.expect(jobs.object < compiles);
    };
}

test "a cross compile's build runs with the jobs it is given, its share or the build's, and with Zig's default without" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a, "{\"targets\":[\"aarch64-linux-gnu\"]}");
    const target = (try src.items(src.get(inputs.config, "targets")))[0];
    const words = try crossArgs(a, inputs.config, target, "ci-check", "debug");
    var c: src.Context = .{ .a = a, .io = std.testing.io };
    for (try c.buildOf(words)) |arg| try std.testing.expect(!std.mem.startsWith(u8, arg, "-j"));
    c.jobs = 3;
    for ([_]struct { []const []const u8, []const u8 }{ .{ try c.buildOf(words), "-j3" }, .{ try c.buildWith(1, words), "-j1" } }) |held| {
        try std.testing.expectEqualStrings("build", held[0][1]);
        try std.testing.expectEqualStrings(held[1], held[0][held[0].len - 1]);
    }
}

test "a configured target a runner executes, on an ABI not its own, runs its Debug suite there in the nightly tier" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a,
        \\{"shards":{"windows":2},"build_args":["-Dfeature=true"],"targets":[
        \\"x86_64-windows-msvc",{"target":"aarch64-windows-msvc","args":["-Dsdk=true"]},"x86_64-linux-musl",
        \\"x86_64-windows-gnu","x86_64-windows",{"target":"aarch64-linux-gnu","cpu":"cortex_a72"},"aarch64-macos","x86_64-macos","riscv64-linux-musl"],
        \\"links_in_one_job":["macos","windows"]}
    );
    var planned: std.ArrayList(Job) = .empty;
    try ownTargetJobs(a, inputs, &planned, .nightly);
    const jobs = planned.items;
    var suites: std.ArrayList([]const u8) = .empty;
    for (jobs) |job| if (job.target) |target| {
        try suites.append(a, job.name);
        try std.testing.expectEqualStrings("ci-test", job.step);
        try std.testing.expect(job.setup);
        try std.testing.expect(std.mem.find(u8, job.args, try a.print("-Dtarget={s}", .{target})) != null);
        try std.testing.expect(std.mem.startsWith(u8, job.args, "-Doptimize=debug -Dci-lint=false"));
        try std.testing.expect(std.mem.find(u8, job.args, "-Dfeature=true") != null);
    };
    try std.testing.expectEqual(@as(usize, 2), jobsNamed(jobs, "test (x86_64-windows-msvc on windows-latest, Debug)"));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(jobs, "test (aarch64-windows-msvc on windows-11-arm, Debug)"));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(jobs, "test (x86_64-linux-musl on ubuntu-latest, Debug)"));
    for (jobs) |job| if (std.mem.eql(u8, baseName(job.name), "test (aarch64-windows-msvc on windows-11-arm, Debug)")) {
        try std.testing.expectEqualStrings(arm_hosts[1], job.os);
        try std.testing.expect(std.mem.endsWith(u8, job.args, "-Dsdk=true"));
    };
    // Only the nightly tier runs them, and a job that sets no target is written, and keyed, as before.
    for (try plan(a, inputs, .ci)) |job| try std.testing.expect(job.target == null);
    for (try plan(a, inputs, .release)) |job| try std.testing.expect(job.target == null);
    try std.testing.expect(std.mem.find(u8, try include(a, &.{.{ .os = hosts[0], .name = "x", .zig = "0.17.0" }}), "\"target\"") == null);
}

test "a target one system alone builds runs its suite there, Debug in the ci tier and ReleaseSafe in the nightly, and is checked there in the release tier, in no Linux job and in no job more" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const without = try parseJson(a, "{\"shards\":{\"windows\":{\"ReleaseSafe\":2}},\"build_args\":[\"-Dfeature=true\"],\"targets\":[\"x86_64-linux-gnu\",\"x86_64-windows-gnu\"]}");
    const inputs = try parseJson(a, "{\"shards\":{\"windows\":{\"ReleaseSafe\":2}},\"build_args\":[\"-Dfeature=true\"],\"targets\":[\"x86_64-linux-gnu\",\"x86_64-windows-gnu\",{\"target\":\"x86_64-windows-msvc\",\"built_on\":\"x86_64-windows\",\"args\":[\"-Dsdk=true\"]}]}");
    const flag = "-Dtarget=x86_64-windows-msvc";
    for ([_]Tier{ .ci, .release, .nightly }) |tier| {
        const jobs = try plan(a, inputs, tier);
        const suite: ?[]const u8 = switch (tier) {
            .ci => "test (x86_64-windows-msvc on windows-latest, Debug)",
            .nightly => "test (x86_64-windows-msvc on windows-latest, ReleaseSafe)",
            .release, .fuzz => null,
        };
        var suites: usize = 0;
        var steps: usize = 0;
        var links: usize = 0;
        for (jobs) |job| {
            errdefer std.debug.print("{t}: {s}: {s}\n", .{ tier, job.name, job.args });
            try std.testing.expect(std.mem.find(u8, job.targets, "msvc") == null);
            if (job.target) |target| {
                try std.testing.expectEqualStrings("x86_64-windows-msvc", target);
                try std.testing.expectEqualStrings(suite.?, baseName(job.name));
                try std.testing.expectEqualStrings("ci-test", job.step);
                try std.testing.expect(std.mem.endsWith(u8, job.args, flag ++ " -Dfeature=true -Dsdk=true"));
                suites += 1;
            }
            for (job.then orelse &.{}) |each| if (std.mem.find(u8, each.args, flag) != null) {
                if (tier == .ci) {
                    try std.testing.expectEqualStrings(suite.?, job.name);
                    try std.testing.expectEqualStrings("ci-link", each.step);
                    try std.testing.expectEqualStrings(job.args, each.args);
                    links += 1;
                    continue;
                }
                try std.testing.expectEqualStrings("test (windows-latest, ReleaseSafe) shard 1/2", job.name);
                try std.testing.expect(std.mem.find(u8, each.args, "-Dfeature=true -Dsdk=true") != null);
                try std.testing.expectEqualStrings(if (steps == 0) "ci-link" else "ci-check", each.step);
                steps += 1;
            };
            if (job.target != null or std.mem.find(u8, job.args, flag) != null) try std.testing.expectEqualStrings(hosts[2], job.os);
        }
        // The nightly's ReleaseSafe suite takes the runner's shards of that mode.
        try std.testing.expectEqual(@as(usize, switch (tier) {
            .ci => 1,
            .nightly => 2,
            .release, .fuzz => 0,
        }), suites);
        // The link, which the ci tier's Debug suite makes too, and the check in Debug and in ReleaseSmall.
        try std.testing.expectEqual(@as(usize, if (tier == .release) 3 else 0), steps);
        try std.testing.expectEqual(@as(usize, @intFromBool(tier == .ci)), links);
        try std.testing.expectEqual((try plan(a, without, tier)).len + suites, jobs.len);
    }
    // Where the runner's own Debug suite is the nightly's, so is the target's.
    const late = try parseJson(a, "{\"nightly_suites\":[\"windows\"],\"targets\":[{\"target\":\"x86_64-windows-msvc\",\"built_on\":\"x86_64-windows\"}]}");
    for (try plan(a, late, .ci)) |job| try std.testing.expect(job.target == null);
    var modes: usize = 0;
    for (try plan(a, late, .nightly)) |job| modes += @intFromBool(job.target != null);
    try std.testing.expectEqual(@as(usize, 2), modes);
    // A target its system builds and cannot run is checked and linked alone, on a runner with no
    // suite in the tier in a job of its own; with no other target, there is no cross job.
    for ([_]struct { target: []const u8, system: []const u8, job: []const u8 }{
        .{ .target = "aarch64-windows-msvc", .system = "x86_64-windows", .job = "test (windows-latest, ReleaseSafe)" },
        .{ .target = "x86_64-windows-msvc", .system = "aarch64-windows", .job = "check and link x86_64-windows-msvc" },
    }) |case| {
        const only = try parseJson(a, try a.print("{{\"targets\":[{{\"target\":\"{s}\",\"built_on\":\"{s}\"}}]}}", .{ case.target, case.system }));
        for ([_]Tier{ .ci, .nightly }) |tier| for (try plan(a, only, tier)) |job| try std.testing.expect(job.target == null);
        var found = false;
        for (try plan(a, only, .release)) |job| {
            try std.testing.expect(job.operation != .objects and job.operation != .link);
            if (!std.mem.eql(u8, job.name, case.job)) continue;
            found = true;
            const linked = if (std.mem.eql(u8, job.step, "ci-link")) job.args else job.then.?[0].args;
            try std.testing.expect(std.mem.find(u8, linked, try a.print("-Dtarget={s}", .{case.target})) != null);
        }
        try std.testing.expect(found);
    }
    // The entry a step builds for, by its options.
    try std.testing.expect(try soleTarget(a, inputs.config, "-Doptimize=debug " ++ flag) != null);
    try std.testing.expect(try soleTarget(a, inputs.config, "-Dtarget=x86_64-windows-gnu") == null);
    const twice = try parseJson(a, "{\"targets\":[\"x86_64-windows-msvc\",{\"target\":\"x86_64-windows-msvc\",\"built_on\":\"x86_64-windows\",\"args\":[\"-Dsdk=true\"]}]}");
    try std.testing.expect(try soleTarget(a, twice.config, "-Dci-lint=false " ++ flag) == null);
    try std.testing.expect(try soleTarget(a, twice.config, "-Dci-lint=false " ++ flag ++ " -Dsdk=true") != null);
    // On its runner's own ABI too, its suite is its own: no other job passes its options.
    for ([_][3][]const u8{
        .{ "x86_64-windows-gnu", "x86_64-windows", "windows-latest" },
        .{ "x86_64-linux", "x86_64-linux", "ubuntu-latest" },
        .{ "aarch64-macos", "aarch64-macos", "macos-latest" },
    }) |own| {
        const only = try parseJson(a, try a.print("{{\"targets\":[{{\"target\":\"{s}\",\"built_on\":\"{s}\",\"args\":[\"-Dsdk=true\"]}}]}}", .{ own[0], own[1] }));
        for ([_]struct { Tier, []const u8 }{ .{ .ci, "Debug" }, .{ .nightly, "ReleaseSafe" } }) |each| {
            const suite = try a.print("test ({s} on {s}, {s})", .{ own[0], own[2], each[1] });
            const jobs = try plan(a, only, each[0]);
            errdefer for (jobs) |job| std.debug.print("{s}\n", .{job.name});
            try std.testing.expectEqual(@as(usize, 1), jobsNamed(jobs, suite));
            for (jobs) |job| if (std.mem.eql(u8, job.name, suite)) try std.testing.expect(std.mem.endsWith(u8, job.args, " -Dsdk=true"));
        }
    }
    // One whose suite is the nightly's is linked in the release too, in a job of its own there.
    const arm = try plan(a, try parseJson(a, "{\"targets\":[{\"target\":\"aarch64-windows-msvc\",\"built_on\":\"aarch64-windows\"}]}"), .release);
    const check = for (arm) |job| {
        if (std.mem.eql(u8, job.name, "check and link aarch64-windows-msvc")) break job;
    } else return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ci-link", check.step);
    try std.testing.expectEqual(@as(usize, 2), check.then.?.len);
    // Refused by name: a system no hosted runner is, one the package leaves out, a key of no target.
    for ([_]struct { config: []const u8, said: []const u8 }{
        .{ .config = "{\"targets\":[{\"target\":\"x86_64-windows-msvc\",\"built_on\":\"windows\"}]}", .said = "targets: x86_64-windows-msvc: built_on names the one system that builds it, one of x86_64-linux, " },
        .{ .config = "{\"targets\":[{\"target\":\"x86_64-freebsd\",\"built_on\":\"x86_64-freebsd\"}]}", .said = "targets: x86_64-freebsd: built_on names the one system" },
        .{ .config = "{\"systems\":[\"x86_64-linux\"],\"targets\":[{\"target\":\"x86_64-windows-msvc\",\"built_on\":\"x86_64-windows\"}]}", .said = "targets: x86_64-windows-msvc: built_on names x86_64-windows, which `systems` leaves out" },
        .{ .config = "{\"targets\":[{\"target\":\"x86_64-windows-msvc\",\"builton\":\"x86_64-windows\"}]}", .said = "targets: x86_64-windows-msvc: `builton` is no key of a target" },
    }) |case| {
        problem = "";
        try std.testing.expectError(error.InvalidCrossTarget, plan(a, try parseJson(a, case.config), .ci));
        try std.testing.expect(std.mem.startsWith(u8, problem, case.said));
    }
}

test "owner SDK link jobs retain configured targets CPUs and feature arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a,
        \\{"build_args":["-Dfeature=true"],"targets":[{"target":"x86_64-macos","cpu":"baseline","args":["-Dtrust-store=true"]},"aarch64-macos","aarch64-windows-gnu","aarch64-linux-gnu"]}
    );
    const cross = try fastTargets(a, inputs.config);
    try std.testing.expectEqual(@as(usize, 5), cross.len);
    const argv = try crossArgs(a, inputs.config, cross[0], "ci-check", "debug");
    try std.testing.expectEqualStrings("ci-check", argv[0]);
    try std.testing.expectEqualStrings("-Dcpu=baseline", argv[3]);
    try std.testing.expectEqualStrings("-Dfeature=true", argv[4]);
    try std.testing.expectEqualStrings("-Dtrust-store=true", argv[5]);
    // One link job per target, as the plan has the runners for them; each link is configured for its target
    // (crossOptions, as main.zig's linkTargets builds it), its CPU and arguments with it.
    var linked: usize = 0;
    for (try plan(a, inputs, .release)) |job| if (std.mem.eql(u8, job.step, "preflight-link")) {
        linked += 1;
        try std.testing.expect(job.operation == .link);
        try std.testing.expect(job.setup);
        try std.testing.expect(!std.mem.eql(u8, job.os, hosts[0]));
        if (std.mem.eql(u8, job.os, hosts[1])) try std.testing.expect(std.mem.eql(u8, job.targets, "x86_64-macos") or std.mem.eql(u8, job.targets, "aarch64-macos"));
        if (std.mem.eql(u8, job.os, hosts[2])) try std.testing.expectEqualStrings("aarch64-windows-gnu", job.targets);
    };
    try std.testing.expectEqual(@as(usize, 3), linked);
    const options = try crossOptions(a, inputs.config, cross[0]);
    try std.testing.expectEqualStrings("-Dtarget=x86_64-macos", options[1]);
    try std.testing.expectEqualStrings("-Dcpu=baseline", options[2]);
    try std.testing.expectEqualStrings("-Dtrust-store=true", options[4]);
    try std.testing.expectError(error.InvalidBuildArgs, plan(a, try parseJson(a, "{\"build_args\":[\"-Dtarget=x86_64-macos\"]}"), .ci));
}

test "a tier's suite_args reach that tier's suite jobs alone, an unknown tier is refused, and none declared changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "\"build_args\":[\"-Dfeature=true\"],\"targets\":[\"x86_64-windows-msvc\",\"aarch64-macos\"],\"jobs\":[{\"name\":\"own\",\"step\":\"ci-test\",\"tiers\":[\"ci\",\"release\"]}]";
    const plain = try parseJson(a, "{" ++ base ++ "}");
    const quick = try parseJson(a, "{" ++ base ++ ",\"suite_args\":{\"ci\":[\"-Dref-formats=files\"]}}");
    // In ci, every suite job takes them after build_args; no other job does, a job of the
    // package's own that runs ci-test among them.
    var suites: usize = 0;
    for (try plan(a, quick, .ci)) |job| {
        const takes = std.mem.endsWith(u8, job.args, try a.print("-Dfeature=true -Dref-formats=files -Dcpu={s}", .{kindCpu(job.os)}));
        if (std.mem.eql(u8, job.step, "ci-test") and !job.declared) {
            suites += 1;
            try std.testing.expect(takes);
        } else try std.testing.expect(std.mem.find(u8, job.args, "-Dref-formats") == null);
    }
    try std.testing.expectEqual(@as(usize, 3), suites);
    // Release and nightly run the whole suite: their jobs are as with none declared, keys and all.
    for ([_]Tier{ .release, .nightly }) |tier| {
        try std.testing.expectEqualStrings(try include(a, try plan(a, plain, tier)), try include(a, try plan(a, quick, tier)));
    }
    // A suite job's arguments are in its record: ci's Debug job given them is a record of its
    // own, and release's, given none, is the one it was.
    const ci_debug = (try plan(a, quick, .ci))[2];
    const release_debug = (try plan(a, quick, .release))[2];
    try std.testing.expectEqualStrings("test (ubuntu-latest, Debug)", ci_debug.name);
    try std.testing.expectEqualStrings(ci_debug.name, release_debug.name);
    try std.testing.expect(!std.mem.eql(u8, ci_debug.cache_key, (try plan(a, plain, .ci))[2].cache_key));
    try std.testing.expectEqualStrings((try plan(a, plain, .release))[2].cache_key, release_debug.cache_key);
    // None declared, or none for a tier: every tier's matrix byte for byte as before.
    const empty = try parseJson(a, "{" ++ base ++ ",\"suite_args\":{}}");
    for ([_]Tier{ .ci, .release, .nightly, .fuzz }) |tier| {
        try std.testing.expectEqualStrings(try include(a, try plan(a, plain, tier)), try include(a, try plan(a, empty, tier)));
    }
    // An unknown tier, a tier with no suites, a value that is no list of flags: refused.
    try std.testing.expectError(error.InvalidSuiteArgs, plan(a, try parseJson(a, "{\"suite_args\":{\"merge\":[\"-Dx=1\"]}}"), .ci));
    try std.testing.expect(std.mem.find(u8, problem, "`merge` is no tier") != null);
    try std.testing.expectError(error.InvalidSuiteArgs, plan(a, try parseJson(a, "{\"suite_args\":{\"fuzz\":[\"-Dx=1\"]}}"), .release));
    try std.testing.expectError(error.InvalidSuiteArgs, plan(a, try parseJson(a, "{\"suite_args\":[\"-Dx=1\"]}"), .ci));
    try std.testing.expectError(error.InvalidBuildArgs, plan(a, try parseJson(a, "{\"suite_args\":{\"ci\":[\"-Dtarget=x86_64-macos\"]}}"), .nightly));
    try std.testing.expectError(error.InvalidBuildArgs, plan(a, try parseJson(a, "{\"suite_args\":{\"ci\":\"-Dx=1\"}}"), .ci));
}

test "an option a target's args and a tier's suite_args both give is passed once, the target's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = try parseJson(a, "{\"targets\":[{\"target\":\"x86_64-linux-musl\",\"args\":[\"-Dsuite=quick\"]}],\"suite_args\":{\"nightly\":[\"-Dsuite=whole\",\"-Dslow=true\"]}}");
    var own: usize = 0;
    var others: usize = 0;
    for (try plan(a, config, .nightly)) |job| {
        if (!std.mem.eql(u8, job.step, "ci-test")) continue;
        errdefer std.debug.print("{s}: {s}\n", .{ job.name, job.args });
        const quick = std.mem.count(u8, job.args, "-Dsuite=quick");
        const whole = std.mem.count(u8, job.args, "-Dsuite=whole");
        try std.testing.expectEqual(@as(usize, 1), quick + whole);
        try std.testing.expectEqual(job.target != null, quick == 1);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, job.args, "-Dslow=true"));
        if (job.target != null) own += 1 else others += 1;
    }
    try std.testing.expect(own != 0 and others != 0);
}

test "a leg's suite_args reach its suite jobs in every tier it runs in, after build_args, and an option a tier it runs in gives too is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // relic's riscv64 suite under QEMU ran its whole suite out of two shards' twenty minutes;
    // its quick suite takes 9 to 10 in one. The ci tier's suites take
    // the quick suite too; riscv64 runs in the nightly tier alone, so the two never meet.
    const relic = try parseJson(a,
        \\{"build_args":["-Dfeature=true"],"suite_args":{"ci":["-Dref-formats=files","-Dsuite=quick"],"riscv64":["-Dsuite=quick"]}}
    );
    var emulated: usize = 0;
    for (try plan(a, relic, .nightly)) |job| {
        if (job.machine == .riscv64) {
            emulated += 1;
            try std.testing.expect(std.mem.find(u8, job.args, "-Dci-vm -Dfeature=true -Dsuite=quick") != null);
        } else try std.testing.expect(std.mem.find(u8, job.args, "-Dsuite") == null);
        for (job.then orelse &.{}) |folded| try std.testing.expect(std.mem.find(u8, folded.args, "-Dsuite") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), emulated);
    // A hosted runner's leg runs in every tier: Linux's own args reach its Debug suite in ci and
    // in release, which runs ci's jobs, its ReleaseSafe and ReleaseFast legs in release and
    // nightly, folded or not, and no other host's job.
    const linux = try parseJson(a, "{\"hardened\":true,\"suite_args\":{\"linux\":[\"-Dslow=false\"]}}");
    for ([_]Tier{ .ci, .release, .nightly }) |tier| {
        var given: usize = 0;
        for (try plan(a, linux, tier)) |job| {
            const takes = std.mem.find(u8, job.args, "-Dslow=false") != null;
            const suite = std.mem.eql(u8, job.step, "ci-test") and std.mem.eql(u8, job.os, hosts[0]) and job.machine == .none and job.target == null and !job.declared;
            try std.testing.expectEqual(suite, takes);
            given += @intFromBool(takes);
            for (job.then orelse &.{}) |folded| given += @intFromBool(std.mem.find(u8, folded.args, "-Dslow=false") != null);
        }
        try std.testing.expectEqual(@as(usize, switch (tier) {
            .ci => 1,
            .release => 3,
            else => 2,
        }), given);
    }
    // An option a leg and a tier it runs in both give is refused, naming both; an unknown leg too.
    try std.testing.expectError(error.InvalidSuiteArgs, plan(a, try parseJson(a, "{\"suite_args\":{\"ci\":[\"-Dsuite=quick\"],\"linux\":[\"-Dsuite=whole\"]}}"), .ci));
    try std.testing.expect(std.mem.find(u8, problem, "`linux` gives -Dsuite and so does `ci`") != null);
    try std.testing.expectError(error.InvalidSuiteArgs, plan(a, try parseJson(a, "{\"suite_args\":{\"nightly\":[\"-Dsuite=quick\"],\"freebsd\":[\"-Dsuite=whole\"]}}"), .nightly));
    try std.testing.expectError(error.InvalidSuiteArgs, plan(a, try parseJson(a, "{\"suite_args\":{\"tsan\":[\"-Dx=1\"]}}"), .nightly));
    try std.testing.expect(std.mem.find(u8, problem, "`tsan` is no tier that runs the suites (ci, release, nightly), no leg (linux, macos, windows, linux_arm, windows_arm, riscv64, freebsd, macos_intel) and no suite by its name") != null);
    try std.testing.expectError(error.InvalidBuildArgs, plan(a, try parseJson(a, "{\"suite_args\":{\"riscv64\":[\"-Dtarget=riscv64-linux-gnu\"]}}"), .nightly));
}

test "a suite's suite_args reach that suite alone, its compile and what replays it, over a tier's and a leg's, and a name the plan has no suite for is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // relic's shape: the suite compiles apart, in legs folded into one job, two of which run it.
    const base = "\"hardened\":true,\"compile_timeout_minutes\":19,\"build_args\":[\"-Dhttp=true\"],\"shards\":{\"windows\":{\"ReleaseSafe\":2}},\"jobs\":[{\"name\":\"own\",\"step\":\"ci-test\",\"tiers\":[\"release\"]}]";
    const suite = "test (ubuntu-latest, ReleaseSafe)";
    const named = try parseJson(a, "{" ++ base ++ ",\"suite_args\":{\"nightly\":[\"-Dsuite=whole\"],\"linux\":[\"-Dslow=true\"],\"" ++ suite ++ "\":[\"-Dlarge-objects=true\",\"-Dhttp=false\",\"-Dslow=false\"]}}");
    for ([_]Tier{ .release, .nightly }) |tier| {
        var compiled: usize = 0;
        var replayed: usize = 0;
        for (try plan(a, named, tier)) |job| {
            for (0..stepCount(job)) |place| {
                const args = if (place == 0) job.args else job.then.?[place - 1].args;
                if (std.mem.find(u8, args, "-Dlarge-objects=true") == null) continue;
                // One suite's, ReleaseSafe's on Linux, its values in the place of the others'.
                try std.testing.expectEqualStrings(hosts[0], job.os);
                try std.testing.expect(std.mem.find(u8, args, "-Doptimize=safe") != null);
                try std.testing.expect(std.mem.find(u8, args, "-Dhttp=false") != null and std.mem.find(u8, args, "-Dhttp=true") == null);
                try std.testing.expect(std.mem.find(u8, args, "-Dslow=false") != null and std.mem.find(u8, args, "-Dslow=true") == null);
                try std.testing.expectEqual(tier == .nightly, std.mem.find(u8, args, "-Dsuite=whole") != null);
                if (job.operation == .compile) compiled += 1 else replayed += 1;
            }
        }
        // Compiled in one job, whatever its parts, and run in one.
        try std.testing.expect(compiled >= 1);
        try std.testing.expectEqual(@as(usize, 1), replayed);
    }
    // Every other job is the one it was, and so is every job of a tier the suite does not run in.
    const without = try parseJson(a, "{" ++ base ++ ",\"suite_args\":{\"nightly\":[\"-Dsuite=whole\"],\"linux\":[\"-Dslow=true\"]}}");
    try std.testing.expectEqualStrings(try include(a, try plan(a, without, .ci)), try include(a, try plan(a, named, .ci)));
    // Each shard of a suite is the suite's.
    const sharded = try parseJson(a, "{\"shards\":{\"windows\":{\"ReleaseSafe\":2}},\"suite_args\":{\"test (windows-latest, ReleaseSafe)\":[\"-Dx=1\"]}}");
    var shards: usize = 0;
    for (try plan(a, sharded, .release)) |job| shards += @intFromBool(std.mem.find(u8, job.args, "-Dx=1") != null);
    try std.testing.expectEqual(@as(usize, 2), shards);
    // In every tier, a name no tier has a suite for: a mode no tier runs, a shard, a job of another kind.
    for ([_][]const u8{ "test (ubuntu-latest, ReleaseSmall)", "test (windows-latest, ReleaseSafe) shard 1/2", "test (x)" }) |name| for (suite_tiers) |tier| {
        problem = "";
        try std.testing.expectError(error.InvalidSuiteArgs, plan(a, try parseJson(a, try a.print("{{{s},\"suite_args\":{{\"{s}\":[\"-Dx=1\"]}}}}", .{ base, name })), tier));
        try std.testing.expect(std.mem.startsWith(u8, problem, try a.print("suite_args: `{s}` is no suite of the plan: test (ubuntu-latest, Debug), ", .{name})));
    };
    try std.testing.expectError(error.InvalidSuiteArgs, plan(a, try parseJson(a, "{\"suite_args\":{\"hardened\":[\"-Dx=1\"]}}"), .release));
}

test "a job's own value of an option takes the place of build_args', a configuration's, a tier's, a leg's or a target's, and no job is given one twice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a,
        \\{"build_args":["-Dhttp=true","-Dsuite=whole","-Dtag=a","-Dtag=b"],"suite_args":{"ci":["-Dsuite=quick"],"linux":["-Dhttp=false"],"riscv64":["-Dsuite=quick"],"freebsd":["-Dsuite=quick"]},
        \\"targets":[{"target":"x86_64-linux-musl","args":["-Dhttp=false"]}],"configurations":[{"name":"no-http","options":{"http":false}}]}
    );
    for ([_]Tier{ .ci, .release, .nightly }) |tier| for (try plan(a, inputs, tier)) |job| {
        var given: std.StringHashMapUnmanaged(void) = .empty;
        var words = std.mem.tokenizeScalar(u8, job.args, ' ');
        while (words.next()) |word| {
            // Two of one list in one place are the list's: only the package can say it.
            if (std.mem.eql(u8, optionName(word), "tag")) continue;
            if ((try given.getOrPut(a, optionName(word))).found_existing) {
                std.debug.print("{t}: {s}: {s}\n", .{ tier, job.name, job.args });
                return error.TestUnexpectedResult;
            }
        }
    };
    for (try plan(a, inputs, .ci)) |job| {
        if (std.mem.eql(u8, job.name, "check (no-http)")) try std.testing.expectEqualStrings("-Dci-lint=false -Dhttp=false -Dsuite=whole -Dtag=a -Dtag=b", job.args);
        if (!std.mem.eql(u8, job.step, "ci-test")) continue;
        const linux = std.mem.eql(u8, job.os, hosts[0]);
        const own = if (linux) "-Dci-lint=false -Dtag=a -Dtag=b -Dhttp=false -Dsuite=quick" else "-Dci-lint=false -Dhttp=true -Dtag=a -Dtag=b -Dsuite=quick";
        try std.testing.expect(std.mem.find(u8, job.args, own) != null);
    }
    // A tier's own list is given whole, in the place of build_args'.
    const listed = try parseJson(a, "{\"build_args\":[\"-Dtag=a\"],\"suite_args\":{\"ci\":[\"-Dtag=b\",\"-Dtag=c\"]}}");
    var suites: usize = 0;
    for (try plan(a, listed, .ci)) |job| if (std.mem.eql(u8, job.step, "ci-test")) {
        suites += 1;
        try std.testing.expect(std.mem.find(u8, job.args, "-Dtag=b -Dtag=c") != null);
        try std.testing.expect(std.mem.find(u8, job.args, "-Dtag=a") == null);
    };
    try std.testing.expect(suites > 0);
    const target = (try src.items(src.get(inputs.config, "targets")))[0];
    try std.testing.expectEqualStrings("-Dci-lint=false -Dtarget=x86_64-linux-musl -Dsuite=whole -Dtag=a -Dtag=b -Dhttp=false", try std.mem.join(a, " ", try crossOptions(a, inputs.config, target)));
}

test "the macOS links run on Linux when none links a framework, and on a Mac when one does; Windows' on Windows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { sdk: []const u8, os: []const u8, name: []const u8 }{
        .{ .sdk = "[]", .os = hosts[0], .name = "link (macOS)" },
        .{ .sdk = "[\"aarch64-macos\"]", .os = hosts[1], .name = "SDK link (macOS)" },
    }) |case| {
        const inputs = try parseJson(a, try a.print("{{\"targets\":[\"x86_64-macos\",\"aarch64-macos\",\"x86_64-windows-gnu\",\"aarch64-linux-gnu\"],\"sdk_targets\":{s}}}", .{case.sdk}));
        var seen: usize = 0;
        for (try plan(a, inputs, .release)) |job| {
            if (!std.mem.eql(u8, job.step, "preflight-link")) continue;
            seen += 1;
            if (std.mem.eql(u8, job.targets, "x86_64-windows-gnu")) {
                try std.testing.expectEqualStrings(hosts[2], job.os);
                try std.testing.expectEqualStrings("SDK link (Windows)", job.name);
            } else {
                // One job each, as the plan has the runners for them.
                try std.testing.expectEqualStrings(try a.print("{s} {s}", .{ case.name, job.targets }), job.name);
                try std.testing.expectEqualStrings(case.os, job.os);
            }
        }
        try std.testing.expectEqual(@as(usize, 3), seen);
    }
    // No target that needs a system's linker, no link job.
    for (try plan(a, try parseJson(a, "{\"targets\":[\"aarch64-linux-gnu\"]}"), .release)) |job| try std.testing.expect(!std.mem.eql(u8, job.step, "preflight-link"));
}

test "every target the release tier's own suites do not link is linked within its two short Linux jobs, away from the long steps where nothing is measured, and one Zig ships no libc for is named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { targets: []const u8, systems: []const u8 = "", snippets: []const u8 = "", lint: []const u8 = "", unlinked: []const u8 = "" }{
        // The release's own Debug suite links the first. The others' suites are the nightly's, which a release does not wait for.
        .{ .targets = "\"x86_64-linux-gnu\",\"aarch64-linux-gnu\",\"x86_64-linux-musl\",\"riscv64-linux-musl\",\"x86_64-freebsd\"", .lint = "aarch64-linux-gnu x86_64-linux-musl riscv64-linux-musl x86_64-freebsd" },
        // The lint's types half, beside the snippets, weighs as five links: the sixth goes there.
        .{ .targets = "\"aarch64-linux-gnu\",\"x86_64-linux-musl\",\"riscv64-linux-musl\",\"x86_64-freebsd\",\"x86_64-netbsd\",\"x86_64-openbsd\"", .snippets = "x86_64-openbsd", .lint = "aarch64-linux-gnu x86_64-linux-musl riscv64-linux-musl x86_64-freebsd x86_64-netbsd" },
        .{ .targets = "\"x86_64-linux-gnu\"" },
        .{ .targets = "\"x86_64-linux\",\"x86_64-netbsd\"", .lint = "x86_64-netbsd" },
        .{ .targets = "\"x86_64-openbsd\",\"x86_64-macos\",\"x86_64-netbsd\",\"x86_64-windows-gnu\"", .lint = "x86_64-openbsd x86_64-netbsd" },
        // The suite of the one the runner executes runs after the job's links, and never beside the
        // lint's types half: it weighs as eight.
        .{ .targets = "\"x86-linux-musl\",\"powerpc64-linux-musl\",\"riscv64-linux-gnu\"", .snippets = "powerpc64-linux-musl riscv64-linux-gnu", .lint = "x86-linux-musl test:x86-linux-musl" },
        // Zig ships no libc for DragonFly, and a target with no system has no program.
        .{ .targets = "\"x86_64-dragonfly\",\"wasm32-freestanding\"", .unlinked = "x86_64-dragonfly wasm32-freestanding" },
        .{ .targets = "\"x86_64-dragonfly\",\"x86_64-netbsd\"", .lint = "x86_64-netbsd", .unlinked = "x86_64-dragonfly" },
        // The runner's suite passes no entry's options, so it links another build than these.
        .{ .targets = "{\"target\":\"x86_64-linux-gnu\",\"args\":[\"-Dsimd=true\"]},{\"target\":\"aarch64-linux-gnu\",\"cpu\":\"cortex_a72\"},\"x86_64-linux-gnu.2.28\"", .lint = "x86_64-linux-gnu aarch64-linux-gnu x86_64-linux-gnu.2.28" },
        // A package that does not run on x86_64 Linux has no suite there.
        .{ .targets = "\"x86_64-linux-gnu\"", .systems = ",\"systems\":[\"aarch64-macos\"]", .lint = "x86_64-linux-gnu" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.targets});
        const inputs = try parseJson(a, try a.print("{{\"targets\":[{s}]{s}}}", .{ case.targets, case.systems }));
        const release = try plan(a, inputs, .release);
        for (linking_steps, [_][]const u8{ case.snippets, case.lint }) |step, wanted| {
            var linked: std.ArrayList([]const u8) = .empty;
            var setups: usize = 0;
            for (release) |job| if (std.mem.eql(u8, job.step, step)) for (job.then orelse &.{}) |each| {
                const test_run = std.mem.eql(u8, each.step, "ci-test");
                if (!test_run and !std.mem.eql(u8, each.step, "ci-link")) continue;
                const at = std.mem.find(u8, each.args, "-Dtarget=").? + "-Dtarget=".len;
                const target = std.mem.sliceTo(each.args[at..], ' ');
                try linked.append(a, if (test_run) try a.print("test:{s}", .{target}) else target);
                setups += @intFromBool(each.setup);
            };
            try std.testing.expectEqualStrings(wanted, try std.mem.join(a, " ", linked.items));
            // The package's external tools are installed once, before the job's first link.
            try std.testing.expectEqual(@as(usize, @intFromBool(wanted.len != 0)), setups);
        }
        // No job is added for them, and no other tier links any.
        const without = try plan(a, try parseJson(a, try a.print("{{\"targets\":[\"x86_64-linux-gnu\"]{s}}}", .{case.systems})), .release);
        if (std.mem.find(u8, case.targets, "-macos\"") == null) try std.testing.expectEqual(without.len, release.len);
        for ([_]Tier{ .ci, .nightly }) |tier| for (try plan(a, inputs, tier)) |job| for (job.then orelse &.{}) |each| try std.testing.expect(!std.mem.eql(u8, each.step, "ci-link"));
        var named: std.ArrayList([]const u8) = .empty;
        for (try src.items(src.get(inputs.config, "targets"))) |target| if (try unlinked(inputs.config, target)) try named.append(a, try targetName(target));
        try std.testing.expectEqualStrings(case.unlinked, try std.mem.join(a, " ", named.items));
    }
}

/// How many steps and jobs of `jobs` link `label`, an entry of `config`'s targets: its own link, on
/// any runner, or a suite of the runner's own build of it.
fn timesLinked(a: std.mem.Allocator, config: src.Value, jobs: []const Job, label: []const u8) !usize {
    const target = (try labelledTarget(a, try src.items(src.get(config, "targets")), label)).?;
    const options = try std.mem.join(a, " ", try crossOptions(a, config, target));
    var count: usize = 0;
    var suited = false;
    for (jobs) |job| {
        if (job.operation == .link) {
            var labels = std.mem.tokenizeScalar(u8, job.targets, ' ');
            while (labels.next()) |each| count += @intFromBool(std.mem.eql(u8, each, label));
        }
        if (std.mem.eql(u8, job.step, "ci-link") and std.mem.eql(u8, job.args, options)) count += 1;
        for (job.then orelse &.{}) |folded| if (std.mem.eql(u8, folded.step, "ci-link") and std.mem.eql(u8, folded.args, options)) {
            // A red one is told by its target.
            try std.testing.expectEqualStrings(try a.print("link {s}", .{label}), folded.name.?);
            count += 1;
        };
        suited = suited or (std.mem.eql(u8, job.os, hosts[0]) and std.mem.eql(u8, job.step, "ci-test") and job.target == null and job.machine == .none and std.mem.find(u8, job.args, "-Dtarget=") == null);
    }
    return count + @intFromBool(suited and builtOn(target) == null and try releaseSuiteLinks(config, target));
}

test "each declared target is linked in the release tier exactly once, by a suite or a step named for it, in every shape of plan" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const every = "\"targets\":[\"x86_64-linux-gnu\",\"aarch64-linux-gnu\",\"x86_64-linux-musl\",\"x86-linux-musl\",{\"target\":\"x86_64-linux-musl\",\"cpu\":\"znver4\"},\"riscv64-linux-musl\",\"x86_64-freebsd\",\"x86_64-dragonfly\",\"x86_64-windows-gnu\",\"aarch64-windows-gnu\",{\"target\":\"x86_64-windows-msvc\",\"built_on\":\"x86_64-windows\"},\"x86_64-macos\",\"aarch64-macos\"]";
    for ([_][]const u8{
        "",
        ",\"hardened\":true,\"compile_timeout_minutes\":19",
        ",\"links_in_one_job\":[\"macos\",\"windows\"],\"sdk_targets\":[]",
        ",\"shards\":{\"linux\":2,\"windows\":3,\"cross\":2}",
        ",\"nightly_suites\":[\"windows\"]",
        ",\"systems\":[\"aarch64-macos\",\"x86_64-windows\"]",
        ",\"jobs\":[{\"name\":\"sizes\",\"step\":\"check-sizes\",\"tiers\":[\"release\"],\"within\":\"source checks\"}]",
        ",\"options_seconds\":{\"x=true\":60,\"x=false\":40},\"steps_seconds\":{\"source checks\":200,\"link x86_64-freebsd\":90}",
        ",\"options_seconds\":{\"x=true\":400,\"x=false\":null},\"steps_seconds\":{\"link x86-linux-musl\":300,\"test x86-linux-musl\":100}",
    }) |shape| {
        errdefer std.debug.print("{s}\n", .{shape});
        const inputs = try parseJson(a, try a.print("{{{s}{s}}}", .{ every, shape }));
        const targets = try src.items(src.get(inputs.config, "targets"));
        const release = try plan(a, inputs, .release);
        for (targets, 0..) |target, index| {
            const label = try targetLabel(a, targets, index);
            errdefer std.debug.print("{s}\n", .{label});
            try std.testing.expectEqual(@as(usize, @intFromBool(!try unlinked(inputs.config, target))), try timesLinked(a, inputs.config, release, label));
        }
        // With one of the jobs that take links, and with none, no target is left out or linked twice.
        for ([_][]const []const u8{ &.{"snippets"}, &.{"lint"}, &.{ "snippets", "lint" }, &.{ "snippets", "lint", "ci-options" } }) |gone| {
            errdefer for (gone) |step| std.debug.print("without {s}\n", .{step});
            const here = try linkedHere(a, inputs.config);
            var jobs: std.ArrayList(Job) = .empty;
            for ([_]Job{ try lintJob(a, inputs.config, .release, .release), try snippetsJob(a, inputs.config, .release), single(.release, .{ .os = hosts[0], .name = "options", .step = "ci-options", .args = "", .setup = true }) }) |job| {
                for (gone) |step| {
                    if (std.mem.eql(u8, step, job.step)) break;
                } else try jobs.append(a, job);
            }
            const left = jobs.items.len;
            try dealLinks(a, inputs, &jobs);
            for (here) |each| try std.testing.expectEqual(@as(usize, 1), try timesLinked(a, inputs.config, jobs.items, each.link.name.?[link_prefix.len..]));
            if (gone.len == 3) try std.testing.expectEqual(left + 1, jobs.items.len);
            // The suite of the one a runner executes runs once, wherever its link is.
            var suites: usize = 0;
            for (jobs.items) |job| for (job.then orelse &.{}) |folded| {
                suites += @intFromBool(std.mem.eql(u8, folded.name orelse "", "test x86-linux-musl"));
            };
            try std.testing.expectEqual(@as(usize, 1), suites);
        }
    }
}

/// The names of the steps of the release's job `name`, its own first, by `measuredStep`.
fn stepsOf(a: std.mem.Allocator, jobs: []const Job, name: []const u8) ![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (jobs) |job| if (std.mem.eql(u8, job.name, name)) for (0..stepCount(job)) |place| try names.append(a, measuredStep(job, place) orelse "options");
    return std.mem.join(a, ", ", names.items);
}

test "the release's links go to the Linux jobs whose steps take the least, the package's own among them, and a job past its minutes is refused by its steps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // With nothing measured, the job that holds the lint's types half and a step of the package's
    // own takes its link last.
    const own = "\"jobs\":[{\"name\":\"past 4 GiB\",\"step\":\"test-suite\",\"tiers\":[\"release\"],\"within\":\"documented snippets\"}]";
    const in_turn = try plan(a, try parseJson(a, "{\"targets\":[\"x86_64-netbsd\"]," ++ own ++ "}"), .release);
    try std.testing.expectEqualStrings("documented snippets, lint-types, past 4 GiB", try stepsOf(a, in_turn, "documented snippets"));
    try std.testing.expectEqualStrings("source checks, link x86_64-netbsd", try stepsOf(a, in_turn, "source checks"));
    // Measured and heavy, it leaves both links to the other job; light, the job takes one.
    const Case = struct { took: u64, snippets: []const u8, lint: []const u8 };
    for ([_]Case{
        .{ .took = 500, .snippets = "documented snippets, lint-types, past 4 GiB", .lint = "source checks, link x86_64-netbsd, link x86_64-openbsd" },
        .{ .took = 10, .snippets = "documented snippets, lint-types, past 4 GiB, link x86_64-openbsd", .lint = "source checks, link x86_64-netbsd" },
    }) |case| {
        const measured = try plan(a, try parseJson(a, try a.print("{{\"targets\":[\"x86_64-netbsd\",\"x86_64-openbsd\"],\"steps_seconds\":{{\"source checks\":100,\"documented snippets\":5,\"lint-types\":100,\"past 4 GiB\":{d},\"link x86_64-netbsd\":200,\"link x86_64-openbsd\":180}},{s}}}", .{ case.took, own })), .release);
        try std.testing.expectEqualStrings(case.snippets, try stepsOf(a, measured, "documented snippets"));
        try std.testing.expectEqualStrings(case.lint, try stepsOf(a, measured, "source checks"));
    }
    // relic's shape: its two links do not fit beside its source checks, which hold its test of
    // objects past 4 GiB, and its snippets. The options job, its values measured, takes one.
    const relic = "{\"targets\":[\"x86_64-linux-gnu\",\"aarch64-linux-gnu\",\"x86_64-linux-musl\"],\"compile_timeout_minutes\":19,\"jobs\":[{\"name\":\"past 4 GiB\",\"step\":\"test-suite\",\"tiers\":[\"release\"],\"within\":\"source checks\"}]," ++
        "\"steps_seconds\":{\"source checks\":280,\"documented snippets\":5,\"lint-types\":300,\"past 4 GiB\":330,\"link aarch64-linux-gnu\":396,\"link x86_64-linux-musl\":468}";
    const inputs = try parseJson(a, relic ++ ",\"options_seconds\":{\"objects=true\":389,\"objects=false\":436,\"quick=true\":11}}");
    const release = try plan(a, inputs, .release);
    try std.testing.expectEqualStrings("source checks, past 4 GiB", try stepsOf(a, release, "source checks"));
    try std.testing.expectEqualStrings("documented snippets, lint-types, link x86_64-linux-musl", try stepsOf(a, release, "documented snippets"));
    try std.testing.expectEqualStrings("options, link aarch64-linux-gnu", try stepsOf(a, release, "options"));
    // The options job installed the package's tools for its own step.
    for (release) |job| if (std.mem.eql(u8, job.name, "options")) try std.testing.expect(!job.then.?[0].setup);
    // Without that job, one of the other two is past its minutes, and says so by its steps.
    problem = "";
    try std.testing.expectError(error.LinksPastTheirJob, plan(a, try parseJson(a, relic ++ "}"), .release));
    try std.testing.expect(std.mem.startsWith(u8, problem, "steps_seconds: source checks: source checks 280 s, past 4 GiB 330 s, link aarch64-linux-gnu 396 s: 1006 s measured in all, past the 855 s a release job gives its steps"));
    // The other tiers link nothing, so nothing there is refused.
    for ([_]Tier{ .ci, .nightly }) |tier| _ = try plan(a, try parseJson(a, relic ++ "}"), tier);
    // Sizes of another form are refused by name.
    for ([_][]const u8{ "3", "{\"lint-types\":0}", "{\"lint-types\":\"5\"}", "{\"lint-types\":null}" }) |sizes| {
        problem = "";
        try std.testing.expectError(error.InvalidStepsSeconds, plan(a, try parseJson(a, try a.print("{{\"steps_seconds\":{s}}}", .{sizes})), .ci));
        try std.testing.expect(std.mem.startsWith(u8, problem, "steps_seconds: an object of the measured seconds"));
    }
}

test "the job that links 32-bit x86 Linux on musl runs its suite, and no other target's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, bool }{
        .{ "\"x86-linux-musl\"", true },
        .{ "{\"target\":\"x86-linux-musl\",\"args\":[\"-Dsimd=false\"]}", true },
        .{ "{\"target\":\"x86-linux-musl\",\"cpu\":\"pentium4\"}", false },
        .{ "\"x86-linux-gnu\"", false },
        .{ "\"x86-linux\"", false },
        .{ "\"x86_64-linux-musl\"", false },
        .{ "\"arm-linux-musleabihf\"", false },
        .{ "\"x86-windows-gnu\"", false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], try runsWhereLinked((try parseJson(a, case[0])).config));
    }
}

test "a tool's runs build with the newest verified patch of the package's Zig's minor, and every other job with the package's Zig" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tools = [_][]const u8{ "ci-fuzz", "hardened-fuzz", "hardened-tsan" };
    // A 0.17.0 package: its fuzz campaigns and its ThreadSanitizer run on 0.17.1, whose build
    // runner no longer frees its fuzz web server's step names twice; the rest prove 0.17.0.
    const oldest = try parseJson(a, "{\"zig\":\"0.17.0\",\"hardened\":true,\"fuzzed\":true}");
    try std.testing.expectEqualStrings("0.17.1", (try toolZig(a, oldest.facts)).?);
    var tooled: usize = 0;
    for (std.enums.values(Tier)) |tier| for (try plan(a, oldest, tier)) |job| {
        const tool = for (tools) |step| {
            if (std.mem.eql(u8, job.step, step)) break true;
        } else false;
        tooled += @intFromBool(tool);
        try std.testing.expectEqualStrings(if (tool) "0.17.1" else "0.17.0", job.zig.?);
    };
    // The nightly's two campaigns and its ThreadSanitizer run, and the fuzz tier's campaign.
    try std.testing.expectEqual(4, tooled);
    // The nightly takes the Linux toolchain of each Zig its jobs build with.
    const names = try toolchainRunnerNames(a, try plan(a, oldest, .nightly), "0.17.0", .taken);
    for ([_][]const u8{ "linux-zig-0.17.0", "linux-zig-0.17.1" }) |want| {
        for (names) |name| {
            if (std.mem.eql(u8, name, want)) break;
        } else return error.TestExpectedToolchain;
    }
    // Compiled apart, a run takes what the Zig it builds with compiled.
    const apart = try plan(a, try parseJson(a, "{\"zig\":\"0.17.0\",\"hardened\":true,\"fuzzed\":true,\"sdk_targets\":[],\"compile_timeout_minutes\":19,\"legs_seconds\":{\"ReleaseSafe\":60,\"ReleaseFast\":60,\"hardened\":60,\"coverage\":60},\"shards\":{\"macos\":1,\"windows\":1}}"), .nightly);
    var tooled_apart: usize = 0;
    for (apart) |job| {
        if (job.operation == .compile or job.compiled == null) continue;
        const pattern = job.compiled.?;
        var taken: usize = 0;
        for (apart) |compile| {
            if (compile.operation != .compile or !std.mem.startsWith(u8, compile.compiled.?, pattern[0 .. pattern.len - 1])) continue;
            taken += 1;
            try std.testing.expectEqualStrings(job.zig.?, compile.zig.?);
        }
        try std.testing.expectEqual(job.compiles.?, taken);
        tooled_apart += @intFromBool(std.mem.eql(u8, job.zig.?, "0.17.1"));
    }
    try std.testing.expectEqual(3, tooled_apart);
    // A package on the newest patch already: one Zig for every job.
    const newest = try parseJson(a, "{\"zig\":\"0.17.1\",\"hardened\":true,\"fuzzed\":true}");
    try std.testing.expectEqual(null, try toolZig(a, newest.facts));
    for (std.enums.values(Tier)) |tier| for (try plan(a, newest, tier)) |job| try std.testing.expectEqualStrings("0.17.1", job.zig.?);
}

test "the hardened fuzz campaign is planned for a hardened package that declares shakedown and whose fuzz_minutes are not 0, and for no other, as the fuzz job is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // shakedown's own: hardened, declaring no shakedown, so its build has no fuzz tests, and its
    // campaign found none to fuzz every night.
    for ([_][]const u8{ "{\"hardened\":true}", "{\"hardened\":true,\"fuzzed\":false}", "{\"policy\":\"family\",\"fuzzed\":false}", "{\"hardened\":true,\"fuzzed\":true,\"fuzz_minutes\":0}" }) |text| {
        const nightly = try plan(a, try parseJson(a, text), .nightly);
        try std.testing.expectEqual(0, jobsNamed(nightly, "hardened-fuzz"));
        try std.testing.expectEqual(0, jobsNamed(nightly, "fuzz"));
        try std.testing.expect(jobsNamed(nightly, "hardened-tsan") > 0);
    }
    for ([_][]const u8{ "{\"hardened\":true,\"fuzzed\":true}", "{\"policy\":\"family\",\"fuzzed\":true}" }) |text| {
        const nightly = try plan(a, try parseJson(a, text), .nightly);
        try std.testing.expectEqual(1, jobsNamed(nightly, "hardened-fuzz"));
        try std.testing.expectEqual(1, jobsNamed(nightly, "fuzz"));
    }
    // A package that says nothing of hardening has neither hardened run, fuzzed or not.
    try std.testing.expectEqual(0, jobsNamed(try plan(a, try parseJson(a, "{\"fuzzed\":true}"), .nightly), "hardened-fuzz"));
}

test "the hardened runs are every package's under the family's policy, and without it a package's that says hardened" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, ?bool };
    for ([_]Case{
        // The family's: every package's, so the key says nothing there and is refused.
        .{ "{\"policy\":\"family\"}", true },
        .{ "{\"policy\":\"family\",\"hardened\":true}", null },
        .{ "{\"policy\":\"family\",\"hardened\":false}", null },
        // A stranger's: only when asked for.
        .{ "{}", false },
        .{ "{\"hardened\":false}", false },
        .{ "{\"hardened\":true}", true },
        .{ "{\"hardened\":\"yes\"}", null },
    }) |case| {
        const inputs = try parseJson(a, case[0]);
        const want = case[1] orelse {
            try std.testing.expectError(error.InvalidHardenedProfile, plan(a, inputs, .release));
            continue;
        };
        // The safety-on run in the release tier, and nightly as the release tier's; ThreadSanitizer
        // and the native fuzz campaign nightly alone.
        const released = try plan(a, inputs, .release);
        const nightly = try plan(a, inputs, .nightly);
        try std.testing.expectEqual(want, runsStep(released, "hardened"));
        try std.testing.expectEqual(want, runsStep(nightly, "hardened"));
        try std.testing.expectEqual(want, jobsNamed(nightly, "hardened-tsan") > 0);
        // None of these declares shakedown (`fuzzed`): no campaign.
        try std.testing.expectEqual(0, jobsNamed(nightly, "hardened-fuzz"));
        for (released) |job| try std.testing.expect(!std.mem.eql(u8, job.step, "hardened-tsan") and !std.mem.eql(u8, job.step, "hardened-fuzz"));
        for ([_][]const Job{ released, nightly }) |jobs| for (jobs) |job| if (std.mem.startsWith(u8, job.step, "hardened")) {
            try std.testing.expectEqualStrings(hosts[0], job.os);
            try std.testing.expectEqual(.execute, job.operation);
        };
    }
}

test "a package's own job run within another of its runner is a step of that job, and takes no runner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a,
        \\{"jobs":[
        \\ {"name":"suite","step":"verify","os":["ubuntu-latest"],"tiers":["nightly"],"setup":false},
        \\ {"name":"sample","step":"ci","directory":"sample/bay","os":["ubuntu-latest"],"tiers":["nightly"],"args":["-Dx=1"],"within":"suite"},
        \\ {"name":"zero","step":"ci","directory":"sample/zero","os":["macos-latest"],"tiers":["nightly"],"setup":false,"within":"test (macos-latest, ReleaseSafe)"}]}
    );
    const nightly = try plan(a, inputs, .nightly);
    try std.testing.expectEqual(@as(usize, 0), jobsNamed(nightly, "sample") + jobsNamed(nightly, "zero"));
    const suite = for (nightly) |job| {
        if (std.mem.eql(u8, job.name, "suite")) break job;
    } else return error.TestExpectedSuite;
    try std.testing.expectEqual(@as(usize, 1), suite.then.?.len);
    try std.testing.expectEqualStrings("sample/bay", suite.then.?[0].directory);
    try std.testing.expectEqualStrings("ci", suite.then.?[0].step);
    try std.testing.expectEqualStrings("-Dx=1", suite.then.?[0].args);
    try std.testing.expect(suite.then.?[0].setup);
    // Its build's jobs, given once, after its options; no other list of options takes one.
    const wide = try plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"wide\",\"step\":\"t\",\"args\":[\"-j64\",\"-Dx=1\"]}]}"), .ci);
    const narrow = try plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"wide\",\"step\":\"t\",\"args\":[\"-Dx=1\"]}]}"), .ci);
    for (wide, narrow) |with, without| if (std.mem.eql(u8, with.name, "wide")) {
        try std.testing.expectEqualStrings("-Dx=1 -j64", with.args);
        try std.testing.expectEqualStrings(try compileKey(a, without), try compileKey(a, with));
    };
    for ([_][]const u8{ "\"-j0\"", "\"-j\"", "\"-jmany\"", "\"-j2\",\"-j3\"" }) |bad| {
        try std.testing.expectError(error.InvalidBuildArgs, plan(a, try parseJson(a, try a.print("{{\"jobs\":[{{\"name\":\"wide\",\"step\":\"t\",\"args\":[{s}]}}]}}", .{bad})), .ci));
    }
    try std.testing.expectError(error.InvalidBuildArgs, plan(a, try parseJson(a, "{\"build_args\":[\"-j4\"]}"), .ci));
    // A standard job of the tier takes one too.
    const macos = for (nightly) |job| {
        if (std.mem.eql(u8, job.name, "test (macos-latest, ReleaseSafe)")) break job;
    } else return error.TestExpectedMacosJob;
    try std.testing.expectEqualStrings("sample/zero", macos.then.?[0].directory);
    try std.testing.expect(!macos.then.?[0].setup);
    // The matrix carries them, and a job with none carries no field.
    const written = try include(a, nightly);
    try std.testing.expect(std.mem.find(u8, written, "\"then\":[{\"directory\":\"sample/bay\",\"step\":\"ci\",\"args\":\"-Dx=1\",\"setup\":true,\"name\":\"sample\"}]") != null);
    // The suite's, the macOS job's, and the release legs' two jobs', in pairs.
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, written, "\"then\""));
    // One that names its setup step takes it there.
    const reports = for (try plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"reports\",\"step\":\"check-reports\",\"setup\":\"reports-setup\",\"tiers\":[\"release\"],\"within\":\"documented snippets\"}]}"), .release)) |job| {
        if (std.mem.eql(u8, job.name, "documented snippets")) break job;
    } else return error.TestExpectedSnippets;
    // After the lint's types half, which the snippets' job runs first.
    try std.testing.expectEqual(@as(usize, 2), reports.then.?.len);
    try std.testing.expectEqualStrings("check-reports", reports.then.?[1].step);
    try std.testing.expectEqualStrings("reports-setup", reports.then.?[1].prepare.?);
    try std.testing.expect(reports.then.?[1].setup);
    // A tier the job does not name folds nothing.
    for (try plan(a, inputs, .release)) |job| if (job.then) |folded| for (folded) |each| try std.testing.expect(each.directory.len == 0);
    // A job that names none of the tier on its runner, or keeps shards of its own, is refused by name.
    problem = "";
    try std.testing.expectError(error.InvalidDeclaredJob, plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"x\",\"step\":\"ci\",\"os\":[\"windows-latest\"],\"tiers\":[\"nightly\"],\"within\":\"test (macos-latest, ReleaseSafe)\"}]}"), .nightly));
    try std.testing.expectEqualStrings("jobs: x: `within` names `test (macos-latest, ReleaseSafe)`, which is no job of the nightly tier on windows-latest", problem);
    try std.testing.expectError(error.InvalidDeclaredJob, plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"x\",\"step\":\"ci\",\"tiers\":[\"nightly\"],\"shards\":2,\"within\":\"hardened\"}]}"), .nightly));
    try std.testing.expectEqualStrings("jobs: x: a job run `within` another is a step of it, with no shards, timeout, zig or advisory of its own", problem);
    // The cross job takes one as any other does, in the release tier, its only one; the nightly
    // has none to take it.
    const cross = for (try plan(a, try parseJson(a, "{\"targets\":[\"riscv64-linux-musl\"],\"jobs\":[{\"name\":\"x\",\"step\":\"ci\",\"tiers\":[\"release\"],\"within\":\"Cross compile\"}]}"), .release)) |job| {
        if (std.mem.eql(u8, job.name, "Cross compile")) break job;
    } else return error.TestExpectedCrossJob;
    try std.testing.expectEqual(@as(usize, 1), cross.then.?.len);
    try std.testing.expectError(error.InvalidDeclaredJob, plan(a, try parseJson(a, "{\"targets\":[\"riscv64-linux-musl\"],\"jobs\":[{\"name\":\"x\",\"step\":\"ci\",\"tiers\":[\"nightly\"],\"within\":\"Cross compile\"}]}"), .nightly));
    try std.testing.expectEqualStrings("jobs: x: `within` names `Cross compile`, which is no job of the nightly tier on ubuntu-latest", problem);
}

test "a job's steps of the package's build are its own and each run within it there, with their options, a leg's and a declared job's alike" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a,
        \\{"hardened":true,"jobs":[
        \\ {"name":"sizes","step":"check-sizes","tiers":["release"],"args":["-Dx=1"],"within":"documented snippets"},
        \\ {"name":"sample","step":"ci","directory":"sample/bay","tiers":["release"],"within":"documented snippets"},
        \\ {"name":"away","step":"ci","directory":"sample/zero","tiers":["release"]}]}
    );
    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (try plan(a, inputs, .release)) |job| for (try packageSteps(a, job)) |each| {
        try std.testing.expectEqualStrings("", each.directory);
        try std.testing.expect(!std.mem.eql(u8, each.step, "ci"));
        try seen.put(a, each.step, each.args);
    };
    try std.testing.expectEqualStrings("-Dx=1", seen.get("check-sizes").?);
    // The hardened leg, wherever the plan folds it.
    try std.testing.expect(seen.contains("hardened"));
    try std.testing.expect(seen.contains("ci-test"));
}

test "each refusal of a declared job names the job, the key and what it takes there" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "{}", "jobs: an array of the package's own jobs, each an object" },
        .{ "[1]", "jobs: number 1: an object, with a `name` and a `step`" },
        .{ "[{\"step\":\"t\"}]", "jobs: number 1: it has no `name`" },
        .{ "[{\"name\":\"x\"}]", "jobs: x: it has no `step`" },
        .{ "[{\"name\":\"x\",\"step\":\"a b\"}]", "jobs: x: `step` is a text, not empty and with no space or control character" },
        .{ "[{\"name\":\"x\",\"step\":\"t\",\"runner\":1}]", "jobs: x: `runner` is no key of a job: name, step, os, tiers, args, directory, setup, timeout, shards, advisory, zig, within" },
        .{ "[{\"name\":\"x\",\"step\":\"t\",\"directory\":\"../y\"}]", "jobs: x: directory `../y` is no directory below the package's, written with `/`" },
        .{ "[{\"name\":\"x\",\"step\":\"t\",\"tiers\":[]}]", "jobs: x: tiers is an array of ci, release and nightly, as [\"ci\"]" },
        .{ "[{\"name\":\"x\",\"step\":\"t\",\"setup\":1}]", "jobs: x: setup is true, false or the step that prepares the job" },
        .{ "[{\"name\":\"x\",\"step\":\"t\",\"shards\":0}]", "jobs: x: shards is a whole number of jobs from 1" },
        .{ "[{\"name\":\"x\",\"step\":\"t\",\"os\":\"ubuntu-latest\"}]", "jobs: x: os is an array of the runners it runs on, of ubuntu-latest, " },
        .{ "[{\"name\":\"x\",\"step\":\"t\",\"os\":[\"plan9\"]}]", "jobs: x: os: `plan9` is no runner of the plan's, nor another image of one's system: ubuntu-latest, macos-latest, windows-latest, " },
    }) |case| {
        try std.testing.expectError(error.InvalidDeclaredJob, plan(a, try parseJson(a, try a.print("{{\"jobs\":{s}}}", .{case[0]})), .ci));
        try std.testing.expectStringStartsWith(problem, case[1]);
    }
    try std.testing.expectError(error.InvalidJobTimeout, plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"timeout\":0}]}"), .ci));
    try std.testing.expectEqualStrings("jobs: x: timeout is a whole number of minutes from 1 to 360", problem);
    try std.testing.expectError(error.DuplicateDeclaredJob, plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\"},{\"name\":\"x\",\"step\":\"u\"}]}"), .ci));
    try std.testing.expectEqualStrings("jobs: x: two jobs have that name", problem);
}

test "a package's own jobs join the tiers they name, on the hosts they name, with the gate's setup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a,
        \\{"build_args":["-Dsimd=false"],"jobs":[
        \\ {"name":"conformance","step":"ci","directory":"conformance","os":["ubuntu-latest","macos-latest"]},
        \\ {"name":"contracts (values)","step":"contracts-values","tiers":["ci"],"args":["-Dgroup=values"],"setup":false,"timeout":8},
        \\ {"name":"reports","step":"check-reports","setup":"reports-setup","tiers":["release"]},
        \\ {"name":"soak","step":"soak","tiers":["nightly"],"shards":3}]}
    );
    const ci = try plan(a, inputs, .ci);
    const released = try plan(a, inputs, .release);
    const nightly = try plan(a, inputs, .nightly);
    for (released) |job| try std.testing.expect(!std.mem.eql(u8, job.step, "contracts-values"));
    // Unless it names its tiers, a job runs in ci and release.
    try std.testing.expectEqual(@as(usize, 2), jobsNamed(ci, "conformance (ubuntu-latest)") + jobsNamed(ci, "conformance (macos-latest)"));
    try std.testing.expectEqual(@as(usize, 2), jobsNamed(released, "conformance (ubuntu-latest)") + jobsNamed(released, "conformance (macos-latest)"));
    try std.testing.expectEqual(@as(usize, 0), jobsNamed(nightly, "conformance (ubuntu-latest)"));
    for (ci) |job| {
        if (std.mem.eql(u8, job.directory, "conformance")) {
            try std.testing.expectEqualStrings("ci", job.step);
            try std.testing.expect(job.setup);
            // The package's build options are its own builds'; a declared job takes only its own.
            try std.testing.expectEqualStrings("", job.args);
        }
        if (std.mem.eql(u8, job.step, "contracts-values")) {
            try std.testing.expect(!job.setup);
            // Its own timeout, shorter than the tier's minutes.
            try std.testing.expectEqual(@as(usize, 8), job.job_timeout);
            try std.testing.expectEqualStrings("-Dgroup=values", job.args);
        }
        try std.testing.expect(!std.mem.eql(u8, job.step, "check-reports"));
    }
    for (released) |job| if (std.mem.eql(u8, job.step, "check-reports")) try std.testing.expectEqualStrings("reports-setup", job.prepare);
    // A declared test step split in shards is one job per shard, each naming its share.
    // A job that names release and not ci runs nightly too, as the release tier's own jobs do.
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(nightly, "reports"));
    var shards: std.ArrayList([]const u8) = .empty;
    for (nightly) |job| if (job.declared and !std.mem.eql(u8, job.step, "check-reports")) {
        try std.testing.expectEqualStrings("soak", job.step);
        try std.testing.expectEqualStrings(try a.print("soak shard {s}", .{job.shard}), job.name);
        try shards.append(a, job.shard);
    };
    for (shards.items, [_][]const u8{ "1/3", "2/3", "3/3" }) |got, want| try std.testing.expectEqualStrings(want, got);
    for (ci, 0..) |x, i| for (ci[i + 1 ..]) |y| try std.testing.expect(!std.mem.eql(u8, x.cache_key, y.cache_key));
    // A timeout past a tier's minutes, a tier that is none, and the fuzz tier, which is the fuzz
    // job's, are refused by name.
    problem = "";
    try std.testing.expectError(error.InvalidJobTimeout, plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"timeout\":12}]}"), .release));
    try std.testing.expectEqualStrings("jobs: x: its timeout, 12 minutes, is more than a ci job's 10: raise its shards, or name another tier", problem);
    _ = try plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"timeout\":12,\"tiers\":[\"release\"]}]}"), .release);
    try std.testing.expectError(error.InvalidDeclaredJob, plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"tiers\":[\"released\"]}]}"), .release));
    try std.testing.expectEqualStrings("jobs: x: `released` is no tier a job of the package's own runs in: ci, release or nightly", problem);
    try std.testing.expectError(error.InvalidDeclaredJob, plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"tiers\":[\"fuzz\"]}]}"), .release));
    // `shards` is the job's count of jobs on each host.
    try std.testing.expectEqual(@as(usize, 2), jobsNamed(try plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"shards\":2}]}"), .release), "x"));
    for ([_][]const u8{
        "{\"jobs\":{}}",
        "{\"jobs\":[{\"step\":\"test\"}]}",
        "{\"jobs\":[{\"name\":\"x\"}]}",
        "{\"jobs\":[{\"name\":\"x\",\"step\":\"a b\"}]}",
        "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"os\":[\"plan9\"]}]}",
        "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"tiers\":[\"weekly\"]}]}",
        "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"directory\":\"../up\"}]}",
        "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"timeout\":0}]}",
        "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"shards\":0}]}",
        "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"shards\":\"2\"}]}",
        "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"needs\":\"gate\"}]}",
        "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\"},{\"name\":\"x\",\"step\":\"u\"}]}",
        "{\"jobs\":[{\"name\":\"x\",\"step\":\"t\",\"advisory\":\"yes\"}]}",
    }) |bad| try std.testing.expect(std.meta.isError(plan(a, try parseJson(a, bad), .ci)));
}

test "a job of the package's own may build with another verified Zig release, which takes its runner's toolchain built with it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // preflight's own macOS suite on Zig 0.17.1, beside a macOS job on the package's Zig: with
    // the toolchain job that builds for it, the nightly's three macOS runners.
    const inputs = try parseJson(a,
        \\{"jobs":[
        \\ {"name":"suite","step":"verify","os":["macos-latest"],"tiers":["nightly"],"zig":"0.17.1"},
        \\ {"name":"plain","step":"ci","os":["macos-latest"],"tiers":["nightly"]}]}
    );
    const jobs = try plan(a, inputs, .nightly);
    var newer: usize = 0;
    for (jobs) |job| if (job.declared) {
        if (std.mem.eql(u8, job.step, "verify")) {
            newer += 1;
            try std.testing.expectEqualStrings("0.17.1", job.zig.?);
        } else try std.testing.expectEqualStrings("0.17.0", job.zig.?);
    };
    try std.testing.expectEqual(@as(usize, 1), newer);
    // The matrix names each job's Zig and the toolchain built with it.
    const listed = try include(a, jobs);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, listed, "\"zig\":\"0.17.1\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, listed, "\"toolchain\":\"macos-zig-0.17.1\""));
    try std.testing.expect(std.mem.find(u8, listed, "\"toolchain\":\"macos-zig-0.17.0\"") != null);
    // One toolchain job builds it, beside the runner's own with the package's Zig.
    const runners_listed = try toolchainRunners(a, jobs, "0.17.0");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, runners_listed, "\"macos-zig-0.17.1\""));
    try std.testing.expect(std.mem.find(u8, runners_listed, "\"macos-zig-0.17.0\"") != null);
    // The package's own Zig, a release preflight does not verify, a build of master and a number are refused by name.
    for ([_][]const u8{ "\"0.17.0\"", "\"0.17.2\"", "\"0.18.0-dev.131+41f885830\"", "\"master\"", "17" }) |given| {
        problem = "";
        try std.testing.expectError(error.InvalidDeclaredJob, plan(a, try parseJson(a, try a.print("{{\"jobs\":[{{\"name\":\"suite\",\"step\":\"t\",\"zig\":{s}}}]}}", .{given})), .ci));
        try std.testing.expect(std.mem.startsWith(u8, problem, "jobs: suite: "));
    }
}

test "every job builds with the package's own Zig, as bay builds it on the machine: a package on 0.17.1 plans no job and no toolchain of another" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a, "{\"zig\":\"0.17.1\",\"targets\":[\"aarch64-linux-gnu\"],\"policy\":\"family\",\"fuzzed\":true}");
    for (std.enums.values(Tier)) |tier| {
        const jobs = try plan(a, inputs, tier);
        for (jobs) |job| try std.testing.expectEqualStrings("0.17.1", job.zig.?);
        const listed = try include(a, jobs);
        for (toolchain_names) |runner| try std.testing.expectEqual(null, std.mem.find(u8, listed, try a.print("\"toolchain\":\"{t}\"", .{runner.name})));
        for (try toolchainRunnerNames(a, jobs, "0.17.1", .taken)) |name| try std.testing.expect(std.mem.endsWith(u8, name, "-zig-0.17.1"));
    }
    try std.testing.expect(std.mem.find(u8, try toolchainRunners(a, try plan(a, inputs, .ci), "0.17.1"), "\"linux-zig-0.17.1\"") != null);
    // preflight's own release builds every runner's toolchain with each verified Zig, so a
    // release carries one for a package of either.
    const every = try toolchainRunnerNames(a, &.{}, "0.17.1", .every);
    try std.testing.expectEqual(toolchain_names.len * zig_version.releases.len, every.len);
    // A manifest that names no Zig, or one preflight does not verify, plans nothing.
    for ([_]?[]const u8{ null, "0.16.0" }) |named| {
        problem = "";
        var refused = inputs;
        refused.facts.zig = named;
        try std.testing.expectError(error.InvalidWorkflowConfig, plan(a, refused, .ci));
        try std.testing.expect(std.mem.startsWith(u8, problem, "build.zig.zon names"));
    }
}

test "a job whose result the run takes is not named as an advisory one, its own or a configuration's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The words are any job's to say; the ending is an advisory job's.
    const named = try plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"non-blocking sockets\",\"step\":\"t\"}]}"), .ci);
    try std.testing.expectEqual(1, jobsNamed(named, "non-blocking sockets"));
    for ([_][]const u8{
        "{\"jobs\":[{\"name\":\"sockets (non-blocking)\",\"step\":\"t\"}]}",
        "{\"configurations\":[{\"name\":\"non-blocking\",\"options\":{\"blocking\":false}}]}",
    }) |json| {
        try std.testing.expectError(error.AdvisoryJobName, plan(a, try parseJson(a, json), .ci));
        try std.testing.expect(std.mem.find(u8, problem, "(non-blocking): a job's name ends in `non-blocking)` only where") != null);
    }
}

test "an advisory job runs as declared, alone, says non-blocking in its name and carries its flag in the matrix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // relic's git-master leg: its tests against git's unreleased head, shown and not taken.
    const inputs = try parseJson(a,
        \\{"jobs":[
        \\ {"name":"git master","step":"ci-git-master","advisory":true,"shards":2,"timeout":30},
        \\ {"name":"conformance","step":"test","advisory":false}]}
    );
    var advisory: usize = 0;
    for (try plan(a, inputs, .ci)) |job| if (job.declared) {
        if (std.mem.eql(u8, job.step, "ci-git-master")) {
            advisory += 1;
            try std.testing.expectEqual(@as(?bool, true), job.advisory);
            try std.testing.expectEqualStrings(try a.print("git master shard {s} (non-blocking)", .{job.shard}), job.name);
            // Its run has its declared timeout, its job that and its other steps' budgets: it
            // never blocks, so its tier's minutes are not its bound.
            try std.testing.expectEqual(@as(?usize, 30), job.run_timeout);
            try std.testing.expectEqual(30 + advisory_overhead_minutes, job.job_timeout);
        } else {
            // One that says false is any declared job: its result is the run's.
            try std.testing.expectEqual(@as(?bool, null), job.advisory);
            try std.testing.expectEqual(@as(?usize, null), job.run_timeout);
            try std.testing.expectEqual(@as(usize, 10), job.job_timeout);
            try std.testing.expectEqualStrings("conformance", job.name);
        }
    };
    try std.testing.expectEqual(@as(usize, 2), advisory);
    const listed = try include(a, try plan(a, inputs, .ci));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, listed, "\"advisory\":true"));
    try std.testing.expect(std.mem.find(u8, listed, "\"advisory\":false") == null);
    // A timeout that leaves no room for the other steps' budgets within GitHub's 360 is refused.
    problem = "";
    try std.testing.expectError(error.InvalidDeclaredJob, plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"git master\",\"step\":\"t\",\"advisory\":true,\"timeout\":238}]}"), .ci));
    try std.testing.expectEqualStrings("jobs: git master: an advisory job's timeout is at most 232 minutes, which leaves its other steps' 128 within GitHub's 360", problem);
    // An advisory macOS job runs alone, a job of its own, and counts among the run's.
    const mac = try parseJson(a,
        \\{"jobs":[
        \\ {"name":"git master","step":"ci-git-master","advisory":true,"os":["macos-latest"],"tiers":["nightly"]},
        \\ {"name":"conformance","step":"test","os":["macos-latest"],"tiers":["nightly"]}]}
    );
    var alone = false;
    for (try plan(a, mac, .nightly)) |job| {
        if (job.advisory == true) alone = std.mem.eql(u8, job.step, "ci-git-master");
    }
    try std.testing.expect(alone);
    problem = "";
    try std.testing.expectError(error.InvalidDeclaredJob, plan(a, try parseJson(a, "{\"jobs\":[{\"name\":\"git master\",\"step\":\"t\",\"advisory\":1}]}"), .ci));
    try std.testing.expectEqualStrings("jobs: git master: advisory is true or false", problem);
}

test "an option the planner does not know, or a malformed step, is refused rather than ignored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "{\"lnad\":true}", "{\"package\":\"x\"}", "{\"portable_tests\":true}", "{\"compile_step\":3}", "{\"setup_step\":\"a b\"}" }) |bad|
        try std.testing.expect(std.meta.isError(plan(a, try parseJson(a, bad), .ci)));
    // A key no release of the planner reads is refused as unknown, by name, with no table of
    // keys an earlier preflight read.
    for ([_][]const u8{ "test_job_timeout", "portable_hosts" }) |unknown| {
        problem = "";
        try std.testing.expectError(error.UnknownWorkflowOption, plan(a, try parseJson(a, try a.print("{{\"{s}\":30}}", .{unknown})), .ci));
        try std.testing.expect(std.mem.find(u8, problem, unknown) != null);
    }
}

test "a fact the planner reads, and what preflight records, are refused in ci/workflow.json, each with where it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const facts: Facts = .{ .policy = .adapt, .zig = zig_version.releases[0], .fuzzed = true, .sdk_targets = &.{} };
    for ([_]struct { config: []const u8, said: []const u8 }{
        .{ .config = "{\"sdk_targets\":[]}", .said = "`sdk_targets` is not a key of this file: preflight reads it from the package's build" },
        .{ .config = "{\"fuzzed\":true}", .said = "`fuzzed` is not a key of this file: preflight reads it from build.zig.zon, which declares shakedown or not" },
        .{ .config = "{\"zig\":\"0.17.1\"}", .said = "`zig` is not a key of this file: preflight reads it from build.zig.zon's `.zig_version`, else its `.minimum_zig_version`" },
        .{ .config = "{\"policy\":\"family\"}", .said = "`policy` is not a key of this file: `policy` belongs in ci/preflight.json" },
        .{ .config = "{\"toolchain\":{}}", .said = "`toolchain` is not a key of this file: preflight writes it in ci/preflight.lock.json" },
        .{ .config = "{\"legs_seconds\":{}}", .said = "`legs_seconds` is not a key of this file: preflight writes it in ci/preflight.lock.json" },
    }) |case| {
        problem = "";
        try std.testing.expectError(error.UnknownWorkflowOption, plan(a, .{ .config = try src.parseValue(a, case.config), .facts = facts }, .ci));
        try std.testing.expectEqualStrings(case.said, problem);
    }
    // The family's policy decides the hardened profile, whatever the key would say.
    var family_facts = facts;
    family_facts.policy = .family;
    for ([_][]const u8{ "{\"hardened\":true}", "{\"hardened\":false}" }) |text| {
        problem = "";
        try std.testing.expectError(error.InvalidHardenedProfile, plan(a, .{ .config = try src.parseValue(a, text), .facts = family_facts }, .ci));
        try std.testing.expect(std.mem.startsWith(u8, problem, "hardened: every package's under `\"policy\": \"family\"`"));
    }
}

test "only the release tier's source checks hold every aegis-pack finding to the bar" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a, "{}");
    for ([_]Tier{ .ci, .release }) |tier| {
        const lint = for (try plan(a, inputs, tier)) |job| {
            if (std.mem.eql(u8, job.step, "lint")) break job;
        } else return error.NoLintJob;
        try std.testing.expectEqual(tier == .release, std.mem.find(u8, lint.args, "-Dci-release") != null);
    }
}

test "a compile is keyed on what changes it: release's source checks save the key ci's restore, and a package's own flag, a target or a directory is a key of its own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "\"build_args\":[\"-Dfeature=true\"],\"targets\":[\"x86_64-windows-msvc\",\"aarch64-macos\"]";
    const plain = try parseJson(a, "{" ++ base ++ "}");
    const quick = try parseJson(a, "{" ++ base ++ ",\"suite_args\":{\"ci\":[\"-Dref-formats=files\"]}}");
    const ci = try plan(a, plain, .ci);
    const release = try plan(a, plain, .release);
    // Every ci job's compile key is a release job's of the same step and name: a release run on
    // main saves each key a landing's ci run restores, the source checks' though release's
    // run them at its bar (`-Dci-release`, which only the checks' run takes). macOS's and
    // Windows' Debug suites are the ci tier's alone (`suiteMode`): the weekly ci run on main
    // saves their keys, and that of the snippets' job, whose lint reads fewer systems' code in ci.
    for (ci) |job| {
        try std.testing.expect(job.compile_key.?.len == 16);
        const same = for (release) |other| {
            if (std.mem.eql(u8, other.name, job.name) and std.mem.eql(u8, other.step, job.step)) break other;
        } else {
            const ci_only = std.mem.eql(u8, job.step, "ci-test") and suiteMode(job.os, .ci) != suiteMode(job.os, .release);
            if (!ci_only) return error.NoReleaseJob;
            continue;
        };
        try std.testing.expectEqual(std.mem.eql(u8, job.step, "snippets"), !std.mem.eql(u8, job.compile_key.?, same.compile_key.?));
        if (std.mem.eql(u8, job.step, "lint")) try std.testing.expect(!std.mem.eql(u8, job.args, same.args));
    }
    // The nightly's source checks hold the types half, so theirs is not ci's, which hold none.
    const nightly = (try plan(a, plain, .nightly))[0];
    for ([_]Job{ ci[0], nightly }) |job| try std.testing.expectEqualStrings("source checks", job.name);
    try std.testing.expect(!std.mem.eql(u8, ci[0].compile_key.?, nightly.compile_key.?));
    // A package's own flag changes what is compiled: ci's suites given suite_args are keys of
    // their own, and the source checks, which take none, are not.
    for (try plan(a, quick, .ci), ci) |given, none| {
        const suite = std.mem.eql(u8, given.step, "ci-test");
        try std.testing.expectEqual(suite, !std.mem.eql(u8, given.compile_key.?, none.compile_key.?));
    }
    // The cross compile's key says which targets it compiles, and which of them it builds whole.
    const crossKey = struct {
        fn of(jobs: []const Job) ?[]const u8 {
            for (jobs) |job| if (job.operation == .objects) return job.compile_key.?;
            return null;
        }
    }.of;
    const fewer = try parseJson(a, "{\"build_args\":[\"-Dfeature=true\"],\"targets\":[\"x86_64-windows-msvc\"]}");
    try std.testing.expect(!std.mem.eql(u8, crossKey(release).?, crossKey(try plan(a, fewer, .release)).?));
    var objects: Job = .{ .os = hosts[0], .name = "Cross compile", .operation = .objects, .targets = "riscv64-linux-musl x86_64-linux-gnu" };
    const unbuilt = try compileKey(a, objects);
    objects.built = "riscv64-linux-musl";
    const riscv = try compileKey(a, objects);
    try std.testing.expect(!std.mem.eql(u8, unbuilt, riscv));
    objects.built = "x86_64-linux-gnu";
    try std.testing.expect(!std.mem.eql(u8, riscv, try compileKey(a, objects)));
    // The run-only flag goes in any spelling; a flag that only starts like it stays.
    var job: Job = .{ .os = hosts[0], .name = "n", .args = "-Dfeature=true" };
    const bare = try compileKey(a, job);
    for ([_][]const u8{ "-Dfeature=true -Dci-release", "-Dci-release=true -Dfeature=true", "-Dfeature=true  -Dci-release=false" }) |args| {
        job.args = args;
        try std.testing.expectEqualStrings(bare, try compileKey(a, job));
    }
    job.args = "-Dfeature=true -Dci-releases";
    try std.testing.expect(!std.mem.eql(u8, bare, try compileKey(a, job)));
    job.args = "-Dfeature=true";
    job.directory = "sub";
    try std.testing.expect(!std.mem.eql(u8, bare, try compileKey(a, job)));
}

test "the fuzz job: the nightly tier's and a dispatched fuzz run's alone, where the build has its step, within its tier's minutes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fuzzed = try parseJson(a, "{\"fuzzed\":true,\"build_args\":[\"-Dsuite=released\"]}");
    const found = struct {
        fn job(jobs: []const Job) ?Job {
            for (jobs) |each| if (std.mem.eql(u8, each.step, "ci-fuzz")) return each;
            return null;
        }
    }.job;
    try std.testing.expect(found(try plan(a, fuzzed, .ci)) == null);
    try std.testing.expect(found(try plan(a, fuzzed, .release)) == null);
    const nightly = found(try plan(a, fuzzed, .nightly)).?;
    try std.testing.expectEqualStrings("fuzz", nightly.name);
    try std.testing.expectEqualStrings(hosts[0], nightly.os);
    try std.testing.expectEqual(@as(usize, 20), nightly.job_timeout);
    try std.testing.expect(nightly.setup);
    try std.testing.expectEqualStrings("-Dci-lint=false -Dci-bench-smoke=false -Dsuite=released -Dcpu=x86_64_v3", nightly.args);
    // A dispatched fuzz run is that job alone, the same job.
    const alone = try plan(a, fuzzed, .fuzz);
    try std.testing.expectEqual(@as(usize, 1), alone.len);
    try std.testing.expectEqualStrings(nightly.cache_key, alone[0].cache_key);
    // Ten minutes unless the configuration says; none where the build has no fuzz step (it
    // declares no shakedown), or its minutes are 0.
    try std.testing.expectEqual(@as(usize, 10), try fuzzMinutes(fuzzed.config));
    for ([_][]const u8{ "{}", "{\"fuzzed\":false}", "{\"fuzzed\":true,\"fuzz_minutes\":0}" }) |text| {
        const inputs = try parseJson(a, text);
        try std.testing.expect(found(try plan(a, inputs, .nightly)) == null);
        try std.testing.expectEqual(@as(usize, 0), (try plan(a, inputs, .fuzz)).len);
    }
    // Minutes a nightly job cannot hold beside its build, or none, are refused: a longer
    // campaign is a dispatched run's.
    for ([_][]const u8{ "{\"fuzz_minutes\":11}", "{\"fuzz_minutes\":-1}", "{\"fuzz_minutes\":\"10\"}" }) |text| {
        try std.testing.expectError(error.InvalidFuzzMinutes, plan(a, try parseJson(a, text), .nightly));
        try std.testing.expectError(error.InvalidFuzzMinutes, plan(a, try parseJson(a, text), .fuzz));
    }
}

test "the ci tier compiles the package's check in each configuration it declares, by its name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a, "{\"configurations\": [{\"name\": \"default\", \"options\": {\"http\": true, \"lfs\": true}}, {\"name\": \"neither\", \"options\": {\"http\": false, \"lfs\": false}, \"modules\": [\"relic\"]}, {\"name\": \"level-3\", \"options\": {\"level\": 3, \"mode\": \"fast\"}}]}");
    var found: usize = 0;
    for (try plan(a, inputs, .ci)) |job| {
        if (!std.mem.startsWith(u8, job.name, "check (")) continue;
        found += 1;
        try std.testing.expectEqualStrings("check", job.step);
        if (std.mem.eql(u8, baseName(job.name), "check (neither)")) try std.testing.expectEqualStrings("-Dci-lint=false -Dhttp=false -Dlfs=false", job.args);
        if (std.mem.eql(u8, baseName(job.name), "check (level-3)")) try std.testing.expectEqualStrings("-Dci-lint=false -Dlevel=3 -Dmode=fast", job.args);
    }
    try std.testing.expectEqual(@as(usize, 3), found);
    // None declared, none planned; the release tier, the ci tier's jobs and more, plans them too.
    for (try plan(a, try parseJson(a, "{}"), .ci)) |job| try std.testing.expect(!std.mem.startsWith(u8, job.name, "check ("));
    try std.testing.expectEqual(@as(usize, 1), jobsNamed(try plan(a, inputs, .release), "check (neither)"));
    // A name a job and a directory cannot take, or a value the job's arguments cannot carry, is refused.
    for ([_][]const u8{ "{\"configurations\": [{\"name\": \"no http\"}]}", "{\"configurations\": []}", "{\"configurations\": [{\"name\": \"x\", \"options\": {\"mode\": \"a b\"}}]}", "{\"configurations\": [{\"name\": \"x\", \"options\": {\"f\": 1.5}}]}" }) |text| {
        try std.testing.expectError(error.InvalidConfigurations, plan(a, try parseJson(a, text), .ci));
    }
    // As is a name another has, which its job and its consumer's directory would share.
    try std.testing.expectError(error.InvalidConfigurations, plan(a, try parseJson(a, "{\"configurations\": [{\"name\": \"neither\", \"options\": {\"http\": false}}, {\"name\": \"Neither\", \"options\": {\"lfs\": false}}]}"), .ci));
    try std.testing.expectEqualStrings("configurations: `Neither` has the name of an earlier one, case apart", problem);
}

test "a package that names no systems is planned as one naming every default system, job for job, and x86_64-macos is no default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "\"policy\":\"family\",\"fuzzed\":true,\"targets\":[\"aarch64-linux-gnu\",\"x86_64-windows-msvc\",\"x86_64-linux-musl\"],\"shards\":{\"riscv64\":2}";
    const named = "[\"x86_64-linux\",\"aarch64-macos\",\"x86_64-windows\",\"aarch64-linux\",\"aarch64-windows\",\"riscv64-linux\",\"x86_64-freebsd\"]";
    const plain = try parseJson(a, "{" ++ body ++ "}");
    const listed = try parseJson(a, "{" ++ body ++ ",\"systems\":" ++ named ++ "}");
    for (std.enums.values(Tier)) |tier| {
        const before = try plan(a, plain, tier);
        try std.testing.expectEqualStrings(try include(a, before), try include(a, try plan(a, listed, tier)));
        for (before) |job| try std.testing.expect(!std.mem.eql(u8, job.os, intel_mac_host));
    }
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "x86_64-linux", "aarch64-macos", "x86_64-windows", "aarch64-linux", "aarch64-windows", "riscv64-linux", "x86_64-freebsd" }), try supported(a, plain.config));
}

test "a package runs its suites on the systems it names and no other, and the configuration names no leg of one it leaves out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A platform layer that runs on the desktop systems: no riscv64 Linux, no FreeBSD, and the
    // Intel Mac taken by name.
    const inputs = try parseJson(a, "{\"policy\":\"family\",\"targets\":[\"x86_64-linux-musl\"],\"systems\":[\"x86_64-linux\",\"aarch64-linux\",\"aarch64-macos\",\"x86_64-macos\",\"x86_64-windows\",\"aarch64-windows\"]}");
    const nightly = try plan(a, inputs, .nightly);
    var intel: usize = 0;
    for (nightly) |job| {
        try std.testing.expectEqual(Machine.none, job.machine);
        if (std.mem.eql(u8, job.os, intel_mac_host)) intel += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), intel);
    try std.testing.expect(std.mem.find(u8, try include(a, nightly), "test (macos-26-intel, ReleaseSafe)") != null);
    // The Intel Mac takes its own toolchain, and is a macOS runner.
    try std.testing.expect(std.mem.find(u8, try toolchainRunners(a, nightly, "0.17.0"), "\"macos-intel-zig-0.17.0\"") != null);
    try std.testing.expectEqual(hostCount(nightly, hosts[1]) + 1, heldAtOnce(.nightly, nightly, .macos));
    for ([_]Tier{ .ci, .release }) |tier| for (try plan(a, inputs, tier)) |job| try std.testing.expect(!std.mem.eql(u8, job.os, intel_mac_host));
    // Each names where its suites run.
    const named = try supportedSystems(a, inputs.config);
    try std.testing.expectEqual(@as(usize, 6), named.len);
    try std.testing.expectEqualStrings("x86_64-macos", named[5].name);
    try std.testing.expectEqualStrings(intel_mac_host, named[5].runner);
    // musl's suite runs on the Linux runner, a system it names.
    try std.testing.expect(std.mem.find(u8, try include(a, nightly), "test (x86_64-linux-musl on ubuntu-latest, Debug)") != null);
    // A setting of a leg it leaves out is refused by name, as no job would read it.
    for ([_][]const u8{ "\"shards\":{\"freebsd\":2}", "\"compile_jobs\":{\"riscv64\":2}", "\"suite_args\":{\"riscv64\":[\"-Dx=1\"]}" }) |setting| {
        problem = "";
        try std.testing.expectError(error.InvalidSystems, plan(a, try parseJson(a, try a.print("{{\"systems\":[\"x86_64-linux\"],{s}}}", .{setting})), .ci));
        try std.testing.expect(std.mem.find(u8, problem, "a leg of a system `systems` leaves out") != null);
    }
    problem = "";
    try std.testing.expectError(error.InvalidSystems, plan(a, try parseJson(a, "{\"systems\":[\"x86_64-linux\"],\"nightly_suites\":[\"windows\"]}"), .ci));
    try std.testing.expect(std.mem.find(u8, problem, "nightly_suites: `windows` is a system") != null);
}

test "a package on no x86_64 Linux runs its landing's suite on the systems it names, and the Linux legs, coverage and Zig master go with Linux" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inputs = try parseJson(a, "{\"systems\":[\"aarch64-macos\",\"x86_64-macos\"]}");
    const ci = try plan(a, inputs, .ci);
    var suites: usize = 0;
    for (ci) |job| if (std.mem.eql(u8, job.step, "ci-test")) {
        suites += 1;
        try std.testing.expectEqualStrings(hosts[1], job.os);
    };
    try std.testing.expectEqual(@as(usize, 1), suites);
    for ([_]Tier{ .release, .nightly }) |tier| for (try plan(a, inputs, tier)) |job| {
        if (std.mem.eql(u8, job.step, "ci-test")) try std.testing.expect(runnerSystem(job.os).?.os == .macos);
        try std.testing.expect(!std.mem.eql(u8, job.step, "ci-coverage"));
    };
    // The source checks, compiles and links stay on Linux: they run none of the package's code.
    try std.testing.expectEqualStrings(hosts[0], ci[0].os);
    // The hardened runs and the fuzz job are Linux's: the profile, or a fuzzed package's
    // minutes, with no x86_64 Linux is refused by name.
    problem = "";
    try std.testing.expectError(error.InvalidSystems, plan(a, try parseJson(a, "{\"policy\":\"family\",\"systems\":[\"aarch64-macos\"]}"), .release));
    try std.testing.expect(std.mem.find(u8, problem, "the hardened profile") != null);
    try std.testing.expectError(error.InvalidSystems, plan(a, try parseJson(a, "{\"hardened\":true,\"systems\":[\"aarch64-macos\"]}"), .release));
    try std.testing.expectError(error.InvalidSystems, plan(a, try parseJson(a, "{\"fuzzed\":true,\"systems\":[\"aarch64-macos\"]}"), .ci));
    // A landing runs the suite somewhere: a package of the nightly's systems alone is refused.
    problem = "";
    try std.testing.expectError(error.InvalidSystems, plan(a, try parseJson(a, "{\"systems\":[\"aarch64-linux\",\"riscv64-linux\"]}"), .ci));
    try std.testing.expect(std.mem.find(u8, problem, "a landing runs the package's suite") != null);
    try std.testing.expectError(error.InvalidSystems, plan(a, try parseJson(a, "{\"systems\":[\"aarch64-macos\"],\"nightly_suites\":[\"macos\"]}"), .ci));
}

test "the lint configures the build of each system the package runs on that no target names, but this machine's" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { config: []const u8, configured: []const []const u8, left: []const u8 }{
        // No target at all: a module only the Windows build adds is still read, on a Mac.
        .{ .config = "{\"systems\":[\"x86_64-linux\",\"aarch64-macos\",\"x86_64-windows\"]}", .configured = &.{}, .left = "x86_64-linux x86_64-windows" },
        .{ .config = "{\"systems\":[\"x86_64-linux\",\"aarch64-macos\",\"x86_64-windows\"]}", .configured = &.{"x86_64-windows-gnu"}, .left = "x86_64-linux" },
        // A version in the triple is the same system; another CPU's target is not.
        .{ .config = "{\"systems\":[\"x86_64-linux\",\"x86_64-windows\"]}", .configured = &.{ "x86_64-linux.5.10-gnu", "aarch64-windows-gnu" }, .left = "x86_64-windows" },
        .{ .config = "{}", .configured = &.{ "x86_64-linux-gnu", "aarch64-linux-gnu", "x86_64-windows-gnu", "aarch64-windows-gnu" }, .left = "riscv64-linux x86_64-freebsd" },
    }) |case| {
        const left = try unmapped(a, (try parseJson(a, case.config)).config, case.configured, .macos, .aarch64);
        const names = try a.alloc([]const u8, left.len);
        for (names, left) |*name, system| name.* = system.name;
        try std.testing.expectEqualStrings(case.left, try std.mem.join(a, " ", names));
    }
}

test "systems is a list of the systems preflight proves, each once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "[]", "\"x86_64-linux\"", "[\"x86_64-linux\",\"x86_64-linux\"]", "[\"x86_64-linux\",\"sparc64-linux\"]", "[\"x86_64-linux\",1]", "[\"x86_64-linux-gnu\"]" }) |value| {
        problem = "";
        try std.testing.expectError(error.InvalidSystems, plan(a, try parseJson(a, try a.print("{{\"systems\":{s}}}", .{value})), .ci));
        try std.testing.expect(std.mem.startsWith(u8, problem, "systems: "));
    }
    problem = "";
    try std.testing.expectError(error.InvalidSystems, plan(a, try parseJson(a, "{\"systems\":[\"x86_64-netbsd\"]}"), .ci));
    try std.testing.expect(std.mem.find(u8, problem, "`x86_64-netbsd` is no system preflight runs a suite on: x86_64-linux, aarch64-macos, x86_64-windows, aarch64-linux, aarch64-windows, riscv64-linux, x86_64-freebsd or x86_64-macos") != null);
}
