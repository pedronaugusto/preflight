//! A hosted job's test machine, made ready on its x86_64 Linux runner (`preflight machine`):
//! QEMU's system emulation for it, the one package installed, from what an earlier run on a runner
//! with the same packages downloaded or from Ubuntu's own repositories alone, named in the job's
//! summary with its seconds; for FreeBSD under KVM, /dev/kvm opened to the job's user by a udev
//! rule. The machine's own run refuses a host it cannot boot on (`vm/freebsd.zig`'s `hostRefusal`: KVM, and the CPU's
//! invariant TSC, as the CPU itself says). Each command is run with its arguments, no shell.
const std = @import("std");
const builtin = @import("builtin");
const src = @import("source.zig");
const seam = @import("input.zig");
const matrix = @import("matrix.zig");
const phases = @import("phases.zig");
const progress = @import("progress.zig");

/// The machines a job runs its tests on under QEMU.
pub const Kind = enum { riscv64, freebsd };

/// Where Ubuntu keeps its own repositories since 24.04, GitHub's images among them, which name
/// GitHub's mirrors of the archive there.
const ubuntu_sources = "etc/apt/sources.list.d/ubuntu.sources";

/// apt reads Ubuntu's own repositories and no other. A runner's image brings repositories of
/// others that no machine installs from, and one of them, refusing or unsigned, fails the index
/// of them all (shakedown's nightly 49703180333: packages.microsoft.com answered 403).
const ubuntu_alone = [_][]const u8{ "-o", "Dir::Etc::sourcelist=/" ++ ubuntu_sources, "-o", "Dir::Etc::sourceparts=/dev/null" };

/// apt's own deadlines end a stalled download and retry it.
const apt_options = [_][]const u8{ "-q", "-o", "Acquire::Retries=3", "-o", "Acquire::http::Timeout=60", "-o", "Acquire::https::Timeout=60" } ++ ubuntu_alone;

/// The package that holds `kind`'s emulator. Ubuntu 26.04 ships qemu-system-riscv64 in a
/// package of its own, which `riscv_listed` says the runner's apt knows; 24.04 has it in
/// qemu-system-misc.
pub fn emulator(kind: Kind, riscv_listed: bool) []const u8 {
    return switch (kind) {
        .riscv64 => if (riscv_listed) "qemu-system-riscv" else "qemu-system-misc",
        .freebsd => "qemu-system-x86",
    };
}

/// The program the machine runs, which the package puts on the path.
pub fn program(kind: Kind) []const u8 {
    return switch (kind) {
        .riscv64 => "qemu-system-riscv64",
        .freebsd => "qemu-system-x86_64",
    };
}

/// The rule that opens /dev/kvm to every user, the job's among them, where udev keeps it.
pub const kvm_rule = "KERNEL==\"kvm\", GROUP=\"kvm\", MODE=\"0666\", OPTIONS+=\"static_node=kvm\"\n";
pub const kvm_rule_path = "/etc/udev/rules.d/99-kvm.rules";

/// Where a job keeps what the machine's install downloaded, under its runner's temporary
/// directory: zig.yml restores its archives by the packages the runner has (`hasPackages`) before
/// the machine is made ready, and saves them once it is. apt downloads what a runner lacks, so
/// they are whole for one that has the same, and for no other: runners of one image and version
/// differ by packages the emulator needs (reactor's nightly 51956619750).
pub const packages_directory = "preflight-machine";

/// The variable the job's later steps read what its machine took from (`outOfTime`), whole
/// seconds.
pub const seconds_variable = "PREFLIGHT_MACHINE_SECONDS";

