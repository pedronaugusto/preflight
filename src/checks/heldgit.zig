//! The package's held git: git's latest release or a newer git on every job that runs the
//! package's tests, the release named with its hashes in `ci/workflow.json` (`"git": {"version",
//! "sha256", "windows": {"x86_64", "aarch64"}}`, `version` the least). A job runs the runner's own
//! git where it is that release or newer (`machineGit`), and preflight provides the release only
//! where it is not: a lagging image, or a machine with no git of its own (the riscv64 and FreeBSD
//! machines, whose git the tests' step builds). A package that names none keeps the runner's git.
//!
//! On Windows it is that Git for Windows release, its portable build (`PortableGit`, the
//! installer's files in a self-extracting archive) checked against the hash the configuration
//! holds and unpacked into the store: no installer runs, so the runner's own Git never matters.
//! Everywhere else, and on the riscv64 machine, preflight builds it from
//! git's release tarball, checked against the configuration's hash, with zig cc for a target
//! named outright and the libraries it links built from the sources preflight pins (zlib,
//! LibreSSL, nghttp2, curl): no compiler, header or library of the host's enters, which the build checks
//! by reading what every program it made links. A build is kept in a store, one per release,
//! recipe and target, which a hosted job caches by that name.
//!
//! What it holds is what the family's interop suites run through git (relic's): HTTP and HTTPS
//! as a client (curl, LibreSSL), git's daemon and http-backend, credential helpers, iconv (the
//! platform's own: glibc's, Apple's /usr/lib/libiconv, musl's) and, on macOS, the fsmonitor
//! daemon. Left out, each failing by name where it is asked for: Perl's commands (send-email,
//! svn), Python's, Tcl's, gettext's translations (git speaks English), PCRE (`grep -P`) and
//! expat (`http-push` over WebDAV).
const std = @import("std");
const aegis = @import("aegis");
const hold = @import("hold");
const warp = @import("warp");
const builtin = @import("builtin");
const src = @import("source.zig");
const seam = @import("input.zig");
const command = @import("command.zig");
const transfer = @import("transfer.zig");
const tries = @import("../held/tries.zig");

/// The recipe below, numbered: a change to how git or its libraries are built takes a new
/// number, and so a new name in the store and in the hosted job's cache. 3: git keeps its
/// assert()s (`gitCflags`). 4: git takes no directory of the build machine's (`git_config`,
/// and no Homebrew).
pub const recipe = 4;

/// The sources preflight pins (`build.zig.zon`), by the versions the store names.
pub const sources = .{ .zlib = "1.4", .libressl = "4.4.1", .nghttp2 = "1.71.0", .curl = "8.23.0" };

/// What the configuration says of the held git.
pub const Held = struct {
    version: []const u8,
    /// Of `git-<version>.tar.xz`, git's release tarball.
    sha256: []const u8,
    /// Of Git for Windows' portable builds of the release, `PortableGit-<version>-64-bit.7z.exe`
    /// and `PortableGit-<version>-arm64.7z.exe`.
    windows_x86_64: []const u8,
    windows_aarch64: []const u8,
};

/// Why the configuration's `git` was refused, set when `parse` fails.
pub var problem: []const u8 = "";

/// The held git `config` (all of `ci/workflow.json`) names; null where it names none.
pub fn parse(config: src.Value) error{InvalidHeldGit}!?Held {
    const value = src.get(config, "git");
    if (value == .null_value) return null;
    if (value != .object) return refuse("git is an object: {\"version\": \"2.56.0\", \"sha256\": ..., \"windows\": {\"x86_64\": ..., \"aarch64\": ...}}; `preflight held-git pin <version>` writes it");
    for (value.object) |member| if (!isOneOf(member.key, &.{ "version", "sha256", "windows" })) return refuse("git takes version, sha256 and windows, nothing else");
    const version = string(value, "version") orelse return refuse("git.version is a release, as 2.56.0");
    if (!isRelease(version)) return refuse("git.version is a release, three numbers, as 2.56.0");
    const sha256 = string(value, "sha256") orelse return refuse("git.sha256 is the sha256 of git-<version>.tar.xz, 64 lowercase hex digits");
    if (!isDigest(sha256)) return refuse("git.sha256 is the sha256 of git-<version>.tar.xz, 64 lowercase hex digits");
    const windows = src.get(value, "windows");
    if (windows != .object) return refuse("git.windows holds the sha256 of each Git for Windows portable build: {\"x86_64\": ..., \"aarch64\": ...}");
    for (windows.object) |member| if (!isOneOf(member.key, &.{ "x86_64", "aarch64" })) return refuse("git.windows takes x86_64 and aarch64, nothing else");
    const x86 = string(windows, "x86_64") orelse return refuse("git.windows.x86_64 is the sha256 of PortableGit-<version>-64-bit.7z.exe");
    const arm = string(windows, "aarch64") orelse return refuse("git.windows.aarch64 is the sha256 of PortableGit-<version>-arm64.7z.exe");
    if (!isDigest(x86) or !isDigest(arm)) return refuse("git.windows's hashes are sha256s, 64 lowercase hex digits");
    return .{ .version = version, .sha256 = sha256, .windows_x86_64 = x86, .windows_aarch64 = arm };
}

fn refuse(why: []const u8) error{InvalidHeldGit} {
    problem = why;
    return error.InvalidHeldGit;
}

fn string(object: src.Value, key: []const u8) ?[]const u8 {
    const value = src.get(object, key);
    return if (value == .string) value.string else null;
}

fn isOneOf(key: []const u8, keys: []const []const u8) bool {
    for (keys) |known| if (std.mem.eql(u8, key, known)) return true;
    return false;
}

/// Whether `text` is a release's version: three dot-separated numbers.
pub fn isRelease(text: []const u8) bool {
    var parts = std.mem.splitScalar(u8, text, '.');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        if (part.len == 0 or part.len > 4) return false;
        for (part) |c| if (!std.ascii.isDigit(c)) return false;
    }
    return count == 3;
}

/// A release's three numbers, from `X.Y.Z` or from what `git --version` prints (`git version
/// 2.56.1`, `git version 2.56.1.windows.1`, `git version 2.39.5 (Apple Git-154)`); null where it
/// names none.
pub fn release(text: []const u8) ?[3]u32 {
    const prefix = "git version ";
    const rest = if (std.mem.find(u8, text, prefix)) |at| text[at + prefix.len ..] else text;
    var numbers = std.mem.splitScalar(u8, rest[0 .. std.mem.findNone(u8, rest, "0123456789.") orelse rest.len], '.');
    var found: [3]u32 = undefined;
    for (&found) |*number| number.* = std.fmt.parseUnsigned(u32, numbers.next() orelse return null, 10) catch return null;
    return found;
}

/// Whether a git that says `said` of itself is the release `floor` or a later one.
pub fn meets(said: []const u8, floor: []const u8) bool {
    const found = release(said) orelse return false;
    const least = release(floor) orelse return false;
    for (found, least) |have, want| if (have != want) return have > want;
    return true;
}

/// The machine's own git, the first on `PATH`.
pub const MachineGit = struct {
    /// Its path, for `PREFLIGHT_GIT`.
    path: []const u8,
    /// What it says of its release (`git version 2.56.1`).
    said: []const u8,
    /// Whether it is the configuration's release or newer: a job runs it, and preflight builds or
    /// installs none.
    serves: bool,

    /// What the phase that builds git `version` is named: the release, and why the machine's git
    /// (`machine`, null for none) is not the job's.
    pub fn building(a: std.mem.Allocator, version: []const u8, machine: ?MachineGit) std.mem.Allocator.Error![]const u8 {
        const git = machine orelse return a.print("build git {s}, as the machine has none", .{version});
        return a.print("build git {s}, as the machine's is older ({s}, {s})", .{ version, git.path, git.said });
    }
};

/// The machine's own git, held to `floor`: the first `git` on `PATH`, as a job's steps find it;
/// null where there is none.
pub fn machineGit(c: *src.Context, environ: *const std.process.Environ.Map, floor: []const u8) !?MachineGit {
    const name = if (builtin.target.os.tag == .windows) "git.exe" else "git";
    const search = environ.get("PATH") orelse return null;
    var dirs = std.mem.tokenizeScalar(u8, search, std.Io.Dir.path.delimiter);
    while (dirs.next()) |dir| {
        const path = try std.Io.Dir.path.join(c.a, &.{ dir, name });
        // As a shell searches the path: a directory with no git, or a git that is no program this
        // machine runs, is passed over for the next.
        std.Io.Dir.cwd().access(c.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied, error.PermissionDenied => continue,
            else => |e| return e,
        };
        const said = seam.run(c.a, c.io, .{ .argv = &.{ path, "--version" } }, .line) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.InvalidExe, error.IsDir => continue,
            else => |e| return e,
        };
        if (!command.succeeded(said)) continue;
        const line = std.mem.trimEnd(u8, said.stdout, "\r\n");
        return .{ .path = path, .said = line, .serves = meets(line, floor) };
    }
    return null;
}

