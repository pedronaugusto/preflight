//! The tar files' input seam, std alone as `tar_files.zig` is (`carry.zig` and `held_fetch.zig`
//! run with `zig run` before any of preflight's dependencies is fetched): the archive a toolchain
//! job unpacks, read as a stream, its files held together to the limit named here.
//! `tar_files.zig` checks every entry of it before anything is written.
const std = @import("std");

/// The most bytes an archive's files may hold together: a runner's toolchain, preflight's
/// programs and bay, is a few hundred MiB.
pub const limit: u64 = 4 << 30;

/// The archive open as `from`, read through `buffer`.
pub fn archive(io: std.Io, from: std.Io.File, buffer: []u8) std.Io.File.Reader {
    return from.reader(io, buffer);
}
