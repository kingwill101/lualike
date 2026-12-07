//! Numeric printf conversions for targets without libc.
const std = @import("std");
const Writer = std.Io.Writer;

pub const Options = struct {
    width: usize,
    precision: ?usize,
    alternate: bool,
    left: bool,
    zero: bool,
    plus: bool,
    space: bool,
};

pub fn render(allocator: std.mem.Allocator, buffer: []u8, spec: u8, number: f64, integer: ?i64, opt: Options) ![]const u8 {
    var storage: [1024]u8 = undefined;
    var body: Writer = .fixed(&storage);
    var prefix: []const u8 = "";
    var negative = false;
    var pad_zero = opt.zero and !opt.left;
    if (integer) |n| {
        const signed = spec == 'd' or spec == 'i';
        negative = signed and n < 0;
        const magnitude = if (signed) @abs(n) else @as(u64, @bitCast(n));
        const base: u8 = switch (spec) {
            'o' => 8,
            'x', 'X' => 16,
            else => 10,
        };
        var digits: [64]u8 = undefined;
        var text: Writer = .fixed(&digits);
        if (magnitude != 0 or opt.precision != 0)
            try text.printInt(magnitude, base, if (spec == 'X') .upper else .lower, .{});
        var precision = opt.precision orelse 0;
        if (opt.alternate and base == 8 and (magnitude != 0 or text.end == 0))
            precision = @max(precision, text.end + 1);
        if (opt.alternate and base == 16 and magnitude != 0)
            prefix = if (spec == 'X') "0X" else "0x";
        try body.splatByteAll('0', precision -| text.end);
        try body.writeAll(text.buffered());
        pad_zero = pad_zero and opt.precision == null;
    } else {
        negative = std.math.signbit(number);
        const magnitude = @abs(number);
        if (!std.math.isFinite(number)) {
            pad_zero = false;
            try body.writeAll(if (std.math.isInf(number)) "inf" else "nan");
        } else if (std.ascii.toLower(spec) == 'a') {
            prefix = if (spec == 'A') "0X" else "0x";
            try hexadecimal(&body, magnitude, opt);
        } else {
            try decimal(allocator, &body, magnitude, std.ascii.toLower(spec), opt);
        }
        if (std.ascii.isUpper(spec)) {
            for (body.buffered()) |*byte| byte.* = std.ascii.toUpper(byte.*);
        }
    }
    const sign: []const u8 = if (negative) "-" else if (opt.plus) "+" else if (opt.space) " " else "";
    const padding = opt.width -| (body.end + sign.len + prefix.len);
    var output: Writer = .fixed(buffer);
    if (!opt.left and !pad_zero) try output.splatByteAll(' ', padding);
    try output.writeAll(sign);
    try output.writeAll(prefix);
    if (pad_zero) try output.splatByteAll('0', padding);
    try output.writeAll(body.buffered());
    if (opt.left) try output.splatByteAll(' ', padding);
    return output.buffered();
}

fn hexadecimal(out: *Writer, magnitude: f64, opt: Options) !void {
    const bits: u64 = @bitCast(magnitude);
    const biased: i32 = @intCast(bits >> 52);
    const exponent: i32 = if (bits == 0) 0 else @as(i32, @max(1, biased)) - 1023;
    var significand = bits & 0xfffffffffffff;
    if (biased != 0) significand |= 1 << 52;
    const precision = opt.precision orelse 13;
    if (precision < 13) {
        const shift: u6 = @intCast(4 * (13 - precision));
        const unit = @as(u64, 1) << shift;
        const remainder = significand % unit;
        significand -= remainder;
        // Keep the original exponent even if rounding produces a leading 2.
        if (remainder > unit / 2 or (remainder == unit / 2 and significand & unit != 0))
            significand += unit;
    }
    var storage: [14]u8 = undefined;
    const hex = try std.fmt.bufPrint(&storage, "{x:0>14}", .{significand});
    const fraction = if (opt.precision == null)
        std.mem.trimEnd(u8, hex[1..], "0")
    else
        hex[1..][0..@min(13, precision)];
    try out.writeByte(hex[0]);
    if (opt.alternate or fraction.len != 0) try out.writeByte('.');
    try out.writeAll(fraction);
    try out.splatByteAll('0', precision -| 13);
    try out.print("p{s}{d}", .{ if (exponent < 0) "-" else "+", @abs(exponent) });
}

