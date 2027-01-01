//! Zig's build-system protocol and the actual configured artifact graph, on the Zig versions `zig_version.zig` lists.
const std = @import("std");
const builtin = @import("builtin");
const src = @import("checks/source.zig");
const seam = @import("checks/input.zig");
const command = @import("checks/command.zig");
const conduit = @import("conduit");
const strand = @import("strand");
const zig_version = @import("zig_version.zig");
const configure = @import("configure.zig");
const configured_build = @import("gantry").zig_build;
pub const revisions = @import("facts/revisions.zig");
const C = std.Build.Configuration;
const Io = std.Io;
const limit = 64 * 1024 * 1024;

/// A configured build, and the package checked in it: the root package, or,
/// under bay, the root's dependency at the package's own directory, since the
/// root is then its development build.
pub const Snapshot = struct {
    config: C,
    path: []const u8,
    options: []const []const u8 = &.{},
    bytes: []const u8 = &.{},
    /// The checked package: one of its instances, which name its root.
    package: C.Package.Index = .root,
    /// Every instance of the checked package. A development build makes one per argument
    /// set (`b.dependency(name, args)`), each over the same files, as a package built in
    /// several configurations is; a step of any of them is the package's.
    instances: []const C.Package.Index = &.{},

    /// Whether `owner` is an instance of the checked package (the root build, read without bay).
    pub fn instance(snapshot: Snapshot, owner: C.Package.Index) bool {
        return owner == snapshot.package or std.mem.findScalar(C.Package.Index, snapshot.instances, owner) != null;
    }

    /// Whether a step or module `owner` owns is the checked package's: the root build's own,
    /// or one of the package's instances'.
    pub fn checks(snapshot: Snapshot, owner: C.Package.Index) bool {
        return owner == .root or snapshot.instance(owner);
    }
};
pub fn read(c: src.Context, zig: []const u8, options: []const []const u8) !Snapshot {
    return readWith(c, zig, options, null);
}

/// The build `base` was read from, configured with other `options`: what `base` says the build
/// declares is not asked again, so it is configured once, and never as a build about to run,
/// which asks for what its runs need (a test machine's kernel and image, `vm.zig`).
pub fn readAgain(c: src.Context, zig: []const u8, options: []const []const u8, base: Snapshot) !Snapshot {
    return readWith(c, zig, options, &base);
}

fn readWith(c: src.Context, zig: []const u8, options: []const []const u8, base: ?*const Snapshot) !Snapshot {
    _ = zig_version.require() catch {
        c.report("preflight: the configured-build reader supports {s}; this one was built with Zig {s}\n", .{ zig_version.supported, builtin.zig_version_string });
        return error.UnsupportedConfigurationVersion;
    };
    const version = try seam.run(c.a, c.io, .{ .argv = &.{ zig, "version" } }, .line);
    try successful(version.term);
    if (!std.mem.eql(u8, std.mem.trim(u8, version.stdout, "\r\n"), builtin.zig_version_string)) return error.UnsupportedCompilerVersion;
    var argv: std.ArrayList([]const u8) = .empty;
    // Under bay the configured build is the development build, which holds the package.
    var by = c;
    by.zig = zig;
    try argv.append(c.a, "--listen=-");
    for (options) |option| {
        if (!std.mem.startsWith(u8, option, "-D") or std.mem.findScalar(u8, option, 0) != null) return error.InvalidConfigurationOption;
    }
    try argv.appendSlice(c.a, try optionsRead(c.a, options, base));
    var snapshot = try capture(c, try by.buildOf(argv.items));
    const known = if (base) |from| declares(&from.config, "ci-bound") else false;
    if (!known and !choosesBound(options) and declares(&snapshot.config, "ci-bound")) {
        try argv.append(c.a, unbound);
        snapshot = try capture(c, try by.buildOf(argv.items));
    }
    snapshot.options = try c.a.dupe([]const u8, options);
    if (c.bay) |bay| {
        snapshot.instances = try checkedPackage(c, bay, &snapshot.config);
        snapshot.package = snapshot.instances[0];
    }
    return snapshot;
}

/// The option that has the build write its graph without the bound program `addCi` puts before
/// each run of preflight's steps in every other configuration (`runs.zig`).
const unbound = "-Dci-bound=false";

/// The options a build read with `options` is configured with: the graph as the build wrote it,
/// with no bound program in it, unless the reader asks for one or the other by name. Only a build
/// that declares the option takes it, as `base`, read before, says: one without `addCi` refuses an
/// option it does not declare, and has no bound to leave out.
pub fn optionsRead(a: std.mem.Allocator, options: []const []const u8, base: ?*const Snapshot) ![]const []const u8 {
    const from = base orelse return options;
    if (choosesBound(options) or !declares(&from.config, "ci-bound")) return options;
    return std.mem.concat(a, []const u8, &.{ options, &.{unbound} });
}

fn choosesBound(options: []const []const u8) bool {
    return for (options) |option| {
        if (std.mem.startsWith(u8, option, "-Dci-bound=")) break true;
    } else false;
}

/// The build configured once with `options` as its runner configures it, the bound programs in it:
/// what its steps are and what they run, no instance of the checked package named.
pub fn readBuilt(c: src.Context, options: []const []const u8) !Snapshot {
    return capture(c, try c.buildOf(try std.mem.concat(c.a, []const u8, &.{ &.{"--listen=-"}, options })));
}

/// Whether the build declares the option `name` (`-D<name>`).
fn declares(config: *const C, name: []const u8) bool {
    for (config.available_options) |option| {
        if (std.mem.eql(u8, option.name.slice(config), name)) return true;
    }
    return false;
}

