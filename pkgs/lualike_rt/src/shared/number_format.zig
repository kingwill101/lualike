//! Lua 5.5 float spelling, using only Zig.
const std = @import("std");
// Scaling an f64 to at most seventeen significant digits needs fewer than
// 1200 bits. Leave room for the quotient comparisons and doubled remainder.
const Wide = u2048;

/// Match Lua 5.5's default double configuration: try fifteen digits, then
/// seventeen when parsing that spelling would lose the original value.
pub fn floatText(buffer: []u8, value: f64) ![]const u8 {
    var temporary: [64]u8 = undefined;
    const first = try formatGeneral(&temporary, value, 15);
    if (std.math.isFinite(value) and try std.fmt.parseFloat(f64, first) != value)
        return formatGeneral(buffer, value, 17);
    if (buffer.len < first.len) return error.BufferTooSmall;
    @memcpy(buffer[0..first.len], first);
    return buffer[0..first.len];
}

/// No allocations or libc calls. Ryu supplies the decimal exponent and a fast
/// path for short normal values. Longer values and subnormals are rounded from
/// their exact binary fraction, not from an already-rounded decimal spelling.
fn formatGeneral(buffer: []u8, value: f64, comptime precision: u8) ![]const u8 {
    const lower = comptime std.math.pow(u64, 10, precision - 1);
    const upper = lower * 10;
    const bits: u64 = @bitCast(value);
    const negative = bits >> 63 != 0;
    if (std.math.isNan(value))
        return std.fmt.bufPrint(buffer, "{s}", .{if (negative) "-nan" else "nan"});
    if (std.math.isInf(value))
        return std.fmt.bufPrint(buffer, "{s}", .{if (negative) "-inf" else "inf"});
    if (value == 0)
        return std.fmt.bufPrint(buffer, "{s}", .{if (negative) "-0.0" else "0.0"});

    var scientific_buffer: [std.fmt.float.min_buffer_size]u8 = undefined;
    const scientific = try std.fmt.float.render(&scientific_buffer, @abs(value), .{ .mode = .scientific });
    const e = std.mem.indexOfScalar(u8, scientific, 'e').?;
    var exponent = try std.fmt.parseInt(i32, scientific[e + 1 ..], 10);
    var digits: [20]u8 = undefined;
    var len: usize = 0;
    for (scientific[0..e]) |byte| {
        if (byte != '.') {
            digits[len] = byte;
            len += 1;
        }
    }
    const biased_exponent = (bits >> 52) & 0x7ff;
    if (precision == 17 or len > precision or biased_exponent == 0) {
        const significand = (bits & 0x000f_ffff_ffff_ffff) |
            (if (biased_exponent == 0) @as(u64, 0) else @as(u64, 1) << 52);
        const binary_exponent: i32 = if (biased_exponent == 0) -1074 else @as(i32, @intCast(biased_exponent)) - 1023 - 52;
        var numerator: Wide = significand;
        var denominator: Wide = 1;
        if (binary_exponent >= 0)
            numerator <<= @intCast(binary_exponent)
        else
            denominator <<= @intCast(-binary_exponent);

        var scaled_numerator: Wide = undefined;
        var scaled_denominator: Wide = undefined;
        while (true) {
            const scale = @as(i32, precision) - 1 - exponent;
            scaled_numerator = numerator;
            scaled_denominator = denominator;
            if (scale >= 0)
                scaled_numerator *= powerOfTen(@intCast(scale))
            else
                scaled_denominator *= powerOfTen(@intCast(-scale));
            if (scaled_numerator < scaled_denominator * lower) {
                exponent -= 1;
            } else if (scaled_numerator >= scaled_denominator * upper) {
                exponent += 1;
            } else break;
        }
        // The quotient fits in u64. Binary search avoids a
        // general arbitrary-width division and keeps all storage on the stack.
        var low: u64 = lower;
        var high: u64 = upper;
        while (high - low > 1) {
            const mid = low + (high - low) / 2;
            if (scaled_denominator * mid <= scaled_numerator) low = mid else high = mid;
        }
        const twice_remainder = (scaled_numerator - scaled_denominator * low) * 2;
        if (twice_remainder > scaled_denominator or
            (twice_remainder == scaled_denominator and low & 1 != 0))
            low += 1;
        if (low == upper) {
            low /= 10;
            exponent += 1;
        }
        len = (try std.fmt.bufPrint(&digits, "{d}", .{low})).len;
    }
    while (len > 1 and digits[len - 1] == '0') len -= 1;
    var result: [64]u8 = undefined;
    var used: usize = 0;
    if (negative) {
        result[used] = '-';
        used += 1;
    }
    if (exponent < -4 or exponent >= precision) {
        result[used] = digits[0];
        used += 1;
        if (len > 1) {
            result[used] = '.';
            used += 1;
            @memcpy(result[used..][0 .. len - 1], digits[1..len]);
            used += len - 1;
        }
        const suffix = try std.fmt.bufPrint(result[used..], "e{s}{d:0>2}", .{
            if (exponent < 0) "-" else "+", @abs(exponent),
        });
        used += suffix.len;
    } else {
        const point = exponent + 1;
        if (point <= 0) {
            @memcpy(result[used..][0..2], "0.");
            used += 2;
            const zeros: usize = @intCast(-point);
            @memset(result[used..][0..zeros], '0');
            used += zeros;
            @memcpy(result[used..][0..len], digits[0..len]);
            used += len;
        } else {
            const whole: usize = @intCast(point);
            for (0..@max(whole, len)) |index| {
                if (index == whole) {
                    result[used] = '.';
                    used += 1;
                }
                result[used] = if (index < len) digits[index] else '0';
                used += 1;
            }
            if (whole >= len) {
                @memcpy(result[used..][0..2], ".0");
                used += 2;
            }
        }
    }
    if (buffer.len < used) return error.BufferTooSmall;
    @memcpy(buffer[0..used], result[0..used]);
    return buffer[0..used];
}

