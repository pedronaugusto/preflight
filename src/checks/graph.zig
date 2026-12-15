//! The packages the consumer check reads: the graph plain `zig build` fetches (`plain.zig`),
//! every pin at the revision written, where a build of bay's fetched only the one it selected.
//! They are fetched here, by `preflight fetch`, and nowhere else: the check itself reads Zig's
//! package store and fetches nothing, so it runs with no network once this has.
const std = @import("std");
const src = @import("source.zig");
const seam = @import("input.zig");
const command = @import("command.zig");
const plain = @import("../plain.zig");

/// The step that reads the graph, which a package's `extra_checks` name.
pub const step = "check-consumer";

/// Whether the configuration `config` (ci/preflight.json) has an extra check run `step`.
pub fn read(a: std.mem.Allocator, config: src.Value) !bool {
    for (try command.Extra.merged(a, try src.items(src.get(config, "extra_checks")))) |extra| {
        for (extra.steps) |name| if (std.mem.eql(u8, name, step)) return true;
    }
    return false;
}

test "a package's graph is fetched where one of its extra checks runs the consumer check" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, bool }{
        .{ "{\"extra_checks\": [[\"zig\", \"build\", \"check-assets\", \"check-consumer\"]]}", true },
        .{ "{\"extra_checks\": [[\"zig\", \"build\", \"check-assets\"]]}", false },
        .{ "{}", false },
    }) |case| try std.testing.expectEqual(case[1], try read(a, try src.parseValue(a, case[0])));
}

/// Fetches each pin of the graph of the package in the context's directory that `global`, Zig's
/// global cache, lacks, a lazy one excepted, until it holds the graph whole; returns how many.
/// Each fetch is bounded and tried again (`command.retry`), in the package's directory and the
/// context's environment, whose Zig keeps what it fetches in `global`. A fetch that leaves its pin missing, as a source whose
/// bytes hash otherwise does, ends it, named.
pub fn fetch(c: src.Context, global: std.Io.Dir) !usize {
    const root = try seam.packageFile(c.io, c.directory(), "build.zig.zon", c.a);
    var asked: std.array_hash_map.String(void) = .empty;
    while (true) {
        const graph = try plain.read(c.a, c.io, root, "build.zig.zon", global);
        if (graph.missing.len == 0) return asked.count();
        for (graph.missing) |pin| {
            if ((try asked.getOrPut(c.a, pin.hash)).found_existing) {
                c.report("preflight: zig fetch {s} left no package {s} in Zig's package store, which {s} pins it as\n", .{ pin.url, pin.hash, pin.by });
                return error.FetchedPackageMissing;
            }
            command.retry(c, "fetch", &.{ c.zig, "fetch", pin.url }) catch |err| {
                c.report("preflight: {s}, pinned by {s}, could not be fetched ({t})\n", .{ pin.url, pin.by, err });
                return err;
            };
        }
    }
}
