//! Math-library functions for the source interpreter.
//!
//! `Library(Core)` adapts shared numeric rules to the source engine's value
//! representation. The pseudo-random generator is state owned by this
//! library, while formatting and logarithm semantics are shared utilities.
const logarithm = @import("../../shared/math.zig").logarithm;

/// Math library implementations. Core supplies the runtime value types and
/// primitive operations, while the PRNG remains owned by this library.
pub fn Library(comptime Core: type) type {
    return struct {
        const State = Core.State;
        const Value = Core.Value;
        const std = @import("std");

        var prng_state: u64 = 123456789;

        fn pushNumber(dst: *Value, number: f64) void {
            Core.lualike_pushnumber(dst, number);
        }

        fn pushNil(dst: *Value) void {
            Core.lualike_pushnil(dst);
        }

        fn unary(args: [*]Value, n: i32, r: [*]Value, nr: *i32, comptime op: anytype) void {
            if (n < 1 or args[0].type != .number) {
                pushNil(&r[0]);
                nr.* = 1;
                return;
            }
            pushNumber(&r[0], op(args[0].payload.n));
            nr.* = 1;
        }

        pub fn stdMathAbs(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            unary(args, n, r, nr, struct {
                fn f(v: f64) f64 {
                    return @abs(v);
                }
            }.f);
        }
        pub fn stdMathFloor(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            unary(args, n, r, nr, struct {
                fn f(v: f64) f64 {
                    return @floor(v);
                }
            }.f);
        }
        pub fn stdMathCeil(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            unary(args, n, r, nr, struct {
                fn f(v: f64) f64 {
                    return @ceil(v);
                }
            }.f);
        }
        pub fn stdMathSin(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            unary(args, n, r, nr, struct {
                fn f(v: f64) f64 {
                    return @sin(v);
                }
            }.f);
        }
        pub fn stdMathCos(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            unary(args, n, r, nr, struct {
                fn f(v: f64) f64 {
                    return @cos(v);
                }
            }.f);
        }
        pub fn stdMathTan(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            unary(args, n, r, nr, struct {
                fn f(v: f64) f64 {
                    return @tan(v);
                }
            }.f);
        }
        pub fn stdMathSqrt(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            unary(args, n, r, nr, struct {
                fn f(v: f64) f64 {
                    return @sqrt(v);
                }
            }.f);
        }
        pub fn stdMathLog(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            unary(args, n, r, nr, struct {
                fn f(v: f64) f64 {
                    return logarithm(v, null);
                }
            }.f);
        }
        pub fn stdMathExp(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            unary(args, n, r, nr, struct {
                fn f(v: f64) f64 {
                    return @exp(v);
                }
            }.f);
        }
        pub fn stdMathAsin(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            unary(args, n, r, nr, std.math.asin);
        }
        pub fn stdMathAcos(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            unary(args, n, r, nr, std.math.acos);
        }
        pub fn stdMathAtan(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            unary(args, n, r, nr, std.math.atan);
        }
        pub fn stdMathAtan2(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 2 or args[0].type != .number or args[1].type != .number) {
                pushNil(&r[0]);
            } else {
                pushNumber(&r[0], std.math.atan2(args[0].payload.n, args[1].payload.n));
            }
            nr.* = 1;
        }
        pub fn stdMathMax(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 1) {
                pushNil(&r[0]);
                nr.* = 1;
                return;
            }
            const nn: usize = @intCast(n);
            var m = args[0].payload.n;
            for (1..nn) |i| if (args[i].type == .number and args[i].payload.n > m) {
                m = args[i].payload.n;
            };
            pushNumber(&r[0], m);
            nr.* = 1;
        }
        pub fn stdMathMin(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 1) {
                pushNil(&r[0]);
                nr.* = 1;
                return;
            }
            const nn: usize = @intCast(n);
            var m = args[0].payload.n;
            for (1..nn) |i| if (args[i].type == .number and args[i].payload.n < m) {
                m = args[i].payload.n;
            };
            pushNumber(&r[0], m);
            nr.* = 1;
        }
        pub fn stdMathDeg(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            unary(args, n, r, nr, struct {
                fn f(v: f64) f64 {
                    return v * 180.0 / std.math.pi;
                }
            }.f);
        }
        pub fn stdMathRad(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            unary(args, n, r, nr, struct {
                fn f(v: f64) f64 {
                    return v * std.math.pi / 180.0;
                }
            }.f);
        }
        pub fn stdMathFmod(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 2 or args[0].type != .number or args[1].type != .number) {
                pushNil(&r[0]);
                nr.* = 1;
                return;
            }
            pushNumber(&r[0], @rem(args[0].payload.n, args[1].payload.n));
            nr.* = 1;
        }
        pub fn stdMathRandom(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            prng_state ^= prng_state << 13;
            prng_state ^= prng_state >> 7;
            prng_state ^= prng_state << 17;
            const raw = @as(f64, @floatFromInt(prng_state & 0x7FFFFFFFFFFFFFFF)) / @as(f64, @floatFromInt(std.math.maxInt(u64)));
            if (n == 0) {
                pushNumber(&r[0], raw);
            } else if (n == 1 and args[0].type == .number) {
                const m: i64 = @intFromFloat(args[0].payload.n);
                pushNumber(&r[0], @floatFromInt(@as(i64, @intFromFloat(raw * @as(f64, @floatFromInt(m)))) + 1));
            } else if (n >= 2 and args[0].type == .number and args[1].type == .number) {
                const m: i64 = @intFromFloat(args[0].payload.n);
                const M: i64 = @intFromFloat(args[1].payload.n);
                const range = M - m + 1;
                pushNumber(&r[0], @floatFromInt(m + @as(i64, @intFromFloat(raw * @as(f64, @floatFromInt(range))))));
            } else pushNumber(&r[0], raw);
            nr.* = 1;
        }
        pub fn stdMathRandomseed(_: *State, args: [*]Value, n: i32, _: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n >= 1 and args[0].type == .number) prng_state = @bitCast(args[0].payload.n);
            nr.* = 0;
        }
        pub fn stdMathModf(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 1 or args[0].type != .number) {
                pushNil(&r[0]);
                nr.* = 1;
                return;
            }
            const v = args[0].payload.n;
            pushNumber(&r[0], @trunc(v));
            pushNumber(&r[1], v - @trunc(v));
            nr.* = 2;
        }
        pub fn stdMathTointeger(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 1 or args[0].type != .number) {
                pushNil(&r[0]);
                nr.* = 1;
                return;
            }
            const v = args[0].payload.n;
            const i: i64 = @intFromFloat(v);
            if (@as(f64, @floatFromInt(i)) == v) {
                pushNumber(&r[0], @floatFromInt(i));
            } else pushNil(&r[0]);
            nr.* = 1;
        }
        pub fn stdMathType(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 1) {
                pushNil(&r[0]);
                nr.* = 1;
                return;
            }
            if (args[0].type == .number) {
                const v = args[0].payload.n;
                const i: i64 = @intFromFloat(v);
                Core.lualike_pushstring(&r[0], null, @ptrCast(@constCast(if (@as(f64, @floatFromInt(i)) == v) "integer" else "float")), if (@as(f64, @floatFromInt(i)) == v) 7 else 5);
            } else pushNil(&r[0]);
            nr.* = 1;
        }
        pub fn stdMathUlt(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 2 or args[0].type != .number or args[1].type != .number) {
                pushNil(&r[0]);
                nr.* = 1;
                return;
            }
            const a: u64 = @bitCast(args[0].payload.n);
            const b: u64 = @bitCast(args[1].payload.n);
            Core.lualike_pushboolean(&r[0], a < b);
            nr.* = 1;
        }
    };
}
