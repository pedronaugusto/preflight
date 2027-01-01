//! A run's files of what its tests did, by the module name the gate gives every test, whose file
//! `results.zig` is.
const std = @import("std");
const results = @import("preflight_results");

const suite: results.Suite = .{
    .artifact = "tests",
    .root = "src/root.zig",
    .shard = "",
    .seed = 7,
    .seconds = 1.5,
    .cases = &.{
        .{ .test_name = "checks.glint.test.a name", .outcome = .passed, .seconds = 0.25 },
        .{ .test_name = "checks.glint.decltest.f", .outcome = .skipped },
        .{ .test_name = "root.test_0", .outcome = .passed_before },
        .{ .test_name = "test.\"<&>\" of .test. itself", .outcome = .not_run },
        .{ .test_name = "root.test.fails", .outcome = .failed, .seconds = 1, .output = "expected <1>,\n\x1b[31mfound\x00 \xff\u{e9}\u{fffe}\xe2\x82" },
        .{ .test_name = "root.test.leaks", .outcome = .failed, .leaks = 2 },
        .{ .test_name = "root.test.logs", .outcome = .failed, .logged_errors = 3 },
    },
};

test "JUnit's form names each test by its container, says why one did not run, and holds any bytes a test wrote" {
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try results.junit(suite, &text.writer);
    try std.testing.expectEqualStrings(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<testsuites tests="7" failures="3" skipped="3" time="1.500">
        \\  <testsuite name="tests" tests="7" failures="3" errors="0" skipped="3" time="1.500">
        \\    <properties>
        \\      <property name="root" value="src/root.zig"/>
        \\      <property name="shard" value=""/>
        \\      <property name="seed" value="7"/>
        \\    </properties>
        \\    <testcase classname="checks.glint" name="a name" time="0.250"/>
        \\    <testcase classname="checks.glint" name="f" time="0.000"><skipped/></testcase>
        \\    <testcase classname="root" name="test_0" time="0.000"><skipped message="passed in an earlier run"/></testcase>
        \\    <testcase classname="tests" name="&quot;&lt;&amp;&gt;&quot; of .test. itself" time="0.000"><skipped message="did not run"/></testcase>
        \\    <testcase classname="root" name="fails" time="1.000"><failure message="failed">expected &lt;1&gt;,
        \\�[31mfound� �é���</failure></testcase>
        \\    <testcase classname="root" name="leaks" time="0.000"><failure message="leaked 2 allocations"></failure></testcase>
        \\    <testcase classname="root" name="logs" time="0.000"><failure message="logged 3 errors"></failure></testcase>
        \\  </testsuite>
        \\</testsuites>
        \\
    , text.written());
}

test "the JSON form holds each test whole" {
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try results.json(suite, &text.writer);
    const read = try std.json.parseFromSlice(results.Suite, std.testing.allocator, text.written(), .{});
    defer read.deinit();
    try std.testing.expectEqual(suite.cases.len, read.value.cases.len);
    for (suite.cases, read.value.cases) |wrote, case| {
        try std.testing.expectEqualStrings(wrote.test_name, case.test_name);
        try std.testing.expectEqual(wrote.outcome, case.outcome);
        try std.testing.expectEqual(wrote.leaks, case.leaks);
    }
    try std.testing.expectEqual(suite.seed, read.value.seed);
}

test "bytes that are no UTF-8 leave the text around them as it is" {
    for ([_][2][]const u8{ .{ "plain", "plain" }, .{ "a\xffb", "a\u{FFFD}b" }, .{ "", "" } }) |case| {
        const text = try results.valid(std.testing.allocator, case[0]);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(case[1], text);
    }
}
