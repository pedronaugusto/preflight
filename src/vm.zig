//! `-Dci-vm`: the tests and programs a build runs for a target no hosted runner
//! is run on that target's own kernel. riscv64 Linux's is booted under QEMU's
//! system emulation, not under its user mode, which emulates one process and
//! leaves out what a kernel does (process reaping, pidfds, io_uring, file maps):
//! Alpine Linux's kernel and root file system, with preflight's own first process
//! (vm/guest.zig) and host side (vm/host.zig). x86_64 FreeBSD's is FreeBSD's
//! kernel and notoolchain image under KVM, with vm/freebsd/guest.zig and
//! vm/freebsd.zig (`ci-vm=freebsd`, an x86_64 Linux host's only). Each machine is pinned
//! by hash in preflight's manifest and fetched only by a build that runs on it.
const std = @import("std");
const builtin = @import("builtin");
const configure = @import("configure.zig");
const held = @import("held.zig");
const Tool = @import("tool.zig").Tool;
const toolchain_name = @import("toolchain_name.zig");

/// How many times slower a test runs on the machine than on the host, at most:
/// QEMU translates every instruction of a whole system, on one host thread per
/// processor it emulates, where a riscv64 board runs it natively. The watchdog's
/// bound scales by it.
pub const slowdown = 10;

/// preflight-vm, the machines' host side, and each machine's first process, as a build takes
/// them: compiled here, or the ones the hosted runner's toolchain holds in `prebuilt`, the
/// directory of its checks (the toolchain step builds them for each Linux runner, `runner_name`
/// and `guestName`). Compiled in each VM job they cost about 46 and 26 s, on the path to
/// the machine's first boot where the package's own compiles are shorter (aegis's riscv64 and
/// FreeBSD jobs in one nightly: 44 and 28 s against its longest test compile's 21).
pub const Programs = union(enum) {
    compiled,
    prebuilt: []const u8,
};

/// preflight-vm's name in the toolchain.
pub const runner_name = toolchain_name.vm_host;

/// `kind`'s machine's first process's name in the toolchain.
pub fn guestName(kind: Kind) []const u8 {
    return switch (kind) {
        .riscv64_linux => toolchain_name.vm_guests[0],
        .x86_64_freebsd => toolchain_name.vm_guests[1],
    };
}

/// The trees each machine is given under its `/usr/local` (`Config.vm_trees`), by machine:
/// each holds programs built for its machine's target, and no machine is given another's.
pub const Trees = struct {
    /// The riscv64 Linux machine's.
    riscv64: []const std.Build.LazyPath = &.{},
    /// The x86_64 FreeBSD machine's.
    freebsd: []const std.Build.LazyPath = &.{},

    /// `kind`'s trees alone.
    pub fn of(trees: Trees, kind: Kind) []const std.Build.LazyPath {
        return switch (kind) {
            .riscv64_linux => trees.riscv64,
            .x86_64_freebsd => trees.freebsd,
        };
    }
};

/// The step that holds every machine's trees.
pub const trees_step = "vm-trees";

/// Declares `vm-trees` on `b` over `trees`, where there is one. A machine is given them only under
/// `-Dci-vm`; this step holds them in every build, as the lint and `ci-check` read the programs
/// that the build's steps hold. Called before those walks.
pub fn holdTrees(b: *std.Build, trees: Trees) void {
    if (trees.riscv64.len == 0 and trees.freebsd.len == 0) return;
    const step = configure.claim(b, trees_step, "Build the trees each test machine is given (vm_trees), as -Dci-vm puts them on it");
    for ([_][]const std.Build.LazyPath{ trees.riscv64, trees.freebsd }) |given| for (given) |tree| tree.addStepDependencies(step);
}

