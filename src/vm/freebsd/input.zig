//! The FreeBSD machine's first process's input seam: where bytes from outside enter it, each
//! read held to a limit named here. The run's description the host writes on the `run` share
//! is read here and nowhere else in it; what reads the bytes these hand back parses them as
//! the input they are. Its module is rooted in this directory, so it cannot reach the
//! machines' seam beside its parent (vm/input.zig); the limits are that seam's for the same
//! files.
const std = @import("std");
const aegis = @import("aegis");

/// How much of a file a read takes: each read names the kind of file it is.
pub const Limit = enum {
    /// A list the host writes to describe a run (its arguments, environment and
    /// directories): at most 16 MiB.
    description,
    /// A line the host writes (the run's directory, its user).
    text,
    /// The machine's own user database and groups (/etc/passwd, /etc/master.passwd,
    /// /etc/group), which a first process gives the run user's account: at most 1 MiB.
    account,

    fn bytes(limit: Limit) aegis.units.Bytes(u64) {
        return .fromRaw(switch (limit) {
            .description => 16 * 1024 * 1024,
            .text => 64 * 1024,
            .account => 1024 * 1024,
        });
    }
};

/// The target of the host's link `name` in `dir`, as the machine recreates it: a path in
/// `buffer`, at most the system's longest.
pub fn link(io: std.Io, dir: std.Io.Dir, name: []const u8, buffer: *[std.Io.Dir.max_path_bytes]u8) std.Io.Dir.ReadLinkError![]const u8 {
    return buffer[0..try dir.readLink(io, name, buffer)];
}

/// The file at `path` under `dir`, at most `limit`'s bytes, owned by the caller.
pub fn file(io: std.Io, dir: std.Io.Dir, path: []const u8, gpa: std.mem.Allocator, limit: Limit) aegis.own.ReadFileError![]u8 {
    return aegis.own.readFile(io, dir, path, gpa, limit.bytes());
}

/// What `argv`, a program of the machine's, wrote, each stream at most `Limit.text`, and how it
/// ended: its words are shown, and nothing is read from them. Owned by the caller.
pub fn output(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) std.process.RunError!std.process.RunResult {
    const most: std.Io.Limit = .limited64(Limit.text.bytes().raw());
    return std.process.run(gpa, io, .{ .argv = argv, .stdout_limit = most, .stderr_limit = most });
}
