//! Lua UTF-8: strict Unicode scalars, or lax historical 1–6 byte sequences.
//! Both modes reject overlong sequences and malformed continuation bytes.
pub fn continuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

pub const Decoded = struct { codepoint: u32, length: usize };
pub fn decode(bytes: []const u8, start: usize, lax: bool) error{InvalidUtf8}!Decoded {
    if (start >= bytes.len) return error.InvalidUtf8;
    const lead = bytes[start];
    if (lead < 0x80) return .{ .codepoint = lead, .length = 1 };
    const length: usize = if (lead >= 0xc2 and lead <= 0xdf) 2 else if (lead >= 0xe0 and lead <= 0xef) 3 else if (lead >= 0xf0 and lead <= 0xf7) 4 else if (lead >= 0xf8 and lead <= 0xfb) 5 else if (lead >= 0xfc and lead <= 0xfd) 6 else return error.InvalidUtf8;
    if (length > bytes.len - start) return error.InvalidUtf8;
    var cp: u32 = lead & (@as(u8, 0x7f) >> @as(u3, @intCast(length)));
    for (bytes[start + 1 ..][0 .. length - 1]) |byte| {
        if (!continuation(byte)) return error.InvalidUtf8;
        cp = (cp << 6) | (byte & 0x3f);
    }
    const minimum = [_]u32{ 0, 0, 0x80, 0x800, 0x10000, 0x200000, 0x4000000 };
    if (cp < minimum[length] or cp > 0x7fffffff or
        (!lax and (cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff))))
        return error.InvalidUtf8;
    return .{ .codepoint = cp, .length = length };
}

pub fn encode(cp: u32, buffer: *[6]u8) error{CodepointRange}![]const u8 {
    if (cp > 0x7fffffff) return error.CodepointRange;
    if (cp < 0x80) {
        buffer[0] = @intCast(cp);
        return buffer[0..1];
    }
    const length: usize = if (cp < 0x800) 2 else if (cp < 0x10000) 3 else if (cp < 0x200000) 4 else if (cp < 0x4000000) 5 else 6;
    var value = cp;
    var i = length;
    while (i > 1) {
        i -= 1;
        buffer[i] = 0x80 | @as(u8, @intCast(value & 0x3f));
        value >>= 6;
    }
    const prefix = [_]u8{ 0, 0, 0xc0, 0xe0, 0xf0, 0xf8, 0xfc };
    buffer[0] = prefix[length] | @as(u8, @intCast(value));
    return buffer[0..length];
}

test "Lua UTF-8 boundaries round trip in strict and lax modes" {
    const std = @import("std");
    for ([_]u32{ 0, 0x7f, 0x80, 0x7ff, 0x800, 0xd7ff, 0xd800, 0xdfff, 0xe000, 0xffff, 0x10000, 0x10ffff, 0x110000, 0x1fffff, 0x200000, 0x3ffffff, 0x4000000, 0x7fffffff }) |cp| {
        var buffer: [6]u8 = undefined;
        const bytes = try encode(cp, &buffer);
        try std.testing.expectEqual(cp, (try decode(bytes, 0, true)).codepoint);
        if (cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) {
            try std.testing.expectError(error.InvalidUtf8, decode(bytes, 0, false));
        } else {
            const decoded = try decode(bytes, 0, false);
            try std.testing.expectEqual(cp, decoded.codepoint);
            try std.testing.expectEqual(bytes.len, decoded.length);
        }
    }
}

test "lax mode still rejects malformed and overlong sequences" {
    const std = @import("std");
    for ([_][]const u8{ "\x80", "\xbf", "\xfe", "\xff", "\xc0\x80", "\xc1\xbf", "\xe0\x9f\xbf", "\xf0\x8f\xbf\xbf", "\xe2\x28\xa1", "\xf4\x8f\xbf" }) |bytes| {
        try std.testing.expectError(error.InvalidUtf8, decode(bytes, 0, false));
        try std.testing.expectError(error.InvalidUtf8, decode(bytes, 0, true));
    }
    try std.testing.expectError(error.InvalidUtf8, decode("", 0, false));
    var buffer: [6]u8 = undefined;
    try std.testing.expectError(error.CodepointRange, encode(0x80000000, &buffer));
}
