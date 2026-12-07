//! Minimal portable `os` library backed only by HostServices.
//!
//! Process, locale, and filesystem operations stay out of the freestanding
//! target. The clock capability is enough for examples that seed `math.random`.
pub fn Library(comptime Core: type) type {
    return struct {
        const Value = Core.Constant;
        const Context = Core.NativeContext;

        fn time(ctx: *Context, _: []const Value) anyerror![]const Value {
            const value: Value = if (ctx.environment.provides(.wall_clock))
                try ctx.environment.service(.wall_clock, &.{})
            else
                .{ .integer = 0 };
            try ctx.output.append(ctx.environment.heap(), value);
            return ctx.output.items;
        }

        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            try table.set(.{ .string = "time" }, .{ .native = time });
            try env.registerModule("os", table);
        }
    };
}
