//! Output capture for native bytecode tests.
const std = @import("std");
pub const TestOutput = struct {
    bytes: std.ArrayList(u8) = .empty,

    pub fn write(context: *anyopaque, bytes: []const u8) !void {
        const self: *TestOutput = @ptrCast(@alignCast(context));
        try self.bytes.appendSlice(std.testing.allocator, bytes);
    }

    pub fn deinit(self: *TestOutput) void {
        self.bytes.deinit(std.testing.allocator);
    }
};

test "output capture appends exact bytes across callback writes" {
    var output: TestOutput = .{};
    defer output.deinit();
    try TestOutput.write(&output, "a\x00");
    try TestOutput.write(&output, "");
    try TestOutput.write(&output, "\xff\n");
    try std.testing.expectEqualSlices(u8, &.{ 'a', 0, 255, '\n' }, output.bytes.items);
}
