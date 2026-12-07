//! Native host-function registration and callback value conversion.
//!
//! This module is the boundary between bytecode function calls and embedder
//! callbacks. It translates VM constants into the callback ABI and translates
//! the callback result back into a VM value. Scalars may be copied; tables,
//! functions, userdata, and threads require explicit session-owned handles.
//!
//! Callback arguments and returned buffers are borrowed according to the ABI
//! contract. A callback must not retain a pointer after returning unless the
//! value has first been copied or registered as a handle.
const std = @import("std");
const vm = @import("vm.zig");
const opcodes = @import("opcodes.zig");
const wire = @import("../testing/tripwire.zig").module(enum { bind_function }, error{OutOfMemory});

/// A stateful iterator uses an ordinary bytecode closure and one captured value.
pub fn statefulIterator(ctx: *vm.NativeContext, comptime next: vm.NativeFunction, state: vm.Constant) !vm.Constant {
    return boundNative(ctx.environment, next, state, false);
}

/// Wrap a native function with a captured first argument. Host callbacks also
/// receive the original Lua arguments after that capture.
pub fn boundNative(env: *vm.Environment, comptime next: vm.NativeFunction, state: vm.Constant, comptime forward_args: bool) !vm.Constant {
    const Definition = struct {
        const code = if (forward_args) [_]u32{ opcodes.vararg_prep, opcodes.load_k, opcodes.get_upvalue | (1 << 7), opcodes.vararg | (2 << 7), opcodes.call, opcodes.@"return" } else [_]u32{
            opcodes.vararg_prep,
            opcodes.load_k,
            opcodes.get_upvalue | (1 << 7),
            opcodes.call | (2 << 16),
            opcodes.@"return",
        };
        const constants = [_]vm.Constant{.{ .native = next }};
        const descriptors = [_]vm.UpvalueDescriptor{.{ .in_stack = false, .index = 0, .kind = 0 }};
        const names = [_]?[]const u8{""};
        const prototype: vm.Prototype = .{
            .code = @constCast(&code),
            .constants = @constCast(&constants),
            .max_stack = if (forward_args) 3 else 2,
            .parameter_count = 0,
            .flags = 1,
            .upvalue_count = 1,
            .child_count = 0,
            .upvalues = @constCast(&descriptors),
            .upvalue_names = @constCast(&names),
        };
    };
    const cell = try env.newCell();
    // No user callbacks run during binding, so this is still the newest cell.
    errdefer {
        std.debug.assert(env.cells.items[env.cells.items.len - 1] == cell);
        _ = env.cells.pop();
        env.freeCapture(cell.closed);
        env.heap().destroy(cell);
        env.closure_budget += @sizeOf(vm.Upvalue);
    }
    cell.closed = try env.ownCapture(state);
    try wire.check(.bind_function);
    const closure = try env.newFunction(&Definition.prototype);
    closure.upvalues[0] = cell;
    return .{ .function = closure };
}

test "binding releases a failed capture and forwards arguments only when requested" {
    const Callback = struct {
        fn count(ctx: *vm.NativeContext, args: []const vm.Constant) anyerror![]const vm.Constant {
            try std.testing.expectEqualStrings("state", args[0].string);
            if (args.len > 1) try std.testing.expectEqual(42, args[1].integer);
            try ctx.output.append(ctx.environment.heap(), .{ .integer = @intCast(args.len) });
            return ctx.output.items;
        }
    };
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const state: vm.Constant = .{ .string = "state" };
    const budget = env.closure_budget;
    defer wire.reset();
    wire.errorAlways(.bind_function, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, boundNative(&env, Callback.count, state, true));
    try wire.end(.reset);
    try std.testing.expectEqual(0, env.cells.items.len);
    try std.testing.expectEqual(0, env.functions.items.len);
    try std.testing.expectEqual(budget, env.closure_budget);
    inline for (.{ false, true }) |forward| {
        const closure = try boundNative(&env, Callback.count, state, forward);
        const result = try vm.callValue(std.testing.allocator, &env, closure, &.{.{ .integer = 42 }});
        try std.testing.expectEqual(@as(i64, if (forward) 2 else 1), result.integer);
    }
}
