//! Primitive Lua value conversions, comparisons and arithmetic.
const std = @import("std");
const Constant = @import("vm.zig").Constant;
const opcodes = @import("opcodes.zig");

fn power(left: f64, right: f64) f64 {
    const result = std.math.pow(f64, left, right);
    if (std.math.isNan(result) or !std.math.isFinite(left) or !std.math.isFinite(right) or left == 0)
        return result;

    // Zig's portable implementation can preserve a very large finite
    // intermediate where Lua/libm has already overflowed. Detect that
    // boundary without calling a platform math library.
    const logarithm = @log(@abs(left)) * right;
    if (logarithm <= @log(std.math.floatMax(f64))) return result;
    const negative = left < 0 and @trunc(right) == right and
        @mod(@abs(right), 2) == 1;
    return if (negative) -std.math.inf(f64) else std.math.inf(f64);
}

pub fn bitwiseInteger(value: Constant) !i64 {
    return switch (value) {
        .integer => |n| n,
        .number => |n| try @import("../shared/base_operations.zig").integerFromFloat(n),
        else => error.BitwiseTypeError,
    };
}

pub fn bitwise(op: u32, left: i64, right: i64) i64 {
    return switch (op) {
        opcodes.band, opcodes.band_k => left & right,
        opcodes.bor, opcodes.bor_k => left | right,
        opcodes.bxor, opcodes.bxor_k => left ^ right,
        opcodes.shl, opcodes.shr => blk: {
            // Reverse negative counts; never negate MININT. Right shifts are logical.
            if (right <= -64 or right >= 64) break :blk 0;
            const amount: u6 = @intCast(@abs(right));
            const bits: u64 = @bitCast(left);
            break :blk @bitCast(if ((op == opcodes.shl) != (right < 0)) bits << amount else bits >> amount);
        },
        else => unreachable,
    };
}

/// Default spelling shared by printing and numeric concatenation. Metamethod
/// dispatch belongs to the VM, not this representation-only conversion.
pub fn valueText(buffer: []u8, value: Constant) ![]const u8 {
    return switch (value) {
        .nil => "nil",
        .boolean => |v| if (v) "true" else "false",
        .string => |s| s,
        .integer => |n| std.fmt.bufPrint(buffer, "{d}", .{n}),
        .number => |n| @import("../shared/base_operations.zig").floatText(buffer, n),
        .table => |p| std.fmt.bufPrint(buffer, "table: 0x{x}", .{@intFromPtr(p)}),
        .function => |p| std.fmt.bufPrint(buffer, "function: 0x{x}", .{@intFromPtr(p)}),
        .native => |p| std.fmt.bufPrint(buffer, "function: 0x{x}", .{@intFromPtr(p)}),
        .thread => |p| std.fmt.bufPrint(buffer, "thread: 0x{x}", .{@intFromPtr(p)}),
        .userdata => |p| std.fmt.bufPrint(buffer, "file: 0x{x}", .{@intFromPtr(p)}),
        .light_userdata => |p| std.fmt.bufPrint(buffer, "userdata: 0x{x}", .{p}),
    };
}

pub fn concatenate(allocator: std.mem.Allocator, registers: []const ?Constant, budget: *usize) !Constant {
    if (registers.len == 1) return registers[0] orelse error.UninitializedRegister;
    if (registers.len == 2) return concatenateSized(2, allocator, registers, budget);
    return concatenateSized(255, allocator, registers, budget);
}

fn concatenateSized(comptime capacity: usize, allocator: std.mem.Allocator, registers: []const ?Constant, budget: *usize) !Constant {
    var buffers: [capacity][64]u8 = undefined;
    var strings: [capacity][]const u8 = undefined;
    var total: usize = 0;
    for (registers, 0..) |slot, index| {
        const value = slot orelse return error.UninitializedRegister;
        const bytes = switch (value) {
            .string, .integer, .number => try valueText(&buffers[index], value),
            else => return error.ConcatTypeError,
        };
        if (bytes.len > budget.* - total) return error.ExecutionMemoryLimit;
        total += bytes.len;
        strings[index] = bytes;
    }
    const joined = try allocator.alloc(u8, total);
    budget.* -= total;
    var offset: usize = 0;
    for (strings[0..registers.len]) |bytes| {
        @memcpy(joined[offset..][0..bytes.len], bytes);
        offset += bytes.len;
    }
    return .{ .string = joined };
}

