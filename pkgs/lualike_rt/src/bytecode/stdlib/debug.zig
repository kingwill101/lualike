//! Call-site names only. Other debug facilities remain explicitly unsupported.
const std = @import("std");
const numbers = @import("../../shared/base_operations.zig");

pub fn Library(comptime Core: type) type {
    return struct {
        fn getInfo(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len < 2 or args[1] != .string) return error.UnsupportedDebugOptions;
            for (args[1].string) |option| {
                if (option != 'n') return error.UnsupportedDebugOptions;
            }
            const info: ?Core.CallName = switch (args[0]) {
                .function, .native => .{},
                .integer => |level| try ctx.callName(level),
                .number => |level| try ctx.callName(try numbers.integerFromFloat(level)),
                else => return error.InvalidDebugLevel,
            };
            const value: Core.Constant = if (info) |name| blk: {
                const table = try ctx.environment.newTable();
                if (std.mem.indexOfScalar(u8, args[1].string, 'n') != null) {
                    if (name.name) |text| try table.set(.{ .string = "name" }, .{ .string = text });
                    try table.set(.{ .string = "namewhat" }, .{ .string = name.what });
                }
                break :blk .{ .table = table };
            } else .nil;
            try ctx.output.append(ctx.environment.heap(), value);
            return ctx.output.items;
        }

        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            try table.set(.{ .string = "getinfo" }, .{ .native = getInfo });
            try env.registerModule("debug", table);
        }
    };
}