/// The system whose apt installs the emulator: the runner's, or a test's own.
const System = struct {
    /// Where its files are.
    root: []const u8 = "/",
    /// What gives apt the right to install.
    as: []const []const u8 = &.{"sudo"},
    /// What installs from the repositories.
    apt_get: []const []const u8 = &.{"apt-get"},
    /// What says whether the repositories have a package.
    apt_cache: []const []const u8 = &.{"apt-cache"},
    /// What installs archives as they are.
    dpkg: []const []const u8 = &.{"dpkg"},
    /// What lists the packages that are installed.
    dpkg_query: []const []const u8 = &.{"dpkg-query"},
    /// apt's environment: this process's own where null.
    environ_map: ?*const std.process.Environ.Map = null,

    /// Runs `argv` to its end, its output held for the refusal: `what` it does is said, with its
    /// seconds, while it runs on.
    fn run(system: System, c: src.Context, what: []const u8, argv: []const []const u8) !seam.Ran {
        var running: progress.Running = .{ .c = c, .what = what, .started = .now(c.io, .awake) };
        running.start();
        defer running.stop();
        return seam.runReport(c.a, c.io, .{ .argv = argv, .environ_map = system.environ_map }, .text);
    }

    /// Runs apt-get with `args`, Ubuntu's own repositories alone read.
    fn apt(system: System, c: src.Context, what: []const u8, args: []const []const u8) !seam.Ran {
        return system.run(c, what, try std.mem.concat(c.a, []const u8, &.{ system.as, system.apt_get, &apt_options, args }));
    }
};

/// The name of the packages this runner has, for the key its machine's packages are kept under
/// (`preflight machine --packages`): equal on two runners only where each package and its version
/// are.
pub fn hasPackages(c: src.Context) ![]const u8 {
    return packagesOf(c, .{});
}

fn packagesOf(c: src.Context, system: System) ![]const u8 {
    const listed = try system.run(c, "machine: listing the runner's packages", try std.mem.concat(c.a, []const u8, &.{ system.dpkg_query, &.{ "--show", "--showformat=${binary:Package} ${Version} ${db:Status-Status}\n" } }));
    if (!succeeded(listed) or listed.stdout.len == 0) {
        c.report("machine: dpkg-query lists no packages of this runner's:\n{s}", .{listed.stderr});
        return error.MachineNotReady;
    }
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(listed.stdout, &digest, .{});
    return c.a.print("{x}", .{&digest});
}

/// The emulator's package as apt downloaded and installed it, that it came from what an earlier
/// run downloaded, or why it is not here, which names the package, the repositories and what apt
/// said.
const Installed = union(enum) { package: []const u8, kept, refused: []const u8 };

/// Installs `kind`'s emulator: from the archives in `packages`, a directory of the system's, what
/// an earlier run downloaded where the same were missing, with nothing read from the network; else
/// from Ubuntu's own repositories, which leaves there what it downloaded.
fn install(c: src.Context, system: System, kind: Kind, packages: []const u8) !Installed {
    const cwd = std.Io.Dir.cwd();
    const kept_in = try std.Io.Dir.path.join(c.a, &.{ system.root, packages });
    const held = try archives(c, kept_in);
    // Archives dpkg stopped in the middle of leave packages unconfigured.
    const half_installed = held.len > 0;
    if (half_installed) {
        const placed = try system.run(c, "machine: installing the packages an earlier run downloaded", try std.mem.concat(c.a, []const u8, &.{ system.as, system.dpkg, &.{"--install"}, held }));
        if (succeeded(placed)) return .kept;
        c.report("machine: the packages an earlier run downloaded do not install, and are downloaded again:\n{s}", .{placed.stderr});
        for (held) |archive| try cwd.deleteFile(c.io, archive);
    }
    // apt keeps each archive it installs, whole, and what it has of one under `partial`.
    try cwd.createDirPath(c.io, try std.Io.Dir.path.join(c.a, &.{ kept_in, "partial" }));
    const path = try std.Io.Dir.path.join(c.a, &.{ system.root, ubuntu_sources });
    // Without the file apt reads no repository and says nothing of it.
    const text = seam.file(c.io, cwd, path, c.a, .settings) catch |err| switch (err) {
        error.FileNotFound => return .{ .refused = try c.a.print("machine: {s} comes from Ubuntu's own repositories, and this runner has no {s} that names them\n", .{ program(kind), path }) },
        else => |e| return e,
    };
    const from = try repositories(c.a, text);
    const updated = try system.apt(c, "machine: apt reading the repositories' index", &.{"update"});
    if (!succeeded(updated)) return .{ .refused = try c.a.print("machine: apt could not read the index of the repositories {s} comes from, {s} ({s}):\n{s}", .{ program(kind), from, path, updated.stderr }) };
    // apt knows the package by name only after its index is read.
    const listed = kind == .riscv64 and succeeded(try system.run(c, "machine: apt looking for qemu-system-riscv", try std.mem.concat(c.a, []const u8, &.{ system.apt_cache, &ubuntu_alone, &.{ "show", "qemu-system-riscv" } })));
    const package = emulator(kind, listed);
    const into = try installing(c, packages);
    if (half_installed) {
        const completed = try system.apt(c, "machine: apt completing what the kept packages left", &(into ++ completing));
        if (!succeeded(completed)) return .{ .refused = try c.a.print("machine: apt could not complete what the packages an earlier run downloaded left half installed, from {s} ({s}):\n{s}{s}", .{ from, path, updated.stderr, completed.stderr }) };
    }
    const installed = try system.apt(c, try c.a.print("machine: apt installing {s}", .{package}), &(into ++ [_][]const u8{package}));
    // An index apt could not read in part is a warning of the update's, and the reason here.
    if (!succeeded(installed)) return .{ .refused = try c.a.print("machine: apt could not install {s} from {s} ({s}):\n{s}{s}", .{ package, from, path, updated.stderr, installed.stderr }) };
    return .{ .package = package };
}

