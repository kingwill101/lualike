//! Typed raw table sequence operations; metamethod-aware access is separate.
const std = @import("std");
const numbers = @import("../../shared/base_operations.zig");
pub fn Library(comptime Core: type) type {
    return struct {
        const Value = Core.Constant;
        const Context = Core.NativeContext;
        fn fail(ctx: *Context, message: []const u8) anyerror {
            ctx.environment.setError(.{ .string = message }) catch |err| return err;
            return error.LuaError;
        }
        fn index(ctx: *Context, args: []const Value, i: usize, default: i64) !i64 {
            if (i >= args.len or args[i] == .nil) return default;
            return switch (args[i]) {
                .integer => |n| n,
                .number => |n| numbers.integerFromFloat(n),
                .string => |s| numbers.integerFromString(s),
                else => fail(ctx, "number expected"),
            };
        }
        fn unpack(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0 or args[0] != .table) return fail(ctx, "table expected");
            const table = args[0].table;
            const first = try index(ctx, args, 1, 1);
            const last = try index(ctx, args, 2, table.length());
            const count = @as(i128, last) - first + 1;
            if (count > Core.max_values) return error.ResultLimitExceeded;
            if (count > 0) for (0..@intCast(count)) |i| {
                const value = table.get(.{ .integer = first + @as(i64, @intCast(i)) });
                const owned = if (value == .string) Value{ .string = try ctx.allocator.dupe(u8, value.string) } else value;
                try ctx.output.append(ctx.environment.heap(), owned);
            };
            return ctx.output.items;
        }
        fn concat(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0 or args[0] != .table) return fail(ctx, "table expected");
            const table = args[0].table;
            var separator_buffer: [64]u8 = undefined;
            const separator: []const u8 = if (args.len <= 1 or args[1] == .nil) "" else switch (args[1]) {
                .string, .number, .integer => try Core.valueText(&separator_buffer, args[1]),
                else => return fail(ctx, "string expected"),
            };
            const first = try index(ctx, args, 2, 1);
            const last = try index(ctx, args, 3, table.length());
            const count = @as(i128, last) - first + 1;
            if (count > Core.max_chunk_bytes) return error.ExecutionMemoryLimit;
            var output: std.ArrayList(u8) = .empty;
            defer output.deinit(ctx.allocator);
            if (count > 0) for (0..@intCast(count)) |i| {
                if (i != 0) {
                    if (separator.len > Core.max_chunk_bytes - output.items.len) return error.ExecutionMemoryLimit;
                    try output.appendSlice(ctx.allocator, separator);
                }
                const value = table.get(.{ .integer = first + @as(i64, @intCast(i)) });
                if (value != .string and value != .number and value != .integer) return fail(ctx, "invalid value in table for concat");
                var buffer: [64]u8 = undefined;
                const bytes = try Core.valueText(&buffer, value);
                if (bytes.len > Core.max_chunk_bytes - output.items.len) return error.ExecutionMemoryLimit;
                try output.appendSlice(ctx.allocator, bytes);
            };
            try ctx.output.append(ctx.environment.heap(), .{ .string = try output.toOwnedSlice(ctx.allocator) });
            return ctx.output.items;
        }
        fn remove(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0 or args[0] != .table) return fail(ctx, "table expected");
            const table = args[0].table;
            const size = table.length();
            var position = try index(ctx, args, 1, size);
            if (position != size and (position < 1 or @as(i128, position) > @as(i128, size) + 1))
                return fail(ctx, "position out of bounds");
            const value = table.get(.{ .integer = position });
            const owned = if (value == .string) Value{ .string = try ctx.allocator.dupe(u8, value.string) } else value;
            while (position < size) : (position += 1)
                try table.set(.{ .integer = position }, table.get(.{ .integer = position + 1 }));
            try table.set(.{ .integer = position }, .nil);
            try ctx.output.append(ctx.environment.heap(), owned);
            return ctx.output.items;
        }
        fn pack(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len > Core.max_values) return error.ResultLimitExceeded;
            const table = try ctx.environment.newTable();
            try table.set(.{ .string = "n" }, .{ .integer = @intCast(args.len) });
            for (args, 0..) |value, i|
                try table.set(.{ .integer = @intCast(i + 1) }, value);
            try ctx.output.append(ctx.environment.heap(), .{ .table = table });
            return ctx.output.items;
        }
        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            try table.set(.{ .string = "unpack" }, .{ .native = unpack });
            try table.set(.{ .string = "concat" }, .{ .native = concat });
            try table.set(.{ .string = "remove" }, .{ .native = remove });
            try table.set(.{ .string = "pack" }, .{ .native = pack });
            try env.registerModule("table", table);
        }
    };
}
