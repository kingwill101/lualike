//! Scoped GC roots held by native operations across Lua callbacks.
//!
//! Native callbacks and FFI requests can keep VM values alive while the normal
//! Lua stack is suspended or while Dart is processing a request. This module
//! records those values as explicit roots. Roots are borrowed by the collector
//! during tracing and must be removed on success, failure, cancellation, and
//! session close.
const std = @import("std");
const Value = @import("vm.zig").Constant;
const max_values = @import("limits.zig").max_values;
const wire = @import("../testing/tripwire.zig").module(enum { grow }, error{OutOfMemory});

pub const NativeRoots = struct {
    stack: *std.ArrayList(Value),
    start: usize,
    count: usize,

    /// Appends a nested root scope to `stack`.
    ///
    /// The returned guard records the exact range it added. If reserve or
    /// append fails, the parent scope remains unchanged.
    pub fn push(stack: *std.ArrayList(Value), allocator: std.mem.Allocator, values: []const Value) !NativeRoots {
        const start = stack.items.len;
        if (values.len > max_values -| start) return error.ResultLimitExceeded;
        if (values.len > stack.capacity - start) try wire.check(.grow);
        try stack.appendSlice(allocator, values);
        return .{ .stack = stack, .start = start, .count = values.len };
    }

    /// Replaces one value in the scope without changing its size.
    pub fn set(self: NativeRoots, index: usize, value: Value) void {
        std.debug.assert(index < self.count);
        self.stack.items[self.start + index] = value;
    }

    /// Pops this scope. Scopes must be destroyed in LIFO order.
    pub fn deinit(self: NativeRoots) void {
        std.debug.assert(self.stack.items.len == self.start + self.count);
        self.stack.shrinkRetainingCapacity(self.start);
    }
};

test "nested native root scopes survive growth failure and restore their parent" {
    const allocator = std.testing.allocator;
    var stack: std.ArrayList(Value) = .empty;
    defer stack.deinit(allocator);
    try stack.ensureTotalCapacityPrecise(allocator, 1);
    const outer = try NativeRoots.push(&stack, allocator, &.{.{ .integer = 1 }});
    defer wire.reset();
    wire.errorAlways(.grow, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, NativeRoots.push(&stack, allocator, &.{.nil}));
    try wire.end(.reset);
    try std.testing.expectEqual(1, stack.items.len);
    try std.testing.expectEqual(1, stack.items[0].integer);
    const inner = try NativeRoots.push(&stack, allocator, &.{.nil});
    outer.set(0, .{ .integer = 2 });
    inner.set(0, .{ .integer = 3 });
    try std.testing.expectEqual(3, stack.items[1].integer);
    inner.deinit();
    try std.testing.expectEqual(1, stack.items.len);
    try std.testing.expectEqual(2, stack.items[0].integer);
    outer.deinit();
    try std.testing.expectEqual(0, stack.items.len);
}
