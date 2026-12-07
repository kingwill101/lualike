//! Math functions for the typed bytecode VM.
const shared = @import("../../shared/base_operations.zig");
const logarithm = @import("../../shared/math.zig").logarithm;

pub fn Library(comptime Core: type) type {
    return struct {
        const std = @import("std");
        const Value = Core.Constant;
        const Op = enum { abs, floor, ceil, log, type, tointeger, modf, fmod, min, max, ult, sin, cos, tan, asin, acos, atan, deg, rad, sqrt, exp, pow, frexp, ldexp };

        fn fail(ctx: *Core.NativeContext) anyerror {
            ctx.environment.setError(.{ .string = "number expected" }) catch |err| return err;
            return error.LuaError;
        }
        fn badNumber(ctx: *Core.NativeContext, op: Op, index: usize, value: Value) anyerror {
            const message = std.fmt.allocPrint(ctx.allocator, "bad argument #{d} to '{s}' (number expected, got {s})", .{ index, @tagName(op), Core.diagnosticType(ctx.environment, value) }) catch |err| return err;
            ctx.environment.setError(.{ .string = message }) catch |err| return err;
            return error.LuaError;
        }
        fn number(ctx: *Core.NativeContext, op: Op, index: usize, value: Value) !f64 {
            return switch (value) {
                .integer => |n| @floatFromInt(n),
                .number => |n| n,
                .string => |s| switch (shared.parseNumber(s) catch return badNumber(ctx, op, index, value)) {
                    .integer => |n| @floatFromInt(n),
                    .number => |n| n,
                },
                else => badNumber(ctx, op, index, value),
            };
        }
        fn rounded(value: f64) Value {
            const whole = shared.integerFromFloat(value) catch return .{ .number = value };
            return .{ .integer = whole };
        }
        fn invoke(comptime op: Op, ctx: *Core.NativeContext, args: []const Value) ![]const Value {
            if (args.len == 0) {
                try ctx.environment.setError(.{ .string = "value expected" });
                return error.LuaError;
            }
            const value = args[0];
            const result: Value = switch (op) {
                .modf => blk: {
                    const n = try number(ctx, op, 1, value);
                    const whole = if (value == .integer) value else rounded(@trunc(n));
                    const fraction: f64 = if (value == .integer or std.math.isInf(n)) 0 else n - @trunc(n);
                    try ctx.output.append(ctx.environment.heap(), whole);
                    break :blk .{ .number = fraction };
                },
                .frexp => blk: {
                    const parts = std.math.frexp(try number(ctx, op, 1, value));
                    try ctx.output.append(ctx.environment.heap(), .{ .number = parts.significand });
                    break :blk .{ .integer = parts.exponent };
                },
                .ldexp => blk: {
                    if (args.len < 2) return fail(ctx);
                    const exponent = try integer(ctx, args[1]);
                    const bounded: i32 = @intCast(std.math.clamp(exponent, std.math.minInt(i32), std.math.maxInt(i32)));
                    break :blk .{ .number = std.math.ldexp(try number(ctx, op, 1, value), bounded) };
                },
                .min, .max => blk: {
                    var best = value;
                    for (args[1..]) |candidate| {
                        const order = if (candidate == .string and best == .string)
                            std.mem.order(u8, candidate.string, best.string)
                        else
                            (try Core.numericOrder(candidate, best)) orelse continue;
                        if (order == (if (op == .min) std.math.Order.lt else std.math.Order.gt)) best = candidate;
                    }
                    break :blk best;
                },
                .ult => blk: {
                    if (args.len < 2) return fail(ctx);
                    const a: u64 = @bitCast(try integer(ctx, value));
                    const b: u64 = @bitCast(try integer(ctx, args[1]));
                    break :blk .{ .boolean = a < b };
                },
                .fmod => blk: {
                    if (args.len < 2) return fail(ctx);
                    const right = args[1];
                    if (value == .integer and right == .integer) {
                        if (right.integer == 0) return error.IntegerDivisionByZero;
                        break :blk .{ .integer = if (right.integer == -1) 0 else @rem(value.integer, right.integer) };
                    }
                    break :blk .{ .number = @rem(try number(ctx, op, 1, value), try number(ctx, op, 2, right)) };
                },
                .sin => .{ .number = @sin(try number(ctx, op, 1, value)) },
                .cos => .{ .number = @cos(try number(ctx, op, 1, value)) },
                .tan => .{ .number = @tan(try number(ctx, op, 1, value)) },
                .asin => .{ .number = std.math.asin(try number(ctx, op, 1, value)) },
                .acos => .{ .number = std.math.acos(try number(ctx, op, 1, value)) },
                .atan => .{ .number = std.math.atan2(try number(ctx, op, 1, value), if (args.len > 1) try number(ctx, op, 2, args[1]) else 1) },
                .sqrt => .{ .number = @sqrt(try number(ctx, op, 1, value)) },
                .pow => if (args.len < 2) return fail(ctx) else .{ .number = std.math.pow(f64, try number(ctx, op, 1, value), try number(ctx, op, 2, args[1])) },
                .exp => .{ .number = @exp(try number(ctx, op, 1, value)) },
                .deg => .{ .number = (try number(ctx, op, 1, value)) * (180.0 / std.math.pi) },
                .rad => .{ .number = (try number(ctx, op, 1, value)) * (std.math.pi / 180.0) },
                .type => switch (value) {
                    .integer => .{ .string = "integer" },
                    .number => .{ .string = "float" },
                    else => .nil,
                },
                .tointeger => blk: {
                    const n = switch (value) {
                        .integer => |n| n,
                        .number => |n| shared.integerFromFloat(n) catch break :blk .nil,
                        .string => |s| shared.integerFromString(s) catch break :blk .nil,
                        else => break :blk .nil,
                    };
                    break :blk .{ .integer = n };
                },
                .abs => if (value == .integer)
                    .{ .integer = if (value.integer < 0) 0 -% value.integer else value.integer }
                else
                    .{ .number = @abs(try number(ctx, op, 1, value)) },
                .floor, .ceil => if (value == .integer) value else rounded(if (op == .floor) @floor(try number(ctx, op, 1, value)) else @ceil(try number(ctx, op, 1, value))),
                .log => .{ .number = logarithm(try number(ctx, op, 1, value), if (args.len > 1 and args[1] != .nil) try number(ctx, op, 2, args[1]) else null) },
            };
            try ctx.output.append(ctx.environment.heap(), result);
            return ctx.output.items;
        }
        fn integer(ctx: *Core.NativeContext, value: Value) !i64 {
            return switch (value) {
                .integer => |n| n,
                .number => |n| shared.integerFromFloat(n),
                .string => |s| shared.integerFromString(s),
                else => fail(ctx),
            };
        }
        fn random(ctx: *Core.NativeContext, args: []const Value) anyerror![]const Value {
            const rng = &ctx.environment.random;
            var value: Value = undefined;
            if (args.len == 0) {
                value = .{ .number = rng.float() };
            } else {
                if (args.len > 2) {
                    try ctx.environment.setError(.{ .string = "wrong number of arguments to 'random'" });
                    return error.LuaError;
                }
                const first = try integer(ctx, args[0]);
                if (args.len == 1 and first == 0) {
                    value = .{ .integer = @bitCast(rng.next()) };
                } else {
                    const low = if (args.len == 1) 1 else first;
                    const high = if (args.len == 1) first else try integer(ctx, args[1]);
                    if (low > high) {
                        try ctx.environment.setError(.{ .string = "interval is empty" });
                        return error.LuaError;
                    }
                    const ulow: u64 = @bitCast(low);
                    const uhigh: u64 = @bitCast(high);
                    value = .{ .integer = @bitCast(ulow +% rng.project(uhigh -% ulow)) };
                }
            }
            try ctx.output.append(ctx.environment.heap(), value);
            return ctx.output.items;
        }
        fn randomseed(ctx: *Core.NativeContext, args: []const Value) anyerror![]const Value {
            const rng = &ctx.environment.random;
            // Without host entropy, advance the per-session generator to obtain
            // a new reproducible seed pair. This is not cryptographic entropy.
            const first: u64 = if (args.len == 0) rng.next() else @bitCast(try integer(ctx, args[0]));
            const second: u64 = if (args.len == 0) rng.next() else if (args.len > 1) @bitCast(try integer(ctx, args[1])) else 0;
            rng.* = .init(first, second);
            try ctx.output.appendSlice(ctx.environment.heap(), &.{
                .{ .integer = @bitCast(first) }, .{ .integer = @bitCast(second) },
            });
            return ctx.output.items;
        }
        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            try table.set(.{ .string = "random" }, .{ .native = random });
            try table.set(.{ .string = "randomseed" }, .{ .native = randomseed });
            inline for (comptime std.meta.tags(Op)) |op| {
                const Function = struct {
                    fn call(ctx: *Core.NativeContext, args: []const Value) anyerror![]const Value {
                        return invoke(op, ctx, args);
                    }
                };
                try table.set(.{ .string = @tagName(op) }, .{ .native = Function.call });
            }
            // Lua keeps atan2 as an alias of the two-argument atan.
            try table.set(.{ .string = "atan2" }, table.get(.{ .string = "atan" }));
            try env.set("tointeger", table.get(.{ .string = "tointeger" }));
            try table.set(.{ .string = "mininteger" }, .{ .integer = std.math.minInt(i64) });
            try table.set(.{ .string = "maxinteger" }, .{ .integer = std.math.maxInt(i64) });
            try table.set(.{ .string = "huge" }, .{ .number = std.math.inf(f64) });
            try table.set(.{ .string = "pi" }, .{ .number = std.math.pi });
            try env.registerModule("math", table);
        }
    };
}
