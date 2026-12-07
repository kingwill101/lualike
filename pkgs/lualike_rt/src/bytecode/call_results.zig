//! Deliver fixed or open return values and prepend protected-call success flags.
const std = @import("std");
const vm = @import("vm.zig");
const Constant = vm.Constant;
const Frame = @import("frame.zig").Frame(Constant, vm.Closure, vm.Upvalue);
const max_values = @import("limits.zig").max_values;

pub fn store(heap: std.mem.Allocator, frame: *Frame, base: usize, expected: ?usize, returned: []const Constant) !void {
    const wanted = expected orelse returned.len;
    const end = base +| wanted;
    try frame.ensureRegisters(heap, end);
    for (0..wanted) |index|
        frame.registers.items[base + index] = if (index < returned.len) returned[index] else .nil;
    frame.open_top = if (expected == null) end else null;
}

pub fn prefix(heap: std.mem.Allocator, output: *std.ArrayList(Constant), scratch: *std.ArrayList(Constant), prefixes: usize, returned: []const Constant, expected: ?usize) ![]const Constant {
    const count = @min(expected orelse max_values + 1, prefixes +| returned.len);
    if (count > max_values) return error.ResultLimitExceeded;
    if (prefixes == 0) return returned[0..count];
    const used_prefixes = @min(count, prefixes);
    var values = returned[0 .. count - used_prefixes];
    if (values.len != 0 and output.items.len != 0 and @intFromPtr(values.ptr) >= @intFromPtr(output.items.ptr) and
        @intFromPtr(values.ptr) < @intFromPtr(output.items[output.items.len..].ptr))
    {
        try scratch.ensureTotalCapacity(heap, values.len);
        scratch.clearRetainingCapacity();
        scratch.appendSliceAssumeCapacity(values);
        values = scratch.items;
    }
    try output.ensureTotalCapacity(heap, count);
    output.clearRetainingCapacity();
    for (0..used_prefixes) |_| output.appendAssumeCapacity(.{ .boolean = true });
    output.appendSliceAssumeCapacity(values);
    return output.items;
}

test "call results truncate or pad fixed returns and track open returns" {
    const heap = std.testing.allocator;
    var frame: Frame = .{ .function = undefined };
    defer frame.registers.deinit(heap);
    const values = [_]Constant{ .{ .integer = 21 }, .{ .integer = 42 } };
    try store(heap, &frame, 1, 1, &values);
    try std.testing.expectEqual(2, frame.registers.items.len);
    try std.testing.expectEqual(21, frame.registers.items[1].?.integer);
    try store(heap, &frame, 1, 3, &values);
    try std.testing.expectEqualDeep(Constant.nil, frame.registers.items[3].?);
    try store(heap, &frame, 0, null, &values);
    try std.testing.expectEqual(2, frame.open_top.?);
    try store(heap, &frame, 3, null, &.{});
    try std.testing.expectEqual(3, frame.open_top.?);
    try std.testing.expectError(error.ResultLimitExceeded, store(heap, &frame, std.math.maxInt(usize), 2, &values));
    try std.testing.expectEqual(3, frame.open_top.?);
    try store(heap, &frame, 0, 0, &values);
    try std.testing.expectEqual(null, frame.open_top);
}

test "protected call results preserve aliased subranges and respect requested arity" {
    const heap = std.testing.allocator;
    var output: std.ArrayList(Constant) = .empty;
    defer output.deinit(heap);
    var scratch: std.ArrayList(Constant) = .empty;
    defer scratch.deinit(heap);
    try output.appendSlice(heap, &.{ .nil, .{ .integer = 21 }, .{ .integer = 42 } });
    const result = try prefix(heap, &output, &scratch, 2, output.items[1..], null);
    try std.testing.expectEqualDeep(@as([]const Constant, &.{ .{ .boolean = true }, .{ .boolean = true }, .{ .integer = 21 }, .{ .integer = 42 } }), result);
    const borrowed = try prefix(heap, &output, &scratch, 0, result[2..], 1);
    try std.testing.expectEqual(result[2..].ptr, borrowed.ptr);
    try std.testing.expectEqual(21, borrowed[0].integer);
    try std.testing.expectError(error.ResultLimitExceeded, prefix(heap, &output, &scratch, std.math.maxInt(usize), borrowed, null));
    const limited = try prefix(heap, &output, &scratch, std.math.maxInt(usize), borrowed, 1);
    try std.testing.expectEqualDeep(@as([]const Constant, &.{.{ .boolean = true }}), limited);
}

test "protected call results remain available when scratch or output allocation fails" {
    const heap = std.testing.allocator;
    var output: std.ArrayList(Constant) = .empty;
    defer output.deinit(heap);
    var scratch: std.ArrayList(Constant) = .empty;
    defer scratch.deinit(heap);
    const original = [_]Constant{ .nil, .{ .integer = 42 } };
    try output.appendSlice(heap, &original);
    var fail_alloc = std.testing.FailingAllocator.init(heap, .{ .fail_index = 0, .resize_fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, prefix(fail_alloc.allocator(), &output, &scratch, 1, output.items[1..], null));
    try std.testing.expectEqualDeep(@as([]const Constant, &original), output.items);
    try scratch.ensureTotalCapacity(heap, 1);
    try std.testing.expectError(error.OutOfMemory, prefix(fail_alloc.allocator(), &output, &scratch, output.capacity, output.items[1..], null));
    try std.testing.expectEqualDeep(@as([]const Constant, &original), output.items);
}