pub fn truthy(value: Constant) bool {
    return switch (value) {
        .nil => false,
        .boolean => |b| b,
        else => true,
    };
}

fn integerFloatOrder(integer: i64, number: f64) ?std.math.Order {
    if (std.math.isNan(number)) return null;
    if (number >= 0x1p63) return .lt;
    if (number < -0x1p63) return .gt;
    const truncated: i64 = @intFromFloat(number);
    const order = std.math.order(integer, truncated);
    if (order != .eq) return order;
    return if (number > @trunc(number)) .lt else if (number < @trunc(number)) .gt else .eq;
}

pub fn numericOrder(left: Constant, right: Constant) !?std.math.Order {
    if ((left != .integer and left != .number) or (right != .integer and right != .number))
        return error.ComparisonTypeError;
    if (left == .integer and right == .integer) return std.math.order(left.integer, right.integer);
    if (left == .integer and right == .number) return integerFloatOrder(left.integer, right.number);
    if (left == .number and right == .integer) {
        const order = integerFloatOrder(right.integer, left.number) orelse return null;
        return switch (order) {
            .lt => .gt,
            .eq => .eq,
            .gt => .lt,
        };
    }
    const l = try numericFloat(left);
    const r = try numericFloat(right);
    if (std.math.isNan(l) or std.math.isNan(r)) return null;
    return std.math.order(l, r);
}

pub fn comparison(op: u32, left: Constant, right: Constant) !bool {
    const is_equal = op == opcodes.eq or op == opcodes.eq_i or op == opcodes.eq_k;
    if (is_equal) {
        if ((left == .integer or left == .number) and (right == .integer or right == .number))
            return (try numericOrder(left, right)) == .eq;
        if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
        return switch (left) {
            .nil => true,
            .boolean => |b| b == right.boolean,
            .string => |s| std.mem.eql(u8, s, right.string),
            .table => |t| t == right.table,
            .function => |f| f == right.function,
            .userdata => |p| p == right.userdata,
            .native => |f| f == right.native,
            .thread => |thread| thread == right.thread,
            .light_userdata => |p| p == right.light_userdata,
            else => false,
        };
    }
    // Byte ordering matches the default C locale; locale-aware string collation
    // and metamethod comparison are not part of this scalar VM slice.
    const order = if (left == .string and right == .string)
        std.mem.order(u8, left.string, right.string)
    else
        (try numericOrder(left, right)) orelse return false;
    return switch (op) {
        opcodes.lt, opcodes.lt_i => order == .lt,
        opcodes.le, opcodes.le_i => order != .gt,
        opcodes.gt_i => order == .gt,
        opcodes.ge_i => order != .lt,
        else => unreachable,
    };
}

/// Only numeric loads/arithmetic pass validation in this execution slice.
pub fn arithmeticNumber(value: Constant) !Constant {
    return switch (value) {
        .integer, .number => value,
        .string => |text| switch (@import("../shared/base_operations.zig").parseNumber(text) catch return error.ArithmeticTypeError) {
            .integer => |n| .{ .integer = n },
            .number => |n| .{ .number = n },
        },
        else => error.ArithmeticTypeError,
    };
}

pub fn numericFloat(value: Constant) !f64 {
    return switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .number => |number| number,
        .string => |s| switch (try @import("../shared/base_operations.zig").parseNumber(s)) {
            .integer => |n| @floatFromInt(n),
            .number => |n| n,
        },
        else => error.ArithmeticTypeError,
    };
}

pub fn floatArithmetic(op: u32, left: f64, right: f64) f64 {
    return switch (op) {
        opcodes.add, opcodes.add_k => left + right,
        opcodes.sub, opcodes.sub_k => left - right,
        opcodes.mul, opcodes.mul_k => left * right,
        opcodes.mod, opcodes.mod_k => luaFloatMod(left, right),
        opcodes.pow, opcodes.pow_k => power(left, right),
        opcodes.div, opcodes.div_k => left / right,
        opcodes.idiv, opcodes.idiv_k => @floor(left / right),
        else => unreachable,
    };
}