/// apt-get's words for an install that keeps in `packages` what it downloads.
fn installing(c: src.Context, packages: []const u8) ![7][]const u8 {
    return .{ "-o", try c.a.print("Dir::Cache::archives={s}/", .{packages}), "-o", "APT::Keep-Downloaded-Packages=true", "install", "-y", "--no-install-recommends" };
}

/// What has apt install the packages a half installed one waits for. Alone: given a package's name
/// too, apt looks for no other and refuses. What it leaves in the packages' directory is only what
/// was still missing, a short set: right because a run that restored a set never saves one (the
/// save step's condition in zig.yml).
const completing = [_][]const u8{"--fix-broken"};

/// The packages' archives in `packages`, each its path, in the order of their names; none where
/// nothing was kept there.
fn archives(c: src.Context, packages: []const u8) ![]const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(c.io, packages, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => |e| return e,
    };
    defer dir.close(c.io);
    var found: std.ArrayList([]const u8) = .empty;
    var listing = dir.iterate();
    while (try listing.next(c.io)) |entry| if (std.mem.endsWith(u8, entry.name, ".deb")) try found.append(c.a, try std.Io.Dir.path.join(c.a, &.{ packages, entry.name }));
    std.mem.sort([]const u8, found.items, {}, struct {
        fn before(_: void, one: []const u8, other: []const u8) bool {
            return std.mem.lessThan(u8, one, other);
        }
    }.before);
    return found.items;
}

/// The repositories apt's sources `text` names (deb822), each its addresses and its suites.
fn repositories(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var named: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        if (value(line, "URIs:")) |uris| {
            if (named.items.len > 0) try named.appendSlice(a, ", ");
            try named.appendSlice(a, uris);
        } else if (value(line, "Suites:")) |suites| try named.print(a, " {s}", .{suites});
    }
    return named.toOwnedSlice(a);
}

/// What `line` gives the field `name`, null where it is another's.
fn value(line: []const u8, name: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(line, name)) return null;
    return std.mem.trim(u8, line[name.len..], " \t");
}

/// A machine made ready: the line the job's summary says it with, and what it took.
pub const Ready = struct { said: []const u8, seconds: u64 };

