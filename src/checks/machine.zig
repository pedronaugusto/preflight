//! A hosted job's test machine, made ready on its x86_64 Linux runner (`preflight machine`):
//! QEMU's system emulation for it, the one package installed, from what an earlier run on the
//! same image downloaded or from Ubuntu's own repositories alone, named in the job's summary with
//! its seconds; for FreeBSD under KVM, /dev/kvm opened to the job's user by a udev rule. The machine's own run
//! refuses a host it cannot boot on (`vm/freebsd.zig`'s `hostRefusal`: KVM, and the CPU's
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
const apt_get = [_][]const u8{ "apt-get", "-q", "-o", "Acquire::Retries=3", "-o", "Acquire::http::Timeout=60", "-o", "Acquire::https::Timeout=60" } ++ ubuntu_alone;
const apt_cache = [_][]const u8{"apt-cache"} ++ ubuntu_alone;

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
/// directory: zig.yml restores its archives by the runner's image before the machine is made
/// ready, and saves them once it is. The same image lacks the same packages, so they install as
/// they are; another image's are never taken.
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
    /// What installs archives as they are.
    dpkg: []const []const u8 = &.{"dpkg"},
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
};

/// The emulator's package as apt downloaded and installed it, that it came from what an earlier
/// run downloaded, or why it is not here, which names the package, the repositories and what apt
/// said.
const Installed = union(enum) { package: []const u8, kept, refused: []const u8 };

/// Installs `kind`'s emulator: from the archives in `packages`, a directory of the system's, what
/// an earlier run downloaded for this runner's image, with nothing read from the network; else
/// from Ubuntu's own repositories, which leaves there what it downloaded.
fn install(c: src.Context, system: System, kind: Kind, packages: []const u8) !Installed {
    const cwd = std.Io.Dir.cwd();
    const kept_in = try std.Io.Dir.path.join(c.a, &.{ system.root, packages });
    const held = try archives(c, kept_in);
    if (held.len > 0) {
        const placed = try system.run(c, "machine: installing the packages an earlier run downloaded", try std.mem.concat(c.a, []const u8, &.{ system.as, system.dpkg, &.{"--install"}, held }));
        if (succeeded(placed)) return .kept;
        c.report("machine: the packages an earlier run downloaded for this runner's image do not install, and are downloaded again:\n{s}", .{placed.stderr});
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
    const updated = try system.run(c, "machine: apt reading the repositories' index", try std.mem.concat(c.a, []const u8, &.{ system.as, &apt_get, &.{"update"} }));
    if (!succeeded(updated)) return .{ .refused = try c.a.print("machine: apt could not read the index of the repositories {s} comes from, {s} ({s}):\n{s}", .{ program(kind), from, path, updated.stderr }) };
    // apt knows the package by name only after its index is read.
    const listed = kind == .riscv64 and succeeded(try system.run(c, "machine: apt looking for qemu-system-riscv", &(apt_cache ++ .{ "show", "qemu-system-riscv" })));
    const package = emulator(kind, listed);
    // Archives dpkg stopped in the middle of leave packages unconfigured, over which apt installs
    // nothing unless it may complete them (`--fix-broken`).
    const into = [_][]const u8{ "-o", try c.a.print("Dir::Cache::archives={s}/", .{packages}), "-o", "APT::Keep-Downloaded-Packages=true" };
    const installed = try system.run(c, try c.a.print("machine: apt installing {s}", .{package}), try std.mem.concat(c.a, []const u8, &.{ system.as, &apt_get, &into, &.{ "install", "-y", "--fix-broken", "--no-install-recommends", package } }));
    // An index apt could not read in part is a warning of the update's, and the reason here.
    if (!succeeded(installed)) return .{ .refused = try c.a.print("machine: apt could not install {s} from {s} ({s}):\n{s}{s}", .{ package, from, path, updated.stderr, installed.stderr }) };
    return .{ .package = package };
}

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

test "a broken repository beside Ubuntu's does not fail the machine's install, and an install that fails names its package and repository" {
    // The real apt, its root a directory of the test's own.
    const architecture = switch (builtin.target.cpu.arch) {
        .x86_64 => "amd64",
        .aarch64 => "arm64",
        else => return error.SkipZigTest,
    };
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    std.Io.Dir.cwd().access(io, "/usr/bin/apt-get", .{}) catch return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const index = try a.print("ubuntu/dists/resolute/main/binary-{s}", .{architecture});
    for ([_][]const u8{ "etc/apt/apt.conf.d", "etc/apt/preferences.d", "etc/apt/sources.list.d", "var/lib/apt/lists/partial", "var/cache/apt/archives/partial", "var/lib/dpkg", "tmp", index, "extra/dists/resolute" }) |path| try tmp.dir.createDirPath(io, path);
    try tmp.dir.symLink(io, "/usr", "usr", .{ .is_directory = true });
    try tmp.dir.writeFile(io, .{ .sub_path = "var/lib/dpkg/status", .data = "" });
    // Ubuntu's repository lists the emulator, whose archive is missing; the image's extra one
    // is not signed.
    const repository = "Types: deb\nURIs: file:{s}/{s}\nSuites: resolute\nComponents: main\n{s}";
    try tmp.dir.writeFile(io, .{ .sub_path = ubuntu_sources, .data = try a.print(repository, .{ root, "ubuntu", "Trusted: yes\n" }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/apt/sources.list.d/microsoft-prod.sources", .data = try a.print(repository, .{ root, "extra", "" }) });
    for ([_][]const u8{ "ubuntu", "extra" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/dists/resolute/Release", .{name}), .data = "Suite: resolute\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/Packages", .{index}), .data = "Package: qemu-system-riscv\nVersion: 1\nArchitecture: all\nFilename: missing.deb\nSize: 1\nSHA256: 00\n\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "apt.conf", .data = try a.print("RootDir \"{s}\";\nAPT::Sandbox::User \"root\";\n", .{root}) });
    var env = try std.testing.environ.createMap(a);
    try env.put("APT_CONFIG", try a.print("{s}/apt.conf", .{root}));
    try env.put("LC_ALL", "C");
    const system: System = .{ .root = root, .as = &.{}, .environ_map = &env };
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
    try tmp.dir.writeFile(io, .{ .sub_path = "apt.conf", .data = try a.print("RootDir \"{s}\";\nAPT::Sandbox::User \"root\";\nAPT::Get::Download-Only \"true\";\n", .{root}) });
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