/// Whether `text` is a sha256 as the configuration writes one.
pub fn isDigest(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// Where git's release tarball is published.
pub fn tarballUrl(a: std.mem.Allocator, version: []const u8) ![]const u8 {
    return a.print("https://www.kernel.org/pub/software/scm/git/git-{s}.tar.xz", .{version});
}

/// Git for Windows' portable build of `version` for `arch`: the first Windows build of the release.
pub fn windowsPortable(a: std.mem.Allocator, version: []const u8, arch: std.Target.Cpu.Arch) !struct { url: []const u8, name: []const u8 } {
    const name = try a.print("PortableGit-{s}-{s}.7z.exe", .{ version, if (arch == .aarch64) "arm64" else "64-bit" });
    return .{ .url = try a.print("https://github.com/git-for-windows/git/releases/download/v{s}.windows.1/{s}", .{ version, name }), .name = name };
}

/// A target the held git is built for, named outright: the zig cc target, the triple the
/// libraries' configure scripts are given, and what git's Makefile would have asked `uname`.
pub const Platform = struct {
    /// The store's name for it.
    name: []const u8,
    zig: []const u8,
    host: []const u8,
    uname_s: []const u8,
    uname_m: []const u8,
    /// The platform's own certificate bundle, which curl reads at run time: what an HTTPS
    /// URL is verified against unless `http.sslCAInfo` names another.
    ca_bundle: []const u8,
    kind: enum { macos, glibc, musl, freebsd },
};

/// The platforms the held git is built for: hosted Linux and macOS runners, and each test
/// machine (vm.zig's `Kind`): riscv64 Linux and x86_64 FreeBSD. Null for any other.
pub fn platform(target: std.Target) ?Platform {
    const arch = target.cpu.arch;
    if (arch != .x86_64 and arch != .aarch64 and arch != .riscv64) return null;
    switch (target.os.tag) {
        // FreeBSD's libc holds iconv, as its notoolchain image does /etc/ssl/cert.pem.
        .freebsd => if (arch == .x86_64) return .{ .name = "x86_64-freebsd", .zig = "x86_64-freebsd", .host = "x86_64-unknown-freebsd", .uname_s = "FreeBSD", .uname_m = "amd64", .ca_bundle = "/etc/ssl/cert.pem", .kind = .freebsd },
        .macos => if (arch != .riscv64) return .{
            .name = if (arch == .x86_64) "x86_64-macos" else "aarch64-macos",
            .zig = if (arch == .x86_64) "x86_64-macos.13.0" else "aarch64-macos.13.0",
            .host = if (arch == .x86_64) "x86_64-apple-darwin" else "aarch64-apple-darwin",
            .uname_s = "Darwin",
            .uname_m = if (arch == .x86_64) "x86_64" else "arm64",
            .ca_bundle = "/etc/ssl/cert.pem",
            .kind = .macos,
        },
        .linux => if (target.abi.isMusl()) {
            if (arch == .riscv64) return .{ .name = "riscv64-linux-musl", .zig = "riscv64-linux-musl", .host = "riscv64-linux-musl", .uname_s = "Linux", .uname_m = "riscv64", .ca_bundle = "/etc/ssl/certs/ca-certificates.crt", .kind = .musl };
        } else if (arch != .riscv64) return .{
            .name = if (arch == .x86_64) "x86_64-linux-gnu" else "aarch64-linux-gnu",
            // The oldest glibc a hosted runner has had (Ubuntu 20.04).
            .zig = if (arch == .x86_64) "x86_64-linux-gnu.2.31" else "aarch64-linux-gnu.2.31",
            .host = if (arch == .x86_64) "x86_64-linux-gnu" else "aarch64-linux-gnu",
            .uname_s = "Linux",
            .uname_m = if (arch == .x86_64) "x86_64" else "aarch64",
            .ca_bundle = "/etc/ssl/certs/ca-certificates.crt",
            .kind = .glibc,
        },
        else => {},
    }
    return null;
}

/// The store's name for a build: the release, the first twelve digits of its tarball's hash,
/// the recipe and the platform. The hosted job caches the store by it.
pub fn buildName(a: std.mem.Allocator, held: Held, p: Platform) ![]const u8 {
    return a.print("git-{s}-{s}-r{d}-{s}", .{ held.version, held.sha256[0..12], recipe, p.name });
}

/// Where the sources and the machine's SDK are, for a build.
pub const Inputs = struct {
    zig: []const u8,
    zlib: []const u8,
    libressl: []const u8,
    nghttp2: []const u8,
    curl: []const u8,
    /// The macOS SDK, whose base libraries and frameworks a macOS build links.
    sdk: ?[]const u8 = null,
    jobs: usize = 4,
};

/// The environment every step of a build runs with: zig cc for the platform, the libraries
/// built so far, no pkg-config path but theirs, and the build's own CFLAGS.
pub fn environment(a: std.mem.Allocator, parent: *const std.process.Environ.Map, p: Platform, in: Inputs, prefix: []const u8) !std.process.Environ.Map {
    var env = try parent.clone(a);
    try env.put("CC", try a.print("{s} cc -target {s}", .{ in.zig, p.zig }));
    // nghttp2's configure looks for a C++ compiler too: zig's, never the host's.
    try env.put("CXX", try a.print("{s} c++ -target {s}", .{ in.zig, p.zig }));
    try env.put("AR", try a.print("{s} ar", .{in.zig}));
    try env.put("RANLIB", try a.print("{s} ranlib", .{in.zig}));
    try env.put("CPPFLAGS", try a.print("-I{s}/include{s}", .{ prefix, try frameworks(a, p, in) }));
    try env.put("LDFLAGS", try linkPaths(a, p, in, prefix));
    try env.put("PKG_CONFIG_LIBDIR", try a.print("{s}/lib/pkgconfig", .{prefix}));
    _ = env.swapRemove("PKG_CONFIG_PATH");
    try env.put("CFLAGS", library_cflags);
    _ = env.swapRemove("LIBS");
    return env;
}

fn frameworks(a: std.mem.Allocator, p: Platform, in: Inputs) ![]const u8 {
    if (p.kind != .macos) return "";
    return a.print(" -F{s}/System/Library/Frameworks", .{in.sdk.?});
}

fn linkPaths(a: std.mem.Allocator, p: Platform, in: Inputs, prefix: []const u8) ![]const u8 {
    if (p.kind != .macos) return a.print("-L{s}/lib", .{prefix});
    return a.print("-L{s}/lib -L{s}/usr/lib -F{s}/System/Library/Frameworks", .{ prefix, in.sdk.?, in.sdk.? });
}

/// One step of a build: a command in a source directory.
pub const Step = struct { cwd: []const u8, argv: []const []const u8 };

/// The build's steps, in order: zlib, LibreSSL, nghttp2 and curl into `prefix`, then git into
/// `out`,
/// each source copied to `work` first (a pinned source is never written to).
pub fn steps(a: std.mem.Allocator, p: Platform, in: Inputs, work: []const u8, prefix: []const u8, out: []const u8) ![]const Step {
    const jobs = try a.print("-j{d}", .{in.jobs});
    const zlib = try std.Io.Dir.path.join(a, &.{ work, "zlib" });
    const libressl = try std.Io.Dir.path.join(a, &.{ work, "libressl" });
    const nghttp2 = try std.Io.Dir.path.join(a, &.{ work, "nghttp2" });
    const curl = try std.Io.Dir.path.join(a, &.{ work, "curl" });
    const git = try std.Io.Dir.path.join(a, &.{ work, "git" });
    var list: std.ArrayList(Step) = .empty;
    try list.appendSlice(a, &.{
        // zlib's configure picks its archiver by system name, the host's unless told: on a Mac
        // Apple's libtool, which archived a Linux build's objects as nothing. A name it does not
        // know keeps AR (zig's) on every platform, and a static build takes nothing else from it.
        .{ .cwd = zlib, .argv = try a.dupe([]const u8, &.{ "./configure", "--static", "--uname=zig", try a.print("--prefix={s}", .{prefix}) }) },
        .{ .cwd = zlib, .argv = try a.dupe([]const u8, &.{ "make", jobs, "install" }) },
        .{ .cwd = libressl, .argv = try a.dupe([]const u8, &.{ "./configure", try a.print("--host={s}", .{p.host}), try a.print("--prefix={s}", .{prefix}), "--disable-shared", "--enable-static", "--disable-asm", "--disable-tests" }) },
        .{ .cwd = libressl, .argv = try a.dupe([]const u8, &.{ "make", jobs }) },
        .{ .cwd = libressl, .argv = try a.dupe([]const u8, &.{ "make", "install" }) },
        // The library alone (`--enable-lib-only`): its programs need what no runner is given.
        .{ .cwd = nghttp2, .argv = try a.dupe([]const u8, &.{ "./configure", try a.print("--host={s}", .{p.host}), try a.print("--prefix={s}", .{prefix}), "--disable-shared", "--enable-static", "--enable-lib-only" }) },
        .{ .cwd = nghttp2, .argv = try a.dupe([]const u8, &.{ "make", jobs }) },
        .{ .cwd = nghttp2, .argv = try a.dupe([]const u8, &.{ "make", "install" }) },
        .{ .cwd = curl, .argv = try curlConfigure(a, p, prefix) },
        .{ .cwd = curl, .argv = try a.dupe([]const u8, &.{ "make", jobs }) },
        .{ .cwd = curl, .argv = try a.dupe([]const u8, &.{ "make", "install" }) },
    });
    const make = try gitMake(a, p, in, prefix, out);
    try list.append(a, .{ .cwd = git, .argv = try std.mem.concat(a, []const u8, &.{ &.{ "make", jobs }, make, &.{"all"} }) });
    try list.append(a, .{ .cwd = git, .argv = try std.mem.concat(a, []const u8, &.{ &.{"make"}, make, &.{"install"} }) });
    return list.items;
}

fn curlConfigure(a: std.mem.Allocator, p: Platform, prefix: []const u8) ![]const []const u8 {
    return a.dupe([]const u8, &.{
        "./configure",                             try a.print("--host={s}", .{p.host}),
        try a.print("--prefix={s}", .{prefix}),    "--disable-shared",
        "--enable-static",                         try a.print("--with-openssl={s}", .{prefix}),
        try a.print("--with-zlib={s}", .{prefix}), try a.print("--with-ca-bundle={s}", .{p.ca_bundle}),
        "--without-ca-path",                       "--without-libpsl",
        "--without-libidn2",                       "--without-brotli",
        "--without-zstd",                          try a.print("--with-nghttp2={s}", .{prefix}),
        "--without-nghttp3",                       "--without-ngtcp2",
        "--without-libssh2",                       "--without-libssh",
        "--without-librtmp",                       "--without-libgsasl",
        "--disable-ldap",                          "--disable-ldaps",
        "--disable-docs",                          "--disable-manual",
    });
}

/// git's Makefile variables. `uname_*` are the platform's, never the host's; `LD_MAJOR_VERSION`
/// is empty so the Makefile asks no host linker its version (zig's linker takes none of the
/// flags it would add); curl is linked from its archive with what it needs, frameworks git
/// links of its own left out (zig's linker keeps a framework named twice, and dyld refuses a
/// program that names one twice). RUNTIME_PREFIX finds git's programs beside the binary, so a
/// build moved from the store still runs.
fn gitMake(a: std.mem.Allocator, p: Platform, in: Inputs, prefix: []const u8, out: []const u8) ![]const []const u8 {
    const macos = p.kind == .macos;
    var vars: std.ArrayList([]const u8) = .empty;
    try vars.appendSlice(a, &.{
        try a.print("CC={s} cc -target {s}", .{ in.zig, p.zig }),
        try a.print("AR={s} ar", .{in.zig}),
        try a.print("CFLAGS={s}", .{try gitCflags(a, p, in, prefix)}),
        try a.print("LDFLAGS={s}", .{try linkPaths(a, p, in, prefix)}),
        try a.print("CURL_CONFIG={s}/bin/curl-config", .{prefix}),
        try a.print("CURL_LDFLAGS={s}/lib/libcurl.a -lnghttp2 -lssl -lcrypto -lz{s}", .{ prefix, if (macos) " -framework CoreFoundation -framework SystemConfiguration" else " -lpthread" }),
        try a.print("ZLIB_PATH={s}", .{prefix}),
        try a.print("OPENSSLDIR={s}", .{prefix}),
        try a.print("uname_S={s}", .{p.uname_s}),
        try a.print("uname_M={s}", .{p.uname_m}),
        try a.print("uname_O={s}", .{switch (p.kind) {
            .macos => "Darwin",
            .glibc, .musl => "GNU/Linux",
            .freebsd => "FreeBSD",
        }}),
        "uname_R=",
        "uname_P=",
        "uname_V=",
        "LD_MAJOR_VERSION=",
        "RUNTIME_PREFIX=YesPlease",
        "NO_PERL=YesPlease",
        "NO_PYTHON=YesPlease",
        "NO_TCLTK=YesPlease",
        "NO_GETTEXT=YesPlease",
        "NO_EXPAT=YesPlease",
        "NO_RUST=YesPlease",
        // Linux's defaults link git's fuzz programs with a flag zig's linker refuses
        // (`--allow-multiple-definition`); the held git ships none of them.
        "LINK_FUZZ_PROGRAMS=",
        "INSTALL_SYMLINKS=YesPlease",
        // git's Makefile adds Homebrew's gettext and libiconv where the environment names a
        // Homebrew (`brew shellenv` exports HOMEBREW_PREFIX), for any platform: none here.
        "HOMEBREW_PREFIX=",
        try a.print("prefix={s}", .{out}),
    });
    if (macos) try vars.append(a, "NO_APPLE_COMMON_CRYPTO=YesPlease");
    // musl's regex has no REG_STARTEND, which git needs: git's own regex, as Alpine builds it.
    if (p.kind == .musl) try vars.append(a, "NO_REGEX=NeedsStartEnd");
    // git's FreeBSD defaults link the ports' libiconv; FreeBSD's libc holds iconv since 10.0.
    if (p.kind == .freebsd) try vars.append(a, "NEEDS_LIBICONV=");
    return vars.items;
}

/// The work copy's `config.mak`, which git's Makefile reads after its platform's defaults
/// (config.mak.uname): those of FreeBSD, OpenBSD, NetBSD and DragonFly add the ports'
/// /usr/local/include and /usr/local/lib, which on the machine that builds are its own. The
/// held git takes no header or library of the build machine's (`check` reads only what
/// each program links, so a header would pass unseen).
pub const git_config =
    \\BASIC_CFLAGS := $(filter-out -I/usr/local/include,$(BASIC_CFLAGS))
    \\BASIC_LDFLAGS := $(filter-out -L/usr/local/lib,$(BASIC_LDFLAGS))
    \\
;

/// git's CFLAGS: optimized without debug information, as its libraries are, with its own
/// assert()s kept, as distributions and Homebrew build it. zig cc defines NDEBUG at -O2,
/// which compiled git's asserts out, and relic's merge-ort tests pin where git's assert
/// stops a merge (relic's run 44118395187, ubuntu Debug 1/2): `-UNDEBUG`. The libraries
/// (`environment`) keep theirs.
pub fn gitCflags(a: std.mem.Allocator, p: Platform, in: Inputs, prefix: []const u8) ![]const u8 {
    const sdk = if (p.kind == .macos) try a.print(" -idirafter {s}/usr/include -F{s}/System/Library/Frameworks", .{ in.sdk.?, in.sdk.? }) else "";
    return a.print("{s} -UNDEBUG -I{s}/include{s}", .{ library_cflags, prefix, sdk });
}

/// The libraries' CFLAGS: optimized without debug information, which zig cc writes into an
/// ELF object unless told (`-g0`): with it, a Linux build was 150 MB to cache, against 23 on
/// a Mac.
const library_cflags = "-O2 -g0";

/// The libraries a program of the held git may link on `p`: the platform's base and nothing
/// else; on musl none, the build being static.
pub fn allowed(p: Platform, library: []const u8) bool {
    const base: []const []const u8 = switch (p.kind) {
        .macos => &.{
            "/usr/lib/libSystem.B.dylib",
            "/usr/lib/libiconv.2.dylib",
            "/usr/lib/libobjc.A.dylib",
            "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation",
            "/System/Library/Frameworks/CoreServices.framework/Versions/A/CoreServices",
            "/System/Library/Frameworks/SystemConfiguration.framework/Versions/A/SystemConfiguration",
            "/System/Library/Frameworks/Security.framework/Versions/A/Security",
        },
        .glibc => &.{ "libc.so.6", "libm.so.6", "libpthread.so.0", "libdl.so.2", "librt.so.1", "libresolv.so.2", "ld-linux-x86-64.so.2", "ld-linux-aarch64.so.1" },
        .musl => &.{},
        .freebsd => &.{ "libc.so.7", "libm.so.5", "libthr.so.3" },
    };
    return isOneOf(library, base);
}

/// What a program links, read from its own headers: a Mach-O's dylib load commands, an
/// ELF's DT_NEEDED entries; empty for a file that is neither (a script) or links nothing.
pub fn linked(a: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    if (bytes.len >= 4 and std.mem.readInt(u32, bytes[0..4], .little) == 0xfeedfacf) return machoLinked(a, bytes);
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "\x7fELF")) return elfLinked(a, bytes);
    return &.{};
}

