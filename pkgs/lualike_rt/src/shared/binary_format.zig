//! Fixed-width Lua binary-format fields. Variable strings/alignment directives
//! are rejected until implemented; they are never silently ignored.
const std = @import("std");
pub const Kind = enum { signed, unsigned, float, padding };
pub const Field = struct { kind: Kind, size: usize };
pub const Format = struct {
    bytes: []const u8,
    index: usize = 0,
    endian: std.builtin.Endian = @import("builtin").cpu.arch.endian(),

    pub fn next(self: *Format) !?Field {
        while (self.index < self.bytes.len) {
            const c = self.bytes[self.index];
            self.index += 1;
            switch (c) {
                ' ', '\t', '\n' => continue,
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
                else => {},
            }
            const kind: Kind = switch (c) {
                'b', 'h', 'l', 'j', 'i' => .signed,
                'B', 'H', 'L', 'J', 'I' => .unsigned,
                'f', 'd', 'n' => .float,
                'x' => .padding,
                else => return error.UnsupportedPackFormat,
            };
            var size: usize = switch (c) {
                'b', 'B', 'x' => 1,
                'h', 'H' => 2,
                'l', 'L' => @sizeOf(c_long),
                'i', 'I', 'f' => 4,
                else => 8,
            };
            if ((c == 'i' or c == 'I') and self.index < self.bytes.len and std.ascii.isDigit(self.bytes[self.index])) {
                size = 0;
                while (self.index < self.bytes.len and std.ascii.isDigit(self.bytes[self.index])) : (self.index += 1) {
                    size = size * 10 + self.bytes[self.index] - '0';
                    if (size > 8) return error.UnsupportedPackWidth;
                }
                if (size == 0) return error.UnsupportedPackWidth;
            }
            return .{ .kind = kind, .size = size };
        }
        return null;
    }
};