test "each machine is given its own trees and no other's: a FreeBSD tree goes to the FreeBSD machine alone" {
    // relic's git-lfs, held to 3.8.0: one built for riscv64 Linux, one for FreeBSD, which its LFS
    // tests on the FreeBSD machine had no way to be given.
    const riscv64: []const std.Build.LazyPath = &.{.{ .relative = .{ .base = .cwd, .sub_path = "lfs-riscv64" } }};
    const freebsd: []const std.Build.LazyPath = &.{.{ .relative = .{ .base = .cwd, .sub_path = "lfs-freebsd" } }};
    const trees: Trees = .{ .riscv64 = riscv64, .freebsd = freebsd };
    try std.testing.expectEqualStrings("lfs-freebsd", trees.of(.x86_64_freebsd)[0].relative.sub_path);
    try std.testing.expectEqual(@as(usize, 1), trees.of(.x86_64_freebsd).len);
    try std.testing.expectEqualStrings("lfs-riscv64", trees.of(.riscv64_linux)[0].relative.sub_path);
    try std.testing.expectEqual(@as(usize, 1), trees.of(.riscv64_linux).len);
    const only_freebsd: Trees = .{ .freebsd = freebsd };
    try std.testing.expectEqual(@as(usize, 0), only_freebsd.of(.riscv64_linux).len);
}

/// Puts a machine in front of each run under `tests` of an artifact built for a
/// target no runner is: riscv64 Linux's (vm/host.zig), or x86_64 FreeBSD's
/// (vm/freebsd.zig), which runs under KVM and so is refused by name on a host
/// other than x86_64 Linux. `pkg` is the preflight whose sources and pins the machines
/// come from, each fetched only when a run needs it; `packages` are the Alpine
/// packages installed on the riscv64 machine beside its minimal system, and each machine's
/// `trees` go under its own `/usr/local`. Every machine is given the package's held git (`git` in its
/// ci/workflow.json), built for that machine (`heldGit`). Called after every other part of
/// the gate has added its runs.
///
/// Where the build is configured to be read and not run (`boots` false, `-Dci-bound=false`), it
/// refuses by name what it refuses here and makes no machine, so it asks for none of a
/// machine's pins: lint configures the nightly tier's builds on every source checks job, and
/// each fetched kernels, images and a Zig no step of it runs (37 to 81 s of a job that had not
/// cached them, 7 s of one that had).
pub fn add(b: *std.Build, tests: *std.Build.Step, package: *std.Build, pkg: *std.Build, tool: Tool, programs: Programs, host: std.Build.ResolvedTarget, packages: []const []const u8, trees: Trees, boots: bool) void {
    const holds_git = held.named(package);
    for (packages) |entry| if (refusal(entry, holds_git)) |reason| {
        tests.dependOn(&b.addFail(b.fmt("vm_packages: {s}: {s}", .{ entry, reason })).step);
        return;
    };
    var runs: Runs = .initFill(.empty);
    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    visit(b, tests, &runs, &seen);
    if (runs.get(.riscv64_linux).items.len > 0) {
        if (refusesZig(b, tests, pkg, .riscv64_linux, runs.get(.riscv64_linux).items)) return;
        if (boots) {
            const machine = riscv64Machine(b, package, pkg, tool, programs, host, packages, holds_git, trees.of(.riscv64_linux)) orelse return;
            const zig = guestZig(b, pkg, .riscv64_linux, runs.get(.riscv64_linux).items);
            if (zig == .unavailable) return;
            for (runs.get(.riscv64_linux).items) |run| machine.wrap(b, run, zig.given());
        }
    }
    if (runs.get(.x86_64_freebsd).items.len > 0) {
        if (host.result.os.tag != .linux or host.result.cpu.arch != .x86_64) {
            tests.dependOn(configure.hostRefusal(b, "ci-vm=freebsd: the FreeBSD machine is x86_64 under KVM, which only an x86_64 Linux host runs; it runs on the nightly tier's x86_64 Linux runner"));
            return;
        }
        if (refusesZig(b, tests, pkg, .x86_64_freebsd, runs.get(.x86_64_freebsd).items) or !boots) return;
        const machine = freebsdMachine(b, package, pkg, tool, programs, host, holds_git, trees.of(.x86_64_freebsd)) orelse return;
        const zig = guestZig(b, pkg, .x86_64_freebsd, runs.get(.x86_64_freebsd).items);
        if (zig == .unavailable) return;
        for (runs.get(.x86_64_freebsd).items) |run| machine.wrap(b, run, zig.given());
    }
}