pub fn integerArithmetic(op: u32, left: i64, right: i64) !i64 {
    switch (op) {
        opcodes.add, opcodes.add_k => {
            return left +% right;
        },
        opcodes.sub, opcodes.sub_k => {
            return left -% right;
        },
        opcodes.mul, opcodes.mul_k => {
            return left *% right;
        },
        opcodes.mod, opcodes.mod_k => {
            if (right == 0) return error.IntegerModuloByZero;
            if (right == -1) return 0; // Includes minInt % -1 without overflow.
            return @mod(left, right);
        },
        opcodes.idiv, opcodes.idiv_k => {
            if (right == 0) return error.IntegerDivisionByZero;
            if (left == std.math.minInt(i64) and right == -1) return std.math.minInt(i64);
            return @divFloor(left, right);
        },
        else => unreachable,
    }
}

fn luaFloatMod(left: f64, right: f64) f64 {
    const remainder = @rem(left, right);
    if (remainder == 0 or !std.math.isFinite(remainder))
        return remainder;
    return if ((remainder < 0) != (right < 0)) remainder + right else remainder;
}

test "mixed comparisons preserve integer precision and NaN semantics" {
    const max: Constant = .{ .integer = std.math.maxInt(i64) };
    try std.testing.expect(try comparison(opcodes.lt, max, .{ .number = 0x1p63 }));
    try std.testing.expect(!try comparison(opcodes.eq, max, .{ .number = 0x1p63 }));
    try std.testing.expect(try comparison(opcodes.eq, .{ .integer = std.math.minInt(i64) }, .{ .number = -0x1p63 }));
    try std.testing.expect(!try comparison(opcodes.le, max, .{ .number = std.math.nan(f64) }));
    try std.testing.expect(try comparison(opcodes.lt, .{ .integer = -2 }, .{ .number = -1.5 }));
    try std.testing.expect(try comparison(opcodes.lt, .{ .number = -1.5 }, .{ .integer = -1 }));
}

test "bitwise conversion and shift boundaries follow Lua" {
    try std.testing.expectEqual(@as(i64, 0), try bitwiseInteger(.{ .number = -0.0 }));
    try std.testing.expectEqual(std.math.minInt(i64), try bitwiseInteger(.{ .number = -0x1p63 }));
    for ([_]f64{ 1.5, 0x1p63, std.math.inf(f64), std.math.nan(f64) }) |n|
        try std.testing.expectError(error.NotInteger, bitwiseInteger(.{ .number = n }));
    try std.testing.expectError(error.BitwiseTypeError, bitwiseInteger(.nil));
    try std.testing.expectEqual(@as(i64, 2), bitwise(opcodes.shr, 1, -1));
    try std.testing.expectEqual(std.math.maxInt(i64), bitwise(opcodes.shl, -1, -1));
    for ([_]i64{ -64, 64, std.math.minInt(i64), std.math.maxInt(i64) }) |count| {
        try std.testing.expectEqual(@as(i64, 0), bitwise(opcodes.shl, -1, count));
        try std.testing.expectEqual(@as(i64, 0), bitwise(opcodes.shr, -1, count));
    }
}

test "Lua modulo follows the divisor sign for numeric types" {
    try std.testing.expectEqual(@as(i64, -1), try integerArithmetic(opcodes.mod, 5, -3));
    try std.testing.expectEqual(@as(f64, -1), luaFloatMod(5, -3));
    try std.testing.expectEqual(std.math.inf(f64), luaFloatMod(-5.5, std.math.inf(f64)));
    try std.testing.expectEqual(-std.math.inf(f64), luaFloatMod(5.5, -std.math.inf(f64)));
}