fn powerOfTen(exponent: u16) Wide {
    var n = exponent;
    var base: Wide = 10;
    var result: Wide = 1;
    while (n != 0) {
        if (n & 1 != 0) result *= base;
        n >>= 1;
        if (n != 0) base *= base;
    }
    return result;
}

test "Lua float spelling and exact ties use Zig only" {
    const Case = struct { number: f64, text: []const u8 };
    for ([_]Case{
        .{ .number = 0.0, .text = "0.0" },
        .{ .number = -0.0, .text = "-0.0" },
        .{ .number = 1.0, .text = "1.0" },
        .{ .number = 0.1, .text = "0.1" },
        .{ .number = 1e-4, .text = "0.0001" },
        .{ .number = 1e-5, .text = "1e-05" },
        .{ .number = 1e13, .text = "10000000000000.0" },
        .{ .number = 1e14, .text = "100000000000000.0" },
        .{ .number = 1e15, .text = "1e+15" },
        .{ .number = 10000000000000.5, .text = "10000000000000.5" },
        .{ .number = 10000000000001.5, .text = "10000000000001.5" },
        .{ .number = 99999999999999.5, .text = "99999999999999.5" },
        .{ .number = 1.234567890123456, .text = "1.234567890123456" },
        .{ .number = 0x1p-1074, .text = "4.94065645841247e-324" },
        .{ .number = 0x1p-1022, .text = "2.2250738585072014e-308" },
        .{ .number = 0x1.fffffffffffffp1023, .text = "1.7976931348623157e+308" },
        .{ .number = std.math.inf(f64), .text = "inf" },
        .{ .number = -std.math.inf(f64), .text = "-inf" },
    }) |case| {
        var buffer: [64]u8 = undefined;
        try std.testing.expectEqualStrings(case.text, try floatText(&buffer, case.number));
    }
}

test "general formatting rounds ties to even and checks output bounds" {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("100000000000000.0", try formatGeneral(&buffer, 100000000000000.5, 15));
    try std.testing.expectEqualStrings("100000000000002.0", try formatGeneral(&buffer, 100000000000001.5, 15));
    try std.testing.expectEqualStrings("-100000000000000.0", try formatGeneral(&buffer, -100000000000000.5, 15));
    try std.testing.expectEqualStrings("nan", try floatText(&buffer, std.math.nan(f64)));
    try std.testing.expectEqualStrings("-nan", try floatText(&buffer, @bitCast(@as(u64, 0xfff8_0000_0000_0000))));
    try std.testing.expectError(error.BufferTooSmall, floatText(buffer[0..2], 1.0));
    try std.testing.expectEqualStrings("1.0", try floatText(buffer[0..3], 1.0));
}
