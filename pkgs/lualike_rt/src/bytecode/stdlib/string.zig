//! String library for the typed bytecode VM. The pattern engine is shared.
const std = @import("std");
const pattern = @import("../../shared/pattern.zig");
const shared = @import("../../shared/base_operations.zig");
pub const max_string_bytes = 16 * 1024 * 1024;

pub fn Library(comptime Core: type) type {
    return struct {
        const Value = Core.Constant;
        const Context = Core.NativeContext;
        fn fail(ctx: *Context, message: []const u8) anyerror {
            ctx.environment.setError(.{ .string = message }) catch |err| return err;
            return error.LuaError;
        }
        fn text(ctx: *Context, args: []const Value, index: usize) ![]const u8 {
            if (index >= args.len or args[index] != .string) return fail(ctx, "string expected");
            return args[index].string;
        }
        fn integer(ctx: *Context, value: Value) !i64 {
            return switch (value) {
                .integer => |n| n,
                .number => |n| shared.integerFromFloat(n),
                .string => |s| shared.integerFromString(s),
                else => fail(ctx, "number expected"),
            };
        }
        fn result(ctx: *Context, value: Value) ![]const Value {
            try ctx.output.append(ctx.environment.allocator, value);
            return ctx.output.items;
        }
        fn add(ctx: *Context, list: *std.ArrayList(u8), bytes: []const u8) !void {
            if (bytes.len > max_string_bytes -| list.items.len) return error.ExecutionMemoryLimit;
            try list.appendSlice(ctx.allocator, bytes);
        }
        fn relative(index: i64, len: usize) i64 {
            return if (index < 0) @as(i64, @intCast(len)) + index + 1 else index;
        }
        pub fn sub(ctx: *Context, args: []const Value) anyerror![]const Value {
            const s = try text(ctx, args, 0);
            if (args.len < 2) return fail(ctx, "number expected");
            const first = @max(1, relative(try integer(ctx, args[1]), s.len));
            const last = @min(@as(i64, @intCast(s.len)), relative(if (args.len > 2) try integer(ctx, args[2]) else -1, s.len));
            const slice = if (first > last) "" else s[@intCast(first - 1)..@intCast(last)];
            return result(ctx, .{ .string = try ctx.allocator.dupe(u8, slice) });
        }
        pub fn rep(ctx: *Context, args: []const Value) anyerror![]const Value {
            const s = try text(ctx, args, 0);
            if (args.len < 2) return fail(ctx, "number expected");
            const count = try integer(ctx, args[1]);
            const separator = if (args.len > 2) try text(ctx, args, 2) else "";
            const n: usize = @intCast(@max(0, count));
            const size = std.math.mul(usize, s.len, n) catch return error.ExecutionMemoryLimit;
            const separators = std.math.mul(usize, separator.len, n -| 1) catch return error.ExecutionMemoryLimit;
            const total = std.math.add(usize, size, separators) catch return error.ExecutionMemoryLimit;
            if (total > max_string_bytes) return error.ExecutionMemoryLimit;
            const output = try ctx.allocator.alloc(u8, total);
            var offset: usize = 0;
            if (total != 0) for (0..n) |i| {
                if (i != 0) {
                    @memcpy(output[offset..][0..separator.len], separator);
                    offset += separator.len;
                }
                @memcpy(output[offset..][0..s.len], s);
                offset += s.len;
            };
            return result(ctx, .{ .string = output });
        }
        pub fn byte(ctx: *Context, args: []const Value) anyerror![]const Value {
            const s = try text(ctx, args, 0);
            const first = if (args.len > 1) try integer(ctx, args[1]) else 1;
            const last = if (args.len > 2) try integer(ctx, args[2]) else first;
            const start = @max(1, relative(first, s.len));
            const end = @min(@as(i64, @intCast(s.len)), relative(last, s.len));
            if (start <= end) for (s[@intCast(start - 1)..@intCast(end)]) |c| {
                try ctx.output.append(ctx.environment.allocator, .{ .integer = c });
            };
            return ctx.output.items;
        }
        pub fn char(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len > max_string_bytes) return error.ExecutionMemoryLimit;
            const output = try ctx.allocator.alloc(u8, args.len);
            for (args, 0..) |arg, i| {
                const c = try integer(ctx, arg);
                if (c < 0 or c > 255) return fail(ctx, "value out of range");
                output[i] = @intCast(c);
            }
            return result(ctx, .{ .string = output });
        }
        pub fn find(ctx: *Context, args: []const Value) anyerror![]const Value {
            const s = try text(ctx, args, 0);
            const p = try text(ctx, args, 1);
            const start = @max(1, relative(if (args.len > 2) try integer(ctx, args[2]) else 1, s.len));
            if (start > s.len + 1) return result(ctx, .nil);
            if (args.len > 3 and Core.truthy(args[3])) {
                const index = std.mem.indexOfPos(u8, s, @intCast(start - 1), p) orelse return result(ctx, .nil);
                try ctx.output.append(ctx.environment.allocator, .{ .integer = @intCast(index + 1) });
                try ctx.output.append(ctx.environment.allocator, .{ .integer = @intCast(index + p.len) });
            } else {
                const match = pattern.strFind(s, p, @intCast(start - 1)) orelse return result(ctx, .nil);
                try ctx.output.append(ctx.environment.allocator, .{ .integer = @intCast(match.start + 1) });
                try ctx.output.append(ctx.environment.allocator, .{ .integer = @intCast(match.end) });
                for (match.captures[0..match.capture_count]) |capture|
                    try ctx.output.append(ctx.environment.allocator, .{ .string = try ctx.allocator.dupe(u8, capture orelse "") });
            }
            return ctx.output.items;
        }
        pub fn format(ctx: *Context, args: []const Value) anyerror![]const Value {
            const fmt = try text(ctx, args, 0);
            var output: std.ArrayList(u8) = .empty;
            defer output.deinit(ctx.allocator);
            var i: usize = 0;
            var argument: usize = 1;
            while (i < fmt.len) {
                if (fmt[i] != '%') {
                    try add(ctx, &output, fmt[i..][0..1]);
                    i += 1;
                    continue;
                }
                i += 1;
                if (i < fmt.len and fmt[i] == '%') {
                    try add(ctx, &output, "%");
                    i += 1;
                    continue;
                }
                var left = false;
                var zero = false;
                while (i < fmt.len and (fmt[i] == '-' or fmt[i] == '0')) : (i += 1) {
                    if (fmt[i] == '-') left = true else zero = true;
                }
                var width: usize = 0;
                while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {
                    width = width * 10 + fmt[i] - '0';
                    if (width > 1024) return fail(ctx, "format width too large");
                }
                var precision: ?usize = null;
                if (i < fmt.len and fmt[i] == '.') {
                    i += 1;
                    precision = 0;
                    while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {
                        precision = precision.? * 10 + fmt[i] - '0';
                        if (precision.? > 1024) return fail(ctx, "format precision too large");
                    }
                }
                if (i == fmt.len or argument >= args.len) return fail(ctx, "invalid format or missing value");
                const spec = fmt[i];
                i += 1;
                const value = args[argument];
                argument += 1;
                var buffer: [2048]u8 = undefined;
                var rendered: []const u8 = switch (spec) {
                    'd', 'i' => try std.fmt.bufPrint(&buffer, "{d}", .{try integer(ctx, value)}),
                    's' => try Core.valueText(&buffer, value),
                    'f' => blk: {
                        const number: f64 = switch (value) {
                            .integer => |n| @floatFromInt(n),
                            .number => |n| n,
                            else => return fail(ctx, "number expected"),
                        };
                        break :blk try std.fmt.float.render(&buffer, number, .{ .mode = .decimal, .precision = precision orelse 6 });
                    },
                    else => return fail(ctx, "unsupported string format option"),
                };
                if (spec == 's') {
                    if (precision) |p| rendered = rendered[0..@min(p, rendered.len)];
                }
                var field: std.ArrayList(u8) = .empty;
                defer field.deinit(ctx.allocator);
                if ((spec == 'd' or spec == 'i') and precision != null) {
                    const negative = rendered.len != 0 and rendered[0] == '-';
                    if (negative) try add(ctx, &field, "-");
                    const digits = rendered[@intFromBool(negative)..];
                    for (0..precision.? -| digits.len) |_| try add(ctx, &field, "0");
                    try add(ctx, &field, digits);
                } else try add(ctx, &field, rendered);
                const padding = width -| field.items.len;
                if (!left) for (0..padding) |_| try add(ctx, &output, if (zero) "0" else " ");
                try add(ctx, &output, field.items);
                if (left) for (0..padding) |_| try add(ctx, &output, " ");
            }
            return result(ctx, .{ .string = try output.toOwnedSlice(ctx.allocator) });
        }
        fn gsub(ctx: *Context, args: []const Value) anyerror![]const Value {
            const source = try text(ctx, args, 0);
            const pat = try text(ctx, args, 1);
            if (args.len < 3) return fail(ctx, "replacement expected");
            const replacement = args[2];
            if (replacement != .string and replacement != .integer and replacement != .number and
                replacement != .table and replacement != .function and replacement != .native)
                return fail(ctx, "string, function, or table expected");
            const limit = if (args.len > 3) @max(0, try integer(ctx, args[3])) else source.len + 1;
            const anchored = pat.len != 0 and pat[0] == '^';
            var output: std.ArrayList(u8) = .empty;
            defer output.deinit(ctx.allocator);
            var search: usize = 0;
            var copied: usize = 0;
            var count: usize = 0;
            var last_end: ?usize = null;
            while (search <= source.len and count < limit) {
                const match = pattern.strFind(source, pat, search) orelse break;
                if (last_end != null and last_end.? == match.end) {
                    search += 1;
                    if (anchored) break;
                    continue;
                }
                try add(ctx, &output, source[copied..match.start]);
                const matched = source[match.start..match.end];
                if (replacement == .string or replacement == .number or replacement == .integer) {
                    var buffer: [64]u8 = undefined;
                    const template = try Core.valueText(&buffer, replacement);
                    var i: usize = 0;
                    while (i < template.len) : (i += 1) {
                        if (template[i] != '%') {
                            try add(ctx, &output, template[i..][0..1]);
                            continue;
                        }
                        i += 1;
                        if (i >= template.len) return fail(ctx, "invalid replacement escape");
                        const c = template[i];
                        if (c == '%') {
                            try add(ctx, &output, "%");
                        } else if (c == '0' or (c == '1' and match.capture_count == 0)) {
                            try add(ctx, &output, matched);
                        } else if (c >= '1' and c <= '9' and c - '1' < match.capture_count) {
                            try add(ctx, &output, match.captures[c - '1'] orelse return error.UnsupportedPositionCapture);
                        } else return fail(ctx, "invalid capture index");
                    }
                } else {
                    var arguments: [pattern.LUA_MAXCAPTURES]Value = undefined;
                    const argc = @max(1, match.capture_count);
                    if (match.capture_count == 0) arguments[0] = .{ .string = matched } else {
                        for (match.captures[0..match.capture_count], 0..) |capture, i|
                            arguments[i] = .{ .string = capture orelse return error.UnsupportedPositionCapture };
                    }
                    const value = if (replacement == .table) replacement.table.get(arguments[0]) else try ctx.callOne(replacement, arguments[0..argc]);
                    if (value == .nil or (value == .boolean and !value.boolean)) {
                        try add(ctx, &output, matched);
                    } else {
                        if (value != .string and value != .integer and value != .number)
                            return fail(ctx, "invalid replacement value");
                        var buffer: [64]u8 = undefined;
                        try add(ctx, &output, try Core.valueText(&buffer, value));
                    }
                }
                count += 1;
                copied = match.end;
                last_end = match.end;
                search = match.end;
                if (anchored) break;
            }
            try add(ctx, &output, source[copied..]);
            try ctx.output.appendSlice(ctx.environment.allocator, &.{
                .{ .string = try output.toOwnedSlice(ctx.allocator) }, .{ .integer = @intCast(count) },
            });
            return ctx.output.items;
        }

        const BinaryFormat = @import("../../shared/binary_format.zig").Format;
        fn packsize(ctx: *Context, args: []const Value) anyerror![]const Value {
            var fmt: BinaryFormat = .{ .bytes = try text(ctx, args, 0) };
            var size: usize = 0;
            while (try fmt.next()) |field| {
                size += field.size;
                if (size > max_string_bytes) return error.ExecutionMemoryLimit;
            }
            return result(ctx, .{ .integer = @intCast(size) });
        }
        fn pack(ctx: *Context, args: []const Value) anyerror![]const Value {
            var fmt: BinaryFormat = .{ .bytes = try text(ctx, args, 0) };
            var output: std.ArrayList(u8) = .empty;
            defer output.deinit(ctx.allocator);
            var argument: usize = 1;
            while (try fmt.next()) |field| {
                var bits: u64 = 0;
                if (field.kind != .padding) {
                    if (argument >= args.len) return fail(ctx, "value expected");
                    const value = args[argument];
                    argument += 1;
                    if (field.kind == .float) {
                        const n: f64 = switch (value) {
                            .integer => |v| @floatFromInt(v),
                            .number => |v| v,
                            else => return fail(ctx, "number expected"),
                        };
                        bits = if (field.size == 4) @as(u32, @bitCast(@as(f32, @floatCast(n)))) else @bitCast(n);
                    } else {
                        const n = try integer(ctx, value);
                        bits = @bitCast(n);
                        if (field.size < 8) {
                            const bit_count: u6 = @intCast(field.size * 8);
                            if (field.kind == .unsigned) {
                                if (bits >= @as(u64, 1) << bit_count) return fail(ctx, "integer overflow");
                            } else {
                                const bound = @as(i64, 1) << (bit_count - 1);
                                if (n < -bound or n >= bound) return fail(ctx, "integer overflow");
                            }
                        }
                    }
                }
                var bytes: [8]u8 = undefined;
                for (0..field.size) |i| {
                    const shift: u6 = @intCast(8 * (if (fmt.endian == .little) i else field.size - 1 - i));
                    bytes[i] = @truncate(bits >> shift);
                }
                try add(ctx, &output, bytes[0..field.size]);
            }
            return result(ctx, .{ .string = try output.toOwnedSlice(ctx.allocator) });
        }
        fn unpack(ctx: *Context, args: []const Value) anyerror![]const Value {
            var fmt: BinaryFormat = .{ .bytes = try text(ctx, args, 0) };
            const bytes = try text(ctx, args, 1);
            const start = relative(if (args.len > 2) try integer(ctx, args[2]) else 1, bytes.len);
            if (start < 1 or start > bytes.len + 1) return fail(ctx, "initial position out of string");
            var offset: usize = @intCast(start - 1);
            while (try fmt.next()) |field| {
                if (field.size > bytes.len - offset) return fail(ctx, "data string too short");
                var bits: u64 = 0;
                for (bytes[offset..][0..field.size], 0..) |b, i| {
                    const shift: u6 = @intCast(8 * (if (fmt.endian == .little) i else field.size - 1 - i));
                    bits |= @as(u64, b) << shift;
                }
                offset += field.size;
                if (field.kind == .padding) continue;
                const value: Value = if (field.kind == .float)
                    .{ .number = if (field.size == 4) @as(f32, @bitCast(@as(u32, @truncate(bits)))) else @as(f64, @bitCast(bits)) }
                else blk: {
                    if (field.kind == .signed and field.size < 8) {
                        const bit_count: u6 = @intCast(field.size * 8);
                        if (bits & (@as(u64, 1) << (bit_count - 1)) != 0)
                            bits |= @as(u64, std.math.maxInt(u64)) << bit_count;
                    }
                    break :blk .{ .integer = @bitCast(bits) };
                };
                try ctx.output.append(ctx.environment.allocator, value);
            }
            return result(ctx, .{ .integer = @intCast(offset + 1) });
        }

        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            inline for (.{ "sub", "rep", "byte", "char", "find", "format", "gsub", "pack", "unpack", "packsize" }) |name|
                try table.set(.{ .string = name }, .{ .native = @field(@This(), name) });
            try env.registerModule("string", table);
            const metatable = try env.newTable();
            try metatable.set(.{ .string = "__index" }, .{ .table = table });
            env.string_metatable = metatable;
        }
    };
}
