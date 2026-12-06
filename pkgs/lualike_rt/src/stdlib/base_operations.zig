//! Representation-independent base-library semantics, shared by both engines.
const std = @import("std");
const parser = @import("../parser.zig");

pub fn integerFromFloat(number: f64) error{NotInteger}!i64 {
    if (!(number >= -0x1p63 and number < 0x1p63) or @trunc(number) != number)
        return error.NotInteger;
    return @intFromFloat(number);
}

pub fn integerFromString(bytes: []const u8) error{ ExpectedNumber, NotInteger }!i64 {
    const text = std.mem.trim(u8, bytes, " \t\n\r\x0b\x0c");
    if (text.len == 0) return error.ExpectedNumber;
    const negative = text[0] == '-';
    const unsigned = if (negative or text[0] == '+') text[1..] else text;
    if (unsigned.len == 0) return error.ExpectedNumber;
    // Reuse the native lexer instead of accepting Zig-only numeral spellings.
    var lexer = parser.Lexer.init(unsigned);
    const token = lexer.next() catch return error.ExpectedNumber;
    if ((token.kind != .number and token.kind != .integer) or token.start != 0 or token.end != unsigned.len)
        return error.ExpectedNumber;
    const hexadecimal = unsigned.len > 2 and unsigned[0] == '0' and
        (unsigned[1] == 'x' or unsigned[1] == 'X');
    if (hexadecimal and std.mem.indexOfAny(u8, unsigned, ".pP") == null) {
        var value: u64 = 0;
        for (unsigned[2..]) |byte|
            value = value *% 16 +% (std.fmt.charToDigit(byte, 16) catch return error.ExpectedNumber);
        return @bitCast(if (negative) 0 -% value else value);
    }
    if (!hexadecimal) {
        if (std.fmt.parseInt(i64, text, 10)) |value| return value else |_| {}
    }
    const number = parser.parseLuaFloat(unsigned) catch return error.ExpectedNumber;
    return integerFromFloat(if (negative) -number else number);
}

pub fn Operations(comptime Adapter: type) type {
    return struct {
        const Value = Adapter.ValueType;
        const Context = Adapter.Context;

        pub fn assertValues(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0)
                return Adapter.fail(ctx, null, "bad argument #1 to 'assert' (value expected)");
            if (!Adapter.truthy(args[0]))
                return Adapter.fail(ctx, if (args.len > 1) args[1] else null, "assertion failed!");
            return args;
        }

        pub fn typeValues(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0)
                return Adapter.fail(ctx, null, "bad argument #1 to 'type' (value expected)");
            return Adapter.one(ctx, Adapter.string(ctx, Adapter.typeName(args[0])));
        }

        pub fn selectValues(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0)
                return Adapter.fail(ctx, null, "bad argument #1 to 'select' (value expected)");
            const count = args.len - 1;
            if (Adapter.text(args[0])) |text| {
                if (text.len != 0 and text[0] == '#')
                    return Adapter.one(ctx, Adapter.integerResult(ctx, @intCast(count)));
            }
            const index = Adapter.integer(args[0]) catch |err| {
                return Adapter.fail(ctx, null, if (err == error.NotInteger)
                    "bad argument #1 to 'select' (number has no integer representation)"
                else
                    "bad argument #1 to 'select' (number expected)");
            };
            const first = if (index < 0) @as(i64, @intCast(count)) + index + 1 else index;
            if (first < 1)
                return Adapter.fail(ctx, null, "bad argument #1 to 'select' (index out of range)");
            if (first > count) return &.{};
            return args[@intCast(first)..];
        }
    };
}

test "integer argument conversion follows Lua numeral and range rules" {
    try std.testing.expectEqual(@as(i64, 2), try integerFromString(" 2e0 "));
    try std.testing.expectEqual(@as(i64, -1), try integerFromString("0xffffffffffffffff"));
    try std.testing.expectEqual(std.math.maxInt(i64), try integerFromString("9223372036854775807"));
    try std.testing.expectEqual(std.math.minInt(i64), try integerFromString("-9223372036854775808"));
    try std.testing.expectError(error.NotInteger, integerFromFloat(1.5));
    try std.testing.expectError(error.NotInteger, integerFromFloat(std.math.inf(f64)));
    try std.testing.expectError(error.NotInteger, integerFromString("9223372036854775808"));
    try std.testing.expectError(error.ExpectedNumber, integerFromString("0b10"));
    try std.testing.expectError(error.ExpectedNumber, integerFromString("nan"));
}