/// The dependency of preflight's manifest that pins `kind`'s machine's own Zig at `version`,
/// ziglang.org's release build for the machine's target: one for each Zig release preflight
/// verifies (`zig_version.releases`), so a run of either Zig is given its own on the machine.
pub fn guestZigName(a: std.mem.Allocator, kind: Kind, version: []const u8) ![]const u8 {
    const name = try a.print("zig_{s}_{s}", .{ switch (kind) {
        .riscv64_linux => "riscv64_linux",
        .x86_64_freebsd => "x86_64_freebsd",
    }, version });
    std.mem.replaceScalar(u8, name, '.', '_');
    return name;
}

test "each machine's own Zig is pinned for every Zig release preflight verifies, and for no other" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const manifest = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "build.zig.zon", a, .limited(1 << 20));
    for (std.enums.values(Kind)) |kind| for (@import("zig_version.zig").releases) |release| {
        const name = try guestZigName(a, kind, release);
        if (std.mem.find(u8, manifest, try a.print(".{s} = .{{", .{name})) == null) {
            std.debug.print("build.zig.zon pins no .{s}\n", .{name});
            return error.TestUnexpectedResult;
        }
        // Its archive is that release's, for the machine's target.
        const at = std.mem.find(u8, manifest, try a.print(".{s} = .{{", .{name})).?;
        try std.testing.expect(std.mem.find(u8, manifest[at..][0..256], try a.print("/download/{s}/zig-", .{release})) != null);
    };
    try std.testing.expectEqualStrings("zig_x86_64_freebsd_0_17_1", try guestZigName(a, .x86_64_freebsd, "0.17.1"));
}

/// The machine's own Zig, a directory holding `zig` and `lib`, where one of `runs` names the
/// build's Zig: an argument that is the build's Zig is the machine's Zig, for the machine's
/// target. glint's soundness suite takes
/// `.zig_exe` and compiles every case with it, and the host's x86_64 Linux Zig ended
/// InvalidExe on both machines.
const GuestZig = union(enum) {
    /// No run names the build's Zig, so nothing is fetched and every run keeps its arguments.
    unnamed,
    /// The machine's Zig's directory.
    machine: std.Build.LazyPath,
    /// No machine is made: its Zig is not fetched yet, and the build configures again once it
    /// lands.
    unavailable,

    /// The Zig a machine's runs are given, null where they keep their own arguments.
    fn given(zig: GuestZig) ?std.Build.LazyPath {
        return switch (zig) {
            .unnamed, .unavailable => null,
            .machine => |path| path,
        };
    }
};

/// Refuses, by name, runs that name the build's Zig where preflight pins no Zig of its version
/// for the machine: the machine's Zig is the build's own release, and a build of another (Zig
/// master) has none. Whether it did.
fn refusesZig(b: *std.Build, tests: *std.Build.Step, pkg: *std.Build, kind: Kind, runs: []const *std.Build.Step.Run) bool {
    const named = for (runs) |run| {
        if (namesZig(b, run)) break true;
    } else false;
    if (!named or pinned(pkg, guestZigName(b.allocator, kind, builtin.zig_version_string) catch @panic("OOM"))) return false;
    tests.dependOn(&b.addFail(b.fmt("ci-vm: a run names the build's Zig, {s}, and preflight pins the machine's own Zig only for the releases it verifies ({s}): build with one of them", .{ builtin.zig_version_string, @import("zig_version.zig").supported })).step);
    return true;
}

