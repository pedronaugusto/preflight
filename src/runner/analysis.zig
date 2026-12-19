//! The test runner a package's tests are compiled with for a target with no operating system
//! (`freestanding`), in the release tier's cross check (`objects.zig`): it names each test, so
//! Zig analyzes them for the target, and needs nothing of a system. A runner that runs tests
//! (preflight's, Zig's own) reads the process's arguments, writes to stdout and makes a
//! threaded Io, none of which std has where there is no system: their compile failed in std
//! whatever the package held. A freestanding target's tests are never run, only compiled.
const builtin = @import("builtin");

pub fn main() void {
    for (builtin.test_functions) |test_fn| _ = test_fn.func;
}
