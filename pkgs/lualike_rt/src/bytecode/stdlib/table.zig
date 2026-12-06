//! Native sequence operations, using VM index/length dispatch where Lua does.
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

        fn integer(ctx: *Context, args: []const Value, i: usize, default: i64) !i64 {
            if (i >= args.len or args[i] == .nil) return default;
            return switch (args[i]) {
                .integer => |n| n,
                .number => |n| numbers.integerFromFloat(n),
                .string => |s| numbers.integerFromString(s),
                else => fail(ctx, "number expected"),
            };
        }

        fn length(ctx: *Context, receiver: Value) !i64 {
            if (receiver != .table) return fail(ctx, "table expected");
            const value = try ctx.length(receiver);
            return switch (value) {
                .integer => |n| n,
                .number => |n| numbers.integerFromFloat(n) catch return fail(ctx, "object length is not an integer"),
                .string => |s| numbers.integerFromString(s) catch return fail(ctx, "object length is not an integer"),
                else => fail(ctx, "object length is not an integer"),
            };
        }

        fn unpack(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0) return fail(ctx, "table expected");
            const first = try integer(ctx, args, 1, 1);
            if (args[0] != .table) return fail(ctx, "table expected");
            const last = if (args.len > 2 and args[2] != .nil)
                try integer(ctx, args, 2, 0)
            else
                try length(ctx, args[0]);
            const count = @as(i128, last) - first + 1;
            if (count > Core.max_values) return fail(ctx, "too many results");
            if (count > 0) for (0..@intCast(count)) |i| {
                try ctx.charge(1);
                const value = try ctx.getIndex(args[0], .{ .integer = first + @as(i64, @intCast(i)) });
                try ctx.output.append(ctx.environment.heap(), value);
            };
            return ctx.output.items;
        }

        fn concat(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0) return fail(ctx, "table expected");
            const size = try length(ctx, args[0]);
            var separator_buffer: [64]u8 = undefined;
            const separator: []const u8 = if (args.len <= 1 or args[1] == .nil) "" else switch (args[1]) {
                .string, .number, .integer => try Core.valueText(&separator_buffer, args[1]),
                else => return fail(ctx, "string expected"),
            };
            const first = try integer(ctx, args, 2, 1);
            const last = try integer(ctx, args, 3, size);
            const count = @as(i128, last) - first + 1;
            if (count > Core.max_chunk_bytes) return error.ExecutionMemoryLimit;
            var output: std.ArrayList(u8) = .empty;
            defer output.deinit(ctx.allocator);
            if (count > 0) for (0..@intCast(count)) |i| {
                try ctx.charge(1);
                if (i != 0) {
                    if (separator.len > Core.max_chunk_bytes - output.items.len) return error.ExecutionMemoryLimit;
                    try output.appendSlice(ctx.allocator, separator);
                }
                const value = try ctx.getIndex(args[0], .{ .integer = first + @as(i64, @intCast(i)) });
                if (value != .string and value != .number and value != .integer) {
                    var message: [128]u8 = undefined;
                    return fail(ctx, try std.fmt.bufPrint(&message, "invalid value at index {d} in table for concat", .{first + @as(i64, @intCast(i))}));
                }
                var buffer: [64]u8 = undefined;
                const text = try Core.valueText(&buffer, value);
                if (text.len > Core.max_chunk_bytes - output.items.len) return error.ExecutionMemoryLimit;
                try output.appendSlice(ctx.allocator, text);
            };
            try ctx.output.append(ctx.environment.heap(), .{ .string = try output.toOwnedSlice(ctx.allocator) });
            return ctx.output.items;
        }

        fn remove(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0) return fail(ctx, "table expected");
            const size = try length(ctx, args[0]);
            var position = try integer(ctx, args, 1, size);
            if (position != size and @as(u64, @bitCast(position)) -% 1 > @as(u64, @bitCast(size)))
                return fail(ctx, "position out of bounds");
            const value = try ctx.getIndex(args[0], .{ .integer = position });
            const roots = try ctx.root(&.{value});
            defer roots.deinit();
            while (position < size) : (position += 1) {
                try ctx.charge(1);
                const next = try ctx.getIndex(args[0], .{ .integer = position + 1 });
                try ctx.setIndex(args[0], .{ .integer = position }, next);
            }
            try ctx.setIndex(args[0], .{ .integer = position }, .nil);
            try ctx.output.append(ctx.environment.heap(), value);
            return ctx.output.items;
        }

        fn insert(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0) return fail(ctx, "table expected");
            const size = try length(ctx, args[0]);
            if (args.len < 2 or args.len > 3) return fail(ctx, "wrong number of arguments");
            if (args.len == 3 and args[1] == .nil) return fail(ctx, "number expected");
            const limit = size +% 1;
            const position = if (args.len == 2) limit else try integer(ctx, args, 1, 0);
            const item = args[if (args.len == 2) 1 else 2];
            if (args.len == 3 and @as(u64, @bitCast(position)) -% 1 >= @as(u64, @bitCast(limit)))
                return fail(ctx, "position out of bounds");
            var i = limit;
            while (i > position) : (i -= 1) {
                try ctx.charge(1);
                const value = try ctx.getIndex(args[0], .{ .integer = i - 1 });
                try ctx.setIndex(args[0], .{ .integer = i }, value);
            }
            try ctx.setIndex(args[0], .{ .integer = position }, item);
            return ctx.output.items;
        }

        fn move(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len < 4) return fail(ctx, "wrong number of arguments");
            for (args[1..4]) |arg| if (arg == .nil) return fail(ctx, "number expected");
            const from = try integer(ctx, args, 1, 0);
            const end = try integer(ctx, args, 2, 0);
            const to = try integer(ctx, args, 3, 0);
            const dest = if (args.len >= 5 and args[4] != .nil) args[4] else args[0];
            if (args[0] != .table or dest != .table) return fail(ctx, "table expected");
            const count = @as(i128, end) - from + 1;
            if (count <= 0) {
                try ctx.output.append(ctx.environment.heap(), dest);
                return ctx.output.items;
            }
            if (count > std.math.maxInt(i64)) return fail(ctx, "too many elements to move");
            const final_index = @as(i128, to) + count - 1;
            if (final_index > std.math.maxInt(i64) or final_index < std.math.minInt(i64) or
                @as(i128, from) + count - 1 > std.math.maxInt(i64) or
                @as(i128, from) + count - 1 < std.math.minInt(i64))
                return fail(ctx, "integer overflow (wrap around)");
            const n: i64 = @intCast(count);
            const overlapping = to > from and to <= end;
            const backwards = overlapping and
                (args.len < 5 or args[4] == .nil or try ctx.equal(args[0], dest));
            var offset: i64 = 0;
            while (offset < n) : (offset += 1) {
                try ctx.charge(1);
                const index_offset = if (backwards) n - offset - 1 else offset;
                const source_index = @as(i128, from) + index_offset;
                const dest_index = @as(i128, to) + index_offset;
                const value = try ctx.getIndex(args[0], .{ .integer = @intCast(source_index) });
                try ctx.setIndex(dest, .{ .integer = @intCast(dest_index) }, value);
            }
            try ctx.output.append(ctx.environment.heap(), dest);
            return ctx.output.items;
        }

        fn pack(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len > Core.max_values) return error.ResultLimitExceeded;
            const table = try ctx.environment.newTable();
            try table.set(.{ .string = "n" }, .{ .integer = @intCast(args.len) });
            for (args, 0..) |value, i| try table.set(.{ .integer = @intCast(i + 1) }, value);
            try ctx.output.append(ctx.environment.heap(), .{ .table = table });
            return ctx.output.items;
        }

        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            try table.set(.{ .string = "unpack" }, .{ .native = unpack });
            try table.set(.{ .string = "concat" }, .{ .native = concat });
            try table.set(.{ .string = "remove" }, .{ .native = remove });
            try table.set(.{ .string = "insert" }, .{ .native = insert });
            try table.set(.{ .string = "move" }, .{ .native = move });
            try table.set(.{ .string = "pack" }, .{ .native = pack });
            try table.set(.{ .string = "create" }, .{ .native = @import("table_sort.zig").Library(Core).create });
            try table.set(.{ .string = "sort" }, .{ .native = @import("table_sort.zig").Library(Core).sort });
            try env.registerModule("table", table);
        }
    };
}
