//! Call-site names and Lua closure upvalue operations. Other debug facilities
//! remain explicitly unsupported.
const std = @import("std");
const numbers = @import("../../shared/base_operations.zig");

pub fn Library(comptime Core: type) type {
    return struct {
        fn getInfo(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len == 1 and args[0] == .integer) {
                const table = try ctx.environment.newTable();
                try table.set(.{ .string = "what" }, .{ .string = "C" });
                try ctx.output.append(ctx.environment.heap(), .{ .table = table });
                return ctx.output.items;
            }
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

        fn luaClosure(value: Core.Constant) !*Core.Closure {
            return if (value == .function) value.function else error.LuaFunctionExpected;
        }

        fn integer(value: Core.Constant) !i64 {
            return switch (value) {
                .integer => |n| n,
                .number => |n| try numbers.integerFromFloat(n),
                .string => |s| try numbers.integerFromString(s),
                else => return error.InvalidUpvalueIndex,
            };
        }

        fn upvalueIndex(closure: *Core.Closure, value: Core.Constant) !usize {
            const raw = try integer(value);
            if (raw < 1 or raw > closure.upvalues.len) return error.InvalidUpvalueIndex;
            return @intCast(raw - 1);
        }

        fn upvalueId(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len < 2) return error.InvalidUpvalueIdArguments;
            if (args[0] != .native and args[0] != .function) return error.LuaFunctionExpected;
            const raw = try integer(args[1]);
            if (args[0] == .native) {
                try ctx.output.append(ctx.environment.heap(), .nil);
                return ctx.output.items;
            }
            const closure = args[0].function;
            const result: Core.Constant = if (raw < 1 or raw > closure.upvalues.len)
                .nil
            else
                .{ .light_userdata = @intFromPtr(closure.upvalues[@intCast(raw - 1)]) };
            try ctx.output.append(ctx.environment.heap(), result);
            return ctx.output.items;
        }

        fn upvalueJoin(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len < 4) return error.InvalidUpvalueJoinArguments;
            const destination = try luaClosure(args[0]);
            const source = try luaClosure(args[2]);
            const destination_index = try upvalueIndex(destination, args[1]);
            const source_index = try upvalueIndex(source, args[3]);
            destination.upvalues[destination_index] = source.upvalues[source_index];
            _ = ctx;
            return &.{};
        }

        fn setMetatable(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len < 2 or (args[1] != .table and args[1] != .nil))
                return error.InvalidDebugSetMetatableArguments;
            const metatable: ?*Core.Table = if (args[1] == .table) args[1].table else null;
            if (metatable) |table| {
                if (table.get(.{ .string = "__gc" }) != .nil)
                    return error.UnsupportedFinalizers;
            }
            switch (args[0]) {
                .table => |table| table.metatable = metatable,
                .userdata => |value| value.metatable = metatable,
                .string => ctx.environment.string_metatable = metatable,
                .integer, .number => ctx.environment.number_metatable = metatable,
                .boolean => ctx.environment.boolean_metatable = metatable,
                .nil => ctx.environment.nil_metatable = metatable,
                .function, .native => ctx.environment.function_metatable = metatable,
                .light_userdata => ctx.environment.light_userdata_metatable = metatable,
                .thread => ctx.environment.thread_metatable = metatable,
            }
            try ctx.output.append(ctx.environment.heap(), args[0]);
            return ctx.output.items;
        }

        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            try table.set(.{ .string = "getinfo" }, .{ .native = getInfo });
            try table.set(.{ .string = "upvalueid" }, .{ .native = upvalueId });
            try table.set(.{ .string = "upvaluejoin" }, .{ .native = upvalueJoin });
            try table.set(.{ .string = "setmetatable" }, .{ .native = setMetatable });
            try env.registerModule("debug", table);
        }
    };
}
