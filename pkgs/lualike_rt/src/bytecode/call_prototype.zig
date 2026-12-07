//! Temporary Lua bytecode used to call a value from an embedder or native callback.
const std = @import("std");
const vm = @import("vm.zig");
const opcodes = @import("opcodes.zig");
const Constant = vm.Constant;
const Prototype = vm.Prototype;

pub fn init(allocator: std.mem.Allocator, callee: Constant, args: []const Constant, all_results: bool) !Prototype {
    if (args.len > 253) return error.ResultLimitExceeded;
    const values = try allocator.alloc(Constant, args.len + 1);
    errdefer allocator.free(values);
    values[0] = callee;
    @memcpy(values[1..], args);
    const code = try allocator.alloc(u32, values.len + 2);
    errdefer allocator.free(code);
    for (values, 0..) |_, i| {
        const r: u32 = @intCast(i);
        code[i] = opcodes.load_k | (r << 7) | (r << 15);
    }
    code[values.len] = opcodes.call | (@as(u32, @intCast(values.len)) << 16);
    if (!all_results) code[values.len] |= 2 << 24;
    code[values.len + 1] = if (!all_results) opcodes.return1 | (2 << 16) else opcodes.@"return";
    return .{
        .code = code,
        .constants = values,
        .max_stack = values.len,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
}

pub fn deinit(allocator: std.mem.Allocator, prototype: Prototype) void {
    allocator.free(prototype.code);
    allocator.free(prototype.constants);
}

test "host call prototype preserves arguments and selects its return convention" {
    const args = [_]Constant{.{ .integer = 41 }} ** 253;
    for ([_]bool{ false, true }) |all| {
        const prototype = try init(std.testing.allocator, .nil, &args, all);
        defer deinit(std.testing.allocator, prototype);
        try std.testing.expectEqual(254, prototype.max_stack);
        try std.testing.expectEqualDeep(Constant.nil, prototype.constants[0]);
        try std.testing.expectEqualSlices(Constant, &args, prototype.constants[1..]);
        const call = prototype.code[254];
        try std.testing.expectEqual(@as(u32, 254), (call >> 16) & 255);
        try std.testing.expectEqual(@as(u32, if (all) 0 else 2), call >> 24);
        try std.testing.expectEqual(@as(u32, if (all) opcodes.@"return" else opcodes.return1), prototype.code[255] & 127);
    }
    const excessive = [_]Constant{.nil} ** 254;
    try std.testing.expectError(error.ResultLimitExceeded, init(std.testing.allocator, .nil, &excessive, false));
}

test "host call prototype releases partial allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            const prototype = try init(allocator, .nil, &.{}, true);
            defer deinit(allocator, prototype);
        }
    }.run, .{});
}
