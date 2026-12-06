//! Lua binary-format parsing, alignment, and integer encoding. No VM values or IO.
const std = @import("std");
pub const max_size: usize = @min(std.math.maxInt(usize), std.math.maxInt(i64));
pub const native_alignment = @max(@alignOf(i64), @alignOf(f64), @alignOf(usize));
pub const Kind = enum { signed, unsigned, float, padding, alignment, fixed_string, sized_string, zero_string };
pub const Field = struct {
    kind: Kind,
    size: usize,
    alignment: usize = 1,

    pub fn padding(self: Field, offset: usize) usize {
        return (0 -% offset) & (self.alignment - 1);
    }
};

pub fn advance(offset: usize, amount: usize) !usize {
    if (offset > max_size or amount > max_size - offset) return error.PackSizeOverflow;
    return offset + amount;
}

pub const Format = struct {
    bytes: []const u8,
    index: usize = 0,
    endian: std.builtin.Endian = @import("builtin").cpu.arch.endian(),
    max_alignment: usize = 1,
    bad_option: u8 = 0,
    bad_size: usize = 0,

    fn number(self: *Format, default: ?usize) !usize {
        if (self.index == self.bytes.len or !std.ascii.isDigit(self.bytes[self.index]))
            return default orelse error.MissingPackSize;
        var size: usize = 0;
        while (self.index < self.bytes.len and std.ascii.isDigit(self.bytes[self.index])) : (self.index += 1) {
            const digit = self.bytes[self.index] - '0';
            if (size > (max_size - digit) / 10) return error.InvalidPackSizeNumber;
            size = size * 10 + digit;
        }
        return size;
    }

    fn width(self: *Format, default: usize) !usize {
        const size = try self.number(default);
        self.bad_size = size;
        if (size == 0 or size > 16) return error.InvalidPackWidth;
        return size;
    }

    fn field(self: *Format, c: u8) !Field {
        self.bad_option = c;
        const kind: Kind = switch (c) {
            'b', 'h', 'l', 'j', 'i' => .signed,
            'B', 'H', 'L', 'J', 'I', 'T' => .unsigned,
            'f', 'd', 'n' => .float,
            'x' => .padding,
            'c' => .fixed_string,
            's' => .sized_string,
            'z' => .zero_string,
            else => return error.InvalidPackOption,
        };
        const size: usize = switch (c) {
            'b', 'B', 'x' => 1,
            'h', 'H' => @sizeOf(c_short),
            'l', 'L' => @sizeOf(c_long),
            'i', 'I' => try self.width(@sizeOf(c_int)),
            'j', 'J', 'd', 'n' => 8,
            'f' => 4,
            'T' => @sizeOf(usize),
            's' => try self.width(@sizeOf(usize)),
            'c' => try self.number(null),
            'z' => 0,
            else => unreachable,
        };
        return .{ .kind = kind, .size = size };
    }

    pub fn next(self: *Format) !?Field {
        // Lua format arguments are C strings: a zero terminates the format,
        // even though packed data and ordinary Lua strings are length-delimited.
        while (self.index < self.bytes.len and self.bytes[self.index] != 0) {
            const c = self.bytes[self.index];
            self.index += 1;
            switch (c) {
                ' ' => continue,
                '<' => {
                    self.endian = .little;
                    continue;
                },
                '>' => {
                    self.endian = .big;
                    continue;
                },
                '=' => {
                    self.endian = @import("builtin").cpu.arch.endian();
                    continue;
                },
                '!' => {
                    self.max_alignment = try self.width(native_alignment);
                    continue;
                },
                else => {},
            }
            var item: Field = undefined;
            if (c == 'X') {
                if (self.index == self.bytes.len) return error.InvalidPackNext;
                const next_option = self.bytes[self.index];
                self.index += 1;
                // Parse the next option before validating X's restrictions so
                // malformed sizes and unknown options keep their own errors.
                switch (next_option) {
                    0, ' ', 'X', '<', '>', '=' => return error.InvalidPackNext,
                    '!' => {
                        _ = try self.width(native_alignment);
                        return error.InvalidPackNext;
                    },
                    else => {},
                }
                item = try self.field(next_option);
                if (item.kind == .fixed_string or item.size == 0) return error.InvalidPackNext;
                item.kind = .alignment;
            } else item = try self.field(c);
            if (item.kind != .fixed_string and item.kind != .zero_string and item.kind != .padding) {
                item.alignment = @min(item.size, self.max_alignment);
                if (item.alignment == 0 or item.alignment & (item.alignment - 1) != 0)
                    return error.InvalidPackAlignment;
            }
            if (item.kind == .alignment) item.size = 0;
            return item;
        }
        return null;
    }

    pub fn message(self: Format, buffer: []u8, err: anyerror) ![]const u8 {
        return switch (err) {
            error.InvalidPackWidth => std.fmt.bufPrint(buffer, "integral size ({d}) out of limits [1,16]", .{self.bad_size}),
            error.InvalidPackOption => std.fmt.bufPrint(buffer, "invalid format option '{c}'", .{self.bad_option}),
            error.MissingPackSize => "missing size for format option 'c'",
            error.InvalidPackSizeNumber => "invalid format option size",
            error.InvalidPackNext => "invalid next option for option 'X'",
            error.InvalidPackAlignment => "format asks for alignment not power of 2",
            else => @errorName(err),
        };
    }
};

