//! The held toolchain's input seam, std alone as `held_fetch.zig` is, which the toolchain job
//! runs with `zig run` before any of preflight's dependencies is fetched: the programs whose
//! output it reads (`zig fetch`), each stream held to a limit named here. `held_toolchain.zig`
//! parses the bytes it hands back.
const std = @import("std");

/// How much of a program's output a run takes.
pub const Output = enum {
    /// `zig fetch`: its package hash on one line, and what Zig says where it fails.
    fetch,

    fn stdout(output: Output) usize {
        return switch (output) {
            .fetch => 4096,
        };
    }

    fn stderr(output: Output) usize {
        return switch (output) {
            .fetch => 64 * 1024,
        };
    }
};

/// `argv` run to its end with `environ` (this process's where null), its output and error
/// output held to `output`'s limits, `a`'s; a program that writes more fails the run
/// (`error.StreamTooLong`).
pub fn run(a: std.mem.Allocator, io: std.Io, argv: []const []const u8, environ: ?*const std.process.Environ.Map, output: Output) std.process.RunError!std.process.RunResult {
    return std.process.run(a, io, .{ .argv = argv, .environ_map = environ, .stdout_limit = .limited(output.stdout()), .stderr_limit = .limited(output.stderr()) });
}
