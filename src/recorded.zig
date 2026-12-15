//! A recorded run, as a suite compiled apart's compile job writes it (`recording.zig`) and its
//! jobs replay it (`checks/replay.zig`): std alone, as both the build helper and the program
//! read it.
const std = @import("std");

/// The directory under the caches' root that holds the runs.
pub const directory = "preflight-runs";

/// The recorded run's file: `<order>.json`, the order the build starts the runs in.
pub fn fileName(buffer: []u8, order: usize) []const u8 {
    return std.fmt.bufPrint(buffer, "{d:0>5}.json", .{order}) catch unreachable;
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
};