fn machoLinked(a: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    if (bytes.len < 32) return error.TruncatedProgram;
    const count = std.mem.readInt(u32, bytes[16..20], .little);
    var at: usize = 32;
    var list: std.ArrayList([]const u8) = .empty;
    for (0..count) |_| {
        if (at + 8 > bytes.len) return error.TruncatedProgram;
        const cmd = std.mem.readInt(u32, bytes[at..][0..4], .little);
        const size = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
        if (size < 8 or at + size > bytes.len) return error.TruncatedProgram;
        // LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LAZY_LOAD_DYLIB, LC_LOAD_UPWARD_DYLIB.
        switch (cmd) {
            0xc, 0x80000018, 0x8000001f, 0x20, 0x80000023 => {
                if (size < 12) return error.TruncatedProgram;
                const offset = std.mem.readInt(u32, bytes[at + 8 ..][0..4], .little);
                if (offset >= size) return error.TruncatedProgram;
                const name = bytes[at + offset .. at + size];
                try list.append(a, name[0 .. std.mem.findScalar(u8, name, 0) orelse name.len]);
            },
            else => {},
        }
        at += size;
    }
    return list.items;
}

fn elfLinked(a: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    // 64-bit little-endian: every platform above.
    if (bytes.len < 64 or bytes[4] != 2 or bytes[5] != 1) return error.UnsupportedProgram;
    const shoff = std.mem.readInt(u64, bytes[0x28..][0..8], .little);
    const shentsize = std.mem.readInt(u16, bytes[0x3a..][0..2], .little);
    const shnum = std.mem.readInt(u16, bytes[0x3c..][0..2], .little);
    var list: std.ArrayList([]const u8) = .empty;
    for (0..shnum) |i| {
        const header = std.math.cast(usize, shoff + i * shentsize) orelse return error.TruncatedProgram;
        if (header + 64 > bytes.len) return error.TruncatedProgram;
        // SHT_DYNAMIC.
        if (std.mem.readInt(u32, bytes[header + 4 ..][0..4], .little) != 6) continue;
        const offset: usize = @intCast(std.mem.readInt(u64, bytes[header + 0x18 ..][0..8], .little));
        const size: usize = @intCast(std.mem.readInt(u64, bytes[header + 0x20 ..][0..8], .little));
        const link = std.mem.readInt(u32, bytes[header + 0x28 ..][0..4], .little);
        const strings_header = std.math.cast(usize, shoff + @as(u64, link) * shentsize) orelse return error.TruncatedProgram;
        if (strings_header + 64 > bytes.len or offset + size > bytes.len) return error.TruncatedProgram;
        const strings: usize = @intCast(std.mem.readInt(u64, bytes[strings_header + 0x18 ..][0..8], .little));
        var entry: usize = offset;
        while (entry + 16 <= offset + size) : (entry += 16) {
            const tag = std.mem.readInt(u64, bytes[entry..][0..8], .little);
            if (tag == 0) break;
            // DT_NEEDED.
            if (tag != 1) continue;
            const at = strings + @as(usize, @intCast(std.mem.readInt(u64, bytes[entry + 8 ..][0..8], .little)));
            if (at >= bytes.len) return error.TruncatedProgram;
            const rest = bytes[at..];
            try list.append(a, rest[0 .. std.mem.findScalar(u8, rest, 0) orelse rest.len]);
        }
    }
    return list.items;
}