fn guestZig(b: *std.Build, pkg: *std.Build, kind: Kind, runs: []const *std.Build.Step.Run) GuestZig {
    for (runs) |run| {
        if (!namesZig(b, run)) continue;
        // Fetched on first use: a build that asks for it configures again once it lands. Zig
        // roots the package at the release archive's one top directory.
        const release = pkg.dependencyLazy(guestZigName(b.allocator, kind, builtin.zig_version_string) catch @panic("OOM"), .{}) catch return .unavailable;
        return .{ .machine = release.path(".") };
    }
    return .unnamed;
}

/// Whether preflight's manifest declares the dependency `name`.
fn pinned(pkg: *std.Build, name: []const u8) bool {
    for (pkg.available_deps) |dep| if (std.mem.eql(u8, dep[0], name)) return true;
    return false;
}

/// Whether one of `run`'s arguments is the build's Zig.
fn namesZig(b: *std.Build, run: *const std.Build.Step.Run) bool {
    for (run.argv.items) |arg| switch (arg) {
        .lazy_path, .decorated_directory => |path| switch (path.lazy_path) {
            .relative => |relative| if (relative.base == .zig_exe) return true,
            else => {},
        },
        .bytes => |bytes| if (std.mem.eql(u8, bytes, b.graph.zig_exe)) return true,
        else => {},
    };
    return false;
}

/// `arg` as the machine has it: the build's Zig and the paths in its library are the
/// machine's Zig's (`zig`, the directory from `guestZig`), absolute, so the machine binds
/// them; every other argument as it is.
fn guestArg(b: *std.Build, arg: std.Build.Step.Run.Arg, zig: std.Build.LazyPath) std.Build.Step.Run.Arg {
    return switch (arg) {
        .lazy_path => |path| .{ .lazy_path = guestPath(b, path, zig) },
        .decorated_directory => |path| .{ .decorated_directory = guestPath(b, path, zig) },
        .bytes => |bytes| if (std.mem.eql(u8, bytes, b.graph.zig_exe)) std.Build.Step.Run.Arg{ .lazy_path = .{ .prefix = "", .lazy_path = zig.path(b, "zig"), .suffix = "", .make_absolute = true } } else arg,
        else => arg,
    };
}

fn guestPath(b: *std.Build, path: std.Build.Step.Run.DecoratedLazyPath, zig: std.Build.LazyPath) std.Build.Step.Run.DecoratedLazyPath {
    const relative = switch (path.lazy_path) {
        .relative => |relative| relative,
        else => return path,
    };
    var guest = path;
    guest.lazy_path = switch (relative.base) {
        .zig_exe => zig.path(b, "zig"),
        .zig_lib => zig.path(b, if (relative.sub_path.len == 0) "lib" else b.pathJoin(&.{ "lib", relative.sub_path })),
        else => return path,
    };
    guest.make_absolute = true;
    return guest;
}

/// The machine a run's target needs.
pub const Kind = enum {
    riscv64_linux,
    x86_64_freebsd,

    /// Whether QEMU emulates the machine's CPU instruction by instruction, where the other runs
    /// on the host's own under KVM. An emulated machine's tests run one at a time: the bound each
    /// is held to (`slowdown`) is one test's with the machine to itself.
    pub fn isEmulated(kind: Kind) bool {
        return switch (kind) {
            .riscv64_linux => true,
            .x86_64_freebsd => false,
        };
    }

    /// The machine's system, as the package's held git is built for it (`heldGit`).
    pub fn system(kind: Kind) []const u8 {
        return switch (kind) {
            .riscv64_linux => "riscv64-linux-musl",
            .x86_64_freebsd => "x86_64-freebsd",
        };
    }
};

/// The package's held git built for `kind`'s machine with zig cc, as every held git is, and
/// kept in the store: a tree the machine's image puts under `/usr/local`, where its first
/// process names its git in PREFLIGHT_GIT. Every machine a package's tests run on is given it,
/// as every hosted job is (`preflight prepare --held-git`): the FreeBSD machine had none, and
/// relic's check of its held git found no git there. Null while its
/// sources are fetched.
fn heldGit(b: *std.Build, package: *std.Build, pkg: *std.Build, tool: Tool, kind: Kind) ?std.Build.LazyPath {
    const build = held.run(b, package, pkg, tool, kind.system()) orelse return null;
    build.addArg("--copy-to");
    return build.addOutputDirectoryArg2("held-git", .{});
}

