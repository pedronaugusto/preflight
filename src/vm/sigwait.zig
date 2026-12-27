//! The test machine's host side's wait for a signal: std's checked layer blocks, raises and
//! handles signals and has no call that waits for one, so it is the system's own, here and
//! nowhere else.
const std = @import("std");

/// Waits for a signal of `set`, which every thread holds blocked, and takes it. The system refuses
/// only a set that names no signal of its own.
pub fn wait(set: *std.posix.sigset_t) error{SignalSetRefused}!std.posix.SIG {
    var number: c_int = 0;
    if (std.c.sigwait(set, &number) != 0) return error.SignalSetRefused;
    return @fromBackingInt(@intCast(number)); // safe: a signal sigwait returned is one of the set's
}
