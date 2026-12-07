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
    clock.now = -1;
    const before_epoch = try lua.compiler.compile(allocator, "return os.date('!*t').year");
    const year = try lua.vm.executeWithEnvironment(allocator, before_epoch.*, &env);
    try std.testing.expectEqualDeep(lua.vm.Constant{ .integer = 1969 }, year.?);
}

test "standalone streams seek and UTC dates use the target runtime types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: lua.vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try lua.vm.openLibraries(&env);
    const allocator = arena.allocator();
    const chunk = try lua.compiler.compile(allocator,
        \\local f = assert(io.tmpfile())
        \\assert(f:write("hello"))
        \\assert(f:seek("set", 1) == 1)
        \\local text = f:read(4)
        \\assert(f:close())
        \\local date = os.date("!*t", 0)
        \\local before = os.date("!*t", -1)
        \\assert(before.year == 1969 and before.month == 12 and before.day == 31)
        \\assert(before.hour == 23 and before.min == 59 and before.sec == 59)
        \\assert(before.wday == 4 and before.yday == 365 and not before.isdst)
        \\local leap = os.date("!*t", 951782400)
        \\assert(leap.year == 2000 and leap.month == 2 and leap.day == 29 and leap.yday == 60)
        \\local century = os.date("!*t", -2203891200)
        \\assert(century.year == 1900 and century.month == 3 and century.day == 1 and century.yday == 60)
        \\assert(not pcall(os.date, "!*t", math.maxinteger))
        \\return text == "ello" and date.year == 1970 and date.month == 1 and date.day == 1
    );
    const result = try lua.vm.executeWithEnvironment(allocator, chunk.*, &env);
    try std.testing.expectEqualDeep(lua.vm.Constant{ .boolean = true }, result.?);
}
