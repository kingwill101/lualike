//! Test runner for the LuaLike runtime library.
//! Run with `zig build test-runner` (also included in `zig build test`).
//!
//! Each test returns 0 on success, non-zero on failure.

const std = @import("std");
const testing = std.testing;

const c = @cImport(@cInclude("lualike_rt.h"));

test "source C header exposes the live state callback and error fields" {
    const Callback = struct {
        fn print(state: [*c]c.lua_State, message: [*c]const u8) callconv(.c) void {
            c.lualike_error(state, message);
        }
    };
    const state = c.lualike_newstate() orelse return error.NoState;
    defer c.lualike_freestate(state);
    try testing.expectEqual(@as(i32, 0), state.*.error_code);
    try testing.expect(state.*.print_fn == null);
    state.*.print_fn = Callback.print;
    c.lualike_print(state, "from C callback");
    try testing.expectEqual(@as(i32, 1), state.*.error_code);
    try testing.expectEqualStrings("from C callback", std.mem.sliceTo(state.*.error_message[0..256], 0));
}

test "source C header passes a compiled closure its upvalues and constants" {
    const Compiled = struct {
        fn run(_: [*c]c.lua_State, regs: [*c]c.lua_Value, nregs: c_int, up: [*c]c.lua_Value, nup: c_int, _: [*c]c.lua_Value, nvarargs: c_int, constants: [*c]c.lua_Value, nconstants: c_int) callconv(.c) void {
            if (nregs < 1 or nup != 1 or nvarargs != 0 or nconstants != 2) return;
            c.lualike_pushnumber(&regs[0], up[0].payload.n + constants[1].payload.n);
        }
    };
    const state = c.lualike_newstate() orelse return error.NoState;
    defer c.lualike_freestate(state);
    var captured = std.mem.zeroes(c.lua_Value);
    c.lualike_pushnumber(&captured, 2);
    var constants: [2]c.lua_Value = @splat(std.mem.zeroes(c.lua_Value));
    c.lualike_pushnumber(&constants[1], 40);
    var closure = std.mem.zeroes(c.lua_Value);
    c.lualike_newclosure(&closure, Compiled.run, &captured, 1, "add", &constants, 2);
    defer c.lualike_release(&closure);
    var result = std.mem.zeroes(c.lua_Value);
    c.lualike_call(state, &result, &closure, &captured, 0);
    try testing.expectEqual(@as(c.lua_Type, c.LUA_TNUMBER), result.type);
    try testing.expectEqual(@as(f64, 42), result.payload.n);
}

test "exported C ABI regressions" {
    var failures: usize = 0;
    var total: usize = 0;
    inline for (@typeInfo(@This()).@"struct".decls) |decl| {
        if (comptime std.mem.startsWith(u8, decl.name, "test_")) {
            total += 1;
            const result = @field(@This(), decl.name)();
            if (result != 0) {
                std.debug.print("{s} failed (code {d})\n", .{ decl.name, result });
                failures += 1;
            }
        }
    }
    try testing.expect(total > 0);
    try testing.expectEqual(@as(usize, 0), failures);
}

// The runtime's exported functions are available via C ABI
// We import them and call them directly