/// Why a program of the build may not stand: a library outside the platform's base, or one
/// named twice; null when it may.
pub fn linkProblem(a: std.mem.Allocator, p: Platform, libraries: []const []const u8) !?[]const u8 {
    for (libraries, 0..) |library, i| {
        if (!allowed(p, library)) return try a.print("links {s}, which is neither a pinned source nor the platform's base", .{library});
        for (libraries[0..i]) |earlier| if (std.mem.eql(u8, earlier, library)) return try a.print("links {s} twice, which dyld refuses", .{library});
    }
    return null;
}

/// `url`'s bytes, checked against `sha256`. A transfer that fails, a body cut short among them
/// (`transfer.fetch`), is tried again (`tries.Tries`), a server that refuses waited out as long as
/// it asks; only a whole body whose hash differs is the pin's refusal, naming how many bytes came.
fn fetchChecked(c: *src.Context, url: []const u8, sha256: []const u8) ![]const u8 {
    var waits: tries.Tries = .init(c.io, &command.backoff, try command.refusalsWithin(c.*));
    while (true) {
        var failure: tries.Failure = .other;
        const said = failed: {
            const answer = transfer.fetch(c, .{ .url = url, .most = release_max }, transfer.quiet_limit) catch |err| {
                switch (err) {
                    error.ConnectionRefused, error.ConnectionResetByPeer, error.HttpConnectionClosing, error.UnknownHostName, error.NameServerFailure => failure = .{ .refused = null },
                    else => {},
                }
                break :failed try c.a.print("{t}", .{err});
            };
            if (answer.status == .ok) {
                const found = digest(answer.body);
                if (std.mem.eql(u8, &found, sha256)) return answer.body;
                c.fail("held git: {s}: the whole body, {d} bytes, has sha256 {s}, and ci/workflow.json holds {s}: not the release the package names", .{ url, answer.body.len, &found, sha256 });
                return error.CheckFailed;
            }
            const status = @backingInt(answer.status);
            if (tries.refuses(status) or answer.retry_after != null) failure = .{ .refused = answer.retry_after };
            break :failed try c.a.print("answered {d}", .{status});
        };
        const wait = waits.next(failure) orelse {
            c.fail("held git: {s} could not be fetched: {s}, {d} times", .{ url, said, waits.failed() });
            return error.CheckFailed;
        };
        c.report("held git: {s} failed ({s}); try {d} in {f}\n", .{ url, said, waits.failed() + 1, wait });
        try std.Io.sleep(c.io, wait, .awake);
    }
}

/// The most bytes a release is read to: a portable build is under 100 MB.
const release_max = 512 * 1024 * 1024;

/// A release's bytes at `url`, whole, asked for once.
fn fetch(c: *const src.Context, url: []const u8) ![]const u8 {
    const answer = try transfer.fetch(c, .{ .url = url, .most = release_max }, transfer.quiet_limit);
    return if (answer.status == .ok) answer.body else error.DownloadFailed;
}

fn digest(bytes: []const u8) [64]u8 {
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    return std.fmt.bytesToHex(sum, .lower);
}

/// The store's default: `PREFLIGHT_GIT_STORE` (a hosted job's, which it caches), else
/// `preflight-git` in Zig's global cache.
pub fn defaultStore(c: *src.Context, environ: *const std.process.Environ.Map) ![]const u8 {
    if (environ.get("PREFLIGHT_GIT_STORE")) |store| if (store.len != 0) return store;
    if (environ.get("ZIG_GLOBAL_CACHE_DIR")) |cache| if (cache.len != 0) return std.Io.Dir.path.join(c.a, &.{ cache, "preflight-git" });
    const home = environ.get("HOME") orelse environ.get("USERPROFILE") orelse return error.NoStore;
    return std.Io.Dir.path.join(c.a, &.{ home, ".cache", "zig", "preflight-git" });
}

/// The held git for `p` in `store`, built there from the release tarball and the pinned
/// sources when it is not yet: its directory, whose `bin/git` is the release. One build of it
/// runs in the store at a time (`locked`); one that waited takes what the other built.
pub fn build(c: *src.Context, environ: *const std.process.Environ.Map, held: Held, p: Platform, in: Inputs, store: []const u8) ![]const u8 {
    const io = c.io;
    const name = try buildName(c.a, held, p);
    const out = try std.Io.Dir.path.join(c.a, &.{ store, name });
    if (try keeps(c, store, name)) return out;
    var lock = try locked(c, store, name);
    defer lock.deinit(io);
    if (try keeps(c, store, name)) return out;
    const work = try std.Io.Dir.path.join(c.a, &.{ store, try c.a.print("{s}.work", .{name}) });
    const partial = try std.Io.Dir.path.join(c.a, &.{ store, try c.a.print("{s}.partial", .{name}) });
    try std.Io.Dir.cwd().deleteTree(io, work);
    try std.Io.Dir.cwd().deleteTree(io, partial);
    try std.Io.Dir.cwd().createDirPath(io, work);
    c.report("held git: building {s} (zlib {s}, LibreSSL {s}, nghttp2 {s}, curl {s}, zig cc -target {s})\n", .{ name, sources.zlib, sources.libressl, sources.nghttp2, sources.curl, p.zig });
    const tarball = try fetchChecked(c, try tarballUrl(c.a, held.version), held.sha256);
    try unpackRelease(c, tarball, held.version, work);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(c.a, &.{ work, "git", "config.mak" }), .data = git_config });
    // The pinned sources are read-only: each is copied to be built. A build names them as they
    // sit in the package (`./zig-pkg/<hash>`), and the copy runs in the work directory, so each
    // is made absolute first (every hosted job's held git failed at the first copy).
    for ([_][]const u8{ in.zlib, in.libressl, in.nghttp2, in.curl }, [_][]const u8{ "zlib", "libressl", "nghttp2", "curl" }) |given, to| {
        const from = try std.Io.Dir.cwd().realPathFileAlloc(io, given, c.a);
        try run(c, environ, work, &.{ "cp", "-R", try c.a.print("{s}/.", .{from}), to });
        try run(c, environ, work, &.{ "chmod", "-R", "u+w", to });
        // One time for every file: a package's files carry the time they were unpacked, in no
        // order, so make took a release's generated Makefile.in and configure for older than
        // what they are generated from and ran automake and autoconf, which a runner has not
        // (LibreSSL's make, exit 127, on every Linux and macOS job of run 43773076157).
        try run(c, environ, work, &.{ "find", to, "-exec", "touch", "-h", "-t", "200001010000", "{}", "+" });
    }
    const prefix = try std.Io.Dir.path.join(c.a, &.{ work, "prefix" });
    var env = try environment(c.a, environ, p, in, prefix);
    for (try steps(c.a, p, in, work, prefix, partial)) |step| try run(c, &env, step.cwd, step.argv);
    try speaksHttp2(c, prefix);
    try check(c, held, p, partial);
    try place(io, partial, out);
    try std.Io.Dir.cwd().deleteTree(io, work);
    c.report("held git: {s} built into {s}\n", .{ name, store });
    return out;
}

