//! Register access and argument/result transfers for the bytecode VM.
const std = @import("std");
const Constant = @import("vm.zig").Constant;
const max_values = @import("limits.zig").max_values;

pub fn openCount(top: ?usize, base: usize) !usize {
    const end = top orelse return error.MissingOpenResults;
    if (end < base or end > max_values) return error.InvalidOpenResults;
    return end - base;
}

pub fn read(registers: []const ?Constant, index: usize) !Constant {
    if (index >= registers.len) return error.InvalidRegister;
    return registers[index] orelse error.UninitializedRegister;
}

pub fn transfer(heap: std.mem.Allocator, buffer: *std.ArrayList(Constant), registers: []const ?Constant, base: usize, count: usize) !void {
    if (count > max_values or (count != 0 and (base > registers.len or count > registers.len - base)))
        return error.InvalidRegister;
    buffer.clearRetainingCapacity();
    try buffer.ensureTotalCapacity(heap, count);
    for (buffer.unusedCapacitySlice()[0..count], 0..) |*slot, offset| {
        slot.* = try read(registers, base + offset);
    }
    buffer.items.len = count;
}

test "register read distinguishes Lua nil, an uninitialized slot, and a missing slot" {
    const registers = [_]?Constant{ .nil, null };
    try std.testing.expectEqualDeep(Constant.nil, try read(&registers, 0));
    try std.testing.expectError(error.UninitializedRegister, read(&registers, 1));
    try std.testing.expectError(error.InvalidRegister, read(&registers, 2));
}

test "open register counts accept both endpoints and require a valid top" {
    try std.testing.expectEqual(max_values, try openCount(max_values, 0));
    try std.testing.expectEqual(0, try openCount(max_values, max_values));
    try std.testing.expectEqual(2, try openCount(5, 3));
    try std.testing.expectError(error.MissingOpenResults, openCount(null, 0));
    try std.testing.expectError(error.InvalidOpenResults, openCount(1, 2));
    try std.testing.expectError(error.InvalidOpenResults, openCount(max_values + 1, 0));
}

test "register transfer can reuse its buffer after a partial read or allocation failure" {
    const heap = std.testing.allocator;
    const registers = [_]?Constant{ null, .{ .integer = 42 }, .nil, null };
    var buffer: std.ArrayList(Constant) = .empty;
    defer buffer.deinit(heap);
    var failing = std.testing.FailingAllocator.init(heap, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, transfer(failing.allocator(), &buffer, &registers, 1, 2));
    try std.testing.expectEqual(0, buffer.items.len);
    try transfer(heap, &buffer, &registers, 1, 2);
    try std.testing.expectEqualDeep(@as([]const Constant, &.{ .{ .integer = 42 }, .nil }), buffer.items);
    try std.testing.expectError(error.InvalidRegister, transfer(heap, &buffer, &registers, std.math.maxInt(usize), 1));
    try std.testing.expectError(error.InvalidRegister, transfer(heap, &buffer, &registers, 3, 2));
    try std.testing.expectError(error.InvalidRegister, transfer(heap, &buffer, &registers, 0, max_values + 1));
    try std.testing.expectError(error.UninitializedRegister, transfer(heap, &buffer, &registers, 1, 3));
    try std.testing.expectEqual(0, buffer.items.len);
    try transfer(heap, &buffer, &registers, 1, 1);
    try std.testing.expectEqual(42, buffer.items[0].integer);
    try transfer(heap, &buffer, &registers, std.math.maxInt(usize), 0);
    try std.testing.expectEqual(0, buffer.items.len);
}