/// Make `kind` ready here.
pub fn prepare(c: src.Context, env: *const std.process.Environ.Map, kind: Kind) !Ready {
    const began = phases.Timer.begin(c, "the test machine");
    // apt takes the path of its archives whole.
    const temp = try std.Io.Dir.cwd().realPathFileAlloc(c.io, env.get("RUNNER_TEMP") orelse ".", c.a);
    const from = switch (try install(c, .{}, kind, try std.Io.Dir.path.join(c.a, &.{ temp, packages_directory }))) {
        .package => |package| try c.a.print("{s}, downloaded", .{package}),
        .kept => "from the packages an earlier run downloaded",
        .refused => |why| {
            c.report("{s}", .{why});
            return error.MachineNotReady;
        },
    };
    if (kind == .freebsd) {
        const rule = try std.Io.Dir.path.join(c.a, &.{ temp, "preflight-kvm.rules" });
        try std.Io.Dir.cwd().writeFile(c.io, .{ .sub_path = rule, .data = kvm_rule });
        // The rule, and udev told of it.
        for ([_][]const []const u8{
            &.{ "sudo", "install", "-m", "0644", rule, kvm_rule_path },
            &.{ "sudo", "udevadm", "control", "--reload-rules" },
            &.{ "sudo", "udevadm", "trigger", "--name-match=kvm" },
        }) |argv| {
            const ran = try seam.runReport(c.a, c.io, .{ .argv = argv }, .text);
            if (succeeded(ran)) continue;
            c.report("machine: {s} failed\n{s}", .{ try std.mem.join(c.a, " ", argv), ran.stderr });
            return error.MachineNotReady;
        }
    }
    if (!try onPath(c, env, program(kind))) {
        c.report("machine: the install ({s}) left no {s} on the path\n", .{ from, program(kind) });
        return error.EmulatorMissing;
    }
    const seconds: u64 = std.math.lossyCast(u64, @round(began.seconds(c)));
    return .{
        .said = try c.a.print("- machine {t}: {s} ready in {d} s ({s}){s}\n", .{ kind, program(kind), seconds, from, if (kind == .freebsd) "; /dev/kvm open to the job" else "" }),
        .seconds = seconds,
    };
}

/// What a job whose time ran out says of it: how much of its limit went before its tests, and
/// to its machine, where it has one. The test named as running then is only the one the end met.
/// `before_tests` is the seconds from the job's start to its gate's. Null outside a hosted job,
/// whose environment names its limit.
pub fn outOfTime(a: std.mem.Allocator, env: *const std.process.Environ.Map, before_tests: ?f64) !?[]const u8 {
    const minutes = env.get("PREFLIGHT_JOB_TIMEOUT") orelse return null;
    const before = before_tests orelse return null;
    const machine = if (env.get(seconds_variable)) |seconds| try a.print(", {s} s of them to make its test machine ready", .{seconds}) else "";
    return try a.print("preflight: the job's time ran out: of its {s} minutes, {d:.0} s went before its tests{s}\n", .{ minutes, before, machine });
}

fn succeeded(ran: seam.Ran) bool {
    return ran.term == .exited and ran.term.exited == 0;
}

/// Whether `name` is a file in a directory on PATH.
fn onPath(c: src.Context, env: *const std.process.Environ.Map, name: []const u8) !bool {
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", std.Io.Dir.path.delimiter);
    while (dirs.next()) |dir| {
        // As a shell searches the path: a directory without it is passed over for the next.
        std.Io.Dir.cwd().access(c.io, try std.Io.Dir.path.join(c.a, &.{ dir, name }), .{}) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied, error.PermissionDenied => continue,
            else => |e| return e,
        };
        return true;
    }
    return false;
}

test "each machine installs one package, its emulator, and the plan's machines are these" {
    try std.testing.expectEqualStrings("qemu-system-x86", emulator(.freebsd, false));
    try std.testing.expectEqualStrings("qemu-system-riscv", emulator(.riscv64, true));
    try std.testing.expectEqualStrings("qemu-system-misc", emulator(.riscv64, false));
    for (std.enums.values(matrix.Machine)) |machine| if (machine != .none) {
        _ = std.meta.stringToEnum(Kind, @tagName(machine)) orelse return error.TestUnexpectedResult;
    };
}

