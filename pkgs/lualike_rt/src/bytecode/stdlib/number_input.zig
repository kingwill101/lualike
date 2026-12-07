//! Scan a Lua file:read("n") numeral while leaving its delimiter in the input.
const std = @import("std");
const numeric = @import("../../shared/base_operations.zig");

pub fn read(input: anytype) !?numeric.Numeric {
    const Scanner = struct {
        input: @TypeOf(input),
        byte: ?u8,
        buffer: [200]u8 = undefined,
        len: usize = 0,

        fn advance(self: *@This()) !void {
            self.input.toss(1);
            self.byte = self.input.peekByte() catch |err| switch (err) {
                error.EndOfStream => null,
                else => return err,
            };
        }

        fn consume(self: *@This()) !void {
            if (self.len == self.buffer.len) return error.TooLong;
            self.buffer[self.len] = self.byte.?;
            self.len += 1;
            try self.advance();
        }

        fn matches(self: *@This(), chars: []const u8) bool {
            return self.byte != null and std.mem.indexOfScalar(u8, chars, self.byte.?) != null;
        }

        fn digits(self: *@This(), hex: bool) !void {
            while (self.byte != null and (if (hex) std.ascii.isHex(self.byte.?) else std.ascii.isDigit(self.byte.?))) try self.consume();
        }

        fn scan(self: *@This()) !void {
            if (self.matches("+-")) try self.consume();
            const start = self.len;
            var hex = false;
            if (self.matches("0")) {
                try self.consume();
                if (self.matches("xX")) {
                    try self.consume();
                    hex = true;
                }
            }
            const before_digits = self.len;
            try self.digits(hex);
            var has_digits = self.len > before_digits or (!hex and before_digits > start);
            if (self.matches(".")) {
                try self.consume();
                const dot = self.len;
                try self.digits(hex);
                has_digits = has_digits or self.len > dot;
            }
            if (has_digits and self.matches(if (hex) "pP" else "eE")) {
                try self.consume();
                if (self.matches("+-")) try self.consume();
                try self.digits(false);
            }
        }
    };
    var scanner: Scanner = .{ .input = input, .byte = input.peekByte() catch |err| switch (err) {
        error.EndOfStream => return null,
        else => return err,
    } };
    while (scanner.byte) |byte| {
        if (!std.ascii.isWhitespace(byte)) break;
        try scanner.advance();
    }
    scanner.scan() catch |err| switch (err) {
        error.TooLong => return null,
        else => return err,
    };
    return numeric.parseNumber(scanner.buffer[0..scanner.len]) catch null;
}

test "numeric input consumes Lua numerals and preserves the next byte" {
    var input = std.Io.Reader.fixed(" \t-0x1.fp2,0e+1!");
    try std.testing.expectEqual(-7.75, (try read(&input)).?.number);
    try std.testing.expectEqual(',', try input.takeByte());
    try std.testing.expectEqual(0.0, (try read(&input)).?.number);
    try std.testing.expectEqual('!', try input.peekByte());
    try std.testing.expect(try read(&input) == null);
    try std.testing.expectEqual('!', try input.takeByte());
    try std.testing.expect(try read(&input) == null);
}

test "malformed exponents and overlong numerals leave the first unconsumed byte" {
    var invalid = std.Io.Reader.fixed("1e+x");
    try std.testing.expect(try read(&invalid) == null);
    try std.testing.expectEqual('x', try invalid.peekByte());
    var long = std.Io.Reader.fixed("1" ** 201 ++ ",");
    try std.testing.expect(try read(&long) == null);
    try std.testing.expectEqual(1, (try read(&long)).?.integer);
    try std.testing.expectEqual(',', try long.peekByte());
}

test "a device failure after digits propagates to the caller" {
    const wire = @import("../../testing/tripwire.zig").module(enum { peek }, error{ReadFailed});
    const Device = struct {
        reader: std.Io.Reader,
        pub fn peekByte(self: *@This()) std.Io.Reader.Error!u8 {
            try wire.check(.peek);
            return self.reader.peekByte();
        }
        pub fn toss(self: *@This(), count: usize) void {
            self.reader.toss(count);
        }
    };
    var device: Device = .{ .reader = std.Io.Reader.fixed("12.3") };
    defer wire.reset();
    wire.errorAfter(.peek, error.ReadFailed, 2);
    try std.testing.expectError(error.ReadFailed, read(&device));
    try wire.end(.reset);
    try std.testing.expectEqual('.', try device.reader.peekByte());
}