/// Every instance of the package at the checked directory, among the owners of the build's
/// steps, their root modules and those modules' files, in the order the build makes them.
fn checkedPackage(c: src.Context, bay: []const u8, config: *const C) ![]const C.Package.Index {
    const here = try c.directory().realPathFileAlloc(c.io, ".", c.a);
    // Zig reports a package's root from the directory it runs in, the build's root:
    // under bay the development root, which bay names.
    var build_root = try Io.Dir.cwd().openDir(c.io, try developmentRoot(c, bay), .{});
    defer build_root.close(c.io);
    var owners: std.array_hash_map.Auto(C.Package.Index, void) = .empty;
    for (config.steps) |step| {
        try owners.put(c.a, step.owner, {});
        const compile = step.extended.cast(config, C.Step.Compile) orelse continue;
        const module = compile.root_module.get(config);
        try owners.put(c.a, module.owner, {});
        // A development build makes its own modules from the package's files: the files name the package.
        const file = (module.root_source_file.unwrap() orelse continue).get(config);
        if (file == .source_path) try owners.put(c.a, file.source_path.owner, {});
    }
    var instances: std.ArrayList(C.Package.Index) = .empty;
    for (owners.keys()) |owner| {
        const package = owner.get(config) orelse continue;
        const path = build_root.realPathFileAlloc(c.io, package.root_path.slice(config), c.a) catch |err| switch (err) {
            // A root that is not there (a package not fetched) is not the checked package's,
            // which resolved as `here`.
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        if (std.mem.eql(u8, path, here)) try instances.append(c.a, owner);
    }
    if (instances.items.len == 0) return error.PackageNotInDevelopmentBuild;
    return instances.items;
}

/// The development build's root, as `bay locate --dev` names it. A bay that cannot say,
/// one from before `locate` among them, fails the read with what it wrote.
pub fn developmentRoot(c: src.Context, bay: []const u8) ![]const u8 {
    const located = try seam.run(c.a, c.io, .{ .argv = &.{ bay, "locate", "--dev" }, .cwd = c.childCwd(), .environ_map = c.environ_map }, .line);
    if (located.term != .exited or located.term.exited != 0) {
        c.report("preflight: `{s} locate --dev` failed, and the checked package's root is read from the development build's root it names; a bay with `locate` names it:\n{s}\n", .{ bay, std.mem.trim(u8, located.stderr, "\r\n") });
        return error.BayLocateFailed;
    }
    return std.mem.trim(u8, located.stdout, "\r\n");
}

/// The errors a `bsp_configuration_failed` message's body holds, as Zig renders them: build.zig
/// and what it imports, where they do not compile. Empty for a body that holds none, as a build
/// that failed otherwise sends.
fn configureErrors(a: std.mem.Allocator, body: []const u8) error{OutOfMemory}![]const u8 {
    const bundle = std.zig.Server.allocErrorBundle(a, body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EndOfStream => return "",
    };
    if (bundle.errorMessageCount() == 0) return "";
    var out: Io.Writer.Allocating = .init(a);
    bundle.renderToWriter(.{}, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

/// What a build that would not be configured `said`, where a fetch may have it configured after
/// all: it declares none of preflight's options, as one that returns for want of a lazy package
/// before `addCi`, or the network refused it a package. Null where neither.
fn unfetched(said: []const u8) ?error{ OptionsUndeclared, NetworkRefused } {
    if (command.undeclares(said)) return error.OptionsUndeclared;
    return if (command.refused(said)) error.NetworkRefused else null;
}

fn capture(c: src.Context, argv: []const []const u8) !Snapshot {
    // Contained: the build and what it started end with the read, however it ends.
    var child = try conduit.Child.spawn(c.a, c.io, .{ .argv = argv, .cwd = try c.cwdPath(c.childCwd()), .environ = c.environ_map, .stdio = .{ .pipes = .{} }, .descendants = .contain });
    var stdin = child.takeStdin() orelse return error.BuildProtocolPipe;
    defer stdin.deinit(c.io);
    var stdout = child.takeStdout() orelse return error.BuildProtocolPipe;
    defer stdout.deinit(c.io);
    var stderr = child.takeStderr() orelse return error.BuildProtocolPipe;
    defer stderr.deinit(c.io);
    var streams: Io.File.MultiReader.Buffer(2) = undefined;
    var multi: Io.File.MultiReader = undefined;
    seam.pipes(&multi, c.a, c.io, streams.toStreams(), &.{ stdout.borrow().*, stderr.borrow().* });
    defer multi.deinit();
    // The child ends before its readers do: on Windows, deinit waits for every pending read,
    // and a build left waiting for its next message on stdin never ends one. Ending its tree
    // closes the pipes, which ends them; it is a no-op once `wait` has reaped it.
    defer child.deinit(c.io);
    var protocol: Io.Writer.Allocating = .init(c.a);
    var frame_count: usize = 0;
    while (true) {
        // No wait here is timed: each ends when the build writes or ends. Zig's build sends its
        // handshake before it compiles the configurer, the build script with it (Maker.zig), so
        // the frame after the handshake comes after a compile whose time is its own, minutes
        // cold or on a loaded machine. A build that hangs is the bound's that runs preflight
        // (`bounded.zig`): the job's deadline, or a run's, ends its tree and names it.
        try available(c, &multi, 8);
        const header = try multi.reader(0).takeStruct(std.zig.Server.Message.Header, .little);
        frame_count += 1;
        if (frame_count > 64 or header.bytes_len > 8 * 1024 * 1024) return error.ProtocolFrameTooLong;
        try available(c, &multi, header.bytes_len);
        const body = try multi.reader(0).take(header.bytes_len);
        if (protocol.written().len > limit - 8 - body.len) return error.ProtocolOutputTooLong;
        try protocol.writer.writeStruct(header, .little);
        try protocol.writer.writeAll(body);
        if (header.tag == .bsp_configuration_failed) {
            // build.zig's own compile errors are this message's body, not the build's stderr,
            // which under `--listen` says only "TODO stay running…"
            // (a fixture's build.zig that did not compile on Windows, named nowhere).
            // Read before the stderr below, whose reads may move this body's buffer.
            const compiled = try configureErrors(c.a, body);
            // What the build wrote to stderr says the rest; it ends after saying so.
            while (multi.fill(4096, .none)) |_| {
                if (multi.reader(1).bufferedLen() > limit) break;
            } else |err| switch (err) {
                // The build ended: what it wrote is all there.
                error.EndOfStream => {},
                else => c.report("preflight: the build's error output was not read to its end ({t})\n", .{err}),
            }
            c.report("preflight: the build failed to configure ({s}):\n{s}{s}\n", .{ try std.mem.join(c.a, " ", argv), compiled, multi.reader(1).buffered() });
            return unfetched(multi.reader(1).buffered()) orelse error.BuildConfigurationFailed;
        }
        if (header.tag != .bsp_handshake and header.tag != .bsp_configuration) return error.UnexpectedBuildProtocolMessage;
        if (header.tag != .bsp_configuration) continue;
        var reader = Io.Reader.fixed(protocol.written());
        const config_path = try configured_build.notification(c.a, &reader);
        // A poisoned configuration is deleted at clean exit. Read it while
        // the server is alive; never race a path notification against exit.
        const bytes = try seam.document(c.io, c.directory(), config_path, c.a, .whole);
        const config = try loaded(c, bytes);
        var buffer: [16]u8 = undefined;
        var writer = stdin.borrow().writerStreaming(c.io, &buffer);
        try writer.interface.writeStruct(std.zig.Client.Message.Header{ .tag = .exit, .bytes_len = 0 }, .little);
        try writer.interface.flush();
        while (multi.fill(4096, .none)) |_| {
            if (multi.reader(0).bufferedLen() > limit or multi.reader(1).bufferedLen() > limit) return error.ProtocolOutputTooLong;
        } else |err| switch (err) {
            error.EndOfStream => {},
            else => return err,
        }
        try multi.checkAnyError();
        try successful(try child.wait(c.io));
        if (multi.reader(0).bufferedLen() != 0) return error.UnexpectedBuildProtocolMessage;
        return .{ .config = config, .path = config_path, .bytes = bytes };
    }
}
/// The configuration a build wrote. One refused for what reading it takes is reported with what
/// filled it, which the error does not say.
fn loaded(c: src.Context, bytes: []const u8) !C {
    var said: configured_build.LoadDiagnostics = .{};
    return configured_build.load(c.a, bytes, .{ .diagnostics = &said }) catch |err| {
        if (err == error.ConfigurationBudget) c.report("preflight: the build's configuration takes {f}\n", .{said});
        return err;
    };
}
/// Reads until `count` bytes of the protocol are there. A build that ends
/// before it has said what it configured has failed, and what it wrote to
/// stderr is why: that is what `c` reports.
fn available(c: src.Context, multi: *Io.File.MultiReader, count: usize) !void {
    while (multi.reader(0).bufferedLen() < count) {
        multi.fill(4096, .none) catch |err| switch (err) {
            error.EndOfStream => {
                c.report("preflight: the build ended before it sent its configuration:\n{s}\n", .{multi.reader(1).buffered()});
                return unfetched(multi.reader(1).buffered()) orelse error.TruncatedProtocolFrame;
            },
            else => return err,
        };
        if (multi.reader(0).bufferedLen() > limit or multi.reader(1).bufferedLen() > limit) return error.ProtocolOutputTooLong;
        try multi.checkAnyError();
    }
}
fn successful(term: conduit.Term) !void {
    if (term != .exited) return error.BuildProtocolChildSignal;
    if (term.exited != 0) return error.BuildProtocolChildFailed;
}

/// Whether a module an artifact of the configured build compiles links a framework, which
/// only a host holding Apple's SDK can find.
pub fn linksFramework(a: std.mem.Allocator, snapshot: Snapshot) !bool {
    const c = &snapshot.config;
    var modules: std.AutoHashMapUnmanaged(C.Module.Index, void) = .empty;
    var pending: std.ArrayList(C.Module.Index) = .empty;
    for (c.steps) |step| {
        const compiled = step.extended.cast(c, C.Step.Compile) orelse continue;
        try pending.append(a, compiled.root_module);
    }
    while (pending.pop()) |id| {
        if ((try modules.getOrPut(a, id)).found_existing) continue;
        const module = id.get(c);
        if (module.frameworks.slice.len != 0) return true;
        for (module.import_table.get(c).imports.mal.items(.module)) |imported| try pending.append(a, imported);
    }
    return false;
}

/// `items`, indices into the configuration, as the numbers they are: the facts name a step by
/// its index, which strand writes only as a number it is given.
fn numbered(a: std.mem.Allocator, items: anytype) ![]const u32 {
    const out = try a.alloc(u32, items.len);
    for (items, out) |item, *number| number.* = @backingInt(item);
    return out;
}

pub fn write(a: std.mem.Allocator, snapshot: Snapshot, writer: *Io.Writer) !void {
    const c = &snapshot.config;
    var modules: std.AutoHashMapUnmanaged(C.Module.Index, void) = .empty;
    var pending: std.ArrayList(C.Module.Index) = .empty;
    try writer.writeAll("{\"protocol\":1,\"zig\":");
    try strand.json.write(writer, builtin.zig_version_string, .{});
    try writer.writeAll(",\"configuration\":");
    try strand.json.write(writer, snapshot.path, .{});
    try writer.writeAll(",\"configured_options\":");
    try strand.json.write(writer, snapshot.options, .{});
    try writer.writeAll(",\"steps\":[");
    for (c.steps, 0..) |step, index| {
        const compiled = step.extended.cast(c, C.Step.Compile);
        if (compiled) |artifact| try pending.append(a, artifact.root_module);
        if (index > 0) try writer.writeByte(',');
        try strand.json.write(writer, .{ .id = index, .name = step.name.slice(c), .owner = @backingInt(step.owner), .kind = step.extended.tag(c), .deps = try numbered(a, step.deps.slice(c)), .module = if (compiled) |artifact| @as(?u32, @backingInt(artifact.root_module)) else null, .@"test" = if (compiled) |artifact| (artifact.flags3.kind == .@"test" or artifact.flags3.kind == .test_obj) else false }, .{});
    }
    try writer.writeAll("],\"modules\":[");
    var count: usize = 0;
    while (pending.pop()) |id| {
        if ((try modules.getOrPut(a, id)).found_existing) continue;
        const module = id.get(c);
        if (count > 0) try writer.writeByte(',');
        count += 1;
        try writer.print("{{\"id\":{d},\"owner\":{d},\"flags\":", .{ @backingInt(id), @backingInt(module.owner) });
        try strand.json.write(writer, module.flags, .{});
        try writer.writeAll(",\"flags2\":");
        try strand.json.write(writer, module.flags2, .{});
        try writer.writeAll(",\"source\":");
        try writePath(a, c, module.root_source_file, writer);
        try writer.writeAll(",\"target\":");
        if (module.resolved_target.get(c)) |target| {
            const result = target.result.get(c);
            try strand.json.write(writer, .{ .flags = result.flags, .cpu = if (result.cpu_name.value) |name| name.slice(c) else null, .features_add = result.cpu_features_add.value, .features_sub = result.cpu_features_sub.value }, .{});
        } else try writer.writeAll("null");
        try writer.writeAll(",\"imports\":[");
        const imports = module.import_table.get(c).imports.mal;
        for (imports.items(.name), imports.items(.module), 0..) |name, imported, i| {
            try pending.append(a, imported);
            if (i > 0) try writer.writeByte(',');
            try strand.json.write(writer, .{ .name = name.slice(c), .module = @backingInt(imported) }, .{});
        }
        try writer.writeAll("],\"frameworks\":[");
        for (module.frameworks.slice, 0..) |framework, i| {
            if (i > 0) try writer.writeByte(',');
            try strand.json.write(writer, .{ .name = framework.name.slice(c), .needed = framework.flags.needed, .weak = framework.flags.weak }, .{});
        }
        try writer.writeAll("]}");
    }
    try writer.writeAll("],\"options\":[");
    for (c.available_options, 0..) |option, i| {
        if (i > 0) try writer.writeByte(',');
        try strand.json.write(writer, .{ .name = option.name.slice(c), .type = option.type }, .{});
    }
    try writer.writeAll("],\"lazy_dependencies\":[");
    for (c.unlazy_deps, 0..) |dependency, i| {
        if (i > 0) try writer.writeByte(',');
        try strand.json.write(writer, dependency.slice(c), .{});
    }
    try writer.writeAll("],\"test_roots\":[");
    var first = true;
    for (c.steps, 0..) |step, i| {
        const artifact = step.extended.cast(c, C.Step.Compile) orelse continue;
        if (artifact.flags3.kind != .@"test" and artifact.flags3.kind != .test_obj) continue;
        if (!first) try writer.writeByte(',');
        first = false;
        try writer.print("{{\"step\":{d},\"module\":{d},\"source\":", .{ i, @backingInt(artifact.root_module) });
        try writePath(a, c, artifact.root_module.get(c).root_source_file, writer);
        try writer.writeByte('}');
    }
    try writer.writeAll("],\"packages\":[");
    var owners: std.AutoHashMapUnmanaged(C.Package.Index, void) = .empty;
    first = true;
    for (c.steps) |step| {
        if ((try owners.getOrPut(a, step.owner)).found_existing) continue;
        const owner = step.owner.get(c) orelse continue;
        if (!first) try writer.writeByte(',');
        first = false;
        try strand.json.write(writer, .{ .id = @backingInt(step.owner), .prefix = owner.dep_prefix.slice(c), .hash = owner.hash.slice(c), .root = owner.root_path.slice(c) }, .{});
    }
    try writer.writeAll("]}\n");
}
fn writePath(a: std.mem.Allocator, c: *const C, index: C.LazyPath.OptionalIndex, writer: *Io.Writer) !void {
    const value = (index.unwrap() orelse return writer.writeAll("null")).get(c);
    switch (value) {
        .source_path => |source| try strand.json.write(writer, .{ .kind = "source", .owner = @backingInt(source.owner), .path = try configured_build.named(a, source.sub_path.slice(c)) }, .{}),
        .relative => |relative| try strand.json.write(writer, .{ .kind = "relative", .base = relative.flags.base, .path = try configured_build.named(a, relative.sub_path.slice(c)) }, .{}),
        .generated => |generated| try strand.json.write(writer, .{ .kind = "generated", .id = @backingInt(generated.index), .up = generated.flags.up, .path = try configured_build.named(a, generated.sub_path.slice(c)) }, .{}),
    }
}

/// The configured modules, as lint resolves a name an import leads by: each
/// module a compile step reaches, its root file where the build names one
/// (generated roots are not on disk) and what each of its import names leads to.
/// `zig_lib` is Zig's library, where a module the build roots there is read (std's test
/// runner, which preflight's runner takes as `preflight_default_test_runner`).
pub fn buildModules(a: std.mem.Allocator, snapshot: Snapshot, zig_lib: ?[]const u8) ![]const src.BuildModule {
    return configured_build.modules(a, &snapshot.config, .{ .checked = snapshot.package, .zig_lib = zig_lib, .generated = ".preflight-generated" });
}

/// The modules of several configured builds as one list: the builds of each target a repository's
/// CI runs, so a module only one target's build adds (a Windows-only dependency) is the lint's too.
/// A module is one by its root and whether it is a build script; one each build has merges the
/// names each binds.
pub fn unionModules(a: std.mem.Allocator, lists: []const []const src.BuildModule) ![]const src.BuildModule {
    var out: std.ArrayList(src.BuildModule) = .empty;
    var bindings: std.ArrayList(std.ArrayList(src.BuildModule.Binding)) = .empty;
    for (lists) |list| {
        // Where each module of this list lands in `out`.
        const placed = try a.alloc(usize, list.len);
        for (list, placed) |module, *at| {
            at.* = for (out.items, 0..) |known, i| {
                if (known.script == module.script and module.root != null and known.root != null and std.mem.eql(u8, known.root.?, module.root.?)) break i;
            } else blk: {
                try out.append(a, .{ .root = module.root, .imports = &.{}, .contents = module.contents, .script = module.script });
                try bindings.append(a, .empty);
                break :blk out.items.len - 1;
            };
        }
        for (list, placed) |module, at| for (module.imports) |binding| {
            const target = placed[binding.module];
            const known = for (bindings.items[at].items) |each| {
                if (std.mem.eql(u8, each.name, binding.name) and each.module == target) break true;
            } else false;
            if (!known) try bindings.items[at].append(a, .{ .name = binding.name, .module = target });
        };
    }
    for (out.items, bindings.items) |*module, list| module.imports = list.items;
    return out.items;
}

/// `modules` and a module for each build script `text` (the build's `--build-scripts` table,
/// JSON) names: its `build.zig` the root, each dependency's script it imports bound by the
/// dependency's name, as Zig's build runner compiles a package's build script. A script named
/// as an import and not among the table's is refused, as a table the build did not write.
pub fn withBuildScripts(a: std.mem.Allocator, modules: []const src.BuildModule, text: []const u8) ![]const src.BuildModule {
    const Script = struct { script: []const u8, imports: []const struct { name: []const u8, script: []const u8 } };
    const scripts = strand.json.parseLeaky([]const Script, a, text, .{}) catch return error.MalformedBuildScripts;
    const out = try a.alloc(src.BuildModule, modules.len + scripts.len);
    @memcpy(out[0..modules.len], modules);
    for (scripts, out[modules.len..]) |script, *module| {
        const bindings = try a.alloc(src.BuildModule.Binding, script.imports.len);
        for (script.imports, bindings) |import, *binding| {
            const index = for (scripts, 0..) |other, i| {
                if (std.mem.eql(u8, other.script, import.script)) break i;
            } else return error.MalformedBuildScripts;
            binding.* = .{ .name = import.name, .module = modules.len + index };
        }
        module.* = .{ .root = try configured_build.named(a, script.script), .imports = bindings, .script = true };
    }
    return out;
}

test "a build script is a module binding each dependency's script by the dependency's name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const configured: []const src.BuildModule = &.{.{ .root = "src/root.zig", .imports = &.{} }};
    const modules = try withBuildScripts(a, configured, "[{\"script\":\"build.zig\",\"imports\":[{\"name\":\"preflight\",\"script\":\"zig-pkg/preflight/build.zig\"}]},{\"script\":\"zig-pkg/preflight/build.zig\",\"imports\":[]}]");
    try std.testing.expectEqual(3, modules.len);
    try std.testing.expectEqualStrings("build.zig", modules[1].root.?);
    try std.testing.expect(!modules[0].script and modules[1].script and modules[2].script);
    try std.testing.expectEqualStrings("preflight", modules[1].imports[0].name);
    try std.testing.expectEqualStrings("zig-pkg/preflight/build.zig", modules[modules[1].imports[0].module].root.?);
    try std.testing.expectError(error.MalformedBuildScripts, withBuildScripts(a, configured, "[{\"script\":\"build.zig\",\"imports\":[{\"name\":\"gone\",\"script\":\"elsewhere/build.zig\"}]}]"));
}

/// Whether the configured build has a top-level step `name` of its own (a dependency's steps
/// are not the build's).
pub fn hasStep(snapshot: Snapshot, name: []const u8) bool {
    const c = &snapshot.config;
    for (c.steps) |step| {
        if (step.owner != .root or step.extended.cast(c, C.Step.TopLevel) == null) continue;
        if (std.mem.eql(u8, step.name.slice(c), name)) return true;
    }
    return false;
}

/// The words of each run of preflight's command `name` that the top-level step `step_name`
/// reaches, from the command on; one the build works out as it runs (a path, a file it makes) is
/// null. None for a step the build has none of.
pub fn commandRuns(a: std.mem.Allocator, snapshot: Snapshot, step_name: []const u8, name: []const u8) ![]const []const ?[]const u8 {
    const c = &snapshot.config;
    var found: std.ArrayList([]const ?[]const u8) = .empty;
    var steps = try reached(a, snapshot, step_name);
    defer steps.deinit(a);
    for (0..c.steps.len) |at| {
        const index: C.Step.Index = @fromBackingInt(@intCast(at));
        if (!steps.contains(index)) continue;
        const run = index.ptr(c).extended.cast(c, C.Step.Run) orelse continue;
        const words = try runWords(a, c, run);
        for (words, 0..) |word, i| if (i > 0 and word != null and std.mem.eql(u8, word.?, name) and takesZig(words[i + 1 ..])) {
            try found.append(a, words[i..]);
            break;
        };
    }
    return found.toOwnedSlice(a);
}

/// Whether `words` start with a flag and hand the program the build's Zig, as each command of
/// preflight's that configures the package is run: a program's argument of the command's name is none.
fn takesZig(words: []const ?[]const u8) bool {
    if (words.len == 0 or !std.mem.startsWith(u8, words[0] orelse return false, "--")) return false;
    return for (words) |word| {
        if (std.mem.eql(u8, word orelse continue, "--zig-exe")) break true;
    } else false;
}

/// The arguments of `run`, each the graph holds as text; null for the others.
fn runWords(a: std.mem.Allocator, c: *const C, run: C.Step.Run) ![]const ?[]const u8 {
    const words = try a.alloc(?[]const u8, run.args.slice.len);
    for (words, run.args.slice) |*word, index| {
        const arg = index.get(c);
        word.* = if (arg.flags.tag == .string) if (arg.prefix.value) |prefix| prefix.slice(c) else null else null;
    }
    return words;
}

/// What a run of the top-level step `step_name` is refused before it runs anything: the
/// messages of the `Fail` steps it reaches, the build's refusals by name (those the
/// configuring machine decides, `configure.hostRefusal`, apart), and the steps of this same
/// build that a run it reaches builds again, named `--step NAME` with the options each
/// `--build-arg` gives, as the fuzz job builds the properties it fuzzes. Nothing for a step
/// the build has none of.
pub const Refusals = struct {
    build: []const []const u8,
    host: []const []const u8,
    nested: []const Nested,

    pub const Nested = struct { step: []const u8, options: []const []const u8 };
};

pub fn refusals(a: std.mem.Allocator, snapshot: Snapshot, step_name: []const u8) !Refusals {
    const c = &snapshot.config;
    var pending: std.ArrayList(C.Step.Index) = .empty;
    for (c.steps, 0..) |step, index| {
        if (step.owner != .root or step.extended.cast(c, C.Step.TopLevel) == null) continue;
        if (std.mem.eql(u8, step.name.slice(c), step_name)) try pending.append(a, @fromBackingInt(@intCast(index)));
    }
    var seen: std.AutoHashMapUnmanaged(C.Step.Index, void) = .empty;
    var build: std.array_hash_map.String(void) = .empty;
    var host: std.array_hash_map.String(void) = .empty;
    var nested: std.ArrayList(Refusals.Nested) = .empty;
    while (pending.pop()) |index| {
        if ((try seen.getOrPut(a, index)).found_existing) continue;
        const step = index.ptr(c);
        try pending.appendSlice(a, step.deps.slice(c));
        if (step.extended.cast(c, C.Step.Fail)) |fail| {
            const into = if (std.mem.eql(u8, step.name.slice(c), configure.host_refusal)) &host else &build;
            try into.put(a, fail.msg.slice(c), {});
            continue;
        }
        const run = step.extended.cast(c, C.Step.Run) orelse continue;
        const words = try runWords(a, c, run);
        var built: ?[]const u8 = null;
        var options: std.ArrayList([]const u8) = .empty;
        for (1..words.len) |at| {
            const flag = words[at - 1] orelse continue;
            const value = words[at] orelse continue;
            if (std.mem.eql(u8, flag, "--step")) built = value;
            // An option configures the build; a flag of the build runner's (a compile apart's
            // `-j64`, `compiling.jobs`) runs it and declares nothing, so no configure takes it.
            if (std.mem.eql(u8, flag, "--build-arg") and std.mem.startsWith(u8, value, "-D")) try options.append(a, value);
        }
        if (built) |name| try nested.append(a, .{ .step = name, .options = try options.toOwnedSlice(a) });
    }
    return .{ .build = try a.dupe([]const u8, build.keys()), .host = try a.dupe([]const u8, host.keys()), .nested = try nested.toOwnedSlice(a) };
}

/// The test artifacts a run under the top-level step `step_name` runs without preflight's
/// runner: ones a build gave its tests after `addCi` read them, which then run with no
/// watchdog, shard, timing record or riscv64 machine. Empty for a build that gives no test
/// preflight's runner (one without `addCi`, as a declared job's nested build).
pub fn testsOutsideRunner(a: std.mem.Allocator, snapshot: Snapshot, step_name: []const u8) ![]const []const u8 {
    const c = &snapshot.config;
    var instrumented_any = false;
    for (c.steps) |step| {
        const compiled = step.extended.cast(c, C.Step.Compile) orelse continue;
        if (isTest(compiled) and runsPreflight(c, compiled)) instrumented_any = true;
    }
    if (!instrumented_any) return &.{};
    var pending: std.ArrayList(C.Step.Index) = .empty;
    for (c.steps, 0..) |step, index| {
        if (step.owner != .root or step.extended.cast(c, C.Step.TopLevel) == null) continue;
        if (std.mem.eql(u8, step.name.slice(c), step_name)) try pending.append(a, @fromBackingInt(@intCast(index)));
    }
    var seen: std.AutoHashMapUnmanaged(C.Step.Index, void) = .empty;
    var outside: std.array_hash_map.String(void) = .empty;
    while (pending.pop()) |index| {
        if ((try seen.getOrPut(a, index)).found_existing) continue;
        const step = index.ptr(c);
        try pending.appendSlice(a, step.deps.slice(c));
        const run = step.extended.cast(c, C.Step.Run) orelse continue;
        const producer = run.producer.value orelse continue;
        const compiled = producer.ptr(c).extended.cast(c, C.Step.Compile) orelse continue;
        if (isTest(compiled) and !runsPreflight(c, compiled)) try outside.put(a, compiled.root_name.slice(c), {});
    }
    return a.dupe([]const u8, outside.keys());
}

/// Each program, test, object and library of the checked package that the finished build has and
/// the top-level step `seen` (`ci-seen`, `src/seen.zig`) holds neither as read nor under its step
/// `unread`: `addCi` never came upon it, as it was declared later. Named by its artifact and its root
/// file, in the order the build makes them; compared by step, since two may share both. Null for
/// a build without that step, one that calls no `addCi`.
pub fn unseen(a: std.mem.Allocator, snapshot: Snapshot, seen: []const u8, unread: []const u8) !?[]const []const u8 {
    const c = &snapshot.config;
    var held: std.AutoHashMapUnmanaged(C.Step.Index, void) = .empty;
    for (c.steps) |step| {
        if (step.owner != .root or step.extended.cast(c, C.Step.TopLevel) == null or !std.mem.eql(u8, step.name.slice(c), seen)) continue;
        for (step.deps.slice(c)) |index| {
            try held.put(a, index, {});
            const under = index.ptr(c);
            if (std.mem.eql(u8, under.name.slice(c), unread)) for (under.deps.slice(c)) |each| try held.put(a, each, {});
        }
        break;
    } else return null;
    var found: std.ArrayList([]const u8) = .empty;
    for (c.steps, 0..) |step, index| {
        const compiled = step.extended.cast(c, C.Step.Compile) orelse continue;
        if (compiled.flags4.expect_errors != .none or held.contains(@fromBackingInt(@intCast(index)))) continue;
        const file = (compiled.root_module.get(c).root_source_file.unwrap() orelse continue).get(c);
        if (file != .source_path or !snapshot.instance(file.source_path.owner)) continue;
        try found.append(a, try a.print("{s} ({s})", .{ compiled.root_name.slice(c), try configured_build.named(a, file.source_path.sub_path.slice(c)) }));
    }
    return found.items;
}

fn isTest(compiled: C.Step.Compile) bool {
    return compiled.flags3.kind == .@"test" or compiled.flags3.kind == .test_obj;
}

/// Whether `addCi` gave the artifact preflight's runner: its root module then imports the
/// runner's options, an artifact with a runner of its own included.
fn runsPreflight(c: *const C, compiled: C.Step.Compile) bool {
    for (compiled.root_module.get(c).import_table.get(c).imports.mal.items(.name)) |name| {
        if (std.mem.eql(u8, name.slice(c), "preflight_runner_options")) return true;
    }
    return false;
}

/// Whether the top-level step `name` is `other`, or runs it at any depth.
pub fn runsStep(a: std.mem.Allocator, snapshot: Snapshot, name: []const u8, other: []const u8) !bool {
    const c = &snapshot.config;
    var run = try reached(a, snapshot, name);
    defer run.deinit(a);
    var each = run.keyIterator();
    while (each.next()) |index| {
        const step = index.ptr(c);
        if (step.owner == .root and step.extended.cast(c, C.Step.TopLevel) != null and std.mem.eql(u8, step.name.slice(c), other)) return true;
    }
    return false;
}

/// The test roots of the configured build: the root files of the package's test artifacts that
/// a run under one of `steps` (top-level steps CI runs) runs, and those of the ones none runs,
/// each with the artifacts that compile it. Zig runs a test binary's tests only when a run runs
/// it, so a root only compiled holds tests that never run, and reaches no file's tests.
/// Compiler module IDs supply roots; generated roots remain explicit rather than being guessed
/// from path spelling.
/// Every step the root's top-level step `name` depends on, at any depth; none where there is no
/// such step.
fn reached(a: std.mem.Allocator, snapshot: Snapshot, name: []const u8) !std.AutoHashMapUnmanaged(C.Step.Index, void) {
    const c = &snapshot.config;
    var pending: std.ArrayList(C.Step.Index) = .empty;
    for (c.steps, 0..) |step, index| {
        if (step.owner != .root or step.extended.cast(c, C.Step.TopLevel) == null) continue;
        if (std.mem.eql(u8, step.name.slice(c), name)) try pending.append(a, @fromBackingInt(@intCast(index)));
    }
    var found: std.AutoHashMapUnmanaged(C.Step.Index, void) = .empty;
    while (pending.pop()) |index| {
        if ((try found.getOrPut(a, index)).found_existing) continue;
        try pending.appendSlice(a, index.ptr(c).deps.slice(c));
    }
    return found;
}

pub const TestRoots = struct { run: []const []const u8, unrun: []const Unrun };
pub const Unrun = struct { root: []const u8, artifacts: []const []const u8 };

/// The test roots the run steps `steps` run, and those compiled where none runs them. A compile
/// the step `unowed` reaches owes no run: glint's compiled roots (`compiled-roots`),
/// objects that are read and never run, the generated API root among them.
pub fn testRoots(a: std.mem.Allocator, snapshot: Snapshot, steps: []const []const u8, unowed: []const u8) !TestRoots {
    const c = &snapshot.config;
    var ran: std.array_hash_map.String(void) = .empty;
    var pending: std.ArrayList(C.Step.Index) = .empty;
    for (c.steps, 0..) |step, index| {
        if (step.owner != .root or step.extended.cast(c, C.Step.TopLevel) == null) continue;
        for (steps) |name| if (std.mem.eql(u8, step.name.slice(c), name)) try pending.append(a, @fromBackingInt(@intCast(index)));
    }
    const exempt = try reached(a, snapshot, unowed);
    const unread = try reached(a, snapshot, configure.unread_objects);
    var seen: std.AutoHashMapUnmanaged(C.Step.Index, void) = .empty;
    while (pending.pop()) |index| {
        if ((try seen.getOrPut(a, index)).found_existing) continue;
        const step = index.ptr(c);
        try pending.appendSlice(a, step.deps.slice(c));
        const run = step.extended.cast(c, C.Step.Run) orelse continue;
        const producer = run.producer.value orelse continue;
        const compiled = producer.ptr(c).extended.cast(c, C.Step.Compile) orelse continue;
        if (!isTest(compiled)) continue;
        if (try testRoot(a, snapshot, compiled)) |root| try ran.put(a, root, {});
    }
    var unrun: std.array_hash_map.String(std.array_hash_map.String(void)) = .empty;
    var any = false;
    for (c.steps, 0..) |step, index| {
        if (!snapshot.checks(step.owner)) continue;
        const compiled = step.extended.cast(c, C.Step.Compile) orelse continue;
        if (!isTest(compiled)) continue;
        const root = try testRoot(a, snapshot, compiled) orelse continue;
        any = true;
        if (ran.contains(root) or exempt.contains(@fromBackingInt(@intCast(index)))) continue;
        // A test compiled with a runner of its own is a harness: its runner is a program that
        // decides what runs and when (reactor's bench/v11, at bench time), so no run is owed here.
        switch (compiled.test_runner.u) {
            .default => {},
            .simple, .server => continue,
        }
        const entry = try unrun.getOrPut(a, root);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        // A test compiled again for another target or as an object keeps its name.
        try entry.value_ptr.put(a, packageName(c, compiled, unread.contains(@fromBackingInt(@intCast(index)))), {});
    }
    if (!any) return error.MissingConfiguredTestRoot;
    const out = try a.alloc(Unrun, unrun.count());
    for (unrun.keys(), unrun.values(), out) |root, artifacts, *item| item.* = .{ .root = root, .artifacts = artifacts.keys() };
    return .{ .run = ran.keys(), .unrun = out };
}

/// The name the package gives `compiled`, which an object nothing reads (`unread`) is made from.
fn packageName(c: *const C, compiled: C.Step.Compile, unread: bool) []const u8 {
    const name = compiled.root_name.slice(c);
    return if (unread) std.mem.cutSuffix(u8, name, configure.unread_suffix) orelse name else name;
}

/// The root file of a test artifact of the checked package, as lint names it, or null for
/// one of another package's.
fn testRoot(a: std.mem.Allocator, snapshot: Snapshot, compiled: C.Step.Compile) !?[]const u8 {
    const c = &snapshot.config;
    const module = compiled.root_module.get(c);
    if (!snapshot.checks(module.owner)) return null;
    const source = (module.root_source_file.unwrap() orelse return error.MissingConfiguredTestRoot).get(c);
    return switch (source) {
        .source_path => |p| if (snapshot.instance(p.owner)) try configured_build.named(a, p.sub_path.slice(c)) else null,
        .generated => |generated| try generatedName(a, c, generated),
        .relative => |p| if (p.flags.base == .cwd) try configured_build.named(a, p.sub_path.slice(c)) else error.UnsupportedTestRootBase,
    };
}

fn generatedName(a: std.mem.Allocator, c: *const C, generated: C.LazyPath.Generated) ![]const u8 {
    if (generated.flags.up != 0) return error.UnsupportedGeneratedTestRoot;
    return configured_build.named(a, try a.print(".preflight-generated/{d}/{s}", .{ @backingInt(generated.index), generated.sub_path.slice(c) }));
}

/// Embedded WriteFile content is already a compiler fact. Dynamic producer
/// output is not available during configuration and must never be fabricated.
///
/// A test root a step writes as the build runs (a Run's output: the tree `preflight instrument`
/// writes in a coverage build) is refused by name, the test and the step: the lint reads the
/// build as configured, and only a build run again for coverage or a hardened run makes one,
/// which runs no source check (`hardened.Options.runAgain`).
pub fn generatedSources(context: *src.Context, a: std.mem.Allocator, snapshot: Snapshot, unowed: []const u8) ![]const src.Source {
    const c = &snapshot.config;
    var out: std.ArrayList(src.Source) = .empty;
    // The compiled roots' generated API root is preflight's, not the package's.
    const exempt = try reached(a, snapshot, unowed);
    const unread = try reached(a, snapshot, configure.unread_objects);
    for (c.steps, 0..) |step, index| {
        if (!snapshot.checks(step.owner) or exempt.contains(@fromBackingInt(@intCast(index)))) continue;
        const artifact = step.extended.cast(c, C.Step.Compile) orelse continue;
        if (artifact.flags3.kind != .@"test" and artifact.flags3.kind != .test_obj) continue;
        const module = artifact.root_module.get(c);
        const path = (module.root_source_file.unwrap() orelse continue).get(c);
        if (path != .generated) continue;
        const name = try generatedName(a, c, path.generated);
        var found = false;
        for (c.steps) |producer| {
            const files = producer.extended.cast(c, C.Step.WriteFile) orelse continue;
            if (files.generated_directory != path.generated.index) continue;
            for (files.embeds.slice) |embed| {
                if (!std.mem.eql(u8, embed.sub_path.slice(c), path.generated.sub_path.slice(c))) continue;
                try out.append(a, try src.Source.parse(a, name, embed.contents.slice(c)));
                found = true;
            }
        }
        if (!found) context.fail("lint: the test {s}'s root, {s}, is written by the step `{s}` as the build runs, so the lint, which reads the build as configured, cannot read it; only a build run again for coverage or a hardened run (-Dci-coverage, -Dci-hardened) makes such a root, and it runs no lint", .{ packageName(c, artifact, unread.contains(@fromBackingInt(@intCast(index)))), path.generated.sub_path.slice(c), writingStep(c, path.generated.index) });
    }
    return out.items;
}

/// The name of the step that writes the generated file `index`: a Run whose output it is, or
/// "an unnamed step".
fn writingStep(c: *const C, index: C.GeneratedFileIndex) []const u8 {
    for (c.steps) |step| {
        const run = step.extended.cast(c, C.Step.Run) orelse continue;
        for ([_]?C.Step.Run.CapturedStream{ run.captured_stdout.value, run.captured_stderr.value }) |captured| {
            if (captured) |stream| if (stream.generated_file == index) return step.name.slice(c);
        }
        for (run.args.slice) |arg_index| {
            const arg = arg_index.get(c);
            if (arg.flags.tag != .output_directory and arg.flags.tag != .output_file) continue;
            if (arg.generated.value == index) return step.name.slice(c);
        }
    }
    return "an unnamed step";
}

test "build protocol chunked transport cancellation child status and output faults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes: Io.Writer.Allocating = .init(a);
    try bytes.writer.writeStruct(std.zig.Server.Message.Header{ .tag = .bsp_handshake, .bytes_len = 8 }, .little);
    try bytes.writer.writeStruct(std.zig.Server.Message.Handshake{ .version = 1, .flags = .{ .file_system_watch_supported = false } }, .little);
    try bytes.writer.writeStruct(std.zig.Server.Message.Header{ .tag = .bsp_configuration, .bytes_len = 4 }, .little);
    try bytes.writer.writeAll("path");
    var buffer: [64]u8 = undefined;
    var chunked = std.testing.Reader.init(&buffer, &.{.{ .buffer = bytes.written() }});
    chunked.artificial_limit = .limited(1);
    try std.testing.expectEqualStrings("path", try configured_build.notification(a, &chunked.interface));
    try std.testing.expectError(error.BuildProtocolChildSignal, successful(.{ .signal = .TERM }));
    try std.testing.expectError(error.BuildProtocolChildFailed, successful(.{ .exited = 3 }));
    // A build of its own that configures nothing: the repository's build would be configured
    // anew by a plain `zig build`, minutes on a cold host, for faults that need only a build.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.zig", .data = "pub fn build(_: *@import(\"std\").Build) void {}\n" });
    // A build that cannot start fails the read with why.
    try std.testing.expectError(error.FileNotFound, capture(.{ .a = a, .io = std.testing.io, .dir = .of(tmp.dir) }, &.{ "preflight-no-such-program", "build", "--listen=-" }));
    const FaultIo = @import("shakedown").FaultIo;
    const write_fault = try FaultIo.init(std.testing.allocator, std.testing.io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .file_write_streaming, .n = 1 } }, .fault = .{ .fail = error.InputOutput } }} });
    defer write_fault.deinit();
    try std.testing.expectError(error.WriteFailed, capture(.{ .a = a, .io = write_fault.io(), .dir = .of(tmp.dir) }, &.{ "zig", "build", "--listen=-" }));
    var writer = Io.Writer.failing;
    const fixture = @import("facts_test.zig");
    const seed = try fixture.seed(a);
    const config = try configured_build.load(a, seed, .{});
    try std.testing.expectError(error.WriteFailed, write(a, .{ .config = config, .path = "path" }, &writer));
}

