//! Copy a process environment value into runtime-owned memory.
const std = @import("std");
const builtin = @import("builtin");

pub fn get(allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    // Lua passes environment names as C strings.
    const key = std.mem.sliceTo(name, 0);
    if (key.len == 0) return null;
    if (builtin.os.tag == .windows) {
        const environment: std.process.Environ = .{ .block = .global };
        return environment.getAlloc(allocator, key) catch |err| switch (err) {
            error.EnvironmentVariableMissing, error.InvalidWtf8 => null,
            else => return err,
        };
    }
    const terminated = try allocator.dupeZ(u8, key);
    defer allocator.free(terminated);
    const value = std.c.getenv(terminated) orelse return null;
    return try allocator.dupe(u8, std.mem.span(value));
}

test "empty and missing environment names return nil without retaining allocations" {
    const a = std.testing.allocator;
    try std.testing.expect(try get(a, "") == null);
    try std.testing.expect(try get(a, "LUALIKE_MISSING_7924A3DE15") == null);
}

test "Windows environment values preserve Unicode and case-insensitive names" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const kernel = struct {
        extern "kernel32" fn SetEnvironmentVariableW([*:0]const u16, ?[*:0]const u16) callconv(.winapi) i32;
    };
    const key = std.unicode.utf8ToUtf16LeStringLiteral("LUALIKE_ENV_TEST_EAA515");
    const value = std.unicode.utf8ToUtf16LeStringLiteral("東京🌙");
    const previous = try get(std.testing.allocator, "LUALIKE_ENV_TEST_EAA515");
    defer if (previous) |bytes| std.testing.allocator.free(bytes);
    const restore = if (previous) |bytes| try std.unicode.wtf8ToWtf16LeAllocZ(std.testing.allocator, bytes) else null;
    defer if (restore) |wide| std.testing.allocator.free(wide);
    try std.testing.expect(kernel.SetEnvironmentVariableW(key, value) != 0);
    defer _ = kernel.SetEnvironmentVariableW(key, if (restore) |wide| wide.ptr else null);
    const found = (try get(std.testing.allocator, "lualike_env_test_eaa515\x00ignored")) orelse return error.MissingValue;
    defer std.testing.allocator.free(found);
    try std.testing.expectEqualStrings("東京🌙", found);
}