test "the repositories apt's sources name are said with their suites" {
    const a = std.testing.allocator;
    const said = try repositories(a, "# Ubuntu's\nTypes: deb\nURIs: mirror+file:/etc/apt/apt-mirrors.txt\nSuites: resolute resolute-updates\nComponents: main\n\nTypes: deb\nURIs: http://security.ubuntu.com/ubuntu/\nSuites: resolute-security\n");
    defer a.free(said);
    try std.testing.expectEqualStrings("mirror+file:/etc/apt/apt-mirrors.txt resolute resolute-updates, http://security.ubuntu.com/ubuntu/ resolute-security", said);
}

/// The runner's own apt over a directory of a test's own, with Ubuntu's repository in it.
const TestApt = struct {
    root: []const u8,
    /// The directory of the repository's index.
    index: []const u8,
    environ_map: std.process.Environ.Map,

    const settings = "RootDir \"{s}\";\nAPT::Sandbox::User \"root\";\n";
    /// An install goes only as far as its download.
    const download_only = "APT::Get::Download-Only \"true\";\n";

    /// Null where this system has no apt.
    fn init(dir: std.Io.Dir, a: std.mem.Allocator) !?TestApt {
        const architecture = switch (builtin.target.cpu.arch) {
            .x86_64 => "amd64",
            .aarch64 => "arm64",
            else => return null,
        };
        if (builtin.target.os.tag != .linux) return null;
        const io = std.testing.io;
        std.Io.Dir.cwd().access(io, "/usr/bin/apt-get", .{}) catch return null;
        const root = try dir.realPathFileAlloc(io, ".", a);
        const index = try a.print("ubuntu/dists/resolute/main/binary-{s}", .{architecture});
        for ([_][]const u8{ "etc/apt/apt.conf.d", "etc/apt/preferences.d", "etc/apt/sources.list.d", "var/lib/apt/lists/partial", "var/cache/apt/archives/partial", "var/lib/dpkg", "tmp", index }) |path| try dir.createDirPath(io, path);
        try dir.symLink(io, "/usr", "usr", .{ .is_directory = true });
        try dir.writeFile(io, .{ .sub_path = "var/lib/dpkg/status", .data = "" });
        try dir.writeFile(io, .{ .sub_path = "ubuntu/dists/resolute/Release", .data = "Suite: resolute\n" });
        try dir.writeFile(io, .{ .sub_path = "apt.conf", .data = try a.print(settings, .{root}) });
        var environ_map = try std.testing.environ.createMap(a);
        try environ_map.put("APT_CONFIG", try a.print("{s}/apt.conf", .{root}));
        try environ_map.put("LC_ALL", "C");
        return .{ .root = root, .index = index, .environ_map = environ_map };
    }

    fn system(apt: *const TestApt) System {
        return .{ .root = apt.root, .as = &.{}, .environ_map = &apt.environ_map };
    }
};

