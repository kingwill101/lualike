//! Bytecode UTF-8 standard-library bindings.
//!
//! The shared UTF-8 module performs validation and code-point decoding. This
//! adapter converts those results into VM values and reports Lua-compatible
//! argument errors without exposing shared buffers to the caller.
const std = @import("std");
const codec = @import("../../shared/utf8.zig");
const numbers = @import("../../shared/base_operations.zig");

pub fn Library(comptime Core: type) type {
    return struct {
        const Value = Core.Constant;
        const Context = Core.NativeContext;
        fn fail(ctx: *Context, message: []const u8) anyerror {
            ctx.environment.setError(.{ .string = message }) catch |err| return err;
            return error.LuaError;
        }
        fn text(ctx: *Context, args: []const Value) ![]const u8 {
            if (args.len == 0) return fail(ctx, "string expected");
            if (args[0] == .string) return args[0].string;
            if (args[0] != .integer and args[0] != .number) return fail(ctx, "string expected");
            var buffer: [64]u8 = undefined;
            return ctx.allocator.dupe(u8, try Core.valueText(&buffer, args[0]));
        }
        fn integer(ctx: *Context, value: Value) !i64 {
            return switch (value) {
                .integer => |n| n,
                .number => |n| numbers.integerFromFloat(n),
                .string => |s| numbers.integerFromString(s),
                else => fail(ctx, "number expected"),
            };
        }
        fn optional(ctx: *Context, args: []const Value, index: usize, default: i64) !i64 {
            return if (index >= args.len or args[index] == .nil) default else integer(ctx, args[index]);
        }
        fn relative(index: i64, length: usize) i64 {
            return if (index >= 0) index else @max(0, @as(i64, @intCast(length)) + index + 1);
        }
        fn one(ctx: *Context, value: Value) ![]const Value {
            try ctx.output.append(ctx.environment.heap(), value);
            return ctx.output.items;
        }
        fn char(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len > Core.max_chunk_bytes / 6) return error.ExecutionMemoryLimit;
            var output: std.ArrayList(u8) = .empty;
            defer output.deinit(ctx.allocator);
            for (args) |arg| {
                const cp = try integer(ctx, arg);
                if (cp < 0 or cp > 0x7fffffff) return fail(ctx, "value out of range");
                var buffer: [6]u8 = undefined;
                try output.appendSlice(ctx.allocator, try codec.encode(@intCast(cp), &buffer));
            }
            return one(ctx, .{ .string = try output.toOwnedSlice(ctx.allocator) });
        }
        fn len(ctx: *Context, args: []const Value) anyerror![]const Value {
            const s = try text(ctx, args);
            const first = relative(try optional(ctx, args, 1, 1), s.len);
            const last = relative(try optional(ctx, args, 2, -1), s.len);
            if (first < 1 or first > s.len + 1 or last > s.len)
                return fail(ctx, "position out of bounds");
            const lax = args.len > 3 and Core.truthy(args[3]);
            var pos: usize = @intCast(first - 1);
            var count: i64 = 0;
            while (pos < last) {
                const decoded = codec.decode(s, pos, lax) catch {
                    try ctx.output.appendSlice(ctx.environment.heap(), &.{ .nil, .{ .integer = @intCast(pos + 1) } });
                    return ctx.output.items;
                };
                pos += decoded.length;
                count += 1;
            }
            return one(ctx, .{ .integer = count });
        }
        fn codepoint(ctx: *Context, args: []const Value) anyerror![]const Value {
            const s = try text(ctx, args);
            const initial = try optional(ctx, args, 1, 1);
            const first = relative(initial, s.len);
            const last = relative(try optional(ctx, args, 2, initial), s.len);
            if (first < 1 or last > s.len) return fail(ctx, "position out of bounds");
            if (first > last) return ctx.output.items;
            const lax = args.len > 3 and Core.truthy(args[3]);
            var pos: usize = @intCast(first - 1);
            while (pos < last) {
                const decoded = codec.decode(s, pos, lax) catch return fail(ctx, "invalid UTF-8 code");
                if (ctx.output.items.len >= Core.max_values) return error.ResultLimitExceeded;
                try ctx.output.append(ctx.environment.heap(), .{ .integer = decoded.codepoint });
                pos += decoded.length;
            }
            return ctx.output.items;
        }
        fn range(ctx: *Context, s: []const u8, start: usize) ![]const Value {
            var end = start;
            if (end < s.len) {
                end += 1;
                if (s[start] >= 0x80) {
                    while (end < s.len and codec.continuation(s[end])) end += 1;
                }
            } else end += 1;
            try ctx.output.appendSlice(ctx.environment.heap(), &.{
                .{ .integer = @intCast(start + 1) }, .{ .integer = @intCast(end) },
            });
            return ctx.output.items;
        }
        fn offset(ctx: *Context, args: []const Value) anyerror![]const Value {
            const s = try text(ctx, args);
            if (args.len < 2) return fail(ctx, "number expected");
            var count = try integer(ctx, args[1]);
            const initial = relative(try optional(ctx, args, 2, if (count < 0) @intCast(s.len + 1) else 1), s.len);
            if (initial < 1 or initial > s.len + 1) return fail(ctx, "position out of bounds");
            var pos: usize = @intCast(initial - 1);
            if (count == 0) {
                while (pos > 0 and pos < s.len and codec.continuation(s[pos])) pos -= 1;
                if (pos < s.len and codec.continuation(s[pos]))
                    return fail(ctx, "initial position is a continuation byte");
                return range(ctx, s, pos);
            }
            if (pos < s.len and codec.continuation(s[pos]))
                return fail(ctx, "initial position is a continuation byte");
            if (count > 0) {
                count -= 1;
                while (count > 0 and pos < s.len) {
                    pos += 1;
                    while (pos < s.len and codec.continuation(s[pos])) pos += 1;
                    count -= 1;
                }
            } else {
                while (count < 0 and pos > 0) {
                    pos -= 1;
                    while (pos > 0 and codec.continuation(s[pos])) pos -= 1;
                    count += 1;
                }
                if (pos < s.len and codec.continuation(s[pos]))
                    return fail(ctx, "initial position is a continuation byte");
            }
            return if (count == 0) range(ctx, s, pos) else one(ctx, .nil);
        }
        fn iterate(comptime lax: bool, ctx: *Context, args: []const Value) ![]const Value {
            const s = try text(ctx, args);
            if (args.len < 2) return fail(ctx, "number expected");
            const previous = try integer(ctx, args[1]);
            if (previous < 0 or previous >= s.len) return &.{};
            var pos: usize = @intCast(previous);
            while (pos < s.len and codec.continuation(s[pos])) pos += 1;
            if (pos == s.len) return &.{};
            const decoded = codec.decode(s, pos, lax) catch return fail(ctx, "invalid UTF-8 code");
            const end = pos + decoded.length;
            if (end < s.len and codec.continuation(s[end])) return fail(ctx, "invalid UTF-8 code");
            try ctx.output.appendSlice(ctx.environment.heap(), &.{
                .{ .integer = @intCast(pos + 1) }, .{ .integer = decoded.codepoint },
            });
            return ctx.output.items;
        }
        fn strictIterator(ctx: *Context, args: []const Value) anyerror![]const Value {
            return iterate(false, ctx, args);
        }
        fn laxIterator(ctx: *Context, args: []const Value) anyerror![]const Value {
            return iterate(true, ctx, args);
        }
        fn codes(ctx: *Context, args: []const Value) anyerror![]const Value {
            const s = try text(ctx, args);
            if (s.len != 0 and codec.continuation(s[0])) return fail(ctx, "invalid UTF-8 code");
            const lax = args.len > 1 and Core.truthy(args[1]);
            try ctx.output.appendSlice(ctx.environment.heap(), &.{
                .{ .native = if (lax) laxIterator else strictIterator }, .{ .string = s }, .{ .integer = 0 },
            });
            return ctx.output.items;
        }
        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            inline for (.{ "char", "len", "codepoint", "offset", "codes" }) |name|
                try table.set(.{ .string = name }, .{ .native = @field(@This(), name) });
            try table.set(.{ .string = "charpattern" }, .{ .string = "[\x00-\x7f\xc2-\xfd][\x80-\xbf]*" });
            try env.registerModule("utf8", table);
        }
    };
}