/// Compiles under preflight's own `check`, running nothing, what only a `-Dci-vm` build would
/// otherwise build: preflight-vm, the machines' host side, for x86_64 Linux, the one host that
/// runs both machines, and each machine's first process. Those builds run on the hosted x86_64
/// Linux runner alone, so code no Mac compiles broke first in a consumer's release run
/// (preflight 4b63ed1's preflight-vm did not compile there); compiled in preflight's gate, on
/// every host, it is built before any consumer runs it. A package's `check` compiles none of
/// it: the programs are preflight's, and their codecs (warp, hold) are fetched only by a build
/// that boots a machine. Neither needs a machine's pins or an image.
pub fn addCheck(b: *std.Build, pkg: *std.Build, check: *std.Build.Step) void {
    const linux = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux });
    check.dependOn(&b.addObject(.{ .name = "preflight-vm", .root_module = hostModule(b, pkg, linux) orelse return }).step);
    for ([_]Kind{ .riscv64_linux, .x86_64_freebsd }) |kind| check.dependOn(&b.addObject(.{ .name = "preflight-vm-init", .root_module = guestModule(b, pkg, kind) orelse return }).step);
}

/// A machine's first process, preflight's own (vm/guest.zig, vm/freebsd/guest.zig), for that
/// machine's target; null until warp, its gzip, is fetched. It needs no image to compile:
/// `addCheck` compiles both, so the code a machine boots is built, and linted, on every host,
/// not only under `-Dci-vm`.
pub fn guestModule(b: *std.Build, pkg: *std.Build, kind: Kind) ?*std.Build.Module {
    const target = switch (kind) {
        .riscv64_linux => b.resolveTargetQuery(.{ .cpu_arch = .riscv64, .os_tag = .linux, .abi = .none }),
        .x86_64_freebsd => b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .freebsd }),
    };
    return b.createModule(.{
        .root_source_file = pkg.path(switch (kind) {
            .riscv64_linux => "src/vm/guest.zig",
            .x86_64_freebsd => "src/vm/freebsd/guest.zig",
        }),
        .target = target,
        .optimize = .safe,
        .link_libc = kind == .x86_64_freebsd,
        .imports = &.{
            .{ .name = "aegis", .module = pkg.dependency("aegis", .{ .target = target, .optimize = .safe }).module("aegis") },
            .{ .name = "warp", .module = (pkg.dependencyLazy("warp", .{ .target = target, .optimize = .safe }) catch return null).module("warp") },
            // Both machines' one writer of the run user's account, one reader of the host's input,
            // and one reader of the run, as the host writes it.
            .{ .name = "account", .module = b.createModule(.{ .root_source_file = pkg.path("src/vm/account.zig"), .target = target, .optimize = .safe }) },
            .{ .name = "frames", .module = b.createModule(.{ .root_source_file = pkg.path("src/vm/frames.zig"), .target = target, .optimize = .safe }) },
            .{ .name = "described", .module = b.createModule(.{ .root_source_file = pkg.path("src/vm/described.zig"), .target = target, .optimize = .safe }) },
        },
    });
}

/// The runs each machine takes.
const Runs = std.EnumArray(Kind, std.ArrayList(*std.Build.Step.Run));

fn runner(b: *std.Build, pkg: *std.Build, programs: Programs, host: std.Build.ResolvedTarget) ?Tool {
    return switch (programs) {
        .compiled => .{ .compiled = b.addExecutable(.{ .name = runner_name, .root_module = hostModule(b, pkg, host) orelse return null }) },
        .prebuilt => |dir| .{ .prebuilt = b.pathJoin(&.{ dir, runner_name }) },
    };
}

