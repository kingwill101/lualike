//! Lua 5.5 numeric for loops use three slots: count-or-limit, step, and index.
const std = @import("std");
const Constant = @import("vm.zig").Constant;
const read = @import("registers.zig").read;
const scalar = @import("scalar.zig");

/// Initializes the slots and returns true when the loop body should be skipped.
pub fn prepare(slots: *[3]?Constant) !bool {
    const initial = try read(slots, 0);
    const limit = try read(slots, 1);
    const step = try read(slots, 2);
    if (initial == .integer and step == .integer) {
        const start = initial.integer;
        const increment = step.integer;
        if (increment == 0) return error.ForStepZero;
        const end: i64 = if (limit == .integer) limit.integer else blk: {
            const n = scalar.numericFloat(limit) catch return error.InvalidLimit;
            const rounded = if (increment > 0) @floor(n) else @ceil(n);
            if (rounded >= -0x1p63 and rounded < 0x1p63) break :blk @intFromFloat(rounded);
            if (n > 0) {
                if (increment < 0) return true;
                break :blk std.math.maxInt(i64);
            } else {
                if (increment > 0) return true;
                break :blk std.math.minInt(i64);
            }
        };
        if (if (increment > 0) start > end else start < end) return true;
        const count: u64 = if (increment > 0)
            (@as(u64, @bitCast(end)) -% @as(u64, @bitCast(start))) / @as(u64, @intCast(increment))
        else
            (@as(u64, @bitCast(start)) -% @as(u64, @bitCast(end))) / (0 -% @as(u64, @bitCast(increment)));
        slots[0] = .{ .integer = @bitCast(count) };
        slots[1] = step;
        slots[2] = initial;
    } else {
        const start = scalar.numericFloat(initial) catch return error.InvalidInitial;
        const end = scalar.numericFloat(limit) catch return error.InvalidLimit;
        const increment = scalar.numericFloat(step) catch return error.InvalidStep;
        if (increment == 0) return error.ForStepZero;
        if (if (increment > 0) end < start else start < end) return true;
        slots[0] = .{ .number = end };
        slots[1] = .{ .number = increment };
        slots[2] = .{ .number = start };
    }
    return false;
}

pub fn advance(slots: *[3]?Constant) !bool {
    const count = try read(slots, 0);
    const step = try read(slots, 1);
    const index = try read(slots, 2);
    if (step == .integer) {
        if (count != .integer or index != .integer or step.integer == 0) return error.InvalidForState;
        const remaining: u64 = @bitCast(count.integer);
        if (remaining == 0) return false;
        slots[0] = .{ .integer = @bitCast(remaining - 1) };
        slots[2] = .{ .integer = index.integer +% step.integer };
        return true;
    }
    if (step != .number or count != .number or index != .number or step.number == 0) return error.InvalidForState;
    const next = index.number + step.number;
    if (if (step.number > 0) next <= count.number else next >= count.number) {
        slots[2] = .{ .number = next };
        return true;
    }
    return false;
}

test "numeric for rounds integer limits in the direction of the step" {
    var slots: [3]?Constant = .{ .{ .integer = 5 }, .{ .number = 1.25 }, .{ .integer = -2 } };
    try std.testing.expect(!try prepare(&slots));
    try std.testing.expectEqual(5, slots[2].?.integer);
    try std.testing.expect(try advance(&slots));
    try std.testing.expectEqual(3, slots[2].?.integer);
    try std.testing.expect(!try advance(&slots));
}

test "numeric for retains the entire unsigned count for a signed integer range" {
    var slots: [3]?Constant = .{ .{ .integer = std.math.minInt(i64) }, .{ .integer = std.math.maxInt(i64) }, .{ .integer = 1 } };
    try std.testing.expect(!try prepare(&slots));
    try std.testing.expectEqual(std.math.maxInt(u64), @as(u64, @bitCast(slots[0].?.integer)));
    try std.testing.expect(try advance(&slots));
    try std.testing.expectEqual(std.math.minInt(i64) + 1, slots[2].?.integer);
}

test "numeric for coerces numeric strings and preserves a skipped range" {
    var slots: [3]?Constant = .{ .{ .string = "1.25" }, .{ .number = 1.75 }, .{ .number = 0.5 } };
    try std.testing.expect(!try prepare(&slots));
    try std.testing.expect(try advance(&slots));
    try std.testing.expectEqual(1.75, slots[2].?.number);
    try std.testing.expect(!try advance(&slots));
    slots = .{ .{ .integer = 2 }, .{ .integer = 1 }, .{ .integer = 1 } };
    const original = slots;
    try std.testing.expect(try prepare(&slots));
    try std.testing.expectEqualDeep(original, slots);
}

test "numeric for reports the failing operand and rejects malformed loop state" {
    const valid: [3]?Constant = .{ .{ .integer = 1 }, .{ .integer = 5 }, .{ .integer = 1 } };
    inline for (.{ error.InvalidInitial, error.InvalidLimit, error.InvalidStep }, 0..) |expected, i| {
        var slots = valid;
        slots[i] = .nil;
        try std.testing.expectError(expected, prepare(&slots));
        slots[i] = null;
        try std.testing.expectError(error.UninitializedRegister, prepare(&slots));
    }
    var slots = valid;
    slots[2] = .{ .integer = 0 };
    try std.testing.expectError(error.ForStepZero, prepare(&slots));
    slots[1] = .{ .number = 1 };
    try std.testing.expectError(error.InvalidForState, advance(&slots));
}
