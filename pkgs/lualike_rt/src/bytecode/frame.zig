//! Reusable VM frames. Open captures address a frame/index, not a movable slot.
const std = @import("std");

pub fn Frame(comptime Value: type, comptime Function: type, comptime Cell: type) type {
    return struct {
        const Self = @This();
        function: *const Function,
        registers: std.ArrayList(?Value) = .empty,
        varargs: std.ArrayList(Value) = .empty,
        captures: [255]?*Cell = [_]?*Cell{null} ** 255,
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
        // Escaping open cells keep the suspended execution that owns them alive.
        owner: ?@FieldType(Value, "thread") = null,
        to_be_closed: [255]bool = [_]bool{false} ** 255,

        pub fn reset(self: *Self, allocator: std.mem.Allocator, function: *const Function, args: []const Value, base: usize, count: ?usize) !void {
            self.function = function;
            self.pc = 0;
            self.open_top = null;
            self.return_base = base;
            self.return_count = count;
            self.call_pc = null;
            @memset(&self.captures, null);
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
            for (self.captures[base..]) |*slot| {
                if (slot.*) |cell| {
                    cell.close(environment) catch |err| {
                        failure = err;
                    };
                    slot.* = null;
                }
            }
            if (failure) |err| return err;
        }

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.registers.deinit(allocator);
            self.varargs.deinit(allocator);
        }
    };
}