test "a broken repository beside Ubuntu's does not fail the machine's install, and an install that fails names its package and repository" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const apt = try TestApt.init(tmp.dir, a) orelse return error.SkipZigTest;
    const root = apt.root;
    const index = apt.index;
    try tmp.dir.createDirPath(io, "extra/dists/resolute");
    // Ubuntu's repository lists the emulator, whose archive is missing; the image's extra one
    // is not signed.
    const repository = "Types: deb\nURIs: file:{s}/{s}\nSuites: resolute\nComponents: main\n{s}";
    try tmp.dir.writeFile(io, .{ .sub_path = ubuntu_sources, .data = try a.print(repository, .{ root, "ubuntu", "Trusted: yes\n" }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/apt/sources.list.d/microsoft-prod.sources", .data = try a.print(repository, .{ root, "extra", "" }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "extra/dists/resolute/Release", .data = "Suite: resolute\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/Packages", .{index}), .data = "Package: qemu-system-riscv\nVersion: 1\nArchitecture: all\nFilename: missing.deb\nSize: 1\nSHA256: 00\n\n" });
    const system = apt.system();
    const c: src.Context = .{ .a = a, .io = io };

    // Read with the rest, the extra repository fails apt's index.
    const every = try system.run(c, "", &.{ "apt-get", "-q", "update" });
    try std.testing.expect(!succeeded(every));
    try std.testing.expect(std.mem.find(u8, every.stderr, try a.print("The repository 'file:{s}/extra resolute", .{root})) != null);

    const refused = switch (try install(c, system, .riscv64, "/packages")) {
        .package, .kept => return error.TestUnexpectedResult,
        .refused => |why| why,
    };
    errdefer std.debug.print("{s}\n", .{refused});
    try std.testing.expect(std.mem.startsWith(u8, refused, try a.print("machine: apt could not install qemu-system-riscv from file:{s}/ubuntu resolute (", .{root})));
    try std.testing.expect(std.mem.find(u8, refused, try a.print("E: Failed to fetch file:{s}/ubuntu/missing.deb", .{root})) != null);
    try std.testing.expect(std.mem.find(u8, refused, "extra") == null);

    // An archive that is there is kept, whole, for the next run: apt installs here only as far as
    // its download, and copies what it takes from a directory, as it does from a server.
    const archive = "an archive apt reads the hash of";
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(archive, &digest, .{});
    // apt tells a changed index by its time in whole seconds, and this one may be written within
    // the second the first was read in: it reads it anew.
    for ([_][]const u8{ "var/lib/apt/lists", "var/cache/apt" }) |path| try tmp.dir.deleteTree(io, path);
    for ([_][]const u8{ "var/lib/apt/lists/partial", "var/cache/apt/archives/partial" }) |path| try tmp.dir.createDirPath(io, path);
    try tmp.dir.writeFile(io, .{ .sub_path = "ubuntu/qemu.deb", .data = archive });
    try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/Packages", .{index}), .data = try a.print("Package: qemu-system-riscv\nVersion: 1\nArchitecture: all\nFilename: qemu.deb\nSize: {d}\nSHA256: {x}\n\n", .{ archive.len, digest }) });
    try tmp.dir.writeFile(io, .{ .sub_path = ubuntu_sources, .data = try a.print("Types: deb\nURIs: copy:{s}/ubuntu\nSuites: resolute\nComponents: main\nTrusted: yes\n", .{root}) });
    try tmp.dir.writeFile(io, .{ .sub_path = "apt.conf", .data = try a.print(TestApt.settings ++ TestApt.download_only, .{root}) });
    const downloaded = try install(c, system, .riscv64, "/packages");
    if (downloaded == .refused) std.debug.print("{s}\n", .{downloaded.refused});
    try std.testing.expectEqualStrings("qemu-system-riscv", downloaded.package);
    const held = try archives(c, try a.print("{s}/packages", .{root}));
    try std.testing.expectEqual(1, held.len);
    try std.testing.expectEqualStrings(archive, try std.Io.Dir.cwd().readFileAlloc(io, held[0], a, .limited(1024)));

    // A runner that keeps Ubuntu's repositories elsewhere is refused by the file's name.
    try tmp.dir.deleteTree(io, "packages");
    try tmp.dir.deleteFile(io, ubuntu_sources);
    const unnamed = try install(c, system, .riscv64, "/packages");
    try std.testing.expect(unnamed == .refused and std.mem.find(u8, unnamed.refused, ubuntu_sources) != null);
}

test "apt fetches what a half installed package waits for where it is given no name, and refuses where it is given one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const apt = try TestApt.init(tmp.dir, a) orelse return error.SkipZigTest;
    const archive = "an archive apt reads the hash of";
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(archive, &digest, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "ubuntu/libpmem1.deb", .data = archive });
    try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/Packages", .{apt.index}), .data = try a.print("Package: libpmem1\nVersion: 1\nArchitecture: all\nFilename: libpmem1.deb\nSize: {d}\nSHA256: {x}\n\n", .{ archive.len, &digest }) });
    try tmp.dir.writeFile(io, .{ .sub_path = ubuntu_sources, .data = try a.print("Types: deb\nURIs: copy:{s}/ubuntu\nSuites: resolute\nComponents: main\nTrusted: yes\n", .{apt.root}) });
    try tmp.dir.writeFile(io, .{ .sub_path = "apt.conf", .data = try a.print(TestApt.settings ++ TestApt.download_only, .{apt.root}) });
    try tmp.dir.writeFile(io, .{ .sub_path = "var/lib/dpkg/status", .data = "Package: qemu-system-x86\nStatus: install ok unpacked\nMaintainer: a test\nArchitecture: all\nVersion: 1\nDepends: libpmem1\nDescription: left by dpkg\n\n" });
    try tmp.dir.createDirPath(io, "packages/partial");
    const system = apt.system();
    const c: src.Context = .{ .a = a, .io = io };
    const updated = try system.apt(c, "", &.{"update"});
    errdefer std.debug.print("{s}\n", .{updated.stderr});
    try std.testing.expect(succeeded(updated));

    const into = try installing(c, "/packages");
    const named = try system.apt(c, "", &(into ++ completing ++ [_][]const u8{"qemu-system-x86"}));
    errdefer std.debug.print("{s}\n", .{named.stderr});
    try std.testing.expect(!succeeded(named));
    try std.testing.expect(std.mem.find(u8, named.stderr, "Unmet dependencies") != null);
    const completed = try system.apt(c, "", &(into ++ completing));
    errdefer std.debug.print("{s}\n", .{completed.stderr});
    try std.testing.expect(succeeded(completed));
    const fetched = try archives(c, try a.print("{s}/packages", .{apt.root}));
    try std.testing.expectEqual(1, fetched.len);
    try std.testing.expect(std.mem.startsWith(u8, std.Io.Dir.path.basename(fetched[0]), "libpmem1_"));
}

