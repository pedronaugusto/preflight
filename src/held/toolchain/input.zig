//! The held toolchain's input seam, std alone as `held_fetch.zig` and `packages_fetch.zig` are,
//! which a hosted job runs with `zig run` before any of preflight's dependencies is fetched: the
//! programs whose output they read (`zig fetch`, a `zig build` that only configures), each
//! stream held to a limit named here. `held/toolchain.zig` parses the bytes it hands back.
const std = @import("std");

/// How much of a program's output a run takes.
pub const Output = enum {
    /// `zig fetch`: its package hash on one line, and what Zig says where it fails.
    fetch,
    /// `zig build --list-steps`: the steps, and what Zig says where it fails.
    configure,

    fn stdout(output: Output) usize {
        return switch (output) {
            .fetch => 4096,
            .configure => 1024 * 1024,
        };
    }

    fn stderr(output: Output) usize {
        return switch (output) {
            .fetch => 64 * 1024,
            .configure => 1024 * 1024,
        };
    }
};

/// `argv` run to its end with `environ` (this process's where null), its output and error
/// output held to `output`'s limits, `a`'s; a program that writes more fails the run
/// (`error.StreamTooLong`), and one still running after `limit` is ended (`error.Timeout`). It
/// runs in `cwd`.
pub fn run(a: std.mem.Allocator, io: std.Io, argv: []const []const u8, cwd: std.process.Child.Cwd, environ: ?*const std.process.Environ.Map, output: Output, limit: std.Io.Timeout) std.process.RunError!std.process.RunResult {
    return std.process.run(a, io, .{ .argv = argv, .cwd = cwd, .environ_map = environ, .timeout = limit, .stdout_limit = .limited(output.stdout()), .stderr_limit = .limited(output.stderr()) });
}
