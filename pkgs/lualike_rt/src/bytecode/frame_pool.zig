//! Reusable call-frame allocation and cleanup.
//!
//! The pool separates frame lifetime from Lua call lifetime. Pushing a frame
//! may grow the active stack or the spare-frame pool, so every allocation
//! failure must leave both lists consistent. Popping a frame returns its
//! storage to the pool only after the frame has released registers, captures,
//! and pending operations.
//!
//! Tripwire points in this module exercise the boundaries where a failed
//! reserve must not leave a half-pushed frame visible to the VM.
const std = @import("std");
const vm = @import("vm.zig");
const Frame = @import("frame.zig").Frame(vm.Constant, vm.Closure, vm.Upvalue);
const Frames = std.ArrayList(*Frame);
const wire = @import("../testing/tripwire.zig").module(enum { stack_storage, create_frame, pool_storage }, error{OutOfMemory});

fn reserve(heap: std.mem.Allocator, frames: *Frames, comptime point: wire.FailPoint) !void {
    if (frames.items.len < frames.capacity) return;
    try wire.check(point);
    try frames.ensureUnusedCapacity(heap, 1);
}

pub fn push(heap: std.mem.Allocator, stack: *Frames, pool: *Frames, function: *const vm.Closure, args: []const vm.Constant, base: usize, count: ?usize) !void {
    if (stack.items.len >= vm.max_call_frames) return error.CallDepthExceeded;
    if (args.len > vm.max_values) return error.ArgumentLimitExceeded;
    try reserve(heap, stack, .stack_storage);
    const frame = if (pool.getLastOrNull()) |cached| blk: {
        try cached.reset(heap, function, args, base, count);
        break :blk pool.pop().?;
    } else blk: {
        try wire.check(.create_frame);
        const created = try heap.create(Frame);
        created.* = .{ .function = function };
        errdefer {
            created.deinit(heap);
            heap.destroy(created);
        }
        try created.reset(heap, function, args, base, count);
        break :blk created;
    };
    frame.owner = null;
    stack.appendAssumeCapacity(frame);
}

pub fn recycle(heap: std.mem.Allocator, pool: *Frames, frame: *Frame) void {
    reserve(heap, pool, .pool_storage) catch {
        frame.deinit(heap);
        heap.destroy(frame);
        return;
    };
    pool.appendAssumeCapacity(frame);
}

test "frame pool retries failed pushes, reuses frames, and frees uncached returns" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const heap = failing.allocator();
    var stack: Frames = .empty;
    defer stack.deinit(heap);
    var pool: Frames = .empty;
    defer pool.deinit(heap);
    const proto: vm.Prototype = .{ .code = &.{}, .constants = &.{}, .max_stack = 1, .parameter_count = 1, .flags = 0, .upvalue_count = 0, .child_count = 0 };
    const function: vm.Closure = .{ .prototype = &proto, .upvalues = &.{} };
    defer wire.reset();
    for ([_]wire.FailPoint{ .stack_storage, .create_frame }) |point| {
        wire.errorAlways(point, error.OutOfMemory);
        try std.testing.expectError(error.OutOfMemory, push(heap, &stack, &pool, &function, &.{}, 0, null));
        try wire.end(.reset);
        try std.testing.expectEqual(0, stack.items.len);
        try std.testing.expectEqual(0, pool.items.len);
    }
    try push(heap, &stack, &pool, &function, &.{}, 0, null);
    const frame = stack.pop().?;
    recycle(heap, &pool, frame);
    var vararg_proto = proto;
    vararg_proto.flags = 1;
    const vararg_function: vm.Closure = .{ .prototype = &vararg_proto, .upvalues = &.{} };
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, push(heap, &stack, &pool, &vararg_function, &.{ .nil, .nil }, 0, null));
    try std.testing.expectEqual(0, stack.items.len);
    try std.testing.expectEqual(frame, pool.getLast());
    try std.testing.expectEqual(&function, frame.function);
    failing.fail_index = std.math.maxInt(usize);
    try push(heap, &stack, &pool, &function, &.{.{ .integer = 42 }}, 3, 1);
    try std.testing.expectEqual(frame, stack.getLast());
    try std.testing.expectEqual(42, frame.registers.items[0].?.integer);
    try std.testing.expectEqual(3, frame.return_base);
    try std.testing.expectEqual(0, pool.items.len);
    pool.clearAndFree(heap);
    wire.errorAlways(.pool_storage, error.OutOfMemory);
    recycle(heap, &pool, stack.pop().?);
    try wire.end(.reset);
    try std.testing.expectEqual(0, pool.items.len);
}
