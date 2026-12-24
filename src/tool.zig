//! preflight's command program as a build sees it: compiled from the sources
//! here, or the binary a hosted runner already holds. A job that takes the
//! binary spares itself the compile, which a cold cache makes minutes long.
const std = @import("std");

/// The option naming a preflight built from the same commit, which a build takes in place of
/// compiling the program (`-Dci-checks`): the one the hosted runner holds, or a build's own
/// handed to a build it runs again (`Tool.hand`).
pub const option = "ci-checks";

pub const Tool = union(enum) {
    compiled: *std.Build.Step.Compile,
    /// The path of a binary built from the same commit.
    prebuilt: []const u8,

    /// A run of the program. A prebuilt one always runs: nothing says which
    /// files it reads, and a check that is cached passes without looking.
    pub fn run(tool: Tool, b: *std.Build) *std.Build.Step.Run {
        switch (tool) {
            .compiled => |compile| return b.addRunArtifact(compile),
            .prebuilt => |path| {
                const command = b.addSystemCommand(&.{path});
                command.has_side_effects = true;
                return command;
            },
        }
    }

    /// A run of the program that states every file it reads (its arguments and a depfile) and
    /// whose outputs the build takes: cached, the prebuilt binary an input of it as a compiled
    /// one is. Zig names its output by its arguments and what its input files hold, and locks the
    /// entry while it is made, so two runs alike make it once. A run with side effects takes no
    /// lock, and its input files are no part of its output's name: the API roots' listings of one
    /// build removed each other's output (DirNotEmpty), and a root compiled with another's.
    pub fn generate(tool: Tool, b: *std.Build) *std.Build.Step.Run {
        switch (tool) {
            .compiled => |compile| return b.addRunArtifact(compile),
            .prebuilt => |path| {
                const command = b.addSystemCommand(&.{path});
                command.addFileInput(b.graph.cwdRelativePath(path));
                return command;
            },
        }
    }

    /// Hands the program this build compiled to the build `command` runs, as its prebuilt one
    /// (`option`), each argument of `lead` ahead of it: a build run again, on a cache of its own
    /// too, then compiles none. A prebuilt one is an option of this build's, which each build
    /// run again is given (`hardened.forwarded`).
    pub fn hand(tool: Tool, command: *std.Build.Step.Run, lead: []const []const u8) void {
        switch (tool) {
            .compiled => |compile| {
                command.addArgs(lead);
                command.addArtifactArg2(compile, .{ .prefix = command.step.owner.fmt("-D{s}=", .{option}), .make_absolute = true });
            },
            .prebuilt => {},
        }
    }
};
