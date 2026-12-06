//! Lua's xoshiro256** generator and unbiased inclusive integer projection.
const std = @import("std");

pub const Random = struct {
    state: [4]u64,

    pub fn init(first: u64, second: u64) Random {
        var result = Random{ .state = .{ first, 0xff, second, 0 } };
        for (0..16) |_| _ = result.next();
        return result;
    }
    pub fn next(self: *Random) u64 {
        const s = &self.state;
        const result = std.math.rotl(u64, s[1] *% 5, 7) *% 9;
        const t = s[1] << 17;
        s[2] ^= s[0];
        s[3] ^= s[1];
        s[1] ^= s[2];
        s[0] ^= s[3];
        s[2] ^= t;
        s[3] = std.math.rotl(u64, s[3], 45);
        return result;
    }
    pub fn float(self: *Random) f64 {
        return @as(f64, @floatFromInt(self.next() >> 11)) * 0x1p-53;
    }
    pub fn project(self: *Random, inclusive_max: u64) u64 {
        var mask = inclusive_max;
        inline for (.{ 1, 2, 4, 8, 16, 32 }) |shift| mask |= mask >> shift;
        while (true) {
            const value = self.next() & mask;
            if (value <= inclusive_max) return value;
        }
    }
};

test "Lua random seed vector" {
    var random = Random.init(1007, 0);
    try std.testing.expectEqual(@as(u64, 0x7a7040a5a323c9d6), random.next());
    random = Random.init(1007, 0);
    try std.testing.expectEqual(@as(f64, @floatFromInt(@as(u64, 0x7a7040a5a323c9d6) >> 11)) * 0x1p-53, random.float());
}
