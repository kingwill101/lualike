//! Roots retained by a live Lua call frame, whether running or suspended.
const std = @import("std");
const vm = @import("vm.zig");
const wire = @import("../testing/tripwire.zig").module(enum { values, cells }, error{OutOfMemory});

pub fn trace(frame: anytype, collector: anytype) !void {
    try collector.value(.{ .function = @constCast(frame.function) });
    if (frame.unwind_reason) |reason| try collector.value(reason);
    for (frame.registers.items) |slot| if (slot) |item| try collector.value(item);
    for (frame.varargs.items) |item| try collector.value(item);
    for (frame.protected_handlers.items[0..frame.protected_prefixes]) |slot| if (slot) |item| try collector.value(item);
    for (frame.captures.items) |slot| if (slot) |item| try collector.cell(item);
}

/// Collects temporary roots before a collection begins.
pub const Buffer = struct {
    allocator: std.mem.Allocator,
    values: *std.ArrayList(vm.Constant),
    cells: *std.ArrayList(*vm.Upvalue),

    pub fn value(self: Buffer, item: vm.Constant) !void {
        if (self.values.items.len == self.values.capacity) try wire.check(.values);
        try self.values.append(self.allocator, item);
    }

    pub fn cell(self: Buffer, item: *vm.Upvalue) !void {
        if (self.cells.items.len == self.cells.capacity) try wire.check(.cells);
        try self.cells.append(self.allocator, item);
    }
};

test "frame roots propagate buffer growth failures and trace active slots" {
    const Frame = @import("frame.zig").Frame(vm.Constant, vm.Closure, vm.Upvalue);
    var function: vm.Closure = undefined;
    var captured: vm.Upvalue = undefined;
    var frame: Frame = .{ .function = &function, .unwind_reason = .{ .integer = 1 }, .protected_prefixes = 1 };
    const allocator = std.testing.allocator;
    defer frame.deinit(allocator);
    try frame.registers.appendSlice(allocator, &.{ null, .{ .integer = 2 } });
    try frame.varargs.append(allocator, .{ .integer = 3 });
    try frame.protected_handlers.appendSlice(allocator, &.{ .{ .integer = 4 }, .{ .integer = 5 } });
    try frame.captures.appendSlice(allocator, &.{ null, &captured });
    var values: std.ArrayList(vm.Constant) = .empty;
    defer values.deinit(allocator);
    var cells: std.ArrayList(*vm.Upvalue) = .empty;
    defer cells.deinit(allocator);
    const buffer: Buffer = .{ .allocator = allocator, .values = &values, .cells = &cells };
    defer wire.reset();
    wire.errorAlways(.values, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, trace(&frame, buffer));
    try wire.end(.reset);
    wire.errorAlways(.cells, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, trace(&frame, buffer));
    try wire.end(.reset);
    values.clearRetainingCapacity();
    try trace(&frame, buffer);
    try std.testing.expectEqual(5, values.items.len);
    try std.testing.expectEqual(&function, values.items[0].function);
    for (values.items[1..], 1..) |item, i| try std.testing.expectEqual(@as(i64, @intCast(i)), item.integer);
    try std.testing.expectEqualSlices(*vm.Upvalue, &.{&captured}, cells.items);
}
