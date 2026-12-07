//! Call-frame storage for the native register VM.
//!
//! A frame owns the register array and the pending-call state for one active
//! Lua function. `reset` reuses a frame and therefore must clear references to
//! the previous function, arguments, and suspended operation before publishing
//! the new call. `close` performs lexical-scope cleanup, including captured
//! locals and to-be-closed values.
//!
//! Frame registers contain VM values, not borrowed Dart objects. Values that
//! escape the frame must be retained by the environment or another owning
//! object before the frame is reused.
const std = @import("std");

const reset_tripwire = @import("../testing/tripwire.zig").module(enum { register_storage, vararg_storage }, error{OutOfMemory});

/// An interrupted VM instruction waiting on a Lua metamethod/iterator frame.
/// Results land in the caller's registers before `finishPendingOp` runs, so
/// the saved state is only the small amount needed to finish the opcode.
pub const PendingOp = union(enum) {
    closing: struct { pc: usize, top: ?usize },
    /// One-result metamethod (arithmetic/unary/length); result in regs[a],
    /// execution continues at pc + 1.
    unary: struct { a: u16, pc: u32 },
    /// Arithmetic/bitwise metamethod; a following MMBIN companion is skipped.
    binary: struct { a: u16, pc: u32 },
    /// Comparison metamethod; result in regs[a], then apply the opcode skip.
    compare: struct { a: u16, pc: u32, k: bool },
    /// `__concat` chain; accumulator lives in regs[acc].
    concat: struct { a: u16, count: u16, pc: u32, index: u16, acc: u16 },
    /// `__index` result already delivered to regs[a].
    index: struct { a: u16, pc: u32 },
    /// `__newindex` completed.
    newindex: struct { pc: u32 },
};

/// Produces the call-frame type for a VM value/function/cell representation.
///
/// The generic parameters keep frame storage independent of the concrete
/// engine while allowing the frame to retain exactly the pointers used by that
/// engine.
pub fn Frame(comptime Value: type, comptime Function: type, comptime Cell: type) type {
    return struct {
        const Self = @This();
        function: *const Function,
        registers: std.ArrayList(?Value) = .empty,
        varargs: std.ArrayList(Value) = .empty,
        captures: std.ArrayList(?*Cell) = .empty,
        loop_ready: std.StaticBitSet(255) = .empty,
        pc: usize = 0,
        open_top: ?usize = null,
        return_base: usize = 0,
        return_count: ?usize = 0,
        // Only retain the call-site PC; resolve names on debug queries, not calls.
        call_pc: ?usize = null,
        // Nested pcall wrappers share one execution boundary. Tail calls carry
        // this count forward instead of recursively entering the host stack.
        protected_prefixes: usize = 0,
        // Message handler for each protected prefix (outermost first); only
        // xpcall installs one. Consumed when the boundary recovers an error.
        protected_handlers: std.ArrayList(?Value) = .empty,
        // Escaping open cells keep the suspended execution that owns them alive.
        owner: ?@FieldType(Value, "thread") = null,
        to_be_closed: std.StaticBitSet(255) = .empty,
        // Debug hook bookkeeping: last source line executed by this frame and
        // whether this frame is VM scaffolding that must not emit events.
        last_line: i32 = -1,
        last_hook_pc: usize = std.math.maxInt(usize),
        hook_suppressed: bool = false,
        metamethod_name: ?[]const u8 = null,
        // Synthetic trampoline frames stand in for a native caller so debug
        // introspection reports them as C frames.
        native_frame: bool = false,
        tail_called: bool = false,
        extra_args: usize = 0,
        // Set while this frame waits for a metamethod frame it pushed.
        pending_op: ?PendingOp = null,
        unwind_reason: ?Value = null,

        /// Reinitializes a frame for a new invocation or tail call.
        ///
        /// Capacity is reserved before the active function and unwind state
        /// are replaced. This ordering is essential: an allocation failure
        /// must leave the previous invocation available for error unwinding.
        pub fn reset(self: *Self, allocator: std.mem.Allocator, function: *const Function, args: []const Value, base: usize, count: ?usize) !void {
            const proto = function.prototype;
            const extra = if (proto.flags & 3 != 0) args.len -| proto.parameter_count else 0;
            // A tail call reuses a live frame. Reserve both buffers before
            // replacing the old function, registers or unwind state.
            if (proto.max_stack > self.registers.capacity) {
                try reset_tripwire.check(.register_storage);
                try self.registers.ensureTotalCapacity(allocator, proto.max_stack);
            }
            if (extra > self.varargs.capacity) {
                try reset_tripwire.check(.vararg_storage);
                try self.varargs.ensureTotalCapacity(allocator, extra);
            }
            self.function = function;
            self.pc = 0;
            self.open_top = null;
            self.return_base = base;
            self.return_count = count;
            self.call_pc = null;
            self.last_line = -1;
            self.last_hook_pc = std.math.maxInt(usize);
            self.hook_suppressed = false;
            self.metamethod_name = null;
            self.native_frame = false;
            self.tail_called = false;
            self.pending_op = null;
            self.unwind_reason = null;
            self.captures.clearRetainingCapacity();
            self.loop_ready = .empty;
            self.to_be_closed = .empty;
            self.registers.items.len = proto.max_stack;
            @memset(self.registers.items, null);
            for (0..proto.parameter_count) |index|
                self.registers.items[index] = if (index < args.len) args[index] else .nil;
            self.varargs.clearRetainingCapacity();
            if (extra != 0) self.varargs.appendSliceAssumeCapacity(args[proto.parameter_count..]);
            self.extra_args = self.varargs.items.len;
            self.protected_prefixes = 0;
        }

        /// Grows the register file and initializes new slots to null.
        pub fn ensureRegisters(self: *Self, allocator: std.mem.Allocator, count: usize) !void {
            if (count > @import("limits.zig").max_values) return error.ResultLimitExceeded;
            if (count <= self.registers.items.len) return;
            const old_len = self.registers.items.len;
            try self.registers.resize(allocator, count);
            @memset(self.registers.items[old_len..], null);
        }

        /// Closes captured cells at and above `base`.
        ///
        /// Each cell is attempted even when another closer fails. The first
        /// error is returned after all reachable capture slots have been
        /// detached from the frame.
        pub fn close(self: *Self, environment: anytype, base: usize) !void {
            var failure: ?anyerror = null;
            if (base >= self.captures.items.len) return;
            for (self.captures.items[base..]) |*slot| {
                if (slot.*) |cell| {
                    cell.close(environment) catch |err| {
                        failure = err;
                    };
                    slot.* = null;
                }
            }
            self.captures.shrinkRetainingCapacity(base);
            if (failure) |err| return err;
        }

        /// Releases frame-owned buffers; the function and captured cells are
        /// borrowed and must be released by the environment/closure owners.
        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.captures.deinit(allocator);
            self.protected_handlers.deinit(allocator);
            self.registers.deinit(allocator);
            self.varargs.deinit(allocator);
        }
    };
}