/// Encode a Lua integer; wide signed fields sign-extend, wide unsigned fields
/// zero-extend its 64-bit bit pattern. Widths below eight bytes require a fit.
pub fn encodeInteger(bytes: []u8, value: i64, signed: bool, endian: std.builtin.Endian) !void {
    std.debug.assert(bytes.len >= 1 and bytes.len <= 16);
    const low: u64 = @bitCast(value);
    if (bytes.len < 8) {
        const count: u6 = @intCast(bytes.len * 8);
        if (signed) {
            const bound = @as(i64, 1) << (count - 1);
            if (value < -bound or value >= bound) return error.PackIntegerOverflow;
        } else if (low >= @as(u64, 1) << count) return error.PackIntegerOverflow;
    }
    var bits: u128 = low;
    if (signed and value < 0) bits |= @as(u128, std.math.maxInt(u64)) << 64;
    for (bytes, 0..) |*byte, index| {
        const shift: u7 = @intCast(8 * (if (endian == .little) index else bytes.len - 1 - index));
        byte.* = @truncate(bits >> shift);
    }
}

pub fn decodeInteger(bytes: []const u8, signed: bool, endian: std.builtin.Endian) !i64 {
    std.debug.assert(bytes.len >= 1 and bytes.len <= 16);
    var bits: u128 = 0;
    for (bytes, 0..) |byte, index| {
        const shift: u7 = @intCast(8 * (if (endian == .little) index else bytes.len - 1 - index));
        bits |= @as(u128, byte) << shift;
    }
    var low: u64 = @truncate(bits);
    if (bytes.len > 8) {
        const count: u7 = @intCast((bytes.len - 8) * 8);
        const expected: u128 = if (signed and low >> 63 != 0) (@as(u128, 1) << count) - 1 else 0;
        if (bits >> 64 != expected) return error.UnpackIntegerOverflow;
    } else if (signed and bytes.len < 8) {
        const count: u6 = @intCast(bytes.len * 8);
        if (low & (@as(u64, 1) << (count - 1)) != 0)
            low |= @as(u64, std.math.maxInt(u64)) << count;
    }
    return @bitCast(low);
}

