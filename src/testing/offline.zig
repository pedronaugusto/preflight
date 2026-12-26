//! The environment of a test's program that must reach no network: every proxy names a port
//! of this machine nothing listens on, so a fetch is refused at once and never waits on a server.
const std = @import("std");

/// The variables Zig, git and bay read a proxy from.
pub const proxies = [_][]const u8{ "http_proxy", "https_proxy", "all_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY" };

/// Has every fetch made under `env` refused, those of an address `no_proxy` names among them.
pub fn refuse(env: *std.process.Environ.Map) !void {
    for (proxies) |name| try env.put(name, "http://127.0.0.1:9");
    for ([_][]const u8{ "no_proxy", "NO_PROXY" }) |name| _ = env.swapRemove(name);
}