test "a build.zig that does not compile is named by its errors, which a build under --listen sends and does not write" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A path written into a string literal as Windows writes it, as a fixture's once was: `\a`
    // is no escape Zig has. Its stderr said only "TODO stay running…".
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.zig", .data = "pub fn build(_: *@import(\"std\").Build) void {\n    _ = \"D:\\a\\_temp\";\n}\n" });
    var held: Io.Writer.Allocating = .init(a);
    const c: src.Context = .{ .a = a, .io = std.testing.io, .dir = .of(tmp.dir), .held = &held };
    try std.testing.expectError(error.BuildConfigurationFailed, capture(c, &.{ @import("test_options").zig, "build", "--listen=-" }));
    for ([_][]const u8{ "build.zig:2:", "invalid escape character" }) |said| if (std.mem.find(u8, held.written(), said) == null) {
        std.debug.print("expected the report to say {s}:\n{s}\n", .{ said, held.written() });
        return error.TestUnexpectedResult;
    };
}

test "a configuration that repeats itself is refused with what filled it" {
    // The stand-in build is a shell script.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "configuration";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = try @import("facts_test.zig").overlaid(a, 100) });
    var frames: Io.Writer.Allocating = .init(a);
    try frames.writer.writeStruct(std.zig.Server.Message.Header{ .tag = .bsp_handshake, .bytes_len = @sizeOf(std.zig.Server.Message.Handshake) }, .little);
    try frames.writer.writeStruct(std.zig.Server.Message.Handshake{ .version = std.zig.Server.build_system_version, .flags = .{ .file_system_watch_supported = false } }, .little);
    try frames.writer.writeStruct(std.zig.Server.Message.Header{ .tag = .bsp_configuration, .bytes_len = path.len }, .little);
    try frames.writer.writeAll(path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "frames", .data = frames.written() });
    var held: Io.Writer.Allocating = .init(a);
    const c: src.Context = .{ .a = a, .io = std.testing.io, .dir = .of(tmp.dir), .held = &held };
    try std.testing.expectError(error.ConfigurationBudget, capture(c, &.{ "sh", "-c", "cat frames; cat" }));
    // It holds a word for each list and two for the description they share: 8 are read for each.
    try std.testing.expectStringStartsWith(held.written(), "preflight: the build's configuration takes more than 816 words to read (it holds 102, in 100 steps); most: top_level ");
}