/// `kind`'s machine's first process: compiled here, or the toolchain's.
fn firstProcess(b: *std.Build, pkg: *std.Build, programs: Programs, kind: Kind) ?std.Build.LazyPath {
    return switch (programs) {
        .compiled => b.addExecutable(.{ .name = "preflight-vm-init", .root_module = guestModule(b, pkg, kind) orelse return null }).getEmittedBin(),
        .prebuilt => |dir| b.graph.cwdRelativePath(b.pathJoin(&.{ dir, guestName(kind) })),
    };
}

/// preflight-vm's module, the machines' host side (vm/host.zig), for `target`; null until warp
/// and hold, its gzip and tar, are fetched.
pub fn hostModule(b: *std.Build, pkg: *std.Build, target: std.Build.ResolvedTarget) ?*std.Build.Module {
    return b.createModule(.{
        .root_source_file = pkg.path("src/vm/host.zig"),
        .target = target,
        .optimize = .safe,
        .imports = &.{
            .{ .name = "aegis", .module = pkg.dependency("aegis", .{ .target = target, .optimize = .safe }).module("aegis") },
            .{ .name = "warp", .module = (pkg.dependencyLazy("warp", .{ .target = target, .optimize = .safe }) catch return null).module("warp") },
            .{ .name = "hold", .module = (pkg.dependencyLazy("hold", .{ .target = target, .optimize = .safe }) catch return null).module("hold") },
            .{ .name = "ensign", .module = (pkg.dependencyLazy("ensign", .{ .target = target, .optimize = .safe }) catch return null).module("ensign") },
            .{ .name = "conduit", .module = (pkg.dependencyLazy("conduit", .{ .target = target, .optimize = .safe }) catch return null).module("conduit") },
            .{ .name = "strand", .module = (pkg.dependencyLazy("strand", .{ .target = target, .optimize = .safe }) catch return null).module("strand") },
        },
    });
}

/// The riscv64 Linux machine: Alpine's kernel and root file system with preflight's
/// first process, the packages installed on it and the package's held git; null until its
/// pins are fetched.
fn riscv64Machine(b: *std.Build, package: *std.Build, pkg: *std.Build, tool: Tool, programs: Programs, host: std.Build.ResolvedTarget, packages: []const []const u8, holds_git: bool, trees: []const std.Build.LazyPath) ?Machine {
    // Fetched on first use: a build that asks for the machine configures again once they land.
    const alpine = pkg.dependencyLazy("alpine_riscv64", .{}) catch return null;
    const rootfs = pkg.dependencyLazy("alpine_riscv64_rootfs", .{}) catch return null;
    const init = firstProcess(b, pkg, programs, .riscv64_linux) orelse return null;
    const vm = runner(b, pkg, programs, host) orelse return null;
    const boot = vm.generate(b);
    boot.addArg("image");
    boot.addDirectoryArg2(alpine.path("."), .{});
    boot.addDirectoryArg2(rootfs.path("."), .{});
    boot.addFileArg(init);
    const kernel = boot.addOutputFileArg2("Image", .{});
    const base = boot.addOutputFileArg2("initrd.cpio", .{});
    const initrd = if (packages.len == 0) base else installed: {
        const install = vm.generate(b);
        install.addArg("install");
        install.addFileArg(kernel);
        install.addFileArg(base);
        install.addDirectoryArg2(rootfs.path("."), .{});
        const out = install.addOutputFileArg2("initrd-packages.cpio", .{});
        install.addArgs(packages);
        break :installed out;
    };
    const image = if (!holds_git) initrd else with_git: {
        const tree = heldGit(b, package, pkg, tool, .riscv64_linux) orelse return null;
        const add_git = vm.generate(b);
        add_git.addArg("overlay");
        add_git.addFileArg(initrd);
        add_git.addDirectoryArg2(tree, .{});
        break :with_git add_git.addOutputFileArg2("initrd-git.cpio", .{});
    };
    // The package's own trees, each over what came before it: one put later wins a path two share.
    var with_trees = image;
    for (trees, 0..) |tree, i| {
        const add_tree = vm.generate(b);
        add_tree.addArg("overlay");
        add_tree.addFileArg(with_trees);
        add_tree.addDirectoryArg2(tree, .{});
        with_trees = add_tree.addOutputFileArg2(b.fmt("initrd-tree{d}.cpio", .{i}), .{});
    }
    return .{ .runner = vm, .command = "run", .kernel = kernel, .image = with_trees };
}

