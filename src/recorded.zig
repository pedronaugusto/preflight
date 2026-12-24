//! A recorded run, as a suite compiled apart's compile job writes it (`recording.zig`) and its
//! jobs replay it (`checks/replay.zig`): std alone, as both the build helper and the program
//! read it.
const std = @import("std");

/// The directory under the caches' root that holds the runs.
pub const directory = "preflight-runs";

/// What a build makes in a package's directory, Zig's cache unless it is named another.
pub const package_cache = ".zig-cache";
/// Where a package's test runs write the count of their tests and its count step reads them, in
/// its own directory: packages may share a cache, and the records are named by binary. A
/// recording places it in the caches (`checks/roots.zig`), which a replay's job has to itself.
pub const counts_directory = package_cache ++ "/preflight-counts";

/// The recorded run's file: `<order>.json`, the order the build starts the runs in.
pub fn fileName(a: std.mem.Allocator, order: usize) std.mem.Allocator.Error![]const u8 {
    return a.print("{d:0>5}.json", .{order});
}

/// What a recorded run holds beside its command line, its directory and its input, written as
/// the run is configured and read back by the replay.
pub const Spec = struct {
    /// The step's name, which a refusal or a failure names and a shard deals by.
    name: []const u8,
    /// How the run talks: `zig_test` over Zig's test protocol, `check` a command whose exit
    /// and output the checks below hold it to, `inherit` one that must exit 0.
    stdio: enum { inherit, check, zig_test },
    /// Whether the run holds nothing a job's shards divide (`dealt.zig`): one shard runs it.
    once: bool,
    /// The variables the run sets beyond the environment it is started in.
    env: []const [2][]const u8 = &.{},
    /// Variables the run takes out of that environment.
    unset: []const []const u8 = &.{},
    /// Its checks, for a `check` run: each `expect_term` exit code, then the output's.
    exit: ?u8 = null,
    stdout_exact: []const []const u8 = &.{},
    stdout_match: []const []const u8 = &.{},
    stderr_exact: []const []const u8 = &.{},
    stderr_match: []const []const u8 = &.{},
    /// Its input, given as bytes; one given as a file is an argument of the record's (`stdin=`).
    stdin: ?[]const u8 = null,
};

/// Each copied argument's role, ahead of its own prefix: what the recording program reads.
pub const Role = struct {
    /// An argument given as text.
    pub const arg = "arg=";
    /// An argument that is a path the Maker resolved, after the length of its own prefix:
    /// `path=<length>:<prefix><path><suffix>`.
    pub const path = "path=";
    /// The places the compile's paths are in (`checks/roots.zig`), which the replay has its own of.
    pub const package = "package=";
    /// The root of another package the run names a file of, once for each file.
    pub const other_package = "other_package=";
    pub const zig = "zig=";
    pub const zig_lib = "zig_lib=";
    pub const cwd = "cwd=";
    pub const stdin = "stdin=";
    pub const cache = "cache=";
    /// A directory of the build's DLLs the run's program links, once for each: the Maker puts
    /// each on `PATH`, where Windows looks for them.
    pub const libraries = "libraries=";
};

/// A recorded run's file: the run's spec and what the Maker resolved for it.
pub const Recorded = struct {
    spec: Spec,
    /// Its command line, each argument as the Maker gave it, each path from the name of the
    /// place it is in (`checks/roots.zig`), as every path here is.
    argv: []const []const u8,
    /// Its directory; null runs it in the package's.
    cwd: ?[]const u8 = null,
    /// The file its input is read from, where it is given one.
    stdin_file: ?[]const u8 = null,
    /// Zig's cache directory, which a test binary is given (`--cache-dir`).
    cache_dir: ?[]const u8 = null,
    /// The directories of the build's DLLs its program links, which Windows looks for on `PATH`.
    libraries: []const []const u8 = &.{},
};