/// Where a held git sits for the steps after the one that holds it: its directory of programs
/// and the program's name there.
pub const OnPath = struct { bin: []const u8, program: []const u8 };

/// The held git for `target` held with no build of the package, or null when it is still to
/// build. Git for Windows is installed from its release (`installWindows`), which names none
/// of the pinned sources; elsewhere a git the store keeps (a hosted job's comes back from its
/// cache) is the job's. Only a git still to build needs the build (`zig build ci-held-git`)
/// to name the pinned sources, and its build runner compiled cold in every job that held a
/// git, whatever its store held.
pub fn withoutBuild(c: *src.Context, environ: *const std.process.Environ.Map, held: Held, target: std.Target, store: []const u8) !?OnPath {
    if (target.os.tag == .windows) return .{ .bin = try std.Io.Dir.path.join(c.a, &.{ try installWindows(c, environ, held, target.cpu.arch, store), "cmd" }), .program = "git.exe" };
    const p = platform(target) orelse return null;
    const name = try buildName(c.a, held, p);
    const out = try std.Io.Dir.path.join(c.a, &.{ store, name });
    if (!try keeps(c, store, name)) return null;
    return .{ .bin = try std.Io.Dir.path.join(c.a, &.{ out, "bin" }), .program = "git" };
}

/// Whether `store` keeps the build named `name`, which is said where it does.
fn keeps(c: *src.Context, store: []const u8, name: []const u8) !bool {
    if (!try exists(c.io, try std.Io.Dir.path.join(c.a, &.{ store, name, "bin", "git" }))) return false;
    c.report("held git: {s}, kept in {s}\n", .{ name, store });
    return true;
}

/// The lock of the git named `name` in `store`, held until it is closed: every package of the
/// machine shares the default store, and what makes a git there works under names fixed by the
/// git's own. The system lets it go with the process that held it, so one stopped halfway leaves
/// nothing to clear.
fn locked(c: *src.Context, store: []const u8, name: []const u8) !aegis.own.File {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(c.io, store);
    const path = try std.Io.Dir.path.join(c.a, &.{ store, try c.a.print("{s}.lock", .{name}) });
    return .init(cwd.createFile(c.io, path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
        error.WouldBlock => held: {
            c.report("held git: {s} is being made in {s} by another run; waiting for it\n", .{ name, store });
            break :held try cwd.createFile(c.io, path, .{ .truncate = false, .lock = .exclusive });
        },
        else => |e| return e,
    });
}

/// `made`, a git made whole under a name of its own, moved to `out`, its name in the store,
/// which so never holds part of one. What `out` held goes. Called under the git's lock.
fn place(io: std.Io, made: []const u8, out: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, out);
    try std.Io.Dir.rename(cwd, made, cwd, out, io);
}

fn exists(io: std.Io, path: []const u8) !bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

/// The largest xz dictionary a release tarball may use: `xz -9`'s, 64 MiB.
const xz_dictionary_max: u64 = 64 << 20;

/// git's release tarball `tarball` (an xz tar of the one directory `git-<version>`) written under
/// `work` as `git`, by hold's extraction: each name and link kept inside, no device, each mode
/// as its `data` mode leaves it, the archive's times kept for make.
fn unpackRelease(c: *src.Context, tarball: []const u8, version: []const u8, work: []const u8) !void {
    var input: std.Io.Reader = .fixed(tarball);
    var xz_buffer: [16 * 1024]u8 = undefined;
    var xz: warp.xz.Decompress.Reader = .init(c.a, &input, &xz_buffer, warp.xz.Decompress.windowLength(xz_dictionary_max), .{});
    defer xz.deinit();
    var buffer: [16 * 1024]u8 = undefined;
    var tar: hold.tar.Reader = .init(c.a, &xz.interface, &buffer, .{});
    defer tar.deinit();
    var dir = try std.Io.Dir.cwd().openDir(c.io, work, .{});
    defer dir.close(c.io);
    _ = try hold.extract(c.io, c.a, dir, .{ .tar = &tar }, .{});
    const top = try c.a.print("git-{s}", .{version});
    std.Io.Dir.rename(dir, top, dir, "git", c.io) catch |err| switch (err) {
        error.FileNotFound => {
            c.fail("held git: git-{s}.tar.xz holds no directory {s} at its top", .{ version, top });
            return error.CheckFailed;
        },
        else => |e| return e,
    };
}

fn run(c: *src.Context, environ: *const std.process.Environ.Map, cwd: []const u8, argv: []const []const u8) !void {
    if (try c.runChild(.{ .name = "held git build", .argv = argv, .cwd = .{ .path = cwd }, .environ_map = environ })) return;
    c.fail("held git: `{s}` in {s} failed", .{ try std.mem.join(c.a, " ", argv), cwd });
    return error.CheckFailed;
}

/// A build stands when its git is the release and every program it made links the
/// platform's base alone, each library once.
/// Fails unless the curl the build made speaks HTTP/2, as its `curl-config --features` says:
/// curl configured without nghttp2 builds and links all the same, and git's
/// `http.version=HTTP/2` then falls back to HTTP/1.1 (relic's HTTP/2 fetch, run 43807094616).
fn speaksHttp2(c: *src.Context, prefix: []const u8) !void {
    const config = try std.Io.Dir.path.join(c.a, &.{ prefix, "bin", "curl-config" });
    const said = try seam.run(c.a, c.io, .{ .argv = &.{ "sh", config, "--features" } }, .line);
    var features = std.mem.tokenizeAny(u8, said.stdout, " \r\n");
    while (features.next()) |feature| if (std.mem.eql(u8, feature, "HTTP2")) return;
    c.fail("held git: its curl does not speak HTTP/2 ({s} --features says {s})", .{ config, std.mem.trim(u8, said.stdout, " \r\n") });
    return error.CheckFailed;
}

fn check(c: *src.Context, held: Held, p: Platform, out: []const u8) !void {
    const io = c.io;
    // A build for another machine (the riscv64 one) is run there, not here.
    const here = platform(builtin.target);
    if (here != null and std.mem.eql(u8, here.?.name, p.name)) {
        const said = try seam.run(c.a, io, .{ .argv = &.{ try std.Io.Dir.path.join(c.a, &.{ out, "bin", "git" }), "--version" } }, .line);
        const want = try c.a.print("git version {s}", .{held.version});
        if (!command.succeeded(said) or !std.mem.eql(u8, std.mem.trimEnd(u8, said.stdout, "\r\n"), want)) {
            c.fail("held git: the build says {s}, not {s}", .{ std.mem.trimEnd(u8, said.stdout, "\r\n"), want });
            return error.CheckFailed;
        }
    }
    for ([_][]const u8{ "bin", "libexec/git-core" }) |sub| {
        const path = try std.Io.Dir.path.join(c.a, &.{ out, sub });
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            // The build's own programs, read only for what they link.
            const bytes = try seam.file(io, dir, entry.name, c.a, .program);
            const libraries = linked(c.a, bytes) catch |err| {
                c.fail("held git: {s}/{s} could not be read: {t}", .{ path, entry.name, err });
                return error.CheckFailed;
            };
            if (try linkProblem(c.a, p, libraries)) |why| {
                c.fail("held git: {s}/{s} {s}", .{ path, entry.name, why });
                return error.CheckFailed;
            }
        }
    }
}

/// Git for Windows' release `held` names, unpacked into the store (`Git-<version>-<arch>`
/// there) from its portable build checked against the configuration's hash and kept beside it,
/// and returns that directory, whose `cmd\git.exe` runs it. No installer runs: an installer
/// refuses to put an older release beside the runner's newer Git ("InitializeSetup returned
/// False", every Windows job of run 43794141206), and one over it cannot replace the programs
/// of the bash running the job's steps (run 43773076157). One the store kept is used as it is.
/// It is unpacked under a name of its own and moved into place once its git answers, so the
/// store holds it whole or not at all.
pub fn installWindows(c: *src.Context, environ: *const std.process.Environ.Map, held: Held, arch: std.Target.Cpu.Arch, store: []const u8) ![]const u8 {
    const io = c.io;
    const portable = try windowsPortable(c.a, held.version, arch);
    const sha256 = if (arch == .aarch64) held.windows_aarch64 else held.windows_x86_64;
    const kept = try std.Io.Dir.path.join(c.a, &.{ store, portable.name });
    const name = try c.a.print("Git-{s}-{t}", .{ held.version, arch });
    const dir = try std.Io.Dir.path.join(c.a, &.{ store, name });
    const want = try c.a.print("git version {s}.windows.1", .{held.version});
    if (try keepsWindows(c, dir, want)) return dir;
    var lock = try locked(c, store, name);
    defer lock.deinit(io);
    if (try keepsWindows(c, dir, want)) return dir;
    try keepPortable(c, kept, portable.url, sha256);
    const partial = try std.Io.Dir.path.join(c.a, &.{ store, try c.a.print("{s}.partial", .{name}) });
    try std.Io.Dir.cwd().deleteTree(io, partial);
    // 7-Zip's self-extractor: `-o` names where it unpacks, `-y` asks nothing. It then runs the
    // build's own post-install script there, and returns when that has ended.
    try run(c, environ, store, &.{ kept, try c.a.print("-o{s}", .{partial}), "-y" });
    const git = try std.Io.Dir.path.join(c.a, &.{ partial, "cmd", "git.exe" });
    if (try saysOther(c, git, want)) |said| {
        c.fail("held git: {s} says {s}, not {s}", .{ git, said, want });
        return error.CheckFailed;
    }
    try place(io, partial, dir);
    c.report("held git: {s} unpacked in {s}\n", .{ want, dir });
    return dir;
}