test "the configured build is waited for by what it writes, not by time: a configure past any clock still reads" {
    // The stand-in build is a shell script.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const Clock = @import("shakedown").Clock;
    const FaultIo = @import("shakedown").FaultIo;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var frames: Io.Writer.Allocating = .init(a);
    try frames.writer.writeStruct(std.zig.Server.Message.Header{ .tag = .bsp_handshake, .bytes_len = @sizeOf(std.zig.Server.Message.Handshake) }, .little);
    try frames.writer.writeStruct(std.zig.Server.Message.Handshake{ .version = std.zig.Server.build_system_version, .flags = .{ .file_system_watch_supported = false } }, .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "handshake", .data = frames.written() });
    frames.clearRetainingCapacity();
    try frames.writer.writeStruct(std.zig.Server.Message.Header{ .tag = .bsp_configuration_failed, .bytes_len = 0 }, .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "failed", .data = frames.written() });
    // As Zig's build does: the handshake, then a configure as long as the test makes it.
    const build = "cat handshake; while [ ! -e configured ]; do sleep 0.01; done; cat failed; echo 'the build script does not compile' >&2";
    // Every timer fires the moment it is armed: a timed wait anywhere in the read ends it.
    var clock: Clock = .init(io, .{ .advance = .{ .auto = .{} } });
    // Counts the reader's waits, each as it begins.
    const counted = try FaultIo.init(std.testing.allocator, clock.io(), .{});
    defer counted.deinit();
    var held: Io.Writer.Allocating = .init(a);
    const c: src.Context = .{ .a = a, .io = counted.io(), .dir = .of(tmp.dir), .held = &held };
    const Reading = struct {
        result: anyerror!Snapshot = error.Unread,
        fn run(context: src.Context, argv: []const []const u8, into: *@This()) void {
            into.result = capture(context, argv);
        }
    };
    var reading: Reading = .{};
    const thread = try std.Thread.spawn(.{}, Reading.run, .{ c, &[_][]const u8{ "sh", "-c", build }, &reading });
    // The first wait took the handshake; the second waits for the configure.
    while (counted.count(.batchAwaitConcurrent) < 2) std.Thread.yield() catch {};
    try tmp.dir.writeFile(io, .{ .sub_path = "configured", .data = "" });
    thread.join();
    try std.testing.expectError(error.BuildConfigurationFailed, reading.result);
    try std.testing.expect(std.mem.find(u8, held.written(), "the build script does not compile") != null);
}

test "the modules of several targets' builds are one list: a module by its root once, each name every build binds" {
    const a = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const host = [_]src.BuildModule{
        .{ .root = "src/root.zig", .imports = &.{.{ .name = "dep", .module = 1 }} },
        .{ .root = "dep/root.zig", .imports = &.{} },
    };
    const windows = [_]src.BuildModule{
        .{ .root = "src/root.zig", .imports = &.{ .{ .name = "dep", .module = 1 }, .{ .name = "winapi", .module = 2 } } },
        .{ .root = "dep/root.zig", .imports = &.{} },
        .{ .root = "winapi/root.zig", .imports = &.{} },
    };
    const merged = try unionModules(arena.allocator(), &.{ &host, &windows });
    try std.testing.expectEqual(@as(usize, 3), merged.len);
    try std.testing.expectEqual(@as(usize, 2), merged[0].imports.len);
    try std.testing.expectEqualStrings("winapi", merged[0].imports[1].name);
    try std.testing.expectEqualStrings("winapi/root.zig", merged[merged[0].imports[1].module].root.?);
}
