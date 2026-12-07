//! Ownership rules for values returned from bytecode execution.
const std = @import("std");
const vm = @import("vm.zig");
const wire = @import("../testing/tripwire.zig").module(enum { copy_string }, error{OutOfMemory});

pub fn root(value: ?vm.Constant, environment: ?*vm.Environment) !?vm.Constant {
    const result = value orelse return null;
    switch (result) {
        .table, .function, .userdata, .thread => if (environment == null) return error.MissingEnvironment,
        .nil, .boolean, .integer, .number, .string, .native, .light_userdata => {},
    }
    return result;
}

/// Top-level string results outlive execution scratch and belong to the caller.
pub fn escape(allocator: std.mem.Allocator, result: ?vm.Constant) !?vm.Constant {
    const value = result orelse return null;
    if (value != .string) return value;
    try wire.check(.copy_string);
    return .{ .string = try allocator.dupe(u8, value.string) };
}

test "execution result requires an owning environment for heap objects" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var table: vm.Table = undefined;
    var closure: vm.Closure = undefined;
    var userdata: vm.Userdata = undefined;
    var thread: vm.Thread = undefined;
    for ([_]vm.Constant{ .{ .table = &table }, .{ .function = &closure }, .{ .userdata = &userdata }, .{ .thread = &thread } }) |value| {
        try std.testing.expectError(error.MissingEnvironment, root(value, null));
        try std.testing.expect(vm.rawEqual(value, (try root(value, &env)).?));
    }
    try std.testing.expect(try root(null, null) == null);
    try std.testing.expect((try root(.nil, null)).? == .nil);
}

test "execution result string copy failure unwinds and the session can run again" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const chunk = try @import("compiler.zig").compile(arena.allocator(), "return 'abc'");
    var env: vm.Environment = .{ .allocator = allocator };
    defer env.deinit();
    defer wire.reset();
    wire.errorAlways(.copy_string, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, vm.executeWithEnvironment(allocator, chunk.*, &env));
    try wire.end(.reset);
    const result = (try vm.executeWithEnvironment(allocator, chunk.*, &env)).?;
    defer allocator.free(result.string);
    try std.testing.expectEqualStrings("abc", result.string);
}