/// Whether `dir` in the store is the Git for Windows that says `want`, which is said where it is.
fn keepsWindows(c: *src.Context, dir: []const u8, want: []const u8) !bool {
    const git = try std.Io.Dir.path.join(c.a, &.{ dir, "cmd", "git.exe" });
    if (!try exists(c.io, git) or try saysOther(c, git, want) != null) return false;
    c.report("held git: {s}, kept in {s}\n", .{ want, dir });
    return true;
}

/// Leaves at `kept`, in the store, the portable build whose bytes `sha256` names, checked
/// before it runs: the one the store kept, or the one at `url` where it keeps none or other
/// bytes. Written under a name of its own first, so `kept` is never part of one.
fn keepPortable(c: *src.Context, kept: []const u8, url: []const u8, sha256: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (seam.file(c.io, cwd, kept, c.a, .program)) |bytes| {
        if (std.mem.eql(u8, &digest(bytes), sha256)) return;
        c.report("held git: {s}, {d} bytes, is not the build ci/workflow.json names; it is fetched\n", .{ kept, bytes.len });
    } else |err| switch (err) {
        error.Canceled, error.OutOfMemory => |e| return e,
        else => {},
    }
    const bytes = try fetchChecked(c, url, sha256);
    const partial = try c.a.print("{s}.partial", .{kept});
    try cwd.writeFile(c.io, .{ .sub_path = partial, .data = bytes });
    try std.Io.Dir.rename(cwd, partial, cwd, kept, c.io);
}

/// What `git --version` says when it is not `want`; null when it is.
fn saysOther(c: *src.Context, git: []const u8, want: []const u8) !?[]const u8 {
    const said = try seam.run(c.a, c.io, .{ .argv = &.{ git, "--version" } }, .line);
    const line = std.mem.trimEnd(u8, said.stdout, "\r\n");
    return if (command.succeeded(said) and std.mem.eql(u8, line, want)) null else line;
}

/// The `git` of `ci/workflow.json` for `version`: its tarball's and portable builds' hashes, each
/// fetched and hashed here, written for the diff to show.
pub fn pin(c: *src.Context, path: []const u8, version: []const u8) !void {
    if (!isRelease(version)) {
        c.fail("held-git-pin: {s} is no release; name one as 2.56.0", .{version});
        return error.CheckFailed;
    }
    var hashes: [3][64]u8 = undefined;
    const urls = [_][]const u8{ try tarballUrl(c.a, version), (try windowsPortable(c.a, version, .x86_64)).url, (try windowsPortable(c.a, version, .aarch64)).url };
    for (urls, &hashes) |url, *hash| {
        c.report("held-git-pin: {s}\n", .{url});
        hash.* = digest(fetch(c, url) catch |err| {
            c.fail("held-git-pin: {s} could not be fetched: {t}", .{ url, err });
            return error.CheckFailed;
        });
    }
    const config = try c.options(path);
    if (config != .object) {
        c.fail("held-git-pin: {s} is no JSON object", .{path});
        return error.CheckFailed;
    }
    const windows: src.Value = .{ .object = try c.a.dupe(src.Member, &.{ .{ .key = "x86_64", .value = .{ .string = &hashes[1] } }, .{ .key = "aarch64", .value = .{ .string = &hashes[2] } } }) };
    const git: src.Value = .{ .object = try c.a.dupe(src.Member, &.{ .{ .key = "version", .value = .{ .string = version } }, .{ .key = "sha256", .value = .{ .string = &hashes[0] } }, .{ .key = "windows", .value = windows } }) };
    const pinned = try src.with(c.a, config, "git", git);
    const text = try src.writeJson(c.a, pinned, .{ .whitespace = .indent_2 });
    try c.directory().writeFile(c.io, .{ .sub_path = path, .data = try std.mem.concat(c.a, u8, &.{ text, "\n" }) });
    c.report("held-git-pin: {s} holds git {s}\n", .{ path, version });
}

test "a held git is a release and three sha256s, each refused by name" {
    const a = std.testing.allocator;
    const tarball_sha = "26c56c296b38c0695b26fa95f475f1d01704d2d38e73465ca30b0b2f5dc789d3";
    const good = try a.print("{{\"git\": {{\"version\": \"2.56.0\", \"sha256\": \"{s}\", \"windows\": {{\"x86_64\": \"{s}\", \"aarch64\": \"{s}\"}}}}}}", .{ tarball_sha, tarball_sha, tarball_sha });
    defer a.free(good);
    var parsed = try src.parsedValue(a, good);
    defer parsed.deinit();
    const held = (try parse(parsed.value)).?;
    try std.testing.expectEqualStrings("2.56.0", held.version);
    try std.testing.expectEqualStrings(tarball_sha, held.windows_aarch64);
    var none = try src.parsedValue(a, "{\"targets\": []}");
    defer none.deinit();
    try std.testing.expectEqual(null, try parse(none.value));
    for ([_][]const u8{
        "{\"git\": \"2.56.0\"}",
        "{\"git\": {\"version\": \"2.56\", \"sha256\": \"x\", \"windows\": {}}}",
        "{\"git\": {\"version\": \"2.56.0\", \"sha256\": \"ABC\", \"windows\": {}}}",
        "{\"git\": {\"version\": \"2.56.0\", \"latest\": true}}",
    }) |text| {
        var bad = try src.parsedValue(a, text);
        defer bad.deinit();
        try std.testing.expectError(error.InvalidHeldGit, parse(bad.value));
        try std.testing.expect(problem.len != 0);
    }
    try std.testing.expect(isRelease("2.56.0") and !isRelease("2.56") and !isRelease("2.56.0-rc1") and !isRelease("v2.56.0"));
}

test "a git meets the configuration's release when it is that release or later, whatever its build adds" {
    for ([_][]const u8{ "git version 2.56.1", "git version 2.56.1.windows.1", "git version 2.56.2", "git version 2.57.0.rc0.12.gabcdef", "git version 3.0.0 (Apple Git-200)" }) |said| try std.testing.expect(meets(said, "2.56.1"));
    for ([_][]const u8{ "git version 2.56.0", "git version 2.39.5 (Apple Git-154)", "git version 1.99.99", "not git", "" }) |said| try std.testing.expect(!meets(said, "2.56.1"));
    try std.testing.expectEqual([3]u32{ 2, 56, 1 }, release("2.56.1").?);
    try std.testing.expectEqual(@as(?[3]u32, null), release("git version 2.56"));
}

test "the machine's git is the first on PATH, the job's where it meets the release, and why git is built where it does not" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][2][]const u8{ .{ "new", "2.57.0" }, .{ "old", "2.56.0" } }) |git| {
        try tmp.dir.createDirPath(io, git[0]);
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/git", .{git[0]}), .data = try a.print("#!/bin/sh\necho 'git version {s}'\n", .{git[1]}), .flags = .{ .permissions = .executable_file } });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var held: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .held = &held };
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("PATH", try a.print("{s}/none:{s}/new:{s}/old", .{ root, root, root }));
    const found = (try machineGit(&c, &environ, "2.56.1")).?;
    try std.testing.expectEqualStrings(try a.print("{s}/new/git", .{root}), found.path);
    try std.testing.expectEqualStrings("git version 2.57.0", found.said);
    try std.testing.expect(found.serves);
    try environ.put("PATH", try a.print("{s}/old:{s}/new", .{ root, root }));
    const older = (try machineGit(&c, &environ, "2.56.1")).?;
    try std.testing.expect(!older.serves);
    try std.testing.expectEqualStrings(try a.print("build git 2.56.1, as the machine's is older ({s}/old/git, git version 2.56.0)", .{root}), try MachineGit.building(a, "2.56.1", older));
    try environ.put("PATH", try a.print("{s}/none", .{root}));
    try std.testing.expectEqual(@as(?MachineGit, null), try machineGit(&c, &environ, "2.56.1"));
    try std.testing.expectEqualStrings("build git 2.56.1, as the machine has none", try MachineGit.building(a, "2.56.1", null));
}