test "a set of packages that lacks some this runner needs is completed from the repositories, then the emulator is installed" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var held: std.Io.Writer.Allocating = .init(a);
    const c: src.Context = .{ .a = a, .io = io, .held = &held };
    try tmp.dir.createDirPath(io, "packages");
    try tmp.dir.createDirPath(io, "etc/apt/sources.list.d");
    try tmp.dir.writeFile(io, .{ .sub_path = ubuntu_sources, .data = "Types: deb\nURIs: http://archive.ubuntu.com/ubuntu/\nSuites: resolute\n" });
    // dpkg leaves the emulator half installed, and apt answers by its own rule, which the test
    // above holds the real one to.
    try tmp.dir.writeFile(io, .{ .sub_path = "dpkg", .data =
        \\: > "$1/half"
        \\echo 'the emulator depends on libpmem1' >&2
        \\exit 1
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "apt-get", .data =
        \\root=$1; for last; do :; done
        \\case " $* " in *' install '*) ;; *) exit 0 ;; esac
        \\echo "$last" >> "$root/asked"
        \\case $last in
        \\--fix-broken) rm -f "$root/half" ;;
        \\*) [ ! -e "$root/half" ] || { echo 'E: Unmet dependencies.' >&2; exit 100; } ;;
        \\esac
        \\
    });
    const system: System = .{ .root = root, .as = &.{"/bin/sh"}, .apt_get = &.{ try a.print("{s}/apt-get", .{root}), root }, .apt_cache = &.{ "/bin/sh", "-c", ":" }, .dpkg = &.{ try a.print("{s}/dpkg", .{root}), root } };
    for ([_]Kind{ .freebsd, .riscv64 }) |kind| {
        const package = emulator(kind, true);
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("packages/{s}_8_amd64.deb", .{package}), .data = "" });
        const installed = try install(c, system, kind, "/packages");
        errdefer if (installed == .refused) std.debug.print("{t}: {s}\n", .{ kind, installed.refused });
        try std.testing.expect(installed == .package);
        try std.testing.expectEqualStrings(try a.print("--fix-broken\n{s}\n", .{package}), try tmp.dir.readFileAlloc(io, "asked", a, .limited(4096)));
        try std.testing.expect(std.mem.find(u8, held.written(), "libpmem1") != null);

        // With nothing kept there is nothing to complete.
        try tmp.dir.deleteFile(io, "asked");
        try std.testing.expect(try install(c, system, kind, "/packages") == .package);
        try std.testing.expectEqualStrings(try a.print("{s}\n", .{package}), try tmp.dir.readFileAlloc(io, "asked", a, .limited(4096)));
        try tmp.dir.deleteFile(io, "asked");
        held.clearRetainingCapacity();
    }
}