test "frame reset allocation failure preserves the active invocation for unwinding" {
    const vm = @import("vm.zig");
    const allocator = std.testing.allocator;
    const old_proto: vm.Prototype = .{ .code = &.{}, .constants = &.{}, .parameter_count = 1, .max_stack = 2, .flags = 1, .upvalue_count = 0, .child_count = 0 };
    var new_proto = old_proto;
    new_proto.max_stack = 64;
    const old: vm.Closure = .{ .prototype = &old_proto, .upvalues = &.{} };
    const new: vm.Closure = .{ .prototype = &new_proto, .upvalues = &.{} };
    var frame: Frame(vm.Constant, vm.Closure, vm.Upvalue) = .{ .function = &old };
    defer frame.deinit(allocator);
    try frame.reset(allocator, &old, &.{ .{ .integer = 4 }, .{ .integer = 9 } }, 2, 1);
    frame.pc = 7;
    frame.to_be_closed.set(0);
    frame.loop_ready.set(1);
    const args = [_]vm.Constant{.{ .integer = 33 }} ** 100;
    inline for (std.meta.tags(reset_tripwire.FailPoint)) |point| {
        reset_tripwire.errorAlways(point, error.OutOfMemory);
        defer reset_tripwire.reset();
        try std.testing.expectError(error.OutOfMemory, frame.reset(allocator, &new, &args, 1, null));
        try reset_tripwire.end(.reset);
        try std.testing.expectEqual(&old, frame.function);
        try std.testing.expectEqual(7, frame.pc);
        try std.testing.expect(frame.to_be_closed.isSet(0));
        try std.testing.expect(frame.loop_ready.isSet(1));
        try std.testing.expectEqual(2, frame.registers.items.len);
        try std.testing.expectEqual(4, frame.registers.items[0].?.integer);
        try std.testing.expectEqual(9, frame.varargs.items[0].integer);
    }
    try frame.reset(allocator, &new, &args, 1, null);
    try std.testing.expectEqual(&new, frame.function);
    try std.testing.expect(!frame.to_be_closed.isSet(0));
    try std.testing.expect(frame.loop_ready.count() == 0);
    try std.testing.expectEqualSlices(vm.Constant, args[1..], frame.varargs.items);
}