test "format size arithmetic is independent of allocation limits" {
    var fmt: Format = .{ .bytes = "c16777217" };
    const field = (try fmt.next()).?;
    try std.testing.expectEqual(@as(usize, 16777217), field.size);
    try std.testing.expectEqual(@as(usize, 0), field.padding(3));
    try std.testing.expectEqual(max_size, try advance(max_size - 1, 1));
    try std.testing.expectError(error.PackSizeOverflow, advance(max_size, 1));
    fmt = .{ .bytes = "c10000000000000000000000000000000000000000" };
    try std.testing.expectError(error.InvalidPackSizeNumber, fmt.next());
}

test "alignment directives consume exactly one field" {
    var fmt: Format = .{ .bytes = "!8 xXi16 c3 >s2 Xx" };
    var offset: usize = 0;
    while (try fmt.next()) |field| {
        offset = try advance(offset, field.padding(offset));
        offset = try advance(offset, field.size);
    }
    try std.testing.expectEqual(@as(usize, 14), offset);
    try std.testing.expectEqual(std.builtin.Endian.big, fmt.endian);
    for ([_][]const u8{ "X", "XXi", "X i", "Xc0", "Xz", "X<" }) |text| {
        fmt = .{ .bytes = text };
        try std.testing.expectError(error.InvalidPackNext, fmt.next());
    }
    fmt = .{ .bytes = "!4i3" };
    try std.testing.expectError(error.InvalidPackAlignment, fmt.next());
    fmt = .{ .bytes = "Xi17" };
    try std.testing.expectError(error.InvalidPackWidth, fmt.next());
    try std.testing.expectEqual(@as(usize, 17), fmt.bad_size);
    fmt = .{ .bytes = "Xc" };
    try std.testing.expectError(error.MissingPackSize, fmt.next());
    fmt = .{ .bytes = "Xr" };
    try std.testing.expectError(error.InvalidPackOption, fmt.next());
    fmt = .{ .bytes = "X!17" };
    try std.testing.expectError(error.InvalidPackWidth, fmt.next());
    fmt = .{ .bytes = "B\x00B" };
    try std.testing.expectEqual(@as(usize, 1), (try fmt.next()).?.size);
    try std.testing.expect((try fmt.next()) == null);
}

test "wide integer fields validate sign and zero extension" {
    var buffer: [16]u8 = undefined;
    for ([_]std.builtin.Endian{ .little, .big }) |endian| {
        for (1..17) |width| {
            try encodeInteger(buffer[0..width], -1, true, endian);
            for (buffer[0..width]) |byte| try std.testing.expectEqual(@as(u8, 255), byte);
            try std.testing.expectEqual(@as(i64, -1), try decodeInteger(buffer[0..width], true, endian));
            try encodeInteger(buffer[0..width], 127, false, endian);
            try std.testing.expectEqual(@as(i64, 127), try decodeInteger(buffer[0..width], false, endian));
            if (width >= 8) {
                try encodeInteger(buffer[0..width], -1, false, endian);
                try std.testing.expectEqual(@as(i64, -1), try decodeInteger(buffer[0..width], false, endian));
                for ([_]i64{ std.math.minInt(i64), std.math.maxInt(i64) }) |value| {
                    try encodeInteger(buffer[0..width], value, true, endian);
                    try std.testing.expectEqual(value, try decodeInteger(buffer[0..width], true, endian));
                }
            }
        }
    }
    try std.testing.expectError(error.PackIntegerOverflow, encodeInteger(buffer[0..1], 128, true, .little));
    try std.testing.expectError(error.PackIntegerOverflow, encodeInteger(buffer[0..1], -1, false, .little));
    @memset(&buffer, 0);
    buffer[8] = 1;
    try std.testing.expectError(error.UnpackIntegerOverflow, decodeInteger(buffer[0..9], false, .little));
    buffer[8] = 0;
    buffer[7] = 128;
    try std.testing.expectError(error.UnpackIntegerOverflow, decodeInteger(buffer[0..9], true, .little));
    try std.testing.expectEqual(std.math.minInt(i64), try decodeInteger(buffer[0..9], false, .little));
}