test "a held git its store keeps is held with no build of the package, and one it lacks is left to the build" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const target = try std.Target.Query.parse(.{ .arch_os_abi = "x86_64-linux-gnu" });
    const linux = try std.zig.system.resolveTargetQuery(io, target);
    const sha = "26c56c296b38c0695b26fa95f475f1d01704d2d38e73465ca30b0b2f5dc789d3";
    const held: Held = .{ .version = "2.56.0", .sha256 = sha, .windows_x86_64 = sha, .windows_aarch64 = sha };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try tmp.dir.realPathFileAlloc(io, ".", a);
    var said: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .held = &said };
    var environ: std.process.Environ.Map = .init(a);
    try std.testing.expectEqual(@as(?OnPath, null), try withoutBuild(&c, &environ, held, linux, store));
    const name = try buildName(a, held, platform(linux).?);
    try tmp.dir.createDirPath(io, try a.print("{s}/bin", .{name}));
    try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/bin/git", .{name}), .data = "" });
    const on = (try withoutBuild(&c, &environ, held, linux, store)).?;
    try std.testing.expectEqualStrings(try a.print("{s}/{s}/bin", .{ store, name }), on.bin);
    try std.testing.expectEqualStrings("git", on.program);
}

test "a build of a git another run is making in the store waits for it and takes it, and touches nothing of the other's" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const linux = platform(try std.zig.system.resolveTargetQuery(io, try std.Target.Query.parse(.{ .arch_os_abi = "x86_64-linux-gnu" }))).?;
    const sha = "26c56c296b38c0695b26fa95f475f1d01704d2d38e73465ca30b0b2f5dc789d3";
    const held: Held = .{ .version = "2.56.0", .sha256 = sha, .windows_x86_64 = sha, .windows_aarch64 = sha };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: []const u8 = try tmp.dir.realPathFileAlloc(io, ".", a);
    const name = try buildName(a, held, linux);
    var c: src.Context = .{ .a = a, .io = io };
    // The run that is building it: its lock, and its work directory.
    try tmp.dir.createDirPath(io, try a.print("{s}.work/zlib", .{name}));
    var lock = try locked(&c, store, name);
    // Its own memory: the arena is this thread's.
    var other_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer other_arena.deinit();
    var said: std.Io.Writer.Allocating = .init(other_arena.allocator());
    var other: src.Context = .{ .a = other_arena.allocator(), .io = io, .held = &said };
    var environ: std.process.Environ.Map = .init(a);
    const inputs: Inputs = .{ .zig = "zig", .zlib = "", .libressl = "", .nghttp2 = "", .curl = "" };
    var building = io.concurrent(build, .{ &other, &environ, held, linux, inputs, store }) catch |err| {
        lock.deinit(io);
        return err;
    };
    defer _ = building.cancel(io) catch "";
    {
        defer lock.deinit(io);
        try std.Io.sleep(io, .fromMilliseconds(300), .awake);
        try tmp.dir.access(io, try a.print("{s}.work/zlib", .{name}), .{});
        try tmp.dir.createDirPath(io, try a.print("{s}/bin", .{name}));
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/bin/git", .{name}), .data = "" });
    }
    try std.testing.expectEqualStrings(try std.Io.Dir.path.join(a, &.{ store, name }), try building.await(io));
    try tmp.dir.access(io, try a.print("{s}.work/zlib", .{name}), .{});
    try std.testing.expect(std.mem.find(u8, said.written(), "by another run; waiting for it\n") != null);
}

test "Git for Windows is in the store whole or not at all: an unpack that stops leaves none, and the next run's is used" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try tmp.dir.realPathFileAlloc(io, ".", a);
    // A portable build that unpacks its git first, and stops there where the store holds `stop`.
    const portable =
        \\#!/bin/sh
        \\dir=${1#-o}
        \\mkdir -p "$dir/cmd" || exit 1
        \\printf '#!/bin/sh\necho git version 2.56.0.windows.1\n' > "$dir/cmd/git.exe"
        \\chmod +x "$dir/cmd/git.exe"
        \\test -e stop && exit 1
        \\echo rest > "$dir/rest"
        \\
    ;
    const sha = digest(portable);
    const held: Held = .{ .version = "2.56.0", .sha256 = &sha, .windows_x86_64 = &sha, .windows_aarch64 = &sha };
    try tmp.dir.writeFile(io, .{ .sub_path = (try windowsPortable(a, held.version, .x86_64)).name, .data = portable, .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(io, .{ .sub_path = "stop", .data = "" });
    var said: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .held = &said };
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("PATH", "/usr/bin:/bin");
    try std.testing.expectError(error.CheckFailed, installWindows(&c, &environ, held, .x86_64, store));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "Git-2.56.0-x86_64", .{}));
    try tmp.dir.deleteFile(io, "stop");
    const dir = try installWindows(&c, &environ, held, .x86_64, store);
    try std.testing.expectEqualStrings(try a.print("{s}/Git-2.56.0-x86_64", .{store}), dir);
    try tmp.dir.access(io, "Git-2.56.0-x86_64/rest", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "Git-2.56.0-x86_64.partial", .{}));
}

test "a portable build the store holds part of is fetched again, and a whole one is used as it is" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const kept = try std.Io.Dir.path.join(a, &.{ root, "PortableGit.7z.exe" });
    try tmp.dir.writeFile(io, .{ .sub_path = "PortableGit.7z.exe", .data = "abc" });
    var said: std.Io.Writer.Allocating = .init(a);
    var c: src.Context = .{ .a = a, .io = io, .held = &said };
    const sha = digest("abcdefghij");
    const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var accepted: ?std.Io.net.Stream = null;
    const serving = try std.Thread.spawn(.{}, transfer.serve, .{ &server, "abcdefghij", &accepted });
    const url = try a.print("http://127.0.0.1:{d}/PortableGit.7z.exe", .{server.socket.address.getPort()});
    const fetched = keepPortable(&c, kept, url, &sha);
    serving.join();
    if (accepted) |stream| stream.close(io);
    try fetched;
    try std.testing.expectEqualStrings("abcdefghij", try tmp.dir.readFileAlloc(io, "PortableGit.7z.exe", a, .limited(64)));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "PortableGit.7z.exe.partial", .{}));
    // Asked again, no server answers: the store's is used.
    try keepPortable(&c, kept, "http://127.0.0.1:1/PortableGit.7z.exe", &sha);
    try std.testing.expectEqual(@as(usize, 0), c.errors);
}

test "every hosted platform and the riscv64 machine are named outright, and no other" {
    const query = struct {
        fn of(text: []const u8) !std.Target {
            return std.zig.system.resolveTargetQuery(std.testing.io, try std.Target.Query.parse(.{ .arch_os_abi = text }));
        }
    }.of;
    try std.testing.expectEqualStrings("aarch64-macos.13.0", platform(try query("aarch64-macos")).?.zig);
    try std.testing.expectEqualStrings("x86_64-linux-gnu.2.31", platform(try query("x86_64-linux-gnu")).?.zig);
    try std.testing.expectEqualStrings("riscv64-linux-musl", platform(try query("riscv64-linux-musl")).?.zig);
    try std.testing.expectEqual(null, platform(try query("x86_64-windows-gnu")));
    try std.testing.expectEqualStrings("x86_64-freebsd", platform(try query("x86_64-freebsd")).?.zig);
    try std.testing.expectEqual(null, platform(try query("riscv64-linux-gnu")));
}

test "git is made with zig cc for the platform, the host asked nothing, and the features left out named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const riscv: Platform = platform(try std.zig.system.resolveTargetQuery(std.testing.io, try std.Target.Query.parse(.{ .arch_os_abi = "riscv64-linux-musl" }))).?;
    const made = try steps(a, riscv, .{ .zig = "/z/zig", .zlib = "/s/zlib", .libressl = "/s/libressl", .nghttp2 = "/s/nghttp2", .curl = "/s/curl" }, "/w", "/w/prefix", "/out");
    const git = made[made.len - 2].argv;
    // Every directory is joined as the host joins paths: the steps' test runs on Windows too,
    // where git is never made, so no expected directory is written with `/`.
    const work = struct {
        fn in(gpa: std.mem.Allocator, name: []const u8) ![]const u8 {
            return std.Io.Dir.path.join(gpa, &.{ "/w", name });
        }
    }.in;
    try std.testing.expectEqualStrings(try work(a, "git"), made[made.len - 2].cwd);
    for ([_][]const u8{ "CC=/z/zig cc -target riscv64-linux-musl", "uname_S=Linux", "uname_M=riscv64", "LD_MAJOR_VERSION=", "NO_PERL=YesPlease", "NO_EXPAT=YesPlease", "NO_GETTEXT=YesPlease", "RUNTIME_PREFIX=YesPlease", "prefix=/out" }) |variable| {
        try std.testing.expect(isOneOf(variable, git));
    }
    // Neither curl nor iconv is left out: HTTP and HTTPS, and every encoding the platform has.
    for (git) |arg| try std.testing.expect(!std.mem.startsWith(u8, arg, "NO_CURL") and !std.mem.startsWith(u8, arg, "NO_ICONV") and !std.mem.startsWith(u8, arg, "NO_OPENSSL"));
    for (made) |step| try std.testing.expect(std.mem.startsWith(u8, step.cwd, "/w" ++ std.Io.Dir.path.sep_str));
    // nghttp2's library, then curl over it: git speaks HTTP/2 (relic's HTTP/2 fetch, run 43807094616).
    const nghttp2 = made[5];
    try std.testing.expectEqualStrings(try work(a, "nghttp2"), nghttp2.cwd);
    try std.testing.expect(isOneOf("--host=riscv64-linux-musl", nghttp2.argv) and isOneOf("--enable-lib-only", nghttp2.argv) and isOneOf("--disable-shared", nghttp2.argv));
    const curl = made[8].argv;
    try std.testing.expectEqualStrings(try work(a, "curl"), made[8].cwd);
    try std.testing.expect(isOneOf("--host=riscv64-linux-musl", curl) and isOneOf("--with-openssl=/w/prefix", curl) and isOneOf("--with-nghttp2=/w/prefix", curl) and isOneOf("--with-ca-bundle=/etc/ssl/certs/ca-certificates.crt", curl));
    for (git) |arg| if (std.mem.startsWith(u8, arg, "CURL_LDFLAGS=")) try std.testing.expect(std.mem.find(u8, arg, "libcurl.a -lnghttp2 ") != null);
    // No host tool by the host's name: zlib keeps zig's archiver, git links no fuzz program
    // through a flag zig's linker refuses, and musl's regex is git's own.
    try std.testing.expect(isOneOf("--uname=zig", made[0].argv));
    try std.testing.expect(isOneOf("LINK_FUZZ_PROGRAMS=", git) and isOneOf("NO_REGEX=NeedsStartEnd", git));
    var parent = std.process.Environ.Map.init(a);
    try parent.put("CFLAGS", "-g -O0");
    const env = try environment(a, &parent, riscv, .{ .zig = "/z/zig", .zlib = "/s/zlib", .libressl = "/s/libressl", .nghttp2 = "/s/nghttp2", .curl = "/s/curl" }, "/w/prefix");
    try std.testing.expectEqualStrings("/z/zig ar", env.get("AR").?);
    try std.testing.expectEqualStrings("-O2 -g0", env.get("CFLAGS").?);
}