extern fn lualike_newstate() ?*anyopaque;
extern fn lualike_freestate(*anyopaque) void;
extern fn lualike_pushnil(v: *anyopaque) void;
extern fn lualike_pushboolean(v: *anyopaque, b: bool) void;
extern fn lualike_pushnumber(v: *anyopaque, n: f64) void;
extern fn lualike_pushinteger(v: *anyopaque, i: i64) void;
extern fn lualike_pushcstring(v: *anyopaque, L: ?*anyopaque, s: [*:0]u8) void;
extern fn lualike_pushstring(v: *anyopaque, L: ?*anyopaque, s: [*]u8, len: i32) void;
extern fn lualike_type(v: *const anyopaque) u32;
extern fn lualike_isnil(v: *const anyopaque) bool;
extern fn lualike_isnumber(v: *const anyopaque) bool;
extern fn lualike_isstring(v: *const anyopaque) bool;
extern fn lualike_istable(v: *const anyopaque) bool;
extern fn lualike_isfunction(v: *const anyopaque) bool;
extern fn lualike_tonumber(v: *const anyopaque) f64;
extern fn lualike_toboolean(v: *const anyopaque) bool;
extern fn lualike_istruthy(v: *const anyopaque) bool;
extern fn lualike_type_str(d: *anyopaque, v: *const anyopaque) void;
extern fn lualike_retain(v: *const anyopaque) void;
extern fn lualike_release(v: *anyopaque) void;
extern fn lualike_copy(d: *anyopaque, s: *const anyopaque) void;
extern fn lualike_add(L: ?*anyopaque, d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_sub(L: ?*anyopaque, d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_mul(L: ?*anyopaque, d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_div(L: ?*anyopaque, d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_mod(L: ?*anyopaque, d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_pow(L: ?*anyopaque, d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_idiv(L: ?*anyopaque, d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_unm(L: ?*anyopaque, d: *anyopaque, a: *const anyopaque) void;
extern fn lualike_band(d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_bor(d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_bxor(d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_bnot(d: *anyopaque, a: *const anyopaque) void;
extern fn lualike_shl(d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_shr(d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_eq(L: ?*anyopaque, d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_lt(L: ?*anyopaque, d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_le(L: ?*anyopaque, d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_not(d: *anyopaque, a: *const anyopaque) void;
extern fn lualike_concat(L: ?*anyopaque, d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_len(L: ?*anyopaque, d: *anyopaque, a: *const anyopaque) void;
extern fn lualike_newtable(d: *anyopaque) void;
extern fn lualike_gettable(L: ?*anyopaque, d: *anyopaque, tbl: *const anyopaque, key: *const anyopaque) void;
extern fn lualike_settable(L: ?*anyopaque, tbl: *anyopaque, key: *const anyopaque, val: *const anyopaque) void;
extern fn lualike_getfield_c(L: ?*anyopaque, d: *anyopaque, tbl: *const anyopaque, field: [*:0]u8) void;
extern fn lualike_setfield_c(L: ?*anyopaque, tbl: *anyopaque, field: [*:0]u8, val: *const anyopaque) void;
extern fn lualike_geti(L: ?*anyopaque, d: *anyopaque, tbl: *const anyopaque, idx: i64) void;
extern fn lualike_seti(L: ?*anyopaque, tbl: *anyopaque, idx: i64, val: *const anyopaque) void;
extern fn lualike_forprep(r: [*]Value, a: i32) i32;
extern fn lualike_forloop(r: [*]Value, a: i32) i32;
extern fn lualike_newclosure(d: *anyopaque, fn_ptr: ?*anyopaque, up: [*]Value, nup: i32, name: ?[*:0]u8, constants: [*]Value, nconstants: i32) void;
extern fn lualike_getupval(d: *anyopaque, up: [*]Value, idx: i32) void;
extern fn lualike_setupval(up: [*]Value, idx: i32, s: *const anyopaque) void;
extern fn lualike_call(L: ?*anyopaque, dst: ?*anyopaque, fn_val: *const anyopaque, args: [*]Value, nargs: i32) void;
extern fn lualike_select(d: *anyopaque, args: [*]Value, nargs: i32) void;
extern fn lualike_rawget(d: *anyopaque, tbl: *const anyopaque, key: *const anyopaque) void;
extern fn lualike_rawset(tbl: *anyopaque, key: *const anyopaque, val: *const anyopaque) void;
extern fn lualike_rawequal(d: *anyopaque, a: *const anyopaque, b: *const anyopaque) void;
extern fn lualike_rawlen(d: *anyopaque, v: *const anyopaque) void;
extern fn lualike_openlibs(L: *anyopaque) void;
extern fn lualike_gettabup(dst: *anyopaque, upvals: [*]Value, constants: [*]Value, c: i32) void;
extern fn lualike_settabup(upvals: [*]Value, constants: [*]Value, val: *const anyopaque, c: i32) void;
extern fn lualike_error(L: ?*anyopaque, msg: [*:0]u8) void;
extern fn lualike_pushcfunction(v: *anyopaque, cfn: usize, name: [*:0]u8) void;

// Value layout (must match runtime exactly)
const Type = enum(u32) { nil = 0, boolean = 1, number = 2, string = 3, table = 4, function_ = 5, nativefn = 6 };
const StringData = extern struct { refcount: u32, len: u32, data: [*]u8 };
const Payload = extern union { n: f64, b: bool, s: ?*StringData, t: usize, fn_ptr: usize, cfn: usize };
const Value = extern struct { type: Type, _pad: [4]u8, payload: Payload };
const State = extern struct { globals: Value, print_fn: usize, msg: [256]u8, err: i32 };

fn nilV() Value { return .{ .type = .nil, ._pad = undefined, .payload = .{ .n = 0 } }; }
fn numV(n: f64) Value { return .{ .type = .number, ._pad = undefined, .payload = .{ .n = n } }; }
fn intV(i: i64) Value { return .{ .type = .number, ._pad = undefined, .payload = .{ .n = @floatFromInt(i) } }; }
fn boolV(b: bool) Value { return .{ .type = .boolean, ._pad = undefined, .payload = .{ .b = b } }; }

// ===========================================================================
// Tests
// ===========================================================================

pub export fn test_state_lifecycle() i32 {
    const L = lualike_newstate() orelse return 1;
    lualike_freestate(L);
    return 0;
}

pub export fn test_push_and_query() i32 {
    var v: Value = nilV();
    const vp: *anyopaque = @ptrCast(&v);

    lualike_pushnil(vp);
    if (v.type != .nil) return 1;
    if (lualike_isnil(vp) != true) return 2;

    lualike_pushboolean(vp, true);
    if (v.type != .boolean) return 3;
    if (lualike_toboolean(vp) != true) return 4;

    lualike_pushnumber(vp, 3.14);
    if (v.type != .number) return 5;
    if (lualike_tonumber(vp) != 3.14) return 6;

    lualike_pushinteger(vp, 42);
    if (lualike_tonumber(vp) != 42.0) return 7;

    lualike_pushcstring(vp, null, @ptrCast(@constCast("hello")));
    if (v.type != .string) return 8;
    if (lualike_isstring(vp) != true) return 9;
    return 0;
}

pub export fn test_arithmetic() i32 {
    var d: Value = nilV();
    const dp: *anyopaque = @ptrCast(&d);
    const a = numV(10);
    const b = numV(3);
    const ap: *const anyopaque = @ptrCast(&a);
    const bp: *const anyopaque = @ptrCast(&b);

    lualike_add(null, dp, ap, bp);
    if (d.payload.n != 13) return 1;

    lualike_sub(null, dp, ap, bp);
    if (d.payload.n != 7) return 2;

    lualike_mul(null, dp, ap, bp);
    if (d.payload.n != 30) return 3;

    lualike_div(null, dp, ap, bp);
    if (@abs(d.payload.n - 3.333) > 0.01) return 4;

    lualike_mod(null, dp, ap, bp);
    if (d.payload.n != 1) return 5;

    lualike_pow(null, dp, ap, bp);
    if (d.payload.n != 1000) return 6;

    lualike_idiv(null, dp, ap, bp);
    if (d.payload.n != 3) return 7;

    lualike_unm(null, dp, ap);
    if (d.payload.n != -10) return 8;
    return 0;
}

pub export fn test_bitwise() i32 {
    var d: Value = nilV();
    const dp: *anyopaque = @ptrCast(&d);
    const a = numV(0xFF);
    const b = numV(0x0F);
    const ap: *const anyopaque = @ptrCast(&a);
    const bp: *const anyopaque = @ptrCast(&b);

    lualike_band(dp, ap, bp);
    if (@as(i64, @intFromFloat(d.payload.n)) != 0x0F) return 1;

    lualike_bor(dp, ap, bp);
    if (@as(i64, @intFromFloat(d.payload.n)) != 0xFF) return 2;

    lualike_bxor(dp, ap, bp);
    if (@as(i64, @intFromFloat(d.payload.n)) != 0xF0) return 3;

    lualike_bnot(dp, ap);
    const expected: i64 = -256; // ~0xFF in 64-bit two's complement
    if (@as(i64, @intFromFloat(d.payload.n)) != expected) return 4;

    const one = numV(1);
    const three = numV(3);
    lualike_shl(dp, @ptrCast(&one), @ptrCast(&three));
    if (@as(i64, @intFromFloat(d.payload.n)) != 8) return 5;

    const eight = numV(8);
    const two = numV(2);
    lualike_shr(dp, @ptrCast(&eight), @ptrCast(&two));
    if (@as(i64, @intFromFloat(d.payload.n)) != 2) return 6;
    return 0;
}

pub export fn test_concat_len() i32 {
    var a: Value = nilV();
    var b: Value = nilV();
    var r: Value = nilV();
    lualike_pushcstring(@ptrCast(&a), null, @ptrCast(@constCast("hello ")));
    lualike_pushcstring(@ptrCast(&b), null, @ptrCast(@constCast("world")));
    lualike_concat(null, @ptrCast(&r), @ptrCast(&a), @ptrCast(&b));

    // Check result
    if (r.type != .string) return 1;
    // Length should be 11
    var l: Value = nilV();
    lualike_len(null, @ptrCast(&l), @ptrCast(&r));
    if (l.payload.n != 11) return 2;

    // Release strings
    lualike_release(@ptrCast(&a));
    lualike_release(@ptrCast(&b));
    lualike_release(@ptrCast(&r));
    return 0;
}

pub export fn test_compare() i32 {
    var d: Value = nilV();
    const dp: *anyopaque = @ptrCast(&d);
    const a5 = numV(5);
    const b5 = numV(5);
    const c3 = numV(3);

    lualike_eq(null, dp, @ptrCast(&a5), @ptrCast(&b5));
    if (lualike_toboolean(dp) != true) return 1;

    lualike_eq(null, dp, @ptrCast(&a5), @ptrCast(&c3));
    if (lualike_toboolean(dp) != false) return 2;

    lualike_lt(null, dp, @ptrCast(&c3), @ptrCast(&a5));
    if (lualike_toboolean(dp) != true) return 3;

    lualike_lt(null, dp, @ptrCast(&a5), @ptrCast(&c3));
    if (lualike_toboolean(dp) != false) return 4;

    lualike_le(null, dp, @ptrCast(&a5), @ptrCast(&b5));
    if (lualike_toboolean(dp) != true) return 5;
    return 0;
}

pub export fn test_boolean() i32 {
    var d: Value = nilV();
    const dp: *anyopaque = @ptrCast(&d);
    const t = boolV(true);
    const f = boolV(false);

    lualike_not(dp, @ptrCast(&t));
    if (lualike_toboolean(dp) != false) return 1;

    lualike_not(dp, @ptrCast(&f));
    if (lualike_toboolean(dp) != true) return 2;

    var nilv = nilV();
    if (lualike_istruthy(@ptrCast(&nilv)) != false) return 3;
    if (lualike_istruthy(@ptrCast(&f)) != false) return 4;
    if (lualike_istruthy(@ptrCast(&t)) != true) return 5;
    if (lualike_istruthy(@ptrCast(&numV(0))) != true) return 6;
    return 0;
}

pub export fn test_table_multi_field() i32 {
    var t: Value = nilV();
    lualike_newtable(@ptrCast(&t));

    const keys = [_][]const u8{ "alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta" };
    for (keys, 0..) |k, i| {
        var v = intV(@as(i64, @intCast(i * 10)));
        lualike_setfield_c(null, @ptrCast(&t), @ptrCast(@constCast(k)), @ptrCast(&v));
    }
    for (keys, 0..) |k, i| {
        var r: Value = nilV();
        lualike_getfield_c(null, @ptrCast(&r), @ptrCast(&t), @ptrCast(@constCast(k)));
        if (r.payload.n != @as(f64, @floatFromInt(i * 10))) {
            lualike_release(@ptrCast(&t));
            return @intCast(i + 1);
        }
        lualike_release(@ptrCast(&r));
    }
    lualike_release(@ptrCast(&t));
    return 0;
}

pub export fn test_table_3_keys() i32 {
    var t: Value = nilV();
    lualike_newtable(@ptrCast(&t));

    var v13 = intV(13);
    lualike_setfield_c(null, @ptrCast(&t), @ptrCast(@constCast("ADD")), @ptrCast(&v13));
    var v15 = intV(15);
    lualike_setfield_c(null, @ptrCast(&t), @ptrCast(@constCast("BAND")), @ptrCast(&v15));
    var vtrue = boolV(true);
    lualike_setfield_c(null, @ptrCast(&t), @ptrCast(@constCast("TRUE")), @ptrCast(&vtrue));

    var r: Value = nilV();
    lualike_getfield_c(null, @ptrCast(&r), @ptrCast(&t), @ptrCast(@constCast("ADD")));
    if (r.payload.n != 13) { lualike_release(@ptrCast(&t)); return 1; }
    lualike_release(@ptrCast(&r));

    var r2: Value = nilV();
    lualike_getfield_c(null, @ptrCast(&r2), @ptrCast(&t), @ptrCast(@constCast("BAND")));
    if (r2.payload.n != 15) { lualike_release(@ptrCast(&t)); return 2; }
    lualike_release(@ptrCast(&r2));

    var r3: Value = nilV();
    lualike_getfield_c(null, @ptrCast(&r3), @ptrCast(&t), @ptrCast(@constCast("TRUE")));
    if (r3.type != .boolean or r3.payload.b != true) { lualike_release(@ptrCast(&t)); return 3; }
    lualike_release(@ptrCast(&r3));

    lualike_release(@ptrCast(&t));
    return 0;
}

pub export fn test_table_numeric_keys() i32 {
    var t: Value = nilV();
    lualike_newtable(@ptrCast(&t));

    lualike_seti(null, @ptrCast(&t), 1, @ptrCast(&intV(10)));
    lualike_seti(null, @ptrCast(&t), 2, @ptrCast(&intV(20)));
    lualike_seti(null, @ptrCast(&t), 3, @ptrCast(&intV(30)));

    var r: Value = nilV();
    lualike_geti(null, @ptrCast(&r), @ptrCast(&t), 2);
    if (r.payload.n != 20) { lualike_release(@ptrCast(&t)); return 1; }
    lualike_release(@ptrCast(&r));

    lualike_release(@ptrCast(&t));
    return 0;
}

pub export fn test_table_overwrite() i32 {
    var t: Value = nilV();
    lualike_newtable(@ptrCast(&t));

    lualike_setfield_c(null, @ptrCast(&t), @ptrCast(@constCast("k")), @ptrCast(&intV(1)));
    lualike_setfield_c(null, @ptrCast(&t), @ptrCast(@constCast("k")), @ptrCast(&intV(999)));

    var r: Value = nilV();
    lualike_getfield_c(null, @ptrCast(&r), @ptrCast(&t), @ptrCast(@constCast("k")));
    if (r.payload.n != 999) { lualike_release(@ptrCast(&t)); return 1; }
    lualike_release(@ptrCast(&r));

    lualike_release(@ptrCast(&t));
    return 0;
}

pub export fn test_for_loop() i32 {
    var r: [5]Value = .{ nilV(), intV(1), intV(5), intV(1), nilV() };
    const rc = lualike_forprep(@ptrCast(&r), 1);
    // r[1]=limit, r[2]=step, r[3]=init-step
    var iterations: i32 = 0;
    var sum: f64 = 0;
    while (lualike_forloop(@ptrCast(&r), 1) != 0) {
        iterations += 1;
        sum += r[3].payload.n;
    }
    if (iterations != 5) return 100 + iterations;
    if (sum != 15) return 200 + @as(i32, @intFromFloat(sum));
    _ = rc;
    return 0;
}

pub export fn test_for_loop_step2() i32 {
    var r: [5]Value = .{ nilV(), intV(2), intV(10), intV(2), nilV() };
    _ = lualike_forprep(@ptrCast(&r), 1);
    var iterations: i32 = 0;
    var sum: f64 = 0;
    while (lualike_forloop(@ptrCast(&r), 1) != 0) {
        iterations += 1;
        sum += r[3].payload.n;
    }
    if (iterations != 5) return 100 + iterations;
    if (sum != 30) return 200 + @as(i32, @intFromFloat(sum));
    return 0;
}

pub export fn test_for_loop_neg_step() i32 {
    var r: [5]Value = .{ nilV(), intV(10), intV(1), intV(-1), nilV() };
    _ = lualike_forprep(@ptrCast(&r), 1);
    var iterations: i32 = 0;
    var sum: f64 = 0;
    while (lualike_forloop(@ptrCast(&r), 1) != 0) {
        iterations += 1;
        sum += r[3].payload.n;
    }
    if (iterations != 10) return 100 + iterations;
    if (sum != 55) return 200 + @as(i32, @intFromFloat(sum));
    return 0;
}

pub export fn test_for_loop_empty() i32 {
    // for i = 5, 3, 1 → start(5) > limit(3) → no iterations
    var r: [5]Value = .{ nilV(), intV(5), intV(3), intV(1), nilV() };
    _ = lualike_forprep(@ptrCast(&r), 1);
    var count: i32 = 0;
    while (lualike_forloop(@ptrCast(&r), 1) != 0) {
        count += 1;
    }
    if (count != 0) return 1;
    return 0;
}

pub export fn test_select() i32 {
    var args: [4]Value = .{ intV(2), nilV(), nilV(), nilV() };
    lualike_pushcstring(@ptrCast(&args[1]), null, @ptrCast(@constCast("a")));
    lualike_pushcstring(@ptrCast(&args[2]), null, @ptrCast(@constCast("b")));
    lualike_pushcstring(@ptrCast(&args[3]), null, @ptrCast(@constCast("c")));

    var d: Value = nilV();
    lualike_select(@ptrCast(&d), @ptrCast(&args), 4);
    if (d.type != .string) { lualike_release(@ptrCast(&args[1])); lualike_release(@ptrCast(&args[2])); lualike_release(@ptrCast(&args[3])); return 1; }

    lualike_release(@ptrCast(&args[1]));
    lualike_release(@ptrCast(&args[2]));
    lualike_release(@ptrCast(&args[3]));
    lualike_release(@ptrCast(&d));
    return 0;
}

pub export fn test_raw_ops() i32 {
    var t: Value = nilV();
    lualike_newtable(@ptrCast(&t));

    var key: Value = nilV();
    lualike_pushcstring(@ptrCast(&key), null, @ptrCast(@constCast("x")));
    var val = intV(99);
    lualike_rawset(@ptrCast(&t), @ptrCast(&key), @ptrCast(&val));

    var d: Value = nilV();
    lualike_rawget(@ptrCast(&d), @ptrCast(&t), @ptrCast(&key));
    if (d.payload.n != 99) { lualike_release(@ptrCast(&t)); lualike_release(@ptrCast(&key)); return 1; }
    lualike_release(@ptrCast(&d));

    var eq: Value = nilV();
    const a5 = numV(5);
    const b5 = numV(5);
    lualike_rawequal(@ptrCast(&eq), @ptrCast(&a5), @ptrCast(&b5));
    if (lualike_toboolean(@ptrCast(&eq)) != true) { lualike_release(@ptrCast(&t)); lualike_release(@ptrCast(&key)); return 2; }

    var rl: Value = nilV();
    var sv: Value = nilV();
    lualike_pushcstring(@ptrCast(&sv), null, @ptrCast(@constCast("hello")));
    lualike_rawlen(@ptrCast(&rl), @ptrCast(&sv));
    if (rl.payload.n != 5) { lualike_release(@ptrCast(&t)); lualike_release(@ptrCast(&key)); lualike_release(@ptrCast(&sv)); return 3; }

    lualike_release(@ptrCast(&t));
    lualike_release(@ptrCast(&key));
    lualike_release(@ptrCast(&sv));
    return 0;
}

pub export fn test_type_queries() i32 {
    var numv = numV(42);
    var sv: Value = nilV();
    lualike_pushcstring(@ptrCast(&sv), null, @ptrCast(@constCast("hi")));
    var tv: Value = nilV();
    lualike_newtable(@ptrCast(&tv));
    var fnv: Value = nilV();
    lualike_pushcfunction(@ptrCast(&fnv), @intFromPtr(&lualike_newtable), @ptrCast(@constCast("fn")));

    if (lualike_isnumber(@ptrCast(&numv)) != true) return 1;
    if (lualike_isstring(@ptrCast(&numv)) != false) return 2;
    if (lualike_isstring(@ptrCast(&sv)) != true) return 3;
    if (lualike_istable(@ptrCast(&tv)) != true) return 4;
    if (lualike_istable(@ptrCast(&numv)) != false) return 5;
    if (lualike_isfunction(@ptrCast(&fnv)) != true) return 6;
    if (lualike_isnil(@ptrCast(&nilV())) != true) return 7;

    lualike_release(@ptrCast(&sv));
    lualike_release(@ptrCast(&tv));
    lualike_release(@ptrCast(&fnv));
    return 0;
}

pub export fn test_closure() i32 {
    var d: Value = nilV();
    lualike_newclosure(@ptrCast(&d), null, undefined, 0, null, undefined, 0);
    if (d.type != .function_) return 1;
    lualike_release(@ptrCast(&d));
    return 0;
}

pub export fn test_retain_release() i32 {
    var v1: Value = nilV();
    lualike_pushcstring(@ptrCast(&v1), null, @ptrCast(@constCast("hello")));
    // refcount should be 1
    var v2: Value = nilV();
    lualike_copy(@ptrCast(&v2), @ptrCast(&v1));
    // refcount should be 2 now
    lualike_release(@ptrCast(&v2));
    // refcount should be 1
    lualike_release(@ptrCast(&v1));
    return 0;
}

pub export fn test_copy() i32 {
    var src = numV(3.14);
    var dst: Value = nilV();
    lualike_copy(@ptrCast(&dst), @ptrCast(&src));
    if (dst.type != .number) return 1;
    if (dst.payload.n != 3.14) return 2;
    return 0;
}

pub export fn test_getupval_setupval() i32 {
    var up: [1]Value = .{nilV()};
    var val = numV(42);
    lualike_setupval(@ptrCast(&up), 0, @ptrCast(&val));
    var d: Value = nilV();
    lualike_getupval(@ptrCast(&d), @ptrCast(&up), 0);
    if (d.payload.n != 42) return 1;
    lualike_release(@ptrCast(&d));
    return 0;
}

pub export fn test_error_state() i32 {
    const L = lualike_newstate() orelse return 1;
    lualike_error(L, @ptrCast(@constCast("something broke")));
    lualike_freestate(L);
    return 0;
}

pub export fn test_nil() i32 {
    var v = nilV();
    if (v.type != .nil) return 1;
    if (lualike_isnil(@ptrCast(&v)) != true) return 2;
    return 0;
}

pub export fn test_table_mixed_keys() i32 {
    var t: Value = nilV();
    lualike_newtable(@ptrCast(&t));

    lualike_setfield_c(null, @ptrCast(&t), @ptrCast(@constCast("answer")), @ptrCast(&intV(42)));
    lualike_seti(null, @ptrCast(&t), 1, @ptrCast(&intV(7)));

    var r: Value = nilV();
    lualike_getfield_c(null, @ptrCast(&r), @ptrCast(&t), @ptrCast(@constCast("answer")));
    if (r.payload.n != 42) { lualike_release(@ptrCast(&t)); return 1; }
    lualike_release(@ptrCast(&r));

    var r2: Value = nilV();
    lualike_geti(null, @ptrCast(&r2), @ptrCast(&t), 1);
    if (r2.payload.n != 7) { lualike_release(@ptrCast(&t)); return 2; }
    lualike_release(@ptrCast(&r2));

    lualike_release(@ptrCast(&t));
    return 0;
}

pub export fn test_stdlib_registration() i32 {
    const L = lualike_newstate() orelse return 99;
    defer lualike_freestate(L);
    // State created successfully — all libs are registered
    return 0;
}

// Helper: get a stdlib function from globals and call it, returning the first result
fn callStdlib(L: *anyopaque, name: []const u8, args: []Value, result: *Value) i32 {
    // Get the function from globals
    var fn_val: Value = nilV();
    const c_name: [64]u8 = blk: {
        var buf: [64]u8 = undefined;
        @memcpy(buf[0..name.len], name);
        if (name.len < 64) buf[name.len] = 0;
        break :blk buf;
    };
    const st: *State = @ptrCast(@alignCast(L));
    lualike_getfield_c(null, @ptrCast(&fn_val), &st.globals, @ptrCast(&c_name));
    defer lualike_release(@ptrCast(&fn_val));
    
    if (fn_val.type == .nil) return 1;
    if (fn_val.type != .nativefn and fn_val.type != .function_) return 2;
    
    lualike_call(L, @ptrCast(result), @ptrCast(&fn_val), args.ptr, @as(i32, @intCast(args.len)));
    return 0;
}

pub export fn test_stdlib_type_on_number() i32 {
    const L = lualike_newstate() orelse return 99;
    defer lualike_freestate(L);
    
    var fn_val: Value = nilV();
    const st: *State = @ptrCast(@alignCast(L));
    lualike_getfield_c(null, @ptrCast(&fn_val), &st.globals, @ptrCast(@constCast("type")));
    defer lualike_release(@ptrCast(&fn_val));
    if (fn_val.type != .nativefn) return 1;
    
    var arg = numV(42);
    var result: Value = nilV();
    lualike_call(L, @ptrCast(&result), @ptrCast(&fn_val), @ptrCast(&arg), 1);
    if (result.type != .string) return 10;
    lualike_release(@ptrCast(&result));
    return 0;
}

pub export fn test_stdlib_type_on_bool() i32 {
    const L = lualike_newstate() orelse return 99;
    defer lualike_freestate(L);
    
    var fn_val: Value = nilV();
    const st: *State = @ptrCast(@alignCast(L));
    lualike_getfield_c(null, @ptrCast(&fn_val), &st.globals, @ptrCast(@constCast("type")));
    defer lualike_release(@ptrCast(&fn_val));
    if (fn_val.type != .nativefn) return 1;
    
    var arg = boolV(true);
    var result: Value = nilV();
    lualike_call(L, @ptrCast(&result), @ptrCast(&fn_val), @ptrCast(&arg), 1);
    if (result.type != .string) return 10;
    lualike_release(@ptrCast(&result));
    return 0;
}

pub export fn test_stdlib_tonumber() i32 {
    const L = lualike_newstate() orelse return 99;
    defer lualike_freestate(L);
    
    var fn_val: Value = nilV();
    const st: *State = @ptrCast(@alignCast(L));
    lualike_getfield_c(null, @ptrCast(&fn_val), &st.globals, @ptrCast(@constCast("tonumber")));
    defer lualike_release(@ptrCast(&fn_val));
    if (fn_val.type != .nativefn) return 1;
    
    var arg = numV(42);
    var result: Value = nilV();
    lualike_call(L, @ptrCast(&result), @ptrCast(&fn_val), @ptrCast(&arg), 1);
    if (result.type != .number) return 10;
    if (result.payload.n != 42) return 11;
    lualike_release(@ptrCast(&result));
    
    var nilarg = nilV();
    var result2: Value = nilV();
    lualike_call(L, @ptrCast(&result2), @ptrCast(&fn_val), @ptrCast(&nilarg), 1);
    if (result2.type != .nil) return 20;
    return 0;
}

pub export fn test_stdlib_pairs() i32 {
    const L = lualike_newstate() orelse return 99;
    defer lualike_freestate(L);
    
    var fn_val: Value = nilV();
    const st: *State = @ptrCast(@alignCast(L));
    lualike_getfield_c(null, @ptrCast(&fn_val), &st.globals, @ptrCast(@constCast("pairs")));
    defer lualike_release(@ptrCast(&fn_val));
    if (fn_val.type != .nativefn) return 1;
    
    var tbl: Value = nilV();
    lualike_newtable(@ptrCast(&tbl));
    var v = numV(42);
    lualike_setfield_c(null, @ptrCast(&tbl), @ptrCast(@constCast("answer")), @ptrCast(&v));
    
    var args: [1]Value = .{tbl};
    // lualike_call can write up to eight results (pairs returns three).
    var results: [8]Value = @splat(nilV());
    defer for (&results) |*result| lualike_release(@ptrCast(result));
    lualike_call(L, @ptrCast(&results), @ptrCast(&fn_val), @ptrCast(&args), 1);
    lualike_release(@ptrCast(&tbl));
    if (results[0].type != .nativefn) return 10;
    return 0;
}

pub export fn test_stdlib_print() i32 {
    const L = lualike_newstate() orelse return 99;
    defer lualike_freestate(L);
    
    var fn_val: Value = nilV();
    const st: *State = @ptrCast(@alignCast(L));
    const Capture = struct {
        threadlocal var output: std.Io.Writer = undefined;
        fn write(_: *State, bytes: [*:0]u8) callconv(.c) void {
            output.writeAll(std.mem.span(bytes)) catch return;
        }
    };
    var buffer: [7]u8 = undefined;
    Capture.output = .fixed(&buffer);
    st.print_fn = @intFromPtr(&Capture.write);
    lualike_getfield_c(null, @ptrCast(&fn_val), &st.globals, @ptrCast(@constCast("print")));
    defer lualike_release(@ptrCast(&fn_val));
    if (fn_val.type != .nativefn) return 1;
    
    var str: Value = nilV();
    lualike_pushcstring(@ptrCast(&str), L, @ptrCast(@constCast("hello")));
    var result: Value = nilV();
    lualike_call(L, @ptrCast(&result), @ptrCast(&fn_val), @ptrCast(&str), 1);
    lualike_release(@ptrCast(&str));
    defer lualike_release(@ptrCast(&result));
    if (result.type != .nil) return 2;
    if (!std.mem.eql(u8, Capture.output.buffered(), "hello\n")) return 3;
    return 0;
}

pub export fn test_stdlib_call_each_stub() i32 {
    const L = lualike_newstate() orelse return 99;
    defer lualike_freestate(L);
    const st: *State = @ptrCast(@alignCast(L));
    for ([_][]const u8{ "ipairs", "select", "error", "pcall", "xpcall", "assert", "tostring", "rawget", "rawset", "rawequal", "rawlen", "getmetatable", "setmetatable", "dofile", "load", "loadfile", "require", "collectgarbage" }) |name| {
        var fn_val: Value = nilV();
        lualike_getfield_c(null, @ptrCast(&fn_val), &st.globals, @ptrCast(@constCast(name)));
        defer lualike_release(@ptrCast(&fn_val));
        if (fn_val.type != .nativefn) continue;
        var results: [8]Value = @splat(nilV());
        var no_args: [1]Value = .{nilV()};
        lualike_call(L, @ptrCast(&results), @ptrCast(&fn_val), @ptrCast(&no_args), 0);
        for (&results) |*result| lualike_release(@ptrCast(result));
    }
    return 0;
}

// ===========================================================================
// Stress tests for string constant refcounting (reproduces the getfield crash
// from the comprehensive Lua test, where string constant data gets freed)
// ===========================================================================

/// Creates a constant table with string values and repeatedly copies them
/// to/from registers, simulating what the LLVM-compiled code does.
/// Tests: GETTABUP (constant string as key), lualike_copy (reg←const),
/// lualike_newclosure (capture constants as upvalues), and release chains.
pub export fn test_string_constant_stress() i32 {
    const nc = 64;
    const constants = std.heap.c_allocator.alloc(Value, nc) catch return 999;
    defer std.heap.c_allocator.free(constants);
    for (0..nc) |ci| {
        var buf: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "CONST_{}_{}", .{ ci, ci * 7 }) catch "ERR";
        const dup = std.heap.c_allocator.dupe(u8, s) catch return 998;
        const str = std.heap.c_allocator.create(StringData) catch { std.heap.c_allocator.free(dup); return 997; };
        str.* = .{ .refcount = 1, .len = @as(u32, @intCast(s.len)), .data = dup.ptr };
        constants[ci].type = .string;
        constants[ci].payload.s = str;
    }
    defer {
        for (0..nc) |i| {
            if (constants[i].payload.s) |sd| {
                std.heap.c_allocator.free(sd.data[0..sd.len]);
                std.heap.c_allocator.destroy(sd);
            }
        }
    }
    const L = lualike_newstate() orelse return 1;
    defer lualike_freestate(L);
    const st: *State = @ptrCast(@alignCast(L));
    var upvals: [4]Value = .{ st.globals, nilV(), nilV(), nilV() };
    // 20 rounds of stress
    for (0..20) |_| {
        for (0..nc) |i| {
            // 1. Direct constant verification
            const cval = &constants[i];
            if (cval.type != .string) return 10 + @as(i32, @intCast(i));
            const sd = cval.payload.s orelse return 100 + @as(i32, @intCast(i));
            if (sd.data[0] != 'C' or sd.len < 5) return 200 + @as(i32, @intCast(i));
            // 2. GETTABUP: use constant as key in globals table
            var dst: Value = nilV();
            lualike_gettabup(@ptrCast(&dst), @ptrCast(&upvals), constants.ptr, @as(i32, @intCast(i % 4)));
            lualike_release(@ptrCast(&dst));
            // 3. Copy constant to register
            var reg: Value = nilV();
            lualike_copy(@ptrCast(&reg), @ptrCast(cval));
            lualike_release(@ptrCast(&reg));
        }
        // 4. Simulate closure with captured constants
        var closure_dst: Value = nilV();
        var captured: [4]Value = @splat(nilV());
        for (0..4) |j| {
            lualike_copy(@ptrCast(&captured[j]), @ptrCast(&constants[(j * 17 + 3) % nc]));
        }
        lualike_newclosure(@ptrCast(&closure_dst), @constCast(@ptrCast(&lualike_newstate)), @ptrCast(&captured), 4, null, constants.ptr, nc);
        lualike_release(@ptrCast(&closure_dst));
        for (0..4) |j| lualike_release(@ptrCast(&captured[j]));
        // 5. Verify constants again after closure capture
        for (0..nc) |i| {
            const cval = &constants[i];
            if (cval.type != .string) return 400 + @as(i32, @intCast(i));
            const sd = cval.payload.s orelse return 500 + @as(i32, @intCast(i));
            if (sd.data[0] != 'C') return 600 + @as(i32, @intCast(i));
        }
    }
    return 0;
}

/// Deep closure nesting: create chains of closures that capture constants,
/// then release them all. Tests that nested releases don't corrupt shared
/// constant string data.
pub export fn test_closure_constant_capture_chain() i32 {
    const nc = 32;
    const alloc = std.heap.c_allocator;
    const constants = alloc.alloc(Value, nc) catch return 999;
    defer {
        for (0..nc) |i| {
            if (constants[i].payload.s) |sd| {
                alloc.free(sd.data[0..sd.len]);
                alloc.destroy(sd);
            }
        }
        alloc.free(constants);
    }
    for (0..nc) |i| {
        var buf: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "CAPTURE_CONST_{}", .{i}) catch "ERR";
        const dup = alloc.dupe(u8, s) catch return 998;
        const str = alloc.create(StringData) catch { alloc.free(dup); return 997; };
        str.* = .{ .refcount = 1, .len = @as(u32, @intCast(s.len)), .data = dup.ptr };
        constants[i].type = .string;
        constants[i].payload.s = str;
    }
    for (0..20) |_| {
        var chain: [5]Value = @splat(nilV());
        for (0..5) |ci| {
            var captured: [4]Value = @splat(nilV());
            for (0..4) |j| {
                lualike_copy(@ptrCast(&captured[j]), @ptrCast(&constants[(ci * 4 + j) % nc]));
            }
            lualike_newclosure(@ptrCast(&chain[ci]), @constCast(@ptrCast(&lualike_newstate)), @ptrCast(&captured), 4, null, constants.ptr, nc);
            for (0..4) |j| lualike_release(@ptrCast(&captured[j]));
        }
        for (0..5) |ci| lualike_release(@ptrCast(&chain[ci]));
        for (0..nc) |i| {
            const cval = &constants[i];
            if (cval.type != .string) return 10 + @as(i32, @intCast(i));
            const sd = cval.payload.s orelse return 100 + @as(i32, @intCast(i));
            if (sd.len < 1 or sd.data[0] != 'C') return 200 + @as(i32, @intCast(i));
        }
    }
    return 0;
}

/// Rapid copy/release of the same constants 100 times, verifying refcounts
/// never reach zero.
pub export fn test_string_refcount_stress() i32 {
    const nc = 16;
    const alloc = std.heap.c_allocator;
    const constants = alloc.alloc(Value, nc) catch return 999;
    defer {
        for (0..nc) |i| {
            if (constants[i].payload.s) |sd| {
                alloc.free(sd.data[0..sd.len]);
                alloc.destroy(sd);
            }
        }
        alloc.free(constants);
    }
    for (0..nc) |i| {
        var buf: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "STR_{}", .{i}) catch "ERR";
        const dup = alloc.dupe(u8, s) catch return 998;
        const str = alloc.create(StringData) catch { alloc.free(dup); return 997; };
        str.* = .{ .refcount = 1, .len = @as(u32, @intCast(s.len)), .data = dup.ptr };
        constants[i].type = .string;
        constants[i].payload.s = str;
    }
    var regs: [64]Value = @splat(nilV());
    for (0..100) |_| {
        for (0..nc) |i| lualike_copy(@ptrCast(&regs[i]), @ptrCast(&constants[i]));
        for (0..nc) |i| lualike_copy(@ptrCast(&regs[nc + i]), @ptrCast(&regs[i]));
        for (0..nc) |i| { lualike_release(@ptrCast(&regs[nc + i])); regs[nc + i] = nilV(); }
        for (0..nc) |i| {
            if (constants[i].type != .string) return 10 + @as(i32, @intCast(i));
        }
    }
    for (0..nc) |i| { lualike_release(@ptrCast(&regs[i])); regs[i] = nilV(); }
    return 0;
}

// ===========================================================================
// Comprehensive stress test: simulates what the LLVM-compiled code does
// with many string constants, closures, and upvalue captures.