// Convert the binary fraction exactly before rounding. Rounding the shortest
// round-trippable decimal instead gives incorrect ties (e.g. %.2f of 2.675).
fn decimal(allocator: std.mem.Allocator, out: *Writer, number: f64, spec: u8, opt: Options) !void {
    const bits: u64 = @bitCast(number);
    const biased: i32 = @intCast(bits >> 52);
    const significand = (bits & 0xfffffffffffff) | (if (biased == 0) @as(u64, 0) else @as(u64, 1) << 52);
    const power: i32 = if (number == 0) 0 else @as(i32, @max(biased, 1)) - 1075;
    const Big = std.math.big.int.Managed;
    var coefficient = try Big.initSet(allocator, significand);
    defer coefficient.deinit();
    if (power >= 0) {
        try coefficient.shiftLeft(&coefficient, @intCast(power));
    } else {
        var scale = try Big.initSet(allocator, 5);
        defer scale.deinit();
        try scale.pow(&scale, @abs(power));
        try coefficient.mul(&coefficient, &scale);
    }
    const exact = try coefficient.toString(allocator, 10, .lower);
    defer allocator.free(exact);
    var digits = exact;
    var exponent = @as(i32, @intCast(exact.len)) - 1 + @min(power, 0);
    const precision: i32 = @intCast(opt.precision orelse 6);
    const keep = switch (spec) {
        'f' => exponent + 1 + precision,
        'e' => 1 + precision,
        'g' => @max(1, precision),
        else => unreachable,
    };
    if (keep < @as(i32, @intCast(digits.len))) {
        const cut: usize = @intCast(@max(keep, 0));
        const round_up = keep >= 0 and (digits[cut] > '5' or (digits[cut] == '5' and
            (std.mem.trim(u8, digits[cut + 1 ..], "0").len != 0 or (cut != 0 and digits[cut - 1] % 2 == 1))));
        digits = digits[0..cut];
        if (round_up) {
            var i = cut;
            while (i > 0 and digits[i - 1] == '9') : (i -= 1) digits[i - 1] = '0';
            if (i > 0) {
                digits[i - 1] += 1;
            } else {
                exact[0] = '1';
                digits = exact[0..1];
                exponent += 1;
            }
        } else if (cut == 0) {
            exponent = 0;
        }
    }
    const scientific = spec == 'e' or (spec == 'g' and (exponent < -4 or exponent >= keep));
    const point = if (scientific) 1 else exponent + 1;
    var fraction = if (spec == 'g') @max(0, keep - point) else precision;
    if (spec == 'g' and !opt.alternate) {
        const significant: i32 = @intCast(std.mem.trimEnd(u8, digits, "0").len);
        fraction = @min(fraction, @max(0, significant - point));
    }
    for (0..@intCast(@max(1, point))) |i|
        try out.writeByte(if (point > 0 and i < digits.len) digits[i] else '0');
    if (fraction != 0 or opt.alternate) try out.writeByte('.');
    for (0..@intCast(fraction)) |i| {
        const index = point + @as(i32, @intCast(i));
        try out.writeByte(if (index >= 0 and index < digits.len) digits[@intCast(index)] else '0');
    }
    if (scientific)
        try out.print("e{s}{d:0>2}", .{ if (exponent < 0) "-" else "+", @abs(exponent) });
}

test "portable numeric fields match printf rounding, signs and prefixes" {
    var buffer: [1024]u8 = undefined;
    var opt: Options = .{ .width = 0, .precision = 2, .alternate = false, .left = false, .zero = false, .plus = false, .space = false };
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("1.24", try render(a, &buffer, 'f', 1.235, null, opt));
    try std.testing.expectEqualStrings("2.67", try render(a, &buffer, 'f', 2.675, null, opt));
    try std.testing.expectEqualStrings("0.00", try render(a, &buffer, 'f', 0.0001, null, opt));
    try std.testing.expectEqualStrings("1.00E+01", try render(a, &buffer, 'E', 9.999, null, opt));
    try std.testing.expectEqualStrings("1e+02", try render(a, &buffer, 'g', 99.99, null, opt));
    opt.precision = 0;
    try std.testing.expectEqualStrings("0x2p+13", try render(a, &buffer, 'a', 12345.25, null, opt));
    opt.precision = null;
    opt.plus = true;
    try std.testing.expectEqualStrings("+3", try render(a, &buffer, 'd', 0, 3, opt));
    opt.plus = false;
    opt.alternate = true;
    opt.zero = true;
    opt.width = 6;
    try std.testing.expectEqualStrings("0x00ff", try render(a, &buffer, 'x', 0, 255, opt));
}
