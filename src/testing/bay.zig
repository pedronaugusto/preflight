//! A stand-in for bay that the facts' tests run in its place: `locate --dev` names
//! `FAKE_BAY_ROOT`, or, without it, fails as a bay from before `locate` does.
const std = @import("std");
const ensign = @import("ensign");

/// bay's own `locate --dev`, the one command the facts ask it.
const Arguments = struct {
    command: union(enum) {
        locate: struct {
            dev: bool = false,
            pub const spec: ensign.Spec(@This()) = .{ .about = "Name the development build's root", .options = .{ .dev = .{ .help = "The development build's, not the package's" } } };
        },
    },
    pub const spec: ensign.Spec(@This()) = .{ .name = "bay", .about = "A stand-in for bay in the facts' tests" };
};

pub fn main(init: std.process.Init) !void {
    switch (ensign.parseOrExit(Arguments, init).command) {
        .locate => {},
    }
    const root = init.environ_map.get("FAKE_BAY_ROOT") orelse {
        var buffer: [256]u8 = undefined;
        var err = std.Io.File.stderr().writerStreaming(init.io, &buffer);
        try err.interface.writeAll("bay: no command or step named locate\n");
        try err.interface.flush();
        std.process.exit(1);
    };
    var buffer: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try out.interface.print("{s}\n", .{root});
    try out.interface.flush();
}
