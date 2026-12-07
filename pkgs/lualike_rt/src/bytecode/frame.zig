//! Reusable VM frames. Open captures address a frame/index, not a movable slot.
const std = @import("std");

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

pub fn Frame(comptime Value: type, comptime Function: type, comptime Cell: type) type {
    return struct {
        const Self = @This();
        function: *const Function,
        registers: std.ArrayList(?Value) = .empty,
        varargs: std.ArrayList(Value) = .empty,
        captures: std.ArrayList(?*Cell) = .empty,
        loop_ready: [255]bool = [_]bool{false} ** 255,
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
        to_be_closed: [255]bool = [_]bool{false} ** 255,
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

        pub fn reset(self: *Self, allocator: std.mem.Allocator, function: *const Function, args: []const Value, base: usize, count: ?usize) !void {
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
            @memset(&self.loop_ready, false);
            @memset(&self.to_be_closed, false);
            const proto = function.prototype;
            try self.registers.resize(allocator, proto.max_stack);
            @memset(self.registers.items, null);
            for (0..proto.parameter_count) |index|
                self.registers.items[index] = if (index < args.len) args[index] else .nil;
            self.varargs.clearRetainingCapacity();
            if (proto.flags & 3 != 0 and args.len > proto.parameter_count)
                try self.varargs.appendSlice(allocator, args[proto.parameter_count..]);
            self.extra_args = self.varargs.items.len;
            self.protected_prefixes = 0;
        }

        pub fn ensureRegisters(self: *Self, allocator: std.mem.Allocator, count: usize) !void {
            if (count > @import("limits.zig").max_values) return error.ResultLimitExceeded;
            if (count <= self.registers.items.len) return;
            const old_len = self.registers.items.len;
            try self.registers.resize(allocator, count);
            @memset(self.registers.items[old_len..], null);
        }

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

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.captures.deinit(allocator);
            self.protected_handlers.deinit(allocator);
            self.registers.deinit(allocator);
            self.varargs.deinit(allocator);
        }
    };
}