/// The x86_64 FreeBSD machine: FreeBSD's kernel set and notoolchain image with
/// preflight's first process (vm/freebsd/guest.zig) and the package's held git; null until
/// its pins are fetched.
fn freebsdMachine(b: *std.Build, package: *std.Build, pkg: *std.Build, tool: Tool, programs: Programs, host: std.Build.ResolvedTarget, holds_git: bool, trees: []const std.Build.LazyPath) ?Machine {
    const kernel_set = pkg.dependencyLazy("freebsd_amd64_kernel", .{}) catch return null;
    const image = pkg.dependencyLazy("freebsd_amd64_notoolchain", .{}) catch return null;
    const init = firstProcess(b, pkg, programs, .x86_64_freebsd) orelse return null;
    const vm = runner(b, pkg, programs, host) orelse return null;
    const make = vm.generate(b);
    make.addArg("freebsd-image");
    make.addDirectoryArg2(kernel_set.path("."), .{});
    make.addDirectoryArg2(image.path("."), .{});
    make.addFileArg(init);
    const kernel = make.addOutputFileArg2("kernel", .{});
    const root = make.addOutputFileArg2("root.iso", .{});
    if (holds_git) make.addDirectoryArg2(heldGit(b, package, pkg, tool, .x86_64_freebsd) orelse return null, .{});
    // The package's own trees for the machine, after its held git: one put later wins a path two
    // share, as on the riscv64 machine.
    for (trees) |tree| make.addDirectoryArg2(tree, .{});
    return .{ .runner = vm, .command = "freebsd-run", .kernel = kernel, .image = root };
}

const Machine = struct {
    runner: Tool,
    /// preflight-vm's command for one run on it.
    command: []const u8,
    kernel: std.Build.LazyPath,
    /// The riscv64 machine's initrd, the FreeBSD one's root image.
    image: std.Build.LazyPath,

    /// `preflight-vm <command> <kernel> <image>` in front of the run's own command
    /// line, whose program and arguments the machine receives as they are, but for the
    /// build's Zig, which is the machine's own (`zig`, from `guestZig`; null where no run
    /// names it).
    fn wrap(machine: Machine, b: *std.Build, run: *std.Build.Step.Run, zig: ?std.Build.LazyPath) void {
        const own = b.allocator.dupe(std.Build.Step.Run.Arg, run.argv.items) catch @panic("OOM");
        if (zig) |guest| for (own) |*arg| {
            arg.* = guestArg(b, arg.*, guest);
        };
        run.argv.clearRetainingCapacity();
        switch (machine.runner) {
            .compiled => |compile| run.addArtifactArg2(compile, .{}),
            .prebuilt => |path| run.addFileArg(b.graph.cwdRelativePath(path)),
        }
        run.addArg(machine.command);
        run.addFileArg(machine.kernel);
        run.addFileArg(machine.image);
        run.argv.appendSlice(b.graph.arena, own) catch @panic("OOM");
    }
};

fn visit(b: *std.Build, step: *std.Build.Step, runs: *Runs, seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void)) void {
    if ((seen.getOrPut(b.allocator, step) catch @panic("OOM")).found_existing) return;
    for (step.dependencies.items) |child| visit(b, child, runs, seen);
    const run = step.cast(std.Build.Step.Run) orelse return;
    if (run.argv.items.len == 0 or run.argv.items[0] != .artifact) return;
    const target = run.argv.items[0].artifact.artifact.root_module.resolved_target.?.result;
    const kind = machineFor(target, b.graph.host.result) orelse return;
    runs.getPtr(kind).append(b.allocator, run) catch @panic("OOM");
}