test "two runners' packages have one name where each package and its version are the same" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var held: std.Io.Writer.Allocating = .init(a);
    const c: src.Context = .{ .a = a, .io = io, .held = &held };
    const system: System = .{ .root = root, .dpkg_query = &.{ "/bin/sh", "-c", "cat \"$0/installed\"", root } };
    const both = "libc6:amd64 2.43 installed\nlibpmem1:amd64 2.1 installed\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "installed", .data = both });
    const one = try packagesOf(c, system);
    try std.testing.expectEqualStrings(one, try packagesOf(c, system));
    for ([_][]const u8{ "libc6:amd64 2.43 installed\n", "libc6:amd64 2.43 installed\nlibpmem1:amd64 2.2 installed\n" }) |other| {
        try tmp.dir.writeFile(io, .{ .sub_path = "installed", .data = other });
        try std.testing.expect(!std.mem.eql(u8, one, try packagesOf(c, system)));
    }
    // No list names no packages: every such runner would share one name.
    try std.testing.expectEqualStrings("", held.written());
    try tmp.dir.writeFile(io, .{ .sub_path = "installed", .data = "" });
    try std.testing.expectError(error.MachineNotReady, packagesOf(c, system));
}

test "the packages an earlier run downloaded are installed as they are, and one that does not install is let go for the repositories'" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var held: std.Io.Writer.Allocating = .init(a);
    const c: src.Context = .{ .a = a, .io = io, .held = &held };
    // What installs them writes down what it was given, and ends as the test says.
    try tmp.dir.writeFile(io, .{ .sub_path = "dpkg", .data =
        \\printf '%s\n' "$@" > "$1/given"
        \\echo 'libslirp0 is broken' >&2
        \\exit $(cat "$1/exit")
        \\
    });
    const system: System = .{ .root = root, .as = &.{"/bin/sh"}, .dpkg = &.{ try a.print("{s}/dpkg", .{root}), root } };
    try tmp.dir.createDirPath(io, "packages/partial");
    for ([_][]const u8{ "packages/qemu-system-riscv_1%3a8.2_amd64.deb", "packages/libslirp0_4.7_amd64.deb", "packages/lock" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });

    try tmp.dir.writeFile(io, .{ .sub_path = "exit", .data = "0" });
    try std.testing.expect(try install(c, system, .riscv64, "/packages") == .kept);
    try std.testing.expectEqualStrings(try a.print("{0s}\n--install\n{0s}/packages/libslirp0_4.7_amd64.deb\n{0s}/packages/qemu-system-riscv_1%3a8.2_amd64.deb\n", .{root}), try tmp.dir.readFileAlloc(io, "given", a, .limited(4096)));
    try std.testing.expectEqualStrings("", held.written());

    // This system names no repository, which is where the install goes next.
    try tmp.dir.writeFile(io, .{ .sub_path = "exit", .data = "1" });
    const refused = try install(c, system, .riscv64, "/packages");
    try std.testing.expect(refused == .refused and std.mem.find(u8, refused.refused, ubuntu_sources) != null);
    try std.testing.expect(std.mem.find(u8, held.written(), "libslirp0 is broken") != null);
    try std.testing.expectEqual(0, (try archives(c, try a.print("{s}/packages", .{root}))).len);
}

test "a job whose time ran out says what went before its tests, and what its machine took of it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(a);
    try std.testing.expectEqual(null, try outOfTime(a, &env, 40));
    try env.put("PREFLIGHT_JOB_TIMEOUT", "20");
    try std.testing.expectEqual(null, try outOfTime(a, &env, null));
    try std.testing.expectEqualStrings("preflight: the job's time ran out: of its 20 minutes, 40 s went before its tests\n", (try outOfTime(a, &env, 40)).?);
    try env.put(seconds_variable, "448");
    try std.testing.expectEqualStrings("preflight: the job's time ran out: of its 20 minutes, 501 s went before its tests, 448 s of them to make its test machine ready\n", (try outOfTime(a, &env, 501.2)).?);
}
