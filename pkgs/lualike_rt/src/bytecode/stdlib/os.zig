//! Limited bytecode os library: exposes process CPU time through os.clock.
const std = @import("std");

pub fn Library(comptime Core: type) type {
    return struct {
        const Value = Core.Constant;

        fn clock(ctx: *Core.NativeContext, _: []const Value) anyerror![]const Value {
            // Zig 0.16 exposes clock_gettime and PROCESS_CPUTIME_ID through
            // std.c on Linux. Other targets must choose a real CPU-time source
            // explicitly rather than silently substituting a wall clock.
            if (comptime @import("builtin").target.os.tag == .linux) {
                var timestamp: std.c.timespec = undefined;
                if (std.c.clock_gettime(.PROCESS_CPUTIME_ID, &timestamp) != 0) {
                    try ctx.environment.setError(.{ .string = "os.clock failed" });
                    return error.LuaError;
                }
                const seconds = @as(f64, @floatFromInt(timestamp.sec)) +
                    @as(f64, @floatFromInt(timestamp.nsec)) / 1_000_000_000.0;
                try ctx.output.append(ctx.environment.heap(), .{ .number = seconds });
                return ctx.output.items;
            } else return error.UnsupportedProcessCpuClock;
        }

        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            try table.set(.{ .string = "clock" }, .{ .native = clock });
            try env.registerModule("os", table);
        }
    };
}

test "os.clock returns finite nonnegative process CPU timestamps" {
    if (@import("builtin").target.os.tag != .linux) return error.SkipZigTest;
    const Core = @import("../vm.zig");
    var env: Core.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try Library(Core).install(&env);
    const os = (try env.globalTable()).get(.{ .string = "os" });
    try std.testing.expect(os == .table);

    var output: std.ArrayList(Core.Constant) = .empty;
    defer output.deinit(env.heap());
    var ctx: Core.NativeContext = .{
        .environment = &env,
        .allocator = env.heap(),
        .output = &output,
    };
    _ = try Library(Core).clock(&ctx, &.{});
    const first = output.items[0].number;
    try std.testing.expect(first >= 0);
    try std.testing.expect(std.math.isFinite(first));

    output.clearRetainingCapacity();
    // Real CPU work, not a delay: a counter is volatile so the optimizer
    // cannot remove the loop.
    var work: u64 = 0;
    const work_ptr: *volatile u64 = &work;
    for (0..10_000_000) |i| {
        work_ptr.* +%= i;
    }
    std.mem.doNotOptimizeAway(work);
    _ = try Library(Core).clock(&ctx, &.{});
    const second = output.items[0].number;
    try std.testing.expect(second >= first);
    try std.testing.expect(std.math.isFinite(second));
    try std.testing.expect(second > first);
}
