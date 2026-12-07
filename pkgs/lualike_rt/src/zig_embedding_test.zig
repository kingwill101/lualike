//! Exercise the package import from a separate Zig module.
const std = @import("std");
const lua = @import("lualike_bytecode");

test "a Zig embedder provides a clock and retains native globals across chunks" {
    const Clock = struct {
        now: i64 = 42,
        fn call(raw: *anyopaque, op: lua.Service, args: []const lua.vm.Constant) anyerror!lua.vm.Constant {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqual(lua.Service.wall_clock, op);
            try std.testing.expectEqual(0, args.len);
            return .{ .integer = self.now };
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var clock: Clock = .{};
    var env: lua.vm.Environment = .{
        .allocator = std.testing.allocator,
        .host = .{ .context = &clock },
        .service_call = Clock.call,
        .service_mask = @as(u32, 1) << @intFromEnum(lua.Service.wall_clock),
    };
    defer env.deinit();
    try lua.vm.openLibraries(&env);
    const allocator = arena.allocator();
    const first = try lua.compiler.compile(allocator, "saved = os.time()");
    _ = try lua.vm.executeWithEnvironment(allocator, first.*, &env);
    clock.now = 43;
    const second = try lua.compiler.compile(allocator, "return os.time() - saved");
    const result = try lua.vm.executeWithEnvironment(allocator, second.*, &env);
    try std.testing.expectEqualDeep(lua.vm.Constant{ .integer = 1 }, result.?);
}