test "a program may link the platform's base alone, and none twice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mac: Platform = platform(try std.zig.system.resolveTargetQuery(std.testing.io, try std.Target.Query.parse(.{ .arch_os_abi = "aarch64-macos" }))).?;
    const core = "/System/Library/Frameworks/CoreServices.framework/Versions/A/CoreServices";
    try std.testing.expectEqual(null, try linkProblem(a, mac, &.{ "/usr/lib/libSystem.B.dylib", "/usr/lib/libiconv.2.dylib", core }));
    try std.testing.expect(try linkProblem(a, mac, &.{ core, "/usr/lib/libSystem.B.dylib", core }) != null);
    try std.testing.expect(try linkProblem(a, mac, &.{"/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib"}) != null);
    const gnu: Platform = platform(try std.zig.system.resolveTargetQuery(std.testing.io, try std.Target.Query.parse(.{ .arch_os_abi = "x86_64-linux-gnu" }))).?;
    try std.testing.expectEqual(null, try linkProblem(a, gnu, &.{ "libc.so.6", "libpthread.so.0" }));
    try std.testing.expect(try linkProblem(a, gnu, &.{"libcurl.so.4"}) != null);
}

test "what a Mach-O program links is read from its load commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes: [32 + 2 * 56]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], 0xfeedfacf, .little);
    std.mem.writeInt(u32, bytes[16..20], 2, .little);
    for ([_][]const u8{ "/usr/lib/libSystem.B.dylib", "/usr/lib/libiconv.2.dylib" }, 0..) |name, i| {
        const at = 32 + i * 56;
        std.mem.writeInt(u32, bytes[at..][0..4], 0xc, .little);
        std.mem.writeInt(u32, bytes[at + 4 ..][0..4], 56, .little);
        std.mem.writeInt(u32, bytes[at + 8 ..][0..4], 24, .little);
        @memcpy(bytes[at + 24 ..][0..name.len], name);
    }
    const names = try linked(a, &bytes);
    try std.testing.expectEqual(2, names.len);
    try std.testing.expectEqualStrings("/usr/lib/libiconv.2.dylib", names[1]);
    try std.testing.expectEqual(0, (try linked(a, "#!/bin/sh\n")).len);
}

test "git keeps its assert()s, which zig cc's -O2 alone compiles out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A probe that compiles only where assert() is kept.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "probe.c", .data =
        \\#include <assert.h>
        \\#ifdef NDEBUG
        \\#error "assert() is compiled out: NDEBUG is defined"
        \\#endif
        \\int probe(int x) { assert(x > 0); return x; }
        \\
    });
    const in: Inputs = .{ .zig = "zig", .zlib = "/s/zlib", .libressl = "/s/libressl", .nghttp2 = "/s/nghttp2", .curl = "/s/curl" };
    // The Linux platforms, whose libc headers zig ships: the probe compiles on any host.
    for ([_][]const u8{ "x86_64-linux-gnu", "aarch64-linux-gnu", "riscv64-linux-musl" }) |name| {
        const p = platform(try std.zig.system.resolveTargetQuery(std.testing.io, try std.Target.Query.parse(.{ .arch_os_abi = name }))).?;
        for ([_]struct { []const u8, bool }{ .{ try gitCflags(a, p, in, "/w/prefix"), true }, .{ library_cflags, false } }) |case| {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(a, &.{ "zig", "cc", "-target", p.zig, "-c", "probe.c", "-o", "probe.o" });
            var flags = std.mem.tokenizeScalar(u8, case[0], ' ');
            while (flags.next()) |flag| try argv.append(a, flag);
            const compiled = try seam.build(a, std.testing.io, .{ .argv = argv.items, .cwd = .{ .dir = tmp.dir } });
            const kept = compiled.term == .exited and compiled.term.exited == 0;
            if (kept != case[1]) std.debug.print("{s} with {s}: {s}\n", .{ name, case[0], compiled.stderr });
            try std.testing.expectEqual(case[1], kept);
        }
    }
}

test "every test machine is given the package's held git: one is built for each machine's system" {
    const vm = @import("../vm.zig");
    for (std.enums.values(vm.Kind)) |kind| {
        const target = try std.zig.system.resolveTargetQuery(std.testing.io, try std.Target.Query.parse(.{ .arch_os_abi = kind.system() }));
        if (platform(target) == null) {
            std.debug.print("no held git is built for the {t} machine ({s})\n", .{ kind, kind.system() });
            return error.NoHeldGit;
        }
    }
}

test "git's build takes no directory of the host's: its defaults' /usr/local is left out, and Homebrew's" {
    try std.testing.expect(std.mem.find(u8, git_config, "filter-out -I/usr/local/include,$(BASIC_CFLAGS)") != null);
    try std.testing.expect(std.mem.find(u8, git_config, "filter-out -L/usr/local/lib,$(BASIC_LDFLAGS)") != null);
    const a = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const p = platform(try std.zig.system.resolveTargetQuery(std.testing.io, try std.Target.Query.parse(.{ .arch_os_abi = "x86_64-freebsd" }))).?;
    const vars = try gitMake(arena.allocator(), p, .{ .zig = "zig", .zlib = "", .libressl = "", .nghttp2 = "", .curl = "" }, "/prefix", "/out");
    for (vars) |v| if (std.mem.eql(u8, v, "HOMEBREW_PREFIX=")) return;
    return error.HomebrewPrefixKept;
}

/// An xz tar of `entries`, each a name, its bytes and its mode.
fn xzTar(a: std.mem.Allocator, entries: []const struct { []const u8, []const u8, u32 }) ![]const u8 {
    var tarred: std.Io.Writer.Allocating = .init(a);
    var tar: std.tar.Writer = .{ .underlying_writer = &tarred.writer };
    for (entries) |entry| try tar.writeFileBytes(entry[0], entry[1], .{ .mode = entry[2] });
    try tar.finishPedantically();
    var compressed: std.Io.Writer.Allocating = .init(a);
    var state: warp.xz.Compress = try .init(a, .{});
    defer state.deinit();
    var buffer: [4096]u8 = undefined;
    var writer: warp.xz.Compress.Writer = .init(&state, &compressed.writer, &buffer);
    try writer.interface.writeAll(tarred.written());
    try writer.finish();
    return compressed.written();
}

test "git's release tarball is written by hold as `git` under the work directory, each program executable; one that leads out writes nothing there" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var c: src.Context = .{ .a = a, .io = io };
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const work = try std.Io.Dir.path.join(a, &.{ root, "work" });
    try tmp.dir.createDirPath(io, "work");
    const tarball = try xzTar(a, &.{
        .{ "git-9.9.9/configure", "#!/bin/sh\n", 0o755 },
        .{ "git-9.9.9/t/README", "tests\n", 0o644 },
    });
    try unpackRelease(&c, tarball, "9.9.9", work);
    try std.testing.expectEqualStrings("tests\n", try tmp.dir.readFileAlloc(io, "work/git/t/README", a, .limited(64)));
    if (comptime std.Io.File.Permissions.has_executable_bit)
        try std.testing.expect((try tmp.dir.statFile(io, "work/git/configure", .{})).permissions.toMode() & 0o100 != 0);
    // A name that climbs out of the work directory is refused, and nothing is written outside it.
    try tmp.dir.createDirPath(io, "work2");
    const out = try xzTar(a, &.{.{ "git-9.9.9/../../escaped", "out\n", 0o644 }});
    try std.testing.expectError(error.UnsafeName, unpackRelease(&c, out, "9.9.9", try std.Io.Dir.path.join(a, &.{ root, "work2" })));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "escaped", .{}));
}