test "integer arithmetic wraps at signed 64-bit boundaries" {
    const min = std.math.minInt(i64);
    const max = std.math.maxInt(i64);
    try std.testing.expectEqual(min, try integerArithmetic(opcodes.add, max, 1));
    try std.testing.expectEqual(max, try integerArithmetic(opcodes.sub, min, 1));
    try std.testing.expectEqual(@as(i64, -2), try integerArithmetic(opcodes.mul, max, 2));
    try std.testing.expectEqual(min, try integerArithmetic(opcodes.idiv, min, -1));
    try std.testing.expectEqual(@as(i64, 0), try integerArithmetic(opcodes.mod, min, -1));
    try std.testing.expectEqual(@as(i64, -2), try integerArithmetic(opcodes.idiv, -5, 3));
    try std.testing.expectEqual(@as(i64, -2), try integerArithmetic(opcodes.idiv, 5, -3));
    try std.testing.expectError(error.IntegerDivisionByZero, integerArithmetic(opcodes.idiv, min, 0));
    try std.testing.expectError(error.IntegerModuloByZero, integerArithmetic(opcodes.mod, max, 0));
}

test "mixed power matches upstream libm overflow" {
    try std.testing.expect(std.math.isNan(floatArithmetic(opcodes.pow, -1e100, 3.5)));
    try std.testing.expectEqual(
        std.math.inf(f64),
        floatArithmetic(opcodes.pow, 1.0000000000000002, @floatFromInt(@as(i64, 3196577161301000000))),
    );
}

test "numeric conversion preserves Lua integer and float kinds" {
    try std.testing.expectEqualDeep(Constant{ .integer = 16 }, try arithmeticNumber(.{ .string = " 0x10 " }));
    try std.testing.expectEqualDeep(Constant{ .number = 1.5 }, try arithmeticNumber(.{ .string = "1.5" }));
    try std.testing.expectEqual(@as(f64, -7), try numericFloat(.{ .integer = -7 }));
    try std.testing.expectEqual(@as(f64, 125), try numericFloat(.{ .string = "1.25e2" }));
    try std.testing.expectError(error.ArithmeticTypeError, arithmeticNumber(.{ .boolean = true }));
    try std.testing.expectError(error.ArithmeticTypeError, arithmeticNumber(.{ .string = "12x" }));
    try std.testing.expectError(error.ExpectedNumber, numericFloat(.{ .string = "12x" }));
}

test "concatenation preserves binary strings and charges only successful copies" {
    const allocator = std.testing.allocator;
    const operands = [_]?Constant{ .{ .string = "x\x00" }, .{ .integer = -19 } };
    var budget: usize = 5;
    const joined = try concatenate(allocator, &operands, &budget);
    defer allocator.free(joined.string);
    try std.testing.expectEqualStrings("x\x00-19", joined.string);
    try std.testing.expectEqual(0, budget);
    const single = try concatenate(allocator, operands[0..1], &budget);
    try std.testing.expectEqual(operands[0].?.string.ptr, single.string.ptr);
    budget = 4;
    try std.testing.expectError(error.ExecutionMemoryLimit, concatenate(allocator, &operands, &budget));
    try std.testing.expectError(error.ConcatTypeError, concatenate(allocator, &.{ operands[0], .nil }, &budget));
    try std.testing.expectError(error.UninitializedRegister, concatenate(allocator, &.{ operands[0], null }, &budget));
    try std.testing.expectEqual(4, budget);
}

test "truthiness and text distinguish false values from zero and empty strings" {
    var buffer: [32]u8 = undefined;
    const Case = struct { value: Constant, truth: bool, text: []const u8 };
    for ([_]Case{
        .{ .value = .nil, .truth = false, .text = "nil" },
        .{ .value = .{ .boolean = false }, .truth = false, .text = "false" },
        .{ .value = .{ .boolean = true }, .truth = true, .text = "true" },
        .{ .value = .{ .integer = 0 }, .truth = true, .text = "0" },
        .{ .value = .{ .string = "" }, .truth = true, .text = "" },
    }) |case| {
        try std.testing.expectEqual(case.truth, truthy(case.value));
        try std.testing.expectEqualStrings(case.text, try valueText(&buffer, case.value));
    }
}
