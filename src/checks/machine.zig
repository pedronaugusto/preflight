//! A hosted job's test machine, made ready on its x86_64 Linux runner (`preflight machine`):
//! QEMU's system emulation for it, the one package installed, from Ubuntu's own repositories
//! alone, named in the job's summary; for FreeBSD under KVM, /dev/kvm opened to the job's user by a udev rule. The machine's own run
//! refuses a host it cannot boot on (`vm/freebsd.zig`'s `hostRefusal`: KVM, and the CPU's
//! invariant TSC, as the CPU itself says). Each command is run with its arguments, no shell.
const std = @import("std");
const builtin = @import("builtin");
const src = @import("source.zig");
const seam = @import("input.zig");
const matrix = @import("matrix.zig");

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

/// The system whose apt installs the emulator: the runner's, or a test's own.
const System = struct {
    /// Where its files are.
    root: []const u8 = "/",
    /// What gives apt the right to install.
    as: []const []const u8 = &.{"sudo"},
    /// apt's environment: this process's own where null.
    environ_map: ?*const std.process.Environ.Map = null,

    fn run(system: System, c: src.Context, argv: []const []const u8) !seam.Ran {
        return seam.runReport(c.a, c.io, .{ .argv = argv, .environ_map = system.environ_map }, .text);
    }
};

/// The emulator's package as apt installed it, or why it is not, which names the package, the
/// repositories and what apt said.
const Installed = union(enum) { package: []const u8, refused: []const u8 };

/// Installs `kind`'s emulator from Ubuntu's own repositories.
fn install(c: src.Context, system: System, kind: Kind) !Installed {
    const path = try std.Io.Dir.path.join(c.a, &.{ system.root, ubuntu_sources });
    // Without the file apt reads no repository and says nothing of it.
    const text = seam.file(c.io, std.Io.Dir.cwd(), path, c.a, .settings) catch |err| switch (err) {
        error.FileNotFound => return .{ .refused = try c.a.print("machine: {s} comes from Ubuntu's own repositories, and this runner has no {s} that names them\n", .{ program(kind), path }) },
        else => |e| return e,
    };
    const from = try repositories(c.a, text);
    const updated = try system.run(c, try std.mem.concat(c.a, []const u8, &.{ system.as, &apt_get, &.{"update"} }));
    if (!succeeded(updated)) return .{ .refused = try c.a.print("machine: apt could not read the index of the repositories {s} comes from, {s} ({s}):\n{s}", .{ program(kind), from, path, updated.stderr }) };
    // apt knows the package by name only after its index is read.
    const listed = kind == .riscv64 and succeeded(try system.run(c, &(apt_cache ++ .{ "show", "qemu-system-riscv" })));
    const package = emulator(kind, listed);
    const installed = try system.run(c, try std.mem.concat(c.a, []const u8, &.{ system.as, &apt_get, &.{ "install", "-y", "--no-install-recommends", package } }));
    // An index apt could not read in part is a warning of the update's, and the reason here.
    if (!succeeded(installed)) return .{ .refused = try c.a.print("machine: apt could not install {s} from {s} ({s}):\n{s}{s}", .{ package, from, path, updated.stderr, installed.stderr }) };
    return .{ .package = package };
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

/// Make `kind` ready here: the line the job's summary says it with.
pub fn prepare(c: src.Context, env: *const std.process.Environ.Map, kind: Kind) ![]const u8 {
    const package = switch (try install(c, .{}, kind)) {
        .package => |package| package,
        .refused => |why| {
            c.report("{s}", .{why});
            return error.MachineNotReady;
        },
    };
    if (kind == .freebsd) {
        const rule = try std.Io.Dir.path.join(c.a, &.{ env.get("RUNNER_TEMP") orelse ".", "preflight-kvm.rules" });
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
        c.report("machine: {s} installed no {s} on the path\n", .{ package, program(kind) });
        return error.EmulatorMissing;
    }
    return c.a.print("- machine {t}: {s} installed ({s}){s}\n", .{ kind, package, program(kind), if (kind == .freebsd) "; /dev/kvm open to the job" else "" });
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
    const every = try system.run(c, &.{ "apt-get", "-q", "update" });
    try std.testing.expect(!succeeded(every));
    try std.testing.expect(std.mem.find(u8, every.stderr, try a.print("The repository 'file:{s}/extra resolute", .{root})) != null);

    const refused = switch (try install(c, system, .riscv64)) {
        .package => return error.TestUnexpectedResult,
        .refused => |why| why,
    };
    errdefer std.debug.print("{s}\n", .{refused});
    try std.testing.expect(std.mem.startsWith(u8, refused, try a.print("machine: apt could not install qemu-system-riscv from file:{s}/ubuntu resolute (", .{root})));
    try std.testing.expect(std.mem.find(u8, refused, try a.print("E: Failed to fetch file:{s}/ubuntu/missing.deb", .{root})) != null);
    try std.testing.expect(std.mem.find(u8, refused, "extra") == null);

    // A runner that keeps Ubuntu's repositories elsewhere is refused by the file's name.
    try tmp.dir.deleteFile(io, ubuntu_sources);
    const unnamed = try install(c, system, .riscv64);
    try std.testing.expect(unnamed == .refused and std.mem.find(u8, unnamed.refused, ubuntu_sources) != null);
}