/// Why a `vm_packages` entry is refused, or null. An entry is a package of the release's
/// repositories, as apk names it (`openssl`, `bash=5.3.3-r1`). A tagged repository is
/// refused: edge keeps no build a pin names once it has the next (relic's
/// `git@edge=2.56.0-r0` stopped the machine being made when edge moved to 2.56.1), so a
/// pin from it always rots. git is refused beside the package's held git, which the
/// machine has already, built from git's own release.
pub fn refusal(entry: []const u8, holds_git: bool) ?[]const u8 {
    if (std.mem.findScalar(u8, entry, '@') != null) return "a package comes from the release's repositories: edge drops the build a pin names; for git, name the held git (`preflight held-git-pin <version>`), built from git's own release";
    const name = entry[0 .. std.mem.findAny(u8, entry, "<>=~") orelse entry.len];
    if (holds_git and std.mem.eql(u8, name, "git")) return "the machine has the package's held git (ci/workflow.json's git); a second git would shadow it";
    return null;
}

test "a package comes from the release, never edge, and git is the held one where the package holds one" {
    try std.testing.expectEqual(null, refusal("git", false));
    try std.testing.expectEqual(null, refusal("bash=5.3.3-r1", true));
    try std.testing.expect(refusal("git", true) != null);
    try std.testing.expect(refusal("git=2.54.0-r0", true) != null);
    try std.testing.expect(refusal("git@edge=2.56.0-r0", false) != null);
    try std.testing.expect(refusal("openssl@testing", false) != null);
}

/// The machine a run for `target` needs on `host`, or null for one the host runs itself.
pub fn machineFor(target: std.Target, host: std.Target) ?Kind {
    if (target.os.tag == .linux and target.cpu.arch == .riscv64 and !(host.os.tag == .linux and host.cpu.arch == .riscv64)) return .riscv64_linux;
    if (target.os.tag == .freebsd and target.cpu.arch == .x86_64 and !(host.os.tag == .freebsd and host.cpu.arch == .x86_64)) return .x86_64_freebsd;
    return null;
}

test "a riscv64 Linux or x86_64 FreeBSD run on another host needs its machine" {
    const riscv = try std.zig.system.resolveTargetQuery(std.testing.io, .{ .cpu_arch = .riscv64, .os_tag = .linux, .abi = .musl });
    const arm = try std.zig.system.resolveTargetQuery(std.testing.io, .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .gnu });
    const x86 = try std.zig.system.resolveTargetQuery(std.testing.io, .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu });
    const mac = try std.zig.system.resolveTargetQuery(std.testing.io, .{ .cpu_arch = .aarch64, .os_tag = .macos });
    const freebsd = try std.zig.system.resolveTargetQuery(std.testing.io, .{ .cpu_arch = .x86_64, .os_tag = .freebsd });
    const arm_freebsd = try std.zig.system.resolveTargetQuery(std.testing.io, .{ .cpu_arch = .aarch64, .os_tag = .freebsd });
    try std.testing.expectEqual(Kind.riscv64_linux, machineFor(riscv, arm).?);
    try std.testing.expectEqual(Kind.riscv64_linux, machineFor(riscv, mac).?);
    try std.testing.expect(Kind.riscv64_linux.isEmulated() and !Kind.x86_64_freebsd.isEmulated());
    try std.testing.expectEqual(null, machineFor(riscv, riscv));
    try std.testing.expectEqual(null, machineFor(arm, mac));
    try std.testing.expectEqual(Kind.x86_64_freebsd, machineFor(freebsd, x86).?);
    try std.testing.expectEqual(Kind.x86_64_freebsd, machineFor(freebsd, mac).?);
    try std.testing.expectEqual(null, machineFor(freebsd, freebsd));
    // No machine runs aarch64 FreeBSD: its build compiles it and runs nothing.
    try std.testing.expectEqual(null, machineFor(arm_freebsd, x86));
}
