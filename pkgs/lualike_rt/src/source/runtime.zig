//! Source-engine session, parser bridge, and C-compatible source ABI.
//!
//! This is the native source interpreter. It owns the source engine's value
//! representation and libraries and is intentionally separate from the
//! register bytecode VM. The bytecode engine may share frontend and utility
//! modules, but source execution never relies on bytecode execution as an
//! implicit fallback.
//!
//! The session layer owns process-facing state and the allocator used by the
//! source runtime. Exported ABI calls retain only the result data promised by
//! the ABI; borrowed input pointers are valid for the duration of the call.
const std = @import("std");
const mem = std.mem;
const pattern = @import("../shared/pattern.zig");
const string_patterns = @import("stdlib/string_patterns.zig").Library(@This());
pub const parser = @import("../frontend/parser.zig");
const bytecode = @import("../bytecode/vm.zig");
const base_lib = @import("stdlib/base.zig").Library(@This());
const debug_lib = @import("stdlib/debug.zig").Library(@This());
const utf8_lib = @import("stdlib/utf8.zig").Library(@This());
const math_lib = @import("stdlib/math.zig").Library(@This());
const io_lib = @import("stdlib/io.zig").Library(@This());
const os_lib = @import("stdlib/os.zig").Library(@This());
const table_lib = @import("stdlib/table.zig").Library(@This());
const string_lib = @import("stdlib/string.zig").Library(@This());
const package_lib = @import("stdlib/package.zig").Library(@This());

/// Allocator. Uses c_allocator (backs to malloc/free via -lc).
pub const Alloc = std.heap.c_allocator;

/// Discriminant tag for the lualike value system.
///
pub const Type = enum(u32) { nil = 0, boolean = 1, number = 2, string = 3, table = 4, function_ = 5, nativefn = 6, interpreted = 7 };

/// Function signature for native (C ABI) functions that can be called from lualike.
///
pub const NativeFn = *const fn (*State, [*]Value, i32, [*]Value, i32, *i32) callconv(.c) void;

/// Tagged union that holds the concrete payload of a [`Value`].
///
pub const Payload = extern union { n: f64, b: bool, s: ?*String, t: usize, fn_ptr: usize, cfn: usize };

/// A Lua-like tagged value.
///
pub const Value = extern struct { type: Type, _pad: [4]u8 = [_]u8{0} ** 4, payload: Payload };

/// Function signature for LLVM-compiled Lua function bodies.
///
pub const CompiledFn = *const fn (*State, [*]Value, i32, [*]Value, i32, [*]Value, i32, [*]Value, i32) callconv(.c) void;

/// The top-level Lua-like execution state.
///
pub const State = extern struct { globals: Value, print_fn: ?*const fn (*State, [*:0]u8) callconv(.c) void, msg: [256]u8 = [_]u8{0} ** 256, err: i32 = 0, package_context: ?*anyopaque = null, io_context: ?*@import("stdlib/io.zig").Files = null, default_input: u32 = 0, default_output: u32 = 1 };

/// Heap-allocated, reference-counted byte string.
///
pub const String = extern struct {
    refcount: u32,
    len: u32,
    data: [*]u8,
    fn init(bytes: []const u8) !*String {
        const s = try Alloc.create(String);
        errdefer Alloc.destroy(s);
        const buf = try Alloc.dupe(u8, bytes);
        s.* = .{ .refcount = 1, .len = @intCast(bytes.len), .data = buf.ptr };
        _gc_alloc_bytes +%= @sizeOf(String) + bytes.len;
        _gc_alloc_count +%= 1;
        return s;
    }
    fn deref(s: *String) void {
        s.refcount = s.refcount -% 1;
        if (s.refcount == 0) {
            Alloc.free(s.data[0..s.len]);
            _gc_alloc_bytes -%= @sizeOf(String) + s.len;
            Alloc.destroy(s);
            _gc_alloc_count -%= 1;
        }
    }
};

/// A Lua closure: a compiled function together with its captured upvalues.
///
pub const Closure = struct {
    refcount: u32,
    fn_ptr: ?CompiledFn,
    upvals: [*]Value,
    nupvals: i32,
    name: ?[*:0]u8,
    constants: [*]Value = undefined,
    nconstants: i32 = 0,
};

/// A Lua table — an associative array mapping string keys to [`Value`]s.
///
pub const Table = struct {
    refcount: u32,
    map: std.StringHashMapUnmanaged(Value),
    fn init() !*Table {
        const t = try Alloc.create(Table);
        errdefer Alloc.destroy(t);
        t.* = .{ .refcount = 1, .map = .{} };
        try t.map.ensureTotalCapacity(Alloc, 16);
        _gc_alloc_bytes +%= @sizeOf(Table) + 64;
        _gc_alloc_count +%= 1;
        return t;
    }
    fn deref(t: *Table) void {
        t.refcount = t.refcount -% 1;
        if (t.refcount == 0) {
            var it = t.map.iterator();
            while (it.next()) |e| {
                Alloc.free(e.key_ptr.*);
                release(e.value_ptr.*);
            }
            t.map.deinit(Alloc);
            Alloc.destroy(t);
            _gc_alloc_bytes -%= @sizeOf(Table) + 64;
            _gc_alloc_count -%= 1;
        }
    }
};

/// Returns a nil [`Value`] with undefined padding and payload.
///
pub fn nilV() Value {
    return .{ .type = .nil, ._pad = undefined, .payload = undefined };
}

/// Increments the reference count of the heap-allocated object held by `v`.
///
/// Increment the reference count of a heap-allocated object (string, table, or closure).
/// Does nothing for nil, boolean, number, or nativefn values.
fn retain(v: Value) void {
    const tag = @as(u32, @intFromEnum(v.type));
    if (tag == @intFromEnum(Type.string)) {
        if (v.payload.s) |s| s.refcount = s.refcount +% 1;
    } else if (tag == @intFromEnum(Type.table)) {
        if (v.payload.t != 0) {
            const t: *Table = @ptrFromInt(v.payload.t);
            t.refcount = t.refcount +% 1;
        }
    } else if (tag == @intFromEnum(Type.function_)) {
        if (v.payload.fn_ptr != 0) {
            const f: *Closure = @ptrFromInt(v.payload.fn_ptr);
            f.refcount = f.refcount +% 1;
        }
    }
}

/// Decrements the reference count of the heap-allocated object held by `v`,
/// freeing it when the count reaches zero.
///
/// Release a reference to a Closure — decrement refcount, release upvalues + name + struct at 0.
fn releaseClosure(c: *Closure) void {
    c.refcount -%= 1;
    if (c.refcount == 0) {
        const n_up = @as(usize, @intCast(c.nupvals));
        for (0..n_up) |i| release(c.upvals[i]);
        Alloc.free(c.upvals[0..n_up]);
        if (c.name) |nm| Alloc.free(mem.span(nm));
        Alloc.destroy(c);
        _gc_alloc_bytes -%= @sizeOf(Closure) + n_up * @sizeOf(Value);
        _gc_alloc_count -%= 1;
    }
}
/// Release one reference held by a value.
pub fn release(v: Value) void {
    const tag = @as(u32, @intFromEnum(v.type));
    if (tag == @intFromEnum(Type.string)) {
        if (v.payload.s) |s| s.deref();
    } else if (tag == @intFromEnum(Type.table)) {
        if (v.payload.t != 0) @as(*Table, @ptrFromInt(v.payload.t)).deref();
    } else if (tag == @intFromEnum(Type.function_)) {
        if (v.payload.fn_ptr != 0) releaseClosure(@ptrFromInt(v.payload.fn_ptr));
    }
}

// ===========================================================================
// Exported C ABI functions — State lifecycle
// ===========================================================================
/// Creates a new Lua-like execution state.
///
pub export fn lualike_newstate() ?*State {
    const s = Alloc.create(State) catch return null;
    const t = Table.init() catch {
        Alloc.destroy(s);
        return null;
    };
    s.* = .{ .globals = .{ .type = .table, ._pad = undefined, .payload = .{ .t = @intFromPtr(t) } }, .print_fn = null };
    lualike_openlibs(s);
    return s;
}
/// Destroys a Lua-like execution state, releasing all resources.
///
pub export fn lualike_freestate(s: ?*State) void {
    const st = s orelse return;
    for (&saved_chunks) |*slot| {
        if (slot.*) |sc| {
            if (sc.owner == st) {
                slot.* = null;
                sc.arena.deinit();
                Alloc.destroy(sc);
            }
        }
    }
    io_lib.deinit(st);
    package_lib.deinit(st);
    release(st.globals);
    Alloc.destroy(st);
}

// Value constructors
/// Sets `v` to a nil value, releasing any previously-held reference.
pub export fn lualike_pushnil(v: *Value) void {
    release(v.*);
    v.* = nilV();
}
/// Sets `v` to a boolean value, releasing any previously-held reference.
///
pub export fn lualike_pushboolean(v: *Value, b: bool) void {
    release(v.*);
    v.* = .{ .type = .boolean, ._pad = undefined, .payload = .{ .b = b } };
}
/// Sets `v` to a floating-point number, releasing any previously-held reference.
///
pub export fn lualike_pushnumber(v: *Value, n: f64) void {
    release(v.*);
    v.* = .{ .type = .number, ._pad = undefined, .payload = .{ .n = n } };
}
/// Sets `v` to a number converted from a signed 64-bit integer.
///
export fn lualike_pushinteger(v: *Value, i: i64) void {
    v.* = .{ .type = .number, ._pad = undefined, .payload = .{ .n = @floatFromInt(i) } };
}
/// Sets `v` to a string created from a null-terminated C string.
///
pub export fn lualike_pushcstring(v: *Value, _: ?*State, s: [*:0]u8) void {
    const str = String.init(mem.sliceTo(s, 0)) catch {
        lualike_pushnil(v);
        return;
    };
    release(v.*);
    v.* = .{ .type = .string, ._pad = undefined, .payload = .{ .s = str } };
}
/// Sets `v` to a string created from a length-prefixed byte buffer.
///
pub export fn lualike_pushstring(v: *Value, _: ?*State, s: [*]u8, len: i32) void {
    const str = String.init(s[0..@intCast(len)]) catch {
        lualike_pushnil(v);
        return;
    };
    release(v.*);
    v.* = .{ .type = .string, ._pad = undefined, .payload = .{ .s = str } };
}
/// Sets `v` to a function value backed by an existing [`Closure`].
///
export fn lualike_pushfunction(v: *Value, fn_ptr: *Closure) void {
    release(v.*);
    fn_ptr.refcount +%= 1;
    v.* = .{ .type = .function_, ._pad = undefined, .payload = .{ .fn_ptr = @intFromPtr(fn_ptr) } };
}
/// Sets `v` to a native function value (a raw C function pointer).
///
pub export fn lualike_pushcfunction(v: *Value, cfn: usize, _: [*:0]u8) void {
    release(v.*);
    v.* = .{ .type = .nativefn, ._pad = undefined, .payload = .{ .cfn = cfn } };
}

// Value queries
/// Returns the [`Type`] tag of `v`.
export fn lualike_type(v: *const Value) Type {
    return v.type;
}
/// Returns `true` if `v` is nil.
export fn lualike_isnil(v: *const Value) bool {
    return v.type == .nil;
}
/// Returns `true` if `v` is a number.
export fn lualike_isnumber(v: *const Value) bool {
    return v.type == .number;
}
/// Returns `true` if `v` is a string.
export fn lualike_isstring(v: *const Value) bool {
    return v.type == .string;
}
/// Returns `true` if `v` is a table.
export fn lualike_istable(v: *const Value) bool {
    return v.type == .table;
}
/// Returns `true` if `v` is any kind of function (compiled closure or native).
export fn lualike_isfunction(v: *const Value) bool {
    return v.type == .function_ or v.type == .nativefn or v.type == .interpreted;
}
/// Extracts the numeric payload of `v`, returning `0` if `v` is not a number.
export fn lualike_tonumber(v: *const Value) f64 {
    return if (v.type == .number) v.payload.n else 0;
}
/// Extracts the boolean payload of `v`, returning `true` for non-boolean types.
///
export fn lualike_toboolean(v: *const Value) bool {
    return if (v.type == .boolean) v.payload.b else true;
}
/// Returns the Lua truthiness of `v`.
///
pub export fn lualike_istruthy(v: *const Value) bool {
    return switch (v.type) {
        .nil => false,
        .boolean => v.payload.b,
        else => true,
    };
}
/// Writes the Lua type-name string of `v` into `d` as a new string value.
///
pub export fn lualike_type_str(d: *Value, v: *const Value) void {
    pushStr(d, @import("../shared/base_operations.zig").typeName(v.type));
}
/// Explicitly increments the reference count of the heap object in `v`.
///
export fn lualike_retain(v: *const Value) void {
    retain(v.*);
}
/// Explicitly decrements the reference count of the heap object in `v`,
/// freeing it when the count reaches zero.
export fn lualike_release(v: *Value) void {
    release(v.*);
    // Nil out the value to prevent double-free on stale pointers.
    // This is safe because LLVM-compiled code never calls lualike_release
    // directly — it uses lualike_copy for register assignments.
    v.* = .{ .type = .nil, ._pad = undefined, .payload = .{ .n = 0 } };
}
/// Copies `s` into `d`, performing proper retain/release bookkeeping.
///
pub export fn lualike_copy(d: *Value, s: *const Value) void {
    if (d != @as(*const Value, @ptrCast(s))) {
        // The source may be a field of the table held by d.
        const incoming = s.*;
        retain(incoming);
        release(d.*);
        d.* = incoming;
    }
}

test "source copy and release balance heap accounting for nested values" {
    const before = readAllocBytes();
    const count = _gc_alloc_count;
    var table = nilV();
    lualike_newtable(&table);
    var text = nilV();
    pushStr(&text, "shared");
    lualike_setfield_c(null, &table, @constCast("field"), &text);
    lualike_copy(&text, &table);
    lualike_pushnil(&table);
    try testing.expect(readAllocBytes() > before);
    lualike_pushnil(&text);
    try testing.expectEqual(before, readAllocBytes());
    try testing.expectEqual(count, _gc_alloc_count);
}

// Arithmetic
/// Adds two values and writes the result into `d`.
///
export fn lualike_add(_: ?*State, d: *Value, a: *const Value, b: *const Value) void {
    if (a.type == .number and b.type == .number) {
        lualike_pushnumber(d, a.payload.n + b.payload.n);
        return;
    }
    lualike_pushnumber(d, 0);
}
/// Subtracts `b` from `a` and writes the result into `d`.
///
export fn lualike_sub(_: ?*State, d: *Value, a: *const Value, b: *const Value) void {
    if (a.type == .number and b.type == .number) {
        lualike_pushnumber(d, a.payload.n - b.payload.n);
        return;
    }
    lualike_pushnumber(d, 0);
}
/// Multiplies two values and writes the result into `d`.
///
export fn lualike_mul(_: ?*State, d: *Value, a: *const Value, b: *const Value) void {
    if (a.type == .number and b.type == .number) {
        lualike_pushnumber(d, a.payload.n * b.payload.n);
        return;
    }
    lualike_pushnumber(d, 0);
}
/// Divides `a` by `b` and writes the result into `d`.
///
export fn lualike_div(_: ?*State, d: *Value, a: *const Value, b: *const Value) void {
    if (a.type == .number and b.type == .number) {
        lualike_pushnumber(d, a.payload.n / b.payload.n);
        return;
    }
    lualike_pushnumber(d, 0);
}
/// Computes the modulo (`a % b`) using Zig's `@mod` and writes the result into `d`.
///
export fn lualike_mod(_: ?*State, d: *Value, a: *const Value, b: *const Value) void {
    if (a.type == .number and b.type == .number) {
        lualike_pushnumber(d, @mod(a.payload.n, b.payload.n));
        return;
    }
    lualike_pushnumber(d, 0);
}
/// Raises `a` to the power `b` and writes the result into `d`.
///
export fn lualike_pow(_: ?*State, d: *Value, a: *const Value, b: *const Value) void {
    if (a.type == .number and b.type == .number) {
        lualike_pushnumber(d, std.math.pow(f64, a.payload.n, b.payload.n));
        return;
    }
    lualike_pushnumber(d, 0);
}
/// Computes floor division (`a // b`) and writes the result into `d`.
///
export fn lualike_idiv(_: ?*State, d: *Value, a: *const Value, b: *const Value) void {
    if (a.type == .number and b.type == .number) {
        lualike_pushnumber(d, @floor(a.payload.n / b.payload.n));
        return;
    }
    lualike_pushnumber(d, 0);
}
/// Unary negation (`-a`) — writes the negated number into `d`.
///
export fn lualike_unm(_: ?*State, d: *Value, a: *const Value) void {
    if (a.type == .number) {
        lualike_pushnumber(d, -a.payload.n);
        return;
    }
    lualike_pushnumber(d, 0);
}

// Bitwise
/// Converts a [`Value`] to a signed 64-bit integer for bitwise operations.
///
/// Extract a signed 64-bit integer from a Value's number payload (bitwise ops).
fn toi(v: *const Value) i64 {
    return @intFromFloat(v.payload.n);
}
/// Computes bitwise AND of `a` and `b`, writing the result into `d`.
///
export fn lualike_band(d: *Value, a: *const Value, b: *const Value) void {
    lualike_pushnumber(d, @floatFromInt(toi(a) & toi(b)));
}
/// Computes bitwise OR of `a` and `b`, writing the result into `d`.
export fn lualike_bor(d: *Value, a: *const Value, b: *const Value) void {
    lualike_pushnumber(d, @floatFromInt(toi(a) | toi(b)));
}
/// Computes bitwise XOR of `a` and `b`, writing the result into `d`.
export fn lualike_bxor(d: *Value, a: *const Value, b: *const Value) void {
    lualike_pushnumber(d, @floatFromInt(toi(a) ^ toi(b)));
}
/// Computes bitwise NOT of `a`, writing the result into `d`.
///
export fn lualike_bnot(d: *Value, a: *const Value) void {
    lualike_pushnumber(d, @floatFromInt(~toi(a)));
}
/// Left-shifts `a` by `b` bits, writing the result into `d`.
///
export fn lualike_shl(d: *Value, a: *const Value, b: *const Value) void {
    lualike_pushnumber(d, @floatFromInt(toi(a) << @as(u6, @intCast(@as(u64, @bitCast(toi(b)))))));
}
/// Right-shifts `a` by `b` bits (unsigned), writing the result into `d`.
///
export fn lualike_shr(d: *Value, a: *const Value, b: *const Value) void {
    lualike_pushnumber(d, @floatFromInt(@as(u64, @bitCast(toi(a))) >> @as(u6, @intCast(@as(u64, @bitCast(toi(b)))))));
}

// Comparisons
/// Primitive equality and reference identity, without metamethod dispatch.
fn rawEqual(a: *const Value, b: *const Value) bool {
    if (a.type != b.type) return false;
    return switch (a.type) {
        .nil => true,
        .boolean => a.payload.b == b.payload.b,
        .number => a.payload.n == b.payload.n,
        .string => blk: {
            if (a.payload.s == b.payload.s) break :blk true;
            const left = a.payload.s orelse break :blk false;
            const right = b.payload.s orelse break :blk false;
            break :blk mem.eql(u8, left.data[0..left.len], right.data[0..right.len]);
        },
        .table => a.payload.t == b.payload.t,
        .function_ => a.payload.fn_ptr == b.payload.fn_ptr,
        .nativefn => a.payload.cfn == b.payload.cfn,
        .interpreted => a.payload.t == b.payload.t,
    };
}

/// Tests equality (`a == b`) and writes the boolean result into `d`.
///
export fn lualike_eq(_: ?*State, d: *Value, a: *const Value, b: *const Value) void {
    lualike_pushboolean(d, rawEqual(a, b));
}
/// Tests less-than (`a < b`) and writes the boolean result into `d`.
///
export fn lualike_lt(_: ?*State, d: *Value, a: *const Value, b: *const Value) void {
    if (a.type == .number and b.type == .number) {
        lualike_pushboolean(d, a.payload.n < b.payload.n);
        return;
    }
    lualike_pushboolean(d, false);
}
/// Tests less-than-or-equal (`a <= b`) and writes the boolean result into `d`.
///
export fn lualike_le(_: ?*State, d: *Value, a: *const Value, b: *const Value) void {
    if (a.type == .number and b.type == .number) {
        lualike_pushboolean(d, a.payload.n <= b.payload.n);
        return;
    }
    lualike_pushboolean(d, false);
}
/// Logical NOT — writes the boolean negation of [`lualike_istruthy`] into `d`.
///
export fn lualike_not(d: *Value, a: *const Value) void {
    lualike_pushboolean(d, !lualike_istruthy(a));
}

// Length / Concat
/// Writes the length of `a` into `d` as a number.
///
export fn lualike_len(_: ?*State, d: *Value, a: *const Value) void {
    if (a.type == .string) {
        const s = a.payload.s orelse {
            lualike_pushnumber(d, 0);
            return;
        };
        lualike_pushnumber(d, @floatFromInt(s.len));
        return;
    }
    lualike_pushnumber(d, 0);
}
/// Concatenates two string values and writes the result into `d`.
///
export fn lualike_concat(L: ?*State, d: *Value, a: *const Value, b: *const Value) void {
    if (a.type != .string or b.type != .string) {
        lualike_error(L, @ptrCast(@constCast("concat non-string")));
        lualike_pushnil(d);
        return;
    }
    const sa = a.payload.s orelse {
        lualike_pushnil(d);
        return;
    };
    const sb = b.payload.s orelse {
        lualike_pushnil(d);
        return;
    };
    const buf = Alloc.alloc(u8, sa.len + sb.len) catch {
        lualike_pushnil(d);
        return;
    };
    @memcpy(buf[0..sa.len], sa.data[0..sa.len]);
    @memcpy(buf[sa.len..], sb.data[0..sb.len]);
    lualike_pushstring(d, L, buf.ptr, @intCast(buf.len));
    Alloc.free(buf);
}

// Error / Print
pub fn setErrorBytes(s: *State, message: []const u8) void {
    const n = @min(message.len, s.msg.len - 1);
    @memcpy(s.msg[0..n], message[0..n]);
    s.msg[n] = 0;
    s.err = 1;
}

pub export fn lualike_error(L: ?*State, msg: [*:0]u8) void {
    if (L) |s| {
        setErrorBytes(s, mem.sliceTo(msg, 0));
    }
}
pub export fn lualike_print(L: ?*State, s: [*:0]u8) void {
    printBytes(L, mem.sliceTo(s, 0));
}

const print_tripwire = @import("../testing/tripwire.zig").module(enum { terminate_callback_bytes }, error{OutOfMemory});

fn callbackBytes(bytes: []const u8) ![:0]u8 {
    try print_tripwire.check(.terminate_callback_bytes);
    return Alloc.dupeZ(u8, bytes);
}

/// Print length-delimited Lua bytes without reading beyond the string.
pub fn printBytes(L: ?*State, bytes: []const u8) void {
    if (L) |st| {
        if (st.print_fn) |pf| {
            // The legacy callback ABI requires a sentinel. Do not cast a Lua
            // byte string to that ABI: its allocation has no trailing zero.
            const terminated = callbackBytes(bytes) catch {
                setErrorBytes(st, "out of memory");
                return;
            };
            defer Alloc.free(terminated);
            pf(st, terminated.ptr);
            return;
        }
    }
    const count = @import("stdlib/file_output.zig").writeProcess(.stdout(), bytes) catch 0;
    if (count != bytes.len) {
        if (L) |state| setErrorBytes(state, "failed to write stdout");
    }
}

test "print slices respect length at the legacy callback boundary" {
    const Capture = struct {
        var length: usize = 0;
        fn write(_: *State, bytes: [*:0]u8) callconv(.c) void {
            length = mem.len(bytes);
        }
    };
    const state = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(state);
    state.print_fn = &Capture.write;
    defer print_tripwire.reset();
    print_tripwire.errorAlways(.terminate_callback_bytes, error.OutOfMemory);
    printBytes(state, "unused");
    try print_tripwire.end(.reset);
    try testing.expectEqualStrings("out of memory", mem.sliceTo(&state.msg, 0));
    try testing.expectEqual(@as(usize, 0), Capture.length);
    state.err = 0;
    printBytes(state, "AB"[0..1]);
    try testing.expectEqual(@as(usize, 1), Capture.length);
}

// Tables
pub export fn lualike_newtable(d: *Value) void {
    const t = Table.init() catch {
        lualike_pushnil(d);
        return;
    };
    release(d.*);
    d.* = .{ .type = .table, ._pad = undefined, .payload = .{ .t = @intFromPtr(t) } };
}
/// Convert a Value key to a []const u8 for use as a HashMap key.
/// String keys use their data directly. Number keys are formatted into `kbuf`.
/// Returns an error for unsupported key types.
/// Convert a Value key to a []const u8 for use as a HashMap key.
/// String keys use their data directly. Number/boolean keys are formatted into `kbuf`.
/// Returns an error for unsupported key types.
pub fn keyToSlice(key: *const Value, kbuf: []u8) ![]const u8 {
    if (key.type == .string) {
        if (key.payload.s) |ks| return ks.data[0..ks.len];
        return error.NilKey;
    }
    if (key.type == .number) {
        const n = key.payload.n;
        const i = @as(i64, @intFromFloat(n));
        if (n == @as(f64, @floatFromInt(i))) {
            return std.fmt.bufPrint(kbuf, "{d}", .{i}) catch "";
        }
        return std.fmt.bufPrint(kbuf, "{d:.14}", .{n}) catch "";
    }
    if (key.type == .boolean) {
        return if (key.payload.b) "true" else "false";
    }
    return error.UnsupportedKey;
}

pub export fn lualike_gettable(_: ?*State, d: *Value, tbl: *const Value, key: *const Value) void {
    if (tbl.type != .table) {
        lualike_pushnil(d);
        return;
    }
    var kbuf: [64]u8 = undefined;
    const k = keyToSlice(key, &kbuf) catch {
        lualike_pushnil(d);
        return;
    };
    if (tbl.payload.t != 0) {
        const t: *Table = @ptrFromInt(tbl.payload.t);
        if (t.map.get(k)) |v| {
            var vv = v;
            lualike_copy(d, &vv);
            return;
        }
    }
    lualike_pushnil(d);
}
pub export fn lualike_settable(_: ?*State, tbl: *Value, key: *const Value, val: *const Value) void {
    if (tbl.type != .table) return;
    var kbuf: [64]u8 = undefined;
    const k = keyToSlice(key, &kbuf) catch {
        return;
    };
    if (tbl.payload.t != 0) {
        const t: *Table = @ptrFromInt(tbl.payload.t);
        // Snapshot before a possible map reallocation or release of the old
        // entry: val can point directly into this table.
        const incoming = val.*;
        retain(incoming);
        const owned_key = Alloc.dupe(u8, k) catch {
            release(incoming);
            return;
        };
        const r = t.map.getOrPut(Alloc, owned_key) catch {
            Alloc.free(owned_key);
            release(incoming);
            return;
        };
        if (r.found_existing) {
            Alloc.free(r.key_ptr.*);
            release(r.value_ptr.*);
        }
        r.key_ptr.* = owned_key;
        r.value_ptr.* = incoming;
    }
}

export fn lualike_getfield(L: ?*State, d: *Value, tbl: *const Value, field: *const Value) void {
    if (field.type != .string) {
        lualike_pushnil(d);
        return;
    }
    const s = field.payload.s orelse {
        lualike_pushnil(d);
        return;
    };
    const key = String.init(s.data[0..s.len]) catch {
        lualike_pushnil(d);
        return;
    };
    defer key.deref();
    var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
    lualike_gettable(L, d, tbl, &k);
}
export fn lualike_setfield(L: ?*State, tbl: *Value, field: *const Value, val: *const Value) void {
    if (field.type != .string) return;
    const s = field.payload.s orelse return;
    const key = String.init(s.data[0..s.len]) catch return;
    defer key.deref();
    var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
    lualike_settable(L, tbl, &k, val);
}
// C-string convenience wrappers (for test runner and getglobal/setglobal compatibility)
export fn lualike_getfield_c(L: ?*State, d: *Value, tbl: *const Value, field: [*:0]u8) void {
    const key = String.init(mem.sliceTo(field, 0)) catch {
        lualike_pushnil(d);
        return;
    };
    defer key.deref();
    var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
    lualike_gettable(L, d, tbl, &k);
}
export fn lualike_setfield_c(L: ?*State, tbl: *Value, field: [*:0]u8, val: *const Value) void {
    const key = String.init(mem.sliceTo(field, 0)) catch return;
    defer key.deref();
    var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
    lualike_settable(L, tbl, &k, val);
}
pub export fn lualike_geti(L: ?*State, d: *Value, tbl: *const Value, idx: i64) void {
    var k = Value{ .type = .number, ._pad = undefined, .payload = .{ .n = @floatFromInt(idx) } };
    lualike_gettable(L, d, tbl, &k);
}
pub export fn lualike_seti(L: ?*State, tbl: *Value, idx: i64, val: *const Value) void {
    var k = Value{ .type = .number, ._pad = undefined, .payload = .{ .n = @floatFromInt(idx) } };
    lualike_settable(L, tbl, &k, val);
}

// Globals
/// Read a global variable: `dst = upvals[0][constants[c]]`.
/// upvals[0] is _ENV (the globals table). constants[c] is the field name (a string constant).
export fn lualike_gettabup(dst: *Value, upvals: [*]Value, constants: [*]Value, c: i32) void {
    const env = &upvals[0];
    if (env.type != .table) {
        lualike_pushnil(dst);
        return;
    }
    const key = &constants[@as(usize, @intCast(c))];
    if (key.type == .string) {
        if (key.payload.s) |ks| {
            const k = ks.data[0..ks.len];
            if (env.payload.t != 0) {
                const t: *Table = @ptrFromInt(env.payload.t);
                if (t.map.get(k)) |v| {
                    var vv = v;
                    lualike_copy(dst, &vv);
                    return;
                }
            }
        }
    }
    lualike_pushnil(dst);
}
/// Write a global variable: `upvals[0][constants[c]] = val`.
/// upvals[0] is _ENV. constants[c] is the field name. The key is copied (owned).
export fn lualike_settabup(upvals: [*]Value, constants: [*]Value, val: *const Value, c: i32) void {
    const env = &upvals[0];
    if (env.type != .table) return;
    const key = &constants[@as(usize, @intCast(c))];
    if (key.type == .string) {
        if (key.payload.s) |ks| {
            const k = ks.data[0..ks.len];
            if (env.payload.t != 0) {
                const t: *Table = @ptrFromInt(env.payload.t);
                const owned_key = Alloc.dupe(u8, k) catch return;
                const r = t.map.getOrPut(Alloc, owned_key) catch return;
                if (r.found_existing) {
                    Alloc.free(r.key_ptr.*);
                }
                r.key_ptr.* = owned_key;
                r.value_ptr.* = val.*;
                retain(val.*);
            }
        }
    }
}
/// SETLIST — copies register values into a table at consecutive integer keys.
/// r[a] is the table; values are taken from r[a+1]..r[a+count].
/// idx0 is the starting integer key (typically c from the ABC instruction).
/// Implements Lua 5.2's SETLIST opcode.
/// Stores values from registers into a table at sequential indices.
/// - `tbl`: pointer to the table Value
/// - `nvals`: number of values to store (0 means all remaining registers)
/// - `encoded_idx`: encoded starting index from the instruction's `c` field
/// - `first_reg`: the first register containing values (computed from table's register)
///
/// In Lua 5.2's VM, SETLIST stores the values `reg[first_reg+1..first_reg+nvals]`
/// into `tbl[start_idx..start_idx+nvals-1]` where `start_idx = (encoded_idx-1)*50+1`.
///
/// For our LLVM IR, the raw instruction emits `lualike_setlist(L, tbl_ptr, b, c, c)`
/// where b = nvals and c = encoded_idx (repeated for the last two params).
export fn lualike_setlist(_: ?*State, _: *Value, _: i32, _: i32, _: i32) void {}

export fn lualike_getglobal(L: ?*State, d: *Value, name: [*:0]u8) void {
    const key = String.init(mem.sliceTo(name, 0)) catch {
        lualike_pushnil(d);
        return;
    };
    defer key.deref();
    var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
    lualike_getfield(L, d, &L.?.globals, &k);
}
export fn lualike_setglobal(L: ?*State, name: [*:0]u8, v: *const Value) void {
    const key = String.init(mem.sliceTo(name, 0)) catch return;
    defer key.deref();
    var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
    lualike_setfield(L, &L.?.globals, &k, v);
}

// For loop
/// Numeric for-loop preparation. Arranges r[a..a+2] for lualike_forloop.
/// Returns 1 if the loop body should execute, 0 to skip.
export fn lualike_forprep(r: [*]Value, a: i32) i32 {
    const base: usize = @intCast(a);
    const init = r[base].payload.n;
    const limit = r[base + 1].payload.n;
    const step = r[base + 2].payload.n;
    r[base + 2].payload.n = init - step; // pre-decrement loop variable
    r[base + 1].payload.n = step;
    r[base].payload.n = limit;
    const skip = if (step > 0) limit < init else init < limit;
    return if (skip) 0 else 1;
}
/// Numeric for-loop step: advances the loop variable, checks termination.
/// Returns 1 if the body should execute, 0 when done.
export fn lualike_forloop(r: [*]Value, a: i32) i32 {
    const base: usize = @intCast(a);
    const step = r[base + 1].payload.n;
    const limit = r[base].payload.n;
    const next = r[base + 2].payload.n + step;
    const cont = if (step > 0) next <= limit else next >= limit;
    if (cont) r[base + 2].payload.n = next;
    return if (cont) 1 else 0;
}
/// Generic for-loop check: returns 1 if r[a+3] (the key result) is not nil.
export fn lualike_tforloop(r: [*]Value, a: i32) i32 {
    return if (r[@as(usize, @intCast(a)) + 3].type != .nil) 1 else 0;
}

// Closure / upvalue
/// Create a new closure: captures upvalues from `up[0..nup]` and wraps `fn_ptr` with
/// the given constants table. The closure owns its upvalue copies via retain().
pub export fn lualike_newclosure(d: *Value, fn_ptr: ?CompiledFn, up: [*]Value, nup: i32, name: ?[*:0]u8, constants: [*]Value, nconstants: i32) void {
    const c = Alloc.create(Closure) catch {
        lualike_pushnil(d);
        return;
    };
    c.* = .{
        .refcount = 1,
        .fn_ptr = fn_ptr,
        .nupvals = nup,
        .name = null,
        .upvals = (Alloc.alloc(Value, @as(usize, @intCast(nup))) catch {
            Alloc.destroy(c);
            lualike_pushnil(d);
            return;
        }).ptr,
        .constants = constants,
        .nconstants = nconstants,
    };
    _gc_alloc_bytes +%= @sizeOf(Closure) + @as(usize, @intCast(nup)) * @sizeOf(Value);
    _gc_alloc_count +%= 1;
    // Initialize each upvalue slot with nil before retain — avoids
    // lualike_copy releasing uninitialized memory as a string/table/closure
    const uv_count = @as(usize, @intCast(nup));
    for (0..uv_count) |i| {
        c.upvals[i] = up[i];
        retain(c.upvals[i]);
    }
    if (name) |n| {
        const sl = mem.sliceTo(n, 0);
        if (Alloc.dupeZ(u8, sl)) |dup| {
            c.name = dup.ptr;
        } else |_| {}
    }
    lualike_pushfunction(d, c);
    // pushfunction retains its argument; transfer the constructor's ownership.
    releaseClosure(c);
}
/// Copy upvalue `idx` from the current function's upval array into `d`.
export fn lualike_getupval(d: *Value, up: [*]Value, idx: i32) void {
    lualike_copy(d, &up[@as(usize, @intCast(idx))]);
}
/// Write `s` into upvalue `idx` of the current function's upval array.
export fn lualike_setupval(up: [*]Value, idx: i32, s: *const Value) void {
    lualike_copy(&up[@as(usize, @intCast(idx))], s);
}

// Call dispatch
/// Dispatch a function call. Handles three cases:
/// 1. nativefn — directly calls the C ABI function pointer
/// 2. function_ (closure) — sets up a 16-register frame, calls the compiled body
/// 3. error — sets error state for non-function or nil-closure values
/// Multi-return results beyond the first are written to dst[1..min(nr-1,7)].
pub export fn lualike_call(L: ?*State, dst: ?*Value, fn_val: *const Value, args: [*]Value, nargs: i32) void {
    if (fn_val.type == .nativefn) {
        const cfn: NativeFn = @ptrFromInt(fn_val.payload.cfn);
        var results: [8]Value = @splat(nilV());
        var nr: i32 = 0;
        cfn(L.?, args, nargs, &results, 8, &nr);
        if (nr > 0 and dst != null) {
            lualike_copy(dst.?, &results[0]);
            const ncopy = @min(@as(usize, @intCast(nr - 1)), 7);
            const dst_arr: [*]Value = @ptrCast(dst.?);
            for (0..ncopy) |j| lualike_copy(&dst_arr[j + 1], &results[j + 1]);
            for (ncopy + 1..@as(usize, @intCast(nr))) |j| release(results[j]);
        }
        return;
    }
    if (fn_val.type == .interpreted) {
        // Interpreted closure — tree-walk the AST
        const sc: *SavedChunk = @ptrFromInt(fn_val.payload.t);
        var vm = Ivm.init(L.?);
        defer vm.deinit();
        if (sc.params.len > 0) {
            vm.push() catch {
                if (dst) |d| lualike_pushnil(d);
                return;
            };
            if (vm.cur()) |f| {
                var i: usize = 0;
                while (i < sc.params.len and i < @as(usize, @intCast(nargs))) {
                    retain(args[i]);
                    f.set(sc.params[i], args[i]) catch {};
                    i += 1;
                }
            }
            const result = vm.execChunk(sc.chunk) catch {
                if (dst) |d| lualike_pushnil(d);
                return;
            };
            if (dst) |d| lualike_copy(d, &result);
            release(result);
        } else {
            vm.push() catch {
                if (dst) |d| lualike_pushnil(d);
                return;
            };
            vm.execBlock(sc.chunk.stats) catch {};
            if (vm.cur()) |f| {
                if (f.return_pending and f.return_vals.len > 0) {
                    if (dst) |d| lualike_copy(d, &f.return_vals[0]);
                } else if (dst) |d| lualike_pushnil(d);
            } else if (dst) |d| lualike_pushnil(d);
        }
        return;
    }
    if (fn_val.type != .function_) {
        lualike_error(L, @ptrCast(@constCast("call non-function")));
        if (dst) |d| lualike_pushnil(d);
        return;
    }
    if (fn_val.payload.fn_ptr == 0) {
        lualike_error(L, @ptrCast(@constCast("nil closure")));
        if (dst) |d| lualike_pushnil(d);
        return;
    }
    const closure: *Closure = @ptrFromInt(fn_val.payload.fn_ptr);
    if (closure.fn_ptr) |cfn| {
        var regs: [16]Value = @splat(nilV());
        // nargs == -1 means "all remaining registers" (vararg convention)
        const na: i32 = if (nargs < 0) 16 else nargs;
        for (0..@min(@as(usize, @intCast(na)), 16)) |i| lualike_copy(&regs[i], &args[i]);
        var ev: [1]Value = @splat(nilV());
        cfn(L.?, &regs, 16, closure.upvals, closure.nupvals, &ev, 0, closure.constants, closure.nconstants);
        if (dst) |d| lualike_copy(d, &regs[0]);
        for (&regs) |*r| release(r.*);
    } else {
        lualike_error(L, @ptrCast(@constCast("no fn ptr")));
        if (dst) |d| lualike_pushnil(d);
    }
}
/// Tail-call: delegates to lualike_call (stack frame reuse is the caller's responsibility).
export fn lualike_tailcall(L: ?*State, dst: ?*Value, fn_val: *const Value, args: [*]Value, nargs: i32) void {
    lualike_call(L, dst, fn_val, args, nargs);
}

// Select
/// Lua select() — returns the i-th argument or the argument count.
export fn lualike_select(d: *Value, args: [*]Value, nargs: i32) void {
    if (nargs < 1) {
        lualike_pushnil(d);
        return;
    }
    if (args[0].type == .number) {
        var idx = @as(i32, @intFromFloat(args[0].payload.n));
        if (idx < 0) idx = nargs + idx;
        if (idx >= 1 and idx < nargs) lualike_copy(d, &args[@as(usize, @intCast(idx))]);
    } else if (args[0].type == .string) {
        if (args[0].payload.s) |s| {
            if (s.len >= 1 and s.data[0] == '#') lualike_pushnumber(d, @floatFromInt(nargs - 1));
        }
    }
}

// Raw access
/// Raw table read (no metamethods): `d = tbl[key]`.
pub export fn lualike_rawget(d: *Value, tbl: *const Value, key: *const Value) void {
    lualike_gettable(null, d, tbl, key);
}
/// Raw table write (no metamethods): `tbl[key] = val`.
pub export fn lualike_rawset(tbl: *Value, key: *const Value, val: *const Value) void {
    lualike_settable(null, tbl, key, val);
}
/// Raw equality test (no metamethods): primitive values or reference identity.
pub export fn lualike_rawequal(d: *Value, a: *const Value, b: *const Value) void {
    lualike_pushboolean(d, rawEqual(a, b));
}
/// Raw length for strings (returns length). Returns 0 for non-strings.
pub export fn lualike_rawlen(d: *Value, v: *const Value) void {
    if (v.type == .string) {
        const s = v.payload.s orelse {
            lualike_pushnumber(d, 0);
            return;
        };
        lualike_pushnumber(d, @floatFromInt(s.len));
        return;
    }
    lualike_pushnumber(d, 0);
}

// ===========================================================================
// Standard library
// ===========================================================================

/// Register a native function in the globals table (or a library sub-table).
fn reg(L: *State, lib: []const u8, name: []const u8, cfn: NativeFn) void {
    var fv: Value = nilV();
    lualike_pushcfunction(&fv, @intFromPtr(cfn), @ptrCast(@constCast(name)));
    defer release(fv);
    const key = String.init(name) catch return;
    var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
    if (lib.len == 0) {
        lualike_settable(null, &L.globals, &k, &fv);
    } else {
        var libKey = String.init(lib) catch return;
        defer libKey.deref();
        var lk = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = libKey } };
        var libVal: Value = nilV();
        lualike_gettable(null, &libVal, &L.globals, &lk);
        if (libVal.type != .table) {
            lualike_newtable(&libVal);
            lualike_settable(null, &L.globals, &lk, &libVal);
        }
        lualike_settable(null, &libVal, &k, &fv);
        release(libVal);
    }
}

// ===========================================================================
// Standard library implementations
// ===========================================================================

/// Helper: push a string from a Zig slice into a Value.
/// Push a Zig string slice as a new string Value via lualike_pushstring.
pub fn pushStr(r: *Value, s: []const u8) void {
    lualike_pushstring(r, null, @ptrCast(@constCast(s.ptr)), @as(i32, @intCast(s.len)));
}

test "tripwire failed source output registration preserves the file and default" {
    const wire = @import("stdlib/io.zig").tripwire;
    defer wire.reset();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "existing", .data = "keep" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "existing", testing.allocator);
    defer testing.allocator.free(path);
    const state = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(state);
    var args = [_]Value{nilV()};
    defer release(args[0]);
    pushStr(&args[0], path);
    var result = [_]Value{nilV()};
    defer release(result[0]);
    var count: i32 = 0;
    for ([_]wire.FailPoint{ .create_registry, .reserve_handle }) |point| {
        wire.errorAlways(point, error.OutOfMemory);
        io_lib.stdIoOutput(state, &args, 1, &result, 1, &count);
        try testing.expect(result[0].type == .nil);
        try wire.end(.reset);
        try testing.expectEqual(@as(u32, 1), state.default_output);
        if (state.io_context) |files| {
            try testing.expectEqual(@as(u32, 3), files.next);
            try testing.expectEqual(@as(u32, 0), files.streams.count());
        }
        const bytes = try tmp.dir.readFileAlloc(testing.io, "existing", testing.allocator, .limited(16));
        defer testing.allocator.free(bytes);
        try testing.expectEqualStrings("keep", bytes);
    }
    io_lib.stdIoOutput(state, &args, 1, &result, 1, &count);
    try testing.expect(result[0].type == .number and result[0].payload.n == 3);
}

test "source file defaults are local to each state and closed handles retire" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "data", testing.allocator);
    defer testing.allocator.free(path);
    const writer = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(writer);
    const reader = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(reader);
    var args = [_]Value{nilV()};
    defer release(args[0]);
    var result = [_]Value{nilV()};
    defer release(result[0]);
    var count: i32 = 0;

    pushStr(&args[0], path);
    io_lib.stdIoOutput(writer, &args, 1, &result, 1, &count);
    try testing.expect(result[0].type == .number);
    const output_id = result[0].payload.n;
    io_lib.stdIoOutput(reader, &args, 0, &result, 1, &count);
    try testing.expectEqual(@as(f64, 1), result[0].payload.n);
    pushStr(&args[0], "state-local output");
    io_lib.stdIoWrite(writer, &args, 1, &result, 1, &count);
    try testing.expectEqual(@as(f64, 18), result[0].payload.n);
    io_lib.stdIoFlush(writer, &args, 0, &result, 1, &count);
    try testing.expect(result[0].type == .boolean and result[0].payload.b);
    pushStr(&args[0], path);
    io_lib.stdIoInput(reader, &args, 1, &result, 1, &count);
    io_lib.stdIoRead(reader, &args, 0, &result, 1, &count);
    try testing.expect(result[0].type == .string);
    const line = result[0].payload.s.?;
    try testing.expectEqualStrings("state-local output", line.data[0..line.len]);

    lualike_pushnumber(&args[0], output_id);
    io_lib.stdIoClose(writer, &args, 1, &result, 1, &count);
    try testing.expect(result[0].type == .boolean and result[0].payload.b);
    io_lib.stdIoClose(writer, &args, 1, &result, 1, &count);
    try testing.expect(result[0].type == .nil);
    io_lib.stdIoOutput(writer, &args, 0, &result, 1, &count);
    try testing.expectEqual(@as(f64, 1), result[0].payload.n);
    for ([_]f64{ output_id, -1, 1.5, std.math.inf(f64), std.math.nan(f64) }) |invalid| {
        lualike_pushnumber(&args[0], invalid);
        io_lib.stdIoFlush(writer, &args, 1, &result, 1, &count);
        try testing.expect(result[0].type == .nil);
    }
}

test "source standard streams remain borrowed across close and flush" {
    const state = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(state);
    var args = [_]Value{nilV()};
    var result = [_]Value{nilV()};
    var count: i32 = 0;
    for (0..3) |fd| {
        lualike_pushnumber(&args[0], @floatFromInt(fd));
        io_lib.stdIoClose(state, &args, 1, &result, 1, &count);
        try testing.expect(result[0].type == .nil);
        if (fd == 0) continue;
        for (0..3) |_| {
            io_lib.stdIoFlush(state, &args, 1, &result, 1, &count);
            try testing.expect(result[0].type == .boolean and result[0].payload.b);
        }
    }
}

test "source line reads preserve binary bytes and consume exactly one line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const long_line = "a" ** 4095 ++ "\x00tail";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lines", .data = long_line ++ "\n\nlast" });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "lines", testing.allocator);
    defer testing.allocator.free(path);
    const state = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(state);
    var args = [_]Value{nilV()};
    defer release(args[0]);
    pushStr(&args[0], path);
    var result = [_]Value{nilV()};
    defer release(result[0]);
    var count: i32 = 0;
    io_lib.stdIoInput(state, &args, 1, &result, 1, &count);
    try testing.expect(result[0].type == .number);
    for ([_][]const u8{ long_line, "", "last" }) |expected| {
        io_lib.stdIoRead(state, &args, 0, &result, 1, &count);
        try testing.expect(result[0].type == .string);
        const line = result[0].payload.s.?;
        try testing.expectEqualSlices(u8, expected, line.data[0..line.len]);
    }
    io_lib.stdIoRead(state, &args, 0, &result, 1, &count);
    try testing.expect(result[0].type == .nil);
}

test "source io.open and io.read preserve a complete Unicode path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const name = "東京🌙.txt";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "complete path" });
    const directory = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const middle = if (@import("builtin").os.tag == .windows) "" else "./" ** 520;
    const path = try std.fs.path.join(testing.allocator, &.{ directory, middle ++ name });
    defer testing.allocator.free(path);

    const state = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(state);
    var args = [_]Value{nilV()};
    pushStr(&args[0], path);
    var result = [_]Value{nilV()};
    var count: i32 = 0;
    io_lib.stdIoOpen(state, &args, 1, &result, 1, &count);
    try testing.expect(result[0].type == .number);
    args[0] = result[0];
    defer io_lib.stdIoClose(state, &args, 1, &result, 1, &count);
    io_lib.stdIoRead(state, &args, 1, &result, 1, &count);
    try testing.expect(result[0].type == .string);
    const line = result[0].payload.s.?;
    try testing.expectEqualStrings("complete path", line.data[0..line.len]);
}

test "assert failure sets the owning state's error" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    var args = [_]Value{nilV()};
    var result = [_]Value{nilV()};
    var count: i32 = 0;
    base_lib.stdAssert(L, &args, 1, &result, 1, &count);
    try testing.expectEqual(@as(i32, 1), L.err);
    try testing.expectEqualStrings("assertion failed!", mem.sliceTo(&L.msg, 0));
}

var _gc_alloc_bytes: usize = 0;
var _gc_alloc_count: usize = 0;

pub fn readAllocBytes() usize {
    return _gc_alloc_bytes;
}

// ---------------------------------------------------------------------------
// Table library
// ---------------------------------------------------------------------------

test "gmatch iterators advance independently and terminate" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    var args = [_]Value{ nilV(), nilV() };
    lualike_pushcstring(&args[0], L, @ptrCast(@constCast("hello world")));
    lualike_pushcstring(&args[1], L, @ptrCast(@constCast("%a+")));
    defer for (&args) |*arg| release(arg.*);
    var first = [_]Value{nilV()};
    var second = [_]Value{nilV()};
    defer release(first[0]);
    defer release(second[0]);
    var count: i32 = 0;
    string_patterns.stdStringGmatch(L, &args, 2, &first, 1, &count);
    string_patterns.stdStringGmatch(L, &args, 2, &second, 1, &count);
    var result = nilV();
    defer release(result);
    var no_args: [0]Value = .{};
    lualike_call(L, &result, &first[0], &no_args, 0);
    try testing.expectEqualStrings("hello", result.payload.s.?.data[0..result.payload.s.?.len]);
    lualike_call(L, &result, &first[0], &no_args, 0);
    try testing.expectEqualStrings("world", result.payload.s.?.data[0..result.payload.s.?.len]);
    lualike_call(L, &result, &first[0], &no_args, 0);
    try testing.expectEqual(Type.nil, result.type);
    lualike_call(L, &result, &first[0], &no_args, 0);
    try testing.expectEqual(Type.nil, result.type);
    lualike_call(L, &result, &second[0], &no_args, 0);
    try testing.expectEqualStrings("hello", result.payload.s.?.data[0..result.payload.s.?.len]);
}

// ===========================================================================
// OS library
// ===========================================================================

// ===========================================================================
// Stdlib registration
// ===========================================================================

pub export fn lualike_openlibs(L: *State) void {
    // Base library
    reg(L, "", "print", base_lib.stdPrint);
    reg(L, "", "type", base_lib.stdType);
    reg(L, "", "tonumber", base_lib.stdTonumber);
    reg(L, "", "next", base_lib.stdNext);
    reg(L, "", "pairs", base_lib.stdPairs);
    reg(L, "", "ipairs", base_lib.stdIpairs);
    reg(L, "", "select", base_lib.stdSelect);
    reg(L, "", "error", base_lib.stdError);
    reg(L, "", "pcall", base_lib.stdPcall);
    reg(L, "", "xpcall", base_lib.stdPcall);
    reg(L, "", "assert", base_lib.stdAssert);
    reg(L, "", "tostring", base_lib.stdTostring);
    reg(L, "", "rawget", base_lib.stdRawget);
    reg(L, "", "rawset", base_lib.stdRawset);
    reg(L, "", "rawequal", base_lib.stdRawequal);
    reg(L, "", "rawlen", base_lib.stdRawlen);
    reg(L, "", "getmetatable", base_lib.stdGetmetatable);
    reg(L, "", "setmetatable", base_lib.stdSetmetatable);
    reg(L, "", "dofile", base_lib.stdDofile);
    reg(L, "", "load", base_lib.stdLoad);
    reg(L, "", "loadfile", base_lib.stdDofile);
    reg(L, "", "require", package_lib.stdRequire);
    reg(L, "", "collectgarbage", base_lib.stdCollectgarbage);

    // String library
    reg(L, "string", "byte", string_lib.stdStringByte);
    reg(L, "string", "char", string_lib.stdStringChar);
    reg(L, "string", "sub", string_lib.stdStringSub);
    reg(L, "string", "upper", string_lib.stdStringUpper);
    reg(L, "string", "lower", string_lib.stdStringLower);
    reg(L, "string", "reverse", string_lib.stdStringReverse);
    reg(L, "string", "rep", string_lib.stdStringRep);
    reg(L, "string", "len", string_lib.stdStringLen);
    reg(L, "string", "find", string_lib.stdStringFind);
    reg(L, "string", "match", string_patterns.stdStringMatch);
    reg(L, "string", "gmatch", string_patterns.stdStringGmatch);
    reg(L, "string", "gsub", string_patterns.stdStringGsub);
    reg(L, "string", "format", string_lib.stdStringFormat);
    reg(L, "string", "pack", string_lib.stdStringPack);
    reg(L, "string", "unpack", string_lib.stdStringUnpack);
    reg(L, "string", "packsize", string_lib.stdStringPacksize);
    reg(L, "string", "dump", string_lib.stdStringDump);

    // Table library
    reg(L, "table", "insert", table_lib.stdTableInsert);
    reg(L, "table", "remove", table_lib.stdTableRemove);
    reg(L, "table", "concat", table_lib.stdTableConcat);
    reg(L, "table", "sort", table_lib.stdTableSort);
    reg(L, "table", "move", table_lib.stdTableMove);
    reg(L, "table", "pack", table_lib.stdTablePack);
    reg(L, "table", "unpack", table_lib.stdTableUnpack);
    reg(L, "table", "create", table_lib.stdTableCreate);

    // Math library
    reg(L, "math", "abs", math_lib.stdMathAbs);
    reg(L, "math", "floor", math_lib.stdMathFloor);
    reg(L, "math", "ceil", math_lib.stdMathCeil);
    reg(L, "math", "max", math_lib.stdMathMax);
    reg(L, "math", "min", math_lib.stdMathMin);
    reg(L, "math", "sin", math_lib.stdMathSin);
    reg(L, "math", "cos", math_lib.stdMathCos);
    reg(L, "math", "tan", math_lib.stdMathTan);
    reg(L, "math", "asin", math_lib.stdMathAsin);
    reg(L, "math", "acos", math_lib.stdMathAcos);
    reg(L, "math", "atan", math_lib.stdMathAtan);
    reg(L, "math", "atan2", math_lib.stdMathAtan2);
    reg(L, "math", "sqrt", math_lib.stdMathSqrt);
    reg(L, "math", "log", math_lib.stdMathLog);
    reg(L, "math", "exp", math_lib.stdMathExp);
    reg(L, "math", "random", math_lib.stdMathRandom);
    reg(L, "math", "randomseed", math_lib.stdMathRandomseed);
    reg(L, "math", "deg", math_lib.stdMathDeg);
    reg(L, "math", "rad", math_lib.stdMathRad);
    reg(L, "math", "fmod", math_lib.stdMathFmod);
    reg(L, "math", "modf", math_lib.stdMathModf);
    reg(L, "math", "tointeger", math_lib.stdMathTointeger);
    reg(L, "math", "type", math_lib.stdMathType);
    reg(L, "math", "ult", math_lib.stdMathUlt);

    // IO library (sub-table)
    reg(L, "io", "close", io_lib.stdIoClose);
    reg(L, "io", "flush", io_lib.stdIoFlush);
    reg(L, "io", "input", io_lib.stdIoInput);
    reg(L, "io", "lines", io_lib.stdIoLines);
    reg(L, "io", "open", io_lib.stdIoOpen);
    reg(L, "io", "output", io_lib.stdIoOutput);
    reg(L, "io", "popen", io_lib.stdIoPopen);
    reg(L, "io", "read", io_lib.stdIoRead);
    reg(L, "io", "tmpfile", io_lib.stdIoTmpfile);
    reg(L, "io", "type", io_lib.stdIoType);
    reg(L, "io", "write", io_lib.stdIoWrite);

    // OS library (table with clock, date, time, difftime, exit, getenv, tmpname)
    reg(L, "os", "clock", os_lib.stdOsClock);
    reg(L, "os", "date", os_lib.stdOsDate);
    reg(L, "os", "time", os_lib.stdOsTime);
    reg(L, "os", "difftime", os_lib.stdOsDifftime);
    reg(L, "os", "exit", os_lib.stdOsExit);
    reg(L, "os", "getenv", os_lib.stdOsGetenv);
    reg(L, "os", "tmpname", os_lib.stdOsTmpname);
    reg(L, "os", "execute", os_lib.stdOsExecute);

    // Constants
    {
        var v: Value = undefined;
        lualike_pushnumber(&v, std.math.pi);
        const key = String.init("pi") catch return;
        var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
        lualike_setfield(null, &L.globals, &k, &v);
    }
    {
        var v: Value = undefined;
        lualike_pushnumber(&v, std.math.inf(f64));
        const key = String.init("huge") catch return;
        var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
        var mathKey = String.init("math") catch return;
        defer mathKey.deref();
        var mk = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = mathKey } };
        var mathTbl: Value = undefined;
        lualike_getfield(null, &mathTbl, &L.globals, &mk);
        if (mathTbl.type == .table) {
            lualike_setfield(null, &mathTbl, &k, &v);
        }
        release(mathTbl);
    }
    // math.maxinteger / math.mininteger
    {
        var v: Value = undefined;
        lualike_pushnumber(&v, @as(f64, @floatFromInt(std.math.maxInt(i64))));
        const key = String.init("maxinteger") catch return;
        var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
        var mathKey = String.init("math") catch return;
        defer mathKey.deref();
        var mk = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = mathKey } };
        var mathTbl: Value = undefined;
        lualike_getfield(null, &mathTbl, &L.globals, &mk);
        if (mathTbl.type == .table) {
            lualike_setfield(null, &mathTbl, &k, &v);
        }
        release(mathTbl);
    }
    {
        var v: Value = undefined;
        lualike_pushnumber(&v, @as(f64, @floatFromInt(std.math.minInt(i64))));
        const key = String.init("mininteger") catch return;
        var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
        var mathKey = String.init("math") catch return;
        defer mathKey.deref();
        var mk = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = mathKey } };
        var mathTbl: Value = undefined;
        lualike_getfield(null, &mathTbl, &L.globals, &mk);
        if (mathTbl.type == .table) {
            lualike_setfield(null, &mathTbl, &k, &v);
        }
        release(mathTbl);
    }
    {
        var v: Value = undefined;
        lualike_pushcstring(&v, null, @ptrCast(@constCast("Lua 5.5")));
        const key = String.init("_VERSION") catch return;
        var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
        lualike_setfield(null, &L.globals, &k, &v);
        release(v);
    }

    // Debug library
    reg(L, "debug", "traceback", debug_lib.stdDebugTraceback);
    {
        var v: Value = undefined;
        lualike_pushcstring(&v, null, @ptrCast(@constCast("LuaLike 0.3")));
        const key = String.init("version") catch return;
        var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
        var tbl: Value = undefined;
        lualike_getfield_c(null, &tbl, &L.globals, @ptrCast(@constCast("debug")));
        if (tbl.type == .table) {
            lualike_setfield(null, &tbl, &k, &v);
        }
        release(tbl);
        release(v);
    }

    // UTF8 library — basic functions
    reg(L, "utf8", "char", utf8_lib.stdUtf8Char);
    reg(L, "utf8", "len", utf8_lib.stdUtf8Len);
    reg(L, "utf8", "codes", utf8_lib.stdUtf8Codes);

    // Coroutine / Package namespace tables
    inline for (.{ "coroutine", "package" }) |ns| {
        var existing = nilV();
        lualike_getfield_c(null, &existing, &L.globals, @ptrCast(@constCast(ns)));
        if (existing.type != .table) {
            var t = nilV();
            lualike_newtable(&t);
            const key = String.init(ns) catch {
                release(t);
                release(existing);
                return;
            };
            var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
            lualike_setfield(null, &L.globals, &k, &t);
            release(t);
        }
        release(existing);
    }
    package_lib.open(L);
}

// ===========================================================================
// Tree-walk interpreter (for load() / dofile() support)
// ===========================================================================

/// An arena-allocated parsed chunk kept alive for the interpreter.
const SavedChunk = struct {
    owner: *State,
    arena: std.heap.ArenaAllocator,
    chunk: parser.Chunk,
    params: [][]const u8,
};

/// Maximum number of concurrently live interpreted closures.
const MAX_SAVED = 64;
var saved_chunks: [MAX_SAVED]?*SavedChunk = .{null} ** MAX_SAVED;

/// Call frame for the tree-walk interpreter.
const IFlag = struct {
    locals: std.StringHashMapUnmanaged(Value),
    break_pending: bool = false,
    return_pending: bool = false,
    return_storage: [256]Value = @splat(nilV()),
    return_vals: []const Value = &.{},

    fn init() IFlag {
        return .{ .locals = .{} };
    }
    fn deinit(self: *IFlag) void {
        var it = self.locals.iterator();
        while (it.next()) |e| {
            Alloc.free(e.key_ptr.*);
            release(e.value_ptr.*);
        }
        for (self.return_vals) |v| release(v);
        self.locals.deinit(Alloc);
    }
    fn set(self: *IFlag, name: []const u8, v: Value) !void {
        const gop = try self.locals.getOrPut(Alloc, name);
        if (gop.found_existing) {
            release(gop.value_ptr.*);
        } else {
            gop.key_ptr.* = try Alloc.dupe(u8, name);
        }
        gop.value_ptr.* = v;
        retain(v);
    }
    fn get(self: *IFlag, name: []const u8) ?Value {
        return self.locals.get(name);
    }
};

/// Interpreter virtual machine.
const Ivm = struct {
    L: *State,
    frames: std.ArrayList(IFlag) = .{ .items = &.{}, .capacity = 0 },

    fn init(L: *State) Ivm {
        return .{ .L = L };
    }
    fn deinit(self: *Ivm) void {
        for (self.frames.items) |*f| f.deinit();
        self.frames.deinit(Alloc);
    }
    fn push(self: *Ivm) !void {
        try self.frames.append(Alloc, IFlag.init());
    }
    fn pop(self: *Ivm) void {
        if (self.frames.items.len == 0) return;
        self.frames.items[self.frames.items.len - 1].deinit();
        self.frames.shrinkAndFree(Alloc, self.frames.items.len - 1);
    }
    fn cur(self: *Ivm) ?*IFlag {
        if (self.frames.items.len == 0) return null;
        return &self.frames.items[self.frames.items.len - 1];
    }

    fn execBlock(self: *Ivm, ss: []const *parser.Stat) anyerror!void {
        for (ss) |s| {
            if (self.L.err != 0) return error.RuntimeFailure;
            try self.execStat(s);
            if (self.L.err != 0) return error.RuntimeFailure;
            if (self.cur()) |f| if (f.return_pending or f.break_pending) return;
        }
    }

    fn execChunk(self: *Ivm, c: parser.Chunk) anyerror!Value {
        try self.execBlock(c.stats);
        if (self.cur()) |f| if (f.return_pending and f.return_vals.len > 0) {
            retain(f.return_vals[0]);
            return f.return_vals[0];
        };
        return nilV();
    }

    fn execStat(self: *Ivm, st: *const parser.Stat) anyerror!void {
        switch (st.*) {
            .goto_stmt, .label_stmt => {
                setErrorBytes(self.L, "goto/label execution is unsupported");
                return error.UnsupportedGoto;
            },
            .global_decl => {
                setErrorBytes(self.L, "global declaration execution is unsupported");
                return error.UnsupportedGlobalDeclaration;
            },
            .ret_stmt => |r| {
                var n: usize = 0;
                if (self.cur()) |f| {
                    for (f.return_vals) |v| release(v);
                    f.return_vals = &.{};
                    for (r.vals) |v| {
                        if (n >= f.return_storage.len) break;
                        f.return_storage[n] = try self.eval(v);
                        retain(f.return_storage[n]);
                        n += 1;
                    }
                    f.return_vals = f.return_storage[0..n];
                    f.return_pending = true;
                }
            },
            .break_stmt => {
                if (self.cur()) |f| f.break_pending = true;
            },
            .expr_call => |c| {
                const r = try self.eval(c);
                release(r);
            },
            .local_assign => |la| {
                for (la.attributes) |attribute| {
                    if (attribute != .none) {
                        setErrorBytes(self.L, "local attribute execution is unsupported");
                        return error.UnsupportedLocalAttribute;
                    }
                }
                var buf: [256]Value = @splat(nilV());
                var n: usize = 0;
                for (la.vals) |v| {
                    if (n >= 256) break;
                    buf[n] = try self.eval(v);
                    n += 1;
                }
                if (self.cur()) |f| for (la.names, 0..) |nm, i| try f.set(nm, if (i < n) buf[i] else nilV());
            },
            .assign => |a| {
                var buf: [256]Value = @splat(nilV());
                var n: usize = 0;
                for (a.vals) |v| {
                    if (n >= 256) break;
                    buf[n] = try self.eval(v);
                    n += 1;
                }
                for (a.vars, 0..) |ve, i| try self.setVar(ve, if (i < n) buf[i] else nilV());
            },
            .if_stmt => |is| {
                const c = try self.eval(is.cond);
                defer release(c);
                if (lualike_toboolean(&c)) try self.execBlock(is.then_block) else if (is.else_block) |eb| try self.execBlock(eb);
                if (self.cur()) |f| if (f.return_pending or f.break_pending) return;
            },
            .while_stmt => |w| while (true) {
                const c = try self.eval(w.cond);
                defer release(c);
                if (!lualike_toboolean(&c)) break;
                try self.execBlock(w.body);
                if (self.cur()) |f| {
                    if (f.break_pending) {
                        f.break_pending = false;
                        break;
                    }
                    if (f.return_pending) return;
                }
            },
            .repeat_stmt => |r| while (true) {
                try self.execBlock(r.body);
                if (self.cur()) |f| {
                    if (f.break_pending) {
                        f.break_pending = false;
                        break;
                    }
                    if (f.return_pending) return;
                }
                const c = try self.eval(r.cond);
                defer release(c);
                if (lualike_toboolean(&c)) break;
            },
            .for_stmt => |fs| {
                const sv = try self.eval(fs.start);
                defer release(sv);
                const ev = try self.eval(fs.end);
                defer release(ev);
                var stp: f64 = 1.0;
                if (fs.step) |s| {
                    const sv2 = try self.eval(s);
                    defer release(sv2);
                    stp = lualike_tonumber(&sv2);
                }
                var i = lualike_tonumber(&sv);
                const end = lualike_tonumber(&ev);
                if (self.cur()) |f| while ((stp >= 0 and i <= end) or (stp < 0 and i >= end)) {
                    try f.set(fs.var_name, .{ .type = .number, ._pad = undefined, .payload = .{ .n = i } });
                    try self.execBlock(fs.body);
                    if (f.break_pending) {
                        f.break_pending = false;
                        break;
                    }
                    if (f.return_pending) return;
                    i += stp;
                };
            },
            .foreach_stmt => |fe| {
                if (fe.iter_exprs.len != 1) {
                    setErrorBytes(self.L, "multiple iterator expression execution is unsupported");
                    return error.UnsupportedIteratorExpressions;
                }
                // Use evalMulti to capture all return values of the iterator expression
                var iter_results: [3]Value = @splat(nilV());
                const niter = try self.evalMulti(fe.iter_exprs[0], iter_results[0..]);
                defer for (iter_results[0..niter]) |*v| release(v.*);
                var f: Value = if (niter > 0) iter_results[0] else nilV();
                var s: Value = if (niter > 1) iter_results[1] else nilV();
                var var_k: Value = if (niter > 2) iter_results[2] else nilV();
                retain(f);
                retain(s);
                retain(var_k);
                defer {
                    release(f);
                    release(s);
                    release(var_k);
                }
                if (self.cur()) |fr| {
                    // If no function returned, try 'next' global
                    if (f.type != .function_ and f.type != .nativefn and f.type != .interpreted) {
                        const nk = String.init("next") catch return;
                        var nv = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = nk } };
                        defer release(nv);
                        release(f);
                        lualike_getfield(null, &f, &self.L.globals, &nv);
                        if (f.type == .nil) return;
                    }
                    // If no state, use a global lookup or the function itself
                    if (s.type == .nil) {
                        s = f;
                        retain(f);
                    }
                    while (true) {
                        var call_args: [2]Value = .{ s, var_k };
                        retain(s);
                        retain(var_k);
                        defer {
                            release(call_args[0]);
                            release(call_args[1]);
                        }
                        var res: [2]Value = @splat(nilV());
                        const nres = try self.callMulti(f, call_args[0..2], res[0..]);
                        if (nres < 1 or res[0].type == .nil) {
                            defer for (res[0..nres]) |*v| release(v.*);
                            break;
                        }
                        defer for (res[0..nres]) |*v| release(v.*);
                        if (fe.iter_vars.len >= 1) {
                            try fr.set(fe.iter_vars[0], res[0]);
                        }
                        if (fe.iter_vars.len >= 2 and nres >= 2) {
                            try fr.set(fe.iter_vars[1], res[1]);
                        }
                        try self.execBlock(fe.body);
                        if (fr.break_pending) {
                            fr.break_pending = false;
                            break;
                        }
                        if (fr.return_pending) return;
                        var_k = res[0];
                        retain(var_k);
                    }
                }
            },
            .block => |b| try self.execBlock(b),
            .func_def => |fd| {
                if (fd.explicit_global) {
                    setErrorBytes(self.L, "global declaration execution is unsupported");
                    return error.UnsupportedGlobalDeclaration;
                }
                if (fd.name_fields.len != 0 or fd.method_name != null) {
                    setErrorBytes(self.L, "qualified function declaration execution is unsupported");
                    return error.UnsupportedQualifiedFunction;
                }
                try self.checkVarargBinding(fd.vararg_name);
                const closure = self.makeInterpreted(fd.params, fd.body) orelse return;
                const key = String.init(fd.name) catch {
                    release(closure);
                    return;
                };
                var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = key } };
                defer release(k);
                lualike_setfield(null, &self.L.globals, &k, &closure);
                release(closure);
            },
            .local_func_def => |fd| {
                try self.checkVarargBinding(fd.vararg_name);
                const closure = self.makeInterpreted(fd.params, fd.body) orelse return;
                if (self.cur()) |frame| {
                    frame.set(fd.name, closure) catch {};
                }
                release(closure);
            },
        }
    }

    fn checkVarargBinding(self: *Ivm, name: ?[]const u8) error{UnsupportedNamedVararg}!void {
        if (name != null) {
            setErrorBytes(self.L, "named vararg execution is unsupported");
            return error.UnsupportedNamedVararg;
        }
    }

    fn makeInterpreted(self: *Ivm, params: [][]const u8, body: []*parser.Stat) ?Value {
        const sc = Alloc.create(SavedChunk) catch return null;
        sc.* = .{ .owner = self.L, .arena = std.heap.ArenaAllocator.init(Alloc), .chunk = .{ .stats = &.{} }, .params = &.{} };
        sc.params = sc.arena.allocator().dupe([]const u8, params) catch {
            sc.arena.deinit();
            Alloc.destroy(sc);
            return null;
        };
        sc.chunk.stats = sc.arena.allocator().dupe(*parser.Stat, body) catch {
            sc.arena.deinit();
            Alloc.destroy(sc);
            return null;
        };
        var idx: usize = 0;
        while (idx < MAX_SAVED and saved_chunks[idx] != null) idx += 1;
        if (idx >= MAX_SAVED) {
            sc.arena.deinit();
            Alloc.destroy(sc);
            return null;
        }
        saved_chunks[idx] = sc;
        return Value{ .type = .interpreted, ._pad = undefined, .payload = .{ .t = @intFromPtr(sc) } };
    }

    fn setVar(self: *Ivm, ve: *const parser.Exp, v: Value) anyerror!void {
        switch (ve.*) {
            .var_name => |nm| {
                if (self.cur()) |f| {
                    if (f.locals.contains(nm)) {
                        try f.set(nm, v);
                        return;
                    }
                }
                const ks = String.init(nm) catch return;
                var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = ks } };
                defer release(k);
                lualike_setfield(null, &self.L.globals, &k, &v);
            },
            .index => |ix| {
                var o = try self.eval(ix.obj);
                defer release(o);
                const k = try self.eval(ix.key);
                defer release(k);
                lualike_setfield(null, &o, &k, &v);
            },
            .dot => |d| {
                var o = try self.eval(d.obj);
                defer release(o);
                const ks = String.init(d.key) catch return;
                var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = ks } };
                defer release(k);
                lualike_setfield(null, &o, &k, &v);
            },
            else => {},
        }
    }

    /// Call a function and return multiple results into `buf`. Returns count.
    fn callMulti(self: *Ivm, fv: Value, args: []Value, buf: []Value) anyerror!usize {
        if (fv.type == .nativefn) {
            const nbuf = @min(buf.len, 8);
            var tmp: [8]Value = @splat(nilV());
            defer for (&tmp) |value| release(value);
            const cfn: NativeFn = @ptrFromInt(fv.payload.cfn);
            var nr: i32 = 0;
            cfn(self.L, args.ptr, @intCast(args.len), &tmp, @intCast(nbuf), &nr);
            if (self.L.err != 0) return error.RuntimeFailure;
            if (nr < 0 or nr > tmp.len) {
                setErrorBytes(self.L, "invalid native result count");
                return error.RuntimeFailure;
            }
            const n = @min(@as(usize, @intCast(nr)), buf.len);
            for (0..n) |i| {
                buf[i] = tmp[i];
                retain(buf[i]);
            }
            return n;
        }
        if (fv.type == .function_) {
            const c: *Closure = @ptrFromInt(fv.payload.fn_ptr);
            if (c.fn_ptr) |cfn| {
                var regs: [16]Value = @splat(nilV());
                const na = @min(args.len, @as(usize, 16));
                for (0..na) |i| {
                    regs[i] = args[i];
                    retain(regs[i]);
                }
                defer for (&regs) |value| release(value);
                var ev: [1]Value = @splat(nilV());
                cfn(self.L, &regs, 16, c.upvals, c.nupvals, &ev, 0, c.constants, c.nconstants);
                if (self.L.err != 0) return error.RuntimeFailure;
                const n = @min(@as(usize, 1), buf.len);
                if (n > 0) {
                    buf[0] = regs[0];
                    retain(buf[0]);
                }
                return n;
            }
        }
        if (fv.type == .interpreted) {
            const sc: *SavedChunk = @ptrFromInt(fv.payload.t);
            self.push() catch return 0;
            for (sc.params, 0..) |p, i| {
                if (i < args.len) {
                    retain(args[i]);
                    self.cur().?.set(p, args[i]) catch {};
                }
            }
            const r = self.execChunk(sc.chunk) catch nilV();
            self.pop();
            if (self.L.err != 0) {
                release(r);
                return error.RuntimeFailure;
            }
            if (buf.len > 0) {
                buf[0] = r;
                retain(buf[0]);
            }
            release(r);
            return 1;
        }
        setErrorBytes(self.L, "attempt to call a non-function value");
        return error.RuntimeFailure;
    }

    fn call(self: *Ivm, fv: Value, args: []Value) anyerror!Value {
        if (fv.type == .nativefn) {
            const cfn: NativeFn = @ptrFromInt(fv.payload.cfn);
            var rr: [8]Value = @splat(nilV());
            defer for (&rr) |value| release(value);
            var nr: i32 = 0;
            cfn(self.L, args.ptr, @intCast(args.len), &rr, 8, &nr);
            if (self.L.err != 0) return error.RuntimeFailure;
            if (nr < 0 or nr > rr.len) {
                setErrorBytes(self.L, "invalid native result count");
                return error.RuntimeFailure;
            }
            if (nr > 0) {
                retain(rr[0]);
                return rr[0];
            }
            return nilV();
        }
        if (fv.type == .function_) {
            const c: *Closure = @ptrFromInt(fv.payload.fn_ptr);
            if (c.fn_ptr) |cfn| {
                var regs: [16]Value = @splat(nilV());
                const na = @min(@as(usize, @intCast(args.len)), @as(usize, 16));
                for (0..na) |i| {
                    regs[i] = args[i];
                    retain(regs[i]);
                }
                defer for (&regs) |*r| release(r.*);
                var ev: [1]Value = @splat(nilV());
                cfn(self.L, &regs, 16, c.upvals, c.nupvals, &ev, 0, c.constants, c.nconstants);
                if (self.L.err != 0) return error.RuntimeFailure;
                retain(regs[0]);
                return regs[0];
            }
        }
        if (fv.type == .interpreted) {
            const sc: *SavedChunk = @ptrFromInt(fv.payload.t);
            self.push() catch return nilV();
            for (sc.params, 0..) |p, i| {
                if (i < args.len) {
                    retain(args[i]);
                    self.cur().?.set(p, args[i]) catch {};
                }
            }
            const r = self.execChunk(sc.chunk);
            self.pop();
            return r;
        }
        setErrorBytes(self.L, "attempt to call a non-function value");
        return error.RuntimeFailure;
    }

    /// Evaluate an expression, returning multiple results into `buf`.
    /// Returns the number of results written.
    fn evalMulti(self: *Ivm, e: *const parser.Exp, buf: []Value) !usize {
        switch (e.*) {
            .call => |c| {
                if (c.single_result) {
                    const value = try self.eval(e);
                    if (buf.len == 0) {
                        release(value);
                        return 0;
                    }
                    buf[0] = value;
                    return 1;
                }
                const fv = try self.eval(c.func);
                defer release(fv);
                var aa: [256]Value = @splat(nilV());
                var n: usize = 0;
                for (c.args) |a| {
                    if (n >= 256) break;
                    aa[n] = try self.eval(a);
                    n += 1;
                }
                defer for (aa[0..n]) |*a| release(a.*);
                return self.callMulti(fv, aa[0..n], buf);
            },
            .method_call => |m| {
                var o = try self.eval(m.obj);
                defer release(o);
                const ks = String.init(m.method) catch return 0;
                var mk = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = ks } };
                defer release(mk);
                var mv: Value = undefined;
                lualike_getfield(null, &mv, &o, &mk);
                defer release(mv);
                var aa: [256]Value = undefined;
                var n: usize = 0;
                aa[n] = o;
                retain(o);
                n += 1;
                for (m.args) |a| {
                    if (n >= 256) break;
                    aa[n] = try self.eval(a);
                    n += 1;
                }
                defer for (aa[0..n]) |*a| release(a.*);
                return self.callMulti(mv, aa[0..n], buf);
            },
            else => {
                if (buf.len > 0) {
                    buf[0] = try self.eval(e);
                    return 1;
                }
                return 0;
            },
        }
    }

    fn eval(self: *Ivm, e: *const parser.Exp) !Value {
        switch (e.*) {
            .vararg, .vararg_single => {
                self.L.err = 1;
                const message = "vararg execution is unsupported";
                @memcpy(self.L.msg[0..message.len], message);
                self.L.msg[message.len] = 0;
                return error.UnsupportedVarargExecution;
            },
            .nil_literal => return nilV(),
            .bool_literal => |b| {
                var v: Value = undefined;
                lualike_pushboolean(&v, b);
                return v;
            },
            .number_literal => |n| {
                var v: Value = undefined;
                lualike_pushnumber(&v, n);
                return v;
            },
            .integer_literal => |i| {
                var v: Value = undefined;
                lualike_pushinteger(&v, i);
                return v;
            },
            .string_literal => |s| {
                const str = String.init(s) catch return nilV();
                return Value{ .type = .string, ._pad = undefined, .payload = .{ .s = str } };
            },
            .var_name => |nm| {
                if (self.cur()) |f| if (f.get(nm)) |v| {
                    retain(v);
                    return v;
                };
                const ks = String.init(nm) catch return nilV();
                var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = ks } };
                defer release(k);
                var r: Value = undefined;
                lualike_getfield(null, &r, &self.L.globals, &k);
                return r;
            },
            .unop => |u| {
                const rh = try self.eval(u.rhs);
                defer release(rh);
                var r: Value = undefined;
                switch (u.op) {
                    .minus => lualike_unm(null, &r, &rh),
                    .not_op => {
                        lualike_pushboolean(&r, !lualike_toboolean(&rh));
                    },
                    .len => lualike_len(null, &r, &rh),
                    .bnot => lualike_bnot(&r, &rh),
                }
                return r;
            },
            .binop => |b| {
                if (b.op == .and_op) {
                    const lh = try self.eval(b.lhs);
                    defer release(lh);
                    if (!lualike_toboolean(&lh)) return lh;
                    return self.eval(b.rhs);
                }
                if (b.op == .or_op) {
                    const lh = try self.eval(b.lhs);
                    defer release(lh);
                    if (lualike_toboolean(&lh)) return lh;
                    return self.eval(b.rhs);
                }
                const lh = try self.eval(b.lhs);
                defer release(lh);
                const rh = try self.eval(b.rhs);
                defer release(rh);
                var r: Value = undefined;
                switch (b.op) {
                    .add => lualike_add(null, &r, &lh, &rh),
                    .sub => lualike_sub(null, &r, &lh, &rh),
                    .mul => lualike_mul(null, &r, &lh, &rh),
                    .div => lualike_div(null, &r, &lh, &rh),
                    .mod => lualike_mod(null, &r, &lh, &rh),
                    .pow => lualike_pow(null, &r, &lh, &rh),
                    .idiv => lualike_idiv(null, &r, &lh, &rh),
                    .band => lualike_band(&r, &lh, &rh),
                    .bor => lualike_bor(&r, &lh, &rh),
                    .bxor => lualike_bxor(&r, &lh, &rh),
                    .shl => lualike_shl(&r, &lh, &rh),
                    .shr => lualike_shr(&r, &lh, &rh),
                    .concat => lualike_concat(null, &r, &lh, &rh),
                    .lt => lualike_lt(null, &r, &lh, &rh),
                    .gt => lualike_lt(null, &r, &rh, &lh),
                    .le => lualike_le(null, &r, &lh, &rh),
                    .ge => lualike_le(null, &r, &rh, &lh),
                    .eq => lualike_eq(null, &r, &lh, &rh),
                    .ne => {
                        lualike_eq(null, &r, &lh, &rh);
                        r.payload.b = !r.payload.b;
                    },
                    .and_op, .or_op => unreachable,
                }
                return r;
            },
            .call => |c| {
                const fv = try self.eval(c.func);
                defer release(fv);
                var aa: [256]Value = @splat(nilV());
                var n: usize = 0;
                for (c.args) |a| {
                    if (n >= 256) break;
                    aa[n] = try self.eval(a);
                    n += 1;
                }
                defer for (aa[0..n]) |*a| release(a.*);
                return try self.call(fv, aa[0..n]);
            },
            .table => |t| {
                const tb = Table.init() catch return nilV();
                var tv = Value{ .type = .table, ._pad = undefined, .payload = .{ .t = @intFromPtr(tb) } };
                var idx: i64 = 1;
                for (t.fields) |fe| switch (fe.*) {
                    .field => |f| {
                        const k = try self.eval(f.key);
                        defer release(k);
                        const v = try self.eval(f.value);
                        defer release(v);
                        lualike_setfield(null, &tv, &k, &v);
                    },
                    else => {
                        const v = try self.eval(fe);
                        defer release(v);
                        var k: Value = undefined;
                        lualike_pushnumber(&k, @as(f64, @floatFromInt(idx)));
                        defer release(k);
                        lualike_setfield(null, &tv, &k, &v);
                        idx += 1;
                    },
                };
                return tv;
            },
            .field => return nilV(),
            .index => |ix| {
                const o = try self.eval(ix.obj);
                defer release(o);
                const k = try self.eval(ix.key);
                defer release(k);
                var r: Value = undefined;
                lualike_getfield(null, &r, &o, &k);
                return r;
            },
            .dot => |d| {
                const o = try self.eval(d.obj);
                defer release(o);
                const ks = String.init(d.key) catch return nilV();
                var k = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = ks } };
                defer release(k);
                var r: Value = undefined;
                lualike_getfield(null, &r, &o, &k);
                return r;
            },
            .method_call => |m| {
                const o = try self.eval(m.obj);
                defer release(o);
                const ks = String.init(m.method) catch return nilV();
                var mk = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = ks } };
                defer release(mk);
                var mv: Value = undefined;
                lualike_getfield(null, &mv, &o, &mk);
                defer release(mv);
                var aa: [256]Value = undefined;
                var n: usize = 0;
                aa[n] = o;
                retain(o);
                n += 1;
                for (m.args) |a| {
                    if (n >= 256) break;
                    aa[n] = try self.eval(a);
                    n += 1;
                }
                defer for (aa[0..n]) |*a| release(a.*);
                return try self.call(mv, aa[0..n]);
            },
            .function => |f| {
                try self.checkVarargBinding(f.vararg_name);
                return self.makeInterpreted(f.params, f.body) orelse nilV();
            },
        }
    }
};

/// Create an interpreted closure from a parsed chunk.
pub fn interpMakeClosure(owner: *State, dst: *Value, p: *parser.Parser, chunk: parser.Chunk) void {
    const sc = Alloc.create(SavedChunk) catch {
        p.deinit();
        lualike_pushnil(dst);
        return;
    };
    sc.* = .{ .owner = owner, .arena = p.arena, .chunk = chunk, .params = &.{} };
    var idx: usize = 0;
    while (idx < MAX_SAVED and saved_chunks[idx] != null) idx += 1;
    if (idx >= MAX_SAVED) {
        sc.arena.deinit();
        Alloc.destroy(sc);
        lualike_pushnil(dst);
        return;
    }
    saved_chunks[idx] = sc;
    dst.* = Value{ .type = .interpreted, ._pad = undefined, .payload = .{ .t = @intFromPtr(sc) } };
}

/// Small ownership-safe execution facade for native-asset clients.
const RtSession = struct {
    state: *State,
    vm: Ivm,
    result: Value = nilV(),
    host_dispatch: ?*const fn (i64, usize) callconv(.c) i32 = null,
    request_id: i64 = 0,
    run: ?*HostRun = null,
    callback_args: ?[]const bytecode.Constant = null,
    call_args: std.ArrayList(bytecode.Constant) = .empty,
    callback_result: bytecode.Constant = .nil,
    next_handle: i64 = 0,
    handle_tag: u32 = 0,
    exact_integer: i64 = 0,
    has_exact_integer: bool = false,
    bytecode_globals: bytecode.Environment = .{ .allocator = Alloc },
    error_message: [256]u8 = [_]u8{0} ** 256,
    source_arenas: std.ArrayList(std.heap.ArenaAllocator) = .empty,

    fn destroy(self: *RtSession) !void {
        if (self.run) |run| {
            const driver = try HostRun.enterDriver();
            defer driver.leave();
            self.bytecode_globals.host.cancelled = true;
            run.reply = 1;
            _ = run.drive();
        }
        self.call_args.deinit(Alloc);
        release(self.result);
        self.bytecode_globals.deinit();
        self.vm.deinit();
        lualike_freestate(self.state);
        for (self.source_arenas.items) |*arena| arena.deinit();
        self.source_arenas.deinit(Alloc);
        Alloc.destroy(self);
    }

    fn setError(self: *RtSession, message: []const u8) void {
        const n = @min(message.len, self.error_message.len - 1);
        @memcpy(self.error_message[0..n], message[0..n]);
        self.error_message[n] = 0;
    }
};

export fn rt_session_create() ?*anyopaque {
    const state = lualike_newstate() orelse return null;
    state.err = 0;
    const session = Alloc.create(RtSession) catch {
        lualike_freestate(state);
        return null;
    };
    session.* = .{
        .state = state,
        .vm = Ivm.init(state),
    };
    session.vm.push() catch {
        lualike_freestate(state);
        Alloc.destroy(session);
        return null;
    };
    return @ptrCast(session);
}

export fn rt_session_try_destroy(handle: ?*anyopaque) i32 {
    const session: *RtSession = @ptrCast(@alignCast(handle orelse return 0));
    session.destroy() catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    return 0;
}

export fn rt_session_destroy(handle: ?*anyopaque) void {
    if (rt_session_try_destroy(handle) != 0) @panic("unable to unwind a suspended Lua session");
}

/// Execute a chunk and retain one scalar result. Return codes: 0 success,
/// 1 parse/execution failure, 2 unsupported result type.
export fn rt_session_execute(handle: *anyopaque, source: [*]const u8, len: usize) i32 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    release(session.result);
    session.result = nilV();
    session.handle_tag = 0;
    session.has_exact_integer = false;
    session.error_message[0] = 0;
    session.state.err = 0;
    if (session.vm.cur()) |frame| {
        for (frame.return_vals) |v| release(v);
        frame.return_vals = &.{};
        frame.return_pending = false;
        frame.break_pending = false;
    }

    var parsed = parser.Parser.init(source[0..len]);
    const chunk = parsed.parseChunk() catch |err| {
        var message: [256]u8 = undefined;
        const detail = std.fmt.bufPrint(&message, "Lua parse failed at line {d}, byte {d}: {s}", .{
            parsed.lexer.line, parsed.lexer.pos, @errorName(err),
        }) catch "Lua parse failed";
        session.setError(detail);
        parsed.deinit();
        return 1;
    };
    const chunks_before = ownedChunkCount(session.state);
    const result = session.vm.execChunk(chunk) catch {
        if (ownedChunkCount(session.state) != chunks_before) {
            session.source_arenas.append(Alloc, parsed.arena) catch parsed.deinit();
        } else parsed.deinit();
        session.setError(if (session.state.err != 0) mem.sliceTo(&session.state.msg, 0) else "Lua execution failed");
        return 1;
    };
    if (session.state.err != 0) {
        release(result);
        session.setError(mem.sliceTo(&session.state.msg, 0));
        return 1;
    }
    if (ownedChunkCount(session.state) != chunks_before) {
        session.source_arenas.append(Alloc, parsed.arena) catch {
            parsed.deinit();
            session.setError("out of memory");
            return 1;
        };
    } else parsed.deinit();
    if (result.type != .nil and result.type != .boolean and result.type != .number and result.type != .string) {
        release(result);
        session.setError("unsupported result type");
        return 2;
    }
    session.result = result;
    return 0;
}

/// Execute a bounded Lua 5.5 register-bytecode chunk. Unsupported chunks and
/// opcodes fail explicitly; this entry point never falls back to source parsing.
fn bytecodePrint(context: *anyopaque, bytes: []const u8) !void {
    const state: *State = @ptrCast(@alignCast(context));
    if (state.print_fn != null) {
        const Request = struct {
            state: *State,
            bytes: []const u8,
            fn invoke(raw: *anyopaque) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                printBytes(self.state, self.bytes);
            }
        };
        var request: Request = .{ .state = state, .bytes = bytes };
        HostRun.invokeOnCaller(&request, Request.invoke);
    } else printBytes(state, bytes);
    if (state.err != 0) return error.OutputFailed;
}

export fn rt_session_execute_bytecode(handle: *anyopaque, bytes: [*]const u8, len: usize) i32 {
    return startHostRun(handle, bytes, len, false, false, false);
}

export fn rt_session_execute_retained(handle: *anyopaque, bytes: [*]const u8, len: usize) i32 {
    return startHostRun(handle, bytes, len, false, true, false);
}

fn executeSessionBytecode(handle: *anyopaque, bytes: [*]const u8, len: usize, retain_complex: bool) i32 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    session.bytecode_globals.output = .{ .context = session.state, .write = bytecodePrint };
    release(session.result);
    session.result = nilV();
    session.handle_tag = 0;
    session.has_exact_integer = false;
    session.error_message[0] = 0;
    session.state.err = 0;

    // Code can become session-owned; account its backing allocations from birth.
    var arena = std.heap.ArenaAllocator.init(session.bytecode_globals.heap());
    defer arena.deinit();
    if (len > bytecode.max_chunk_bytes) {
        session.setError("ChunkLimitExceeded");
        return 1;
    }
    const owned_bytes = arena.allocator().dupe(u8, bytes[0..len]) catch {
        session.setError("out of memory");
        return 1;
    };
    const proto = bytecode.parse(arena.allocator(), owned_bytes) catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    const validation = @import("../bytecode/validation.zig");
    var failure: validation.UnsupportedInstruction = undefined;
    validation.validateDiagnosed(arena.allocator(), proto, 0, &failure) catch |err| {
        if (err == error.UnsupportedOpcode) {
            var detail: [192]u8 = undefined;
            const message = std.fmt.bufPrint(
                &detail,
                "UnsupportedOpcode opcode={d} pc={d} word=0x{x}",
                .{ failure.opcode, failure.pc, failure.word },
            ) catch "UnsupportedOpcode";
            session.setError(message);
        } else {
            session.setError(@errorName(err));
        }
        return 1;
    };
    const prepared: bytecode.PreparedPrototype = .{ .root = proto };
    const strings = session.bytecode_globals.strings() catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    const checkpoint = strings.checkpoint();
    bytecode.ownLiterals(&session.bytecode_globals, proto) catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    const executing: ?*bool = if (proto.child_count != 0)
        session.bytecode_globals.retainExecutingPrototype(&arena, proto) catch |err| {
            strings.rollback(checkpoint);
            session.setError(@errorName(err));
            return 1;
        }
    else
        null;
    defer if (executing) |active| {
        active.* = false;
    };
    bytecode.openLibraries(&session.bytecode_globals) catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    // Execution scratch is caller-owned and never transferred with code.
    var execution_arena = std.heap.ArenaAllocator.init(Alloc);
    defer execution_arena.deinit();
    const result = bytecode.executePrepared(execution_arena.allocator(), prepared, &session.bytecode_globals) catch |err| {
        const value = session.bytecode_globals.last_error;
        session.setError(if (err == error.LuaError and value != null and value.? == .string)
            value.?.string
        else
            @errorName(err));
        return 1;
    };
    resetHostResult(session);
    return storeBytecodeResult(session, result, retain_complex);
}

const handle_wire = @import("../testing/tripwire.zig").module(enum { reserve }, error{OutOfMemory});

fn reserveResultHandle(session: *RtSession) !void {
    try handle_wire.check(.reserve);
    try session.bytecode_globals.host_handles.ensureUnusedCapacity(session.bytecode_globals.heap(), 1);
}

fn storeBytecodeResult(session: *RtSession, result: ?bytecode.Constant, retain_complex: bool) i32 {
    if (result) |value| switch (value) {
        .integer => |integer| {
            session.exact_integer = integer;
            session.has_exact_integer = true;
        },
        .number => |number| {
            session.result = Value{ .type = .number, ._pad = undefined, .payload = .{ .n = number } };
        },
        .nil => {},
        .boolean => |boolean| {
            session.result = Value{ .type = .boolean, ._pad = undefined, .payload = .{ .b = boolean } };
        },
        .string => |bytes_value| {
            const string = String.init(bytes_value) catch {
                session.setError("out of memory");
                return 1;
            };
            session.result = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = string } };
        },
        .table, .function, .native, .light_userdata, .userdata, .thread => {
            if (retain_complex) {
                const id = std.math.add(i64, session.next_handle, 1) catch {
                    session.setError("handle limit exceeded");
                    return 1;
                };
                reserveResultHandle(session) catch {
                    session.setError("out of memory");
                    return 1;
                };
                session.bytecode_globals.host_handles.putAssumeCapacity(id, value);
                session.next_handle = id;
                session.exact_integer = id;
                session.handle_tag = handleTag(value).?;
                return 0;
            }
            session.setError("unsupported bytecode result type");
            return 2;
        },
    };
    return 0;
}

test "retained result publication preserves prior handles on failure and retry" {
    const handle = rt_session_create() orelse return error.OutOfMemory;
    defer rt_session_destroy(handle);
    const session: *RtSession = @ptrCast(@alignCast(handle));
    const table = try session.bytecode_globals.newTable();
    try session.bytecode_globals.set("held", .{ .table = table });
    try testing.expectEqual(0, rt_session_get_global(handle, "held", 4));
    const first = rt_session_integer(handle);
    defer handle_wire.reset();
    handle_wire.errorAlways(.reserve, error.OutOfMemory);
    try testing.expectEqual(1, rt_session_get_global(handle, "held", 4));
    try handle_wire.end(.reset);
    try testing.expectEqual(0, rt_session_result_type(handle));
    try testing.expectEqual(1, session.bytecode_globals.host_handles.count());
    try testing.expectEqual(table, session.bytecode_globals.host_handles.get(first).?.table);
    try testing.expectEqual(0, rt_session_get_global(handle, "held", 4));
    try testing.expectEqual(5, rt_session_result_type(handle));
    try testing.expectEqual(first + 1, rt_session_integer(handle));
    rt_session_release_handle(handle, first);
    rt_session_release_handle(handle, first + 1);
    try testing.expectEqual(0, session.bytecode_globals.host_handles.count());
}

test "ABI validates retained handle kinds before changing a global" {
    const handle = rt_session_create() orelse return error.OutOfMemory;
    defer rt_session_destroy(handle);
    const session: *RtSession = @ptrCast(@alignCast(handle));
    const table = try session.bytecode_globals.newTable();
    try session.bytecode_globals.set("held", .{ .table = table });
    try testing.expectEqual(0, rt_session_get_global(handle, "held", 4));
    const id = rt_session_integer(handle);
    try testing.expectEqual(0, rt_session_set_global(handle, "alias", 5, 4, 42, 0, "", 0));
    for (6..9) |tag| {
        try testing.expectEqual(1, rt_session_set_global(handle, "alias", 5, @intCast(tag), id, 0, "", 0));
        try testing.expectEqualStrings("InvalidSessionHandle", std.mem.span(rt_session_error(handle)));
        try testing.expectEqual(0, rt_session_get_global(handle, "alias", 5));
        try testing.expectEqual(42, rt_session_integer(handle));
    }
    try testing.expectEqual(0, rt_session_set_global(handle, "alias", 5, 5, id, 0, "", 0));
    rt_session_release_handle(handle, id);
    try testing.expectEqual(1, rt_session_set_global(handle, "alias", 5, 5, id, 0, "", 0));
    try testing.expectEqual(table, (try session.bytecode_globals.globalTable()).get(.{ .string = "alias" }).table);
}

fn ownedChunkCount(owner: *State) usize {
    var count: usize = 0;
    for (saved_chunks) |maybe_chunk| {
        if (maybe_chunk) |chunk| {
            if (chunk.owner == owner) count += 1;
        }
    }
    return count;
}

export fn rt_session_result_type(handle: *anyopaque) u32 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    // Tag 4 is local to the scalar session ABI, not the runtime Value enum.
    if (session.handle_tag != 0) return session.handle_tag;
    if (session.has_exact_integer) return 4;
    return @intFromEnum(session.result.type);
}
export fn rt_session_integer(handle: *anyopaque) i64 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    return if (session.has_exact_integer or session.handle_tag != 0) session.exact_integer else 0;
}
export fn rt_session_number(handle: *anyopaque) f64 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    return if (session.result.type == .number) session.result.payload.n else 0;
}
export fn rt_session_boolean(handle: *anyopaque) bool {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    return session.result.type == .boolean and session.result.payload.b;
}
export fn rt_session_string(handle: *anyopaque) ?[*]const u8 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    if (session.result.type != .string) return null;
    const string = session.result.payload.s orelse return null;
    return string.data;
}
export fn rt_session_string_length(handle: *anyopaque) usize {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    if (session.result.type != .string) return 0;
    const string = session.result.payload.s orelse return 0;
    return string.len;
}
export fn rt_session_error(handle: *anyopaque) [*:0]const u8 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    return @ptrCast(&session.error_message);
}

// ===========================================================================
// Tests
// ===========================================================================
const testing = std.testing;

test "extracted string library exposes its native callback" {
    const state = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(state);
    var args: [1]Value = @splat(nilV());
    var results: [1]Value = @splat(nilV());
    lualike_pushstring(&args[0], null, @constCast("aBc"), 3);
    var result_count: i32 = 0;
    string_lib.stdStringUpper(state, &args, 1, &results, 1, &result_count);
    defer release(args[0]);
    defer release(results[0]);
    try testing.expectEqual(@as(i32, 1), result_count);
    try testing.expectEqualStrings("ABC", results[0].payload.s.?.data[0..results[0].payload.s.?.len]);
}

test "extracted string format callback formats numeric arguments" {
    const state = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(state);
    var args: [2]Value = @splat(nilV());
    var results: [1]Value = @splat(nilV());
    lualike_pushstring(&args[0], null, @constCast("value=%d"), 8);
    lualike_pushnumber(&args[1], 42);
    var result_count: i32 = 0;
    string_lib.stdStringFormat(state, &args, 2, &results, 1, &result_count);
    defer release(args[0]);
    defer release(results[0]);
    try testing.expectEqual(@as(i32, 1), result_count);
    try testing.expectEqualStrings("value=42", results[0].payload.s.?.data[0..results[0].payload.s.?.len]);
}

test "extracted string pack callbacks round-trip a byte" {
    const state = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(state);
    var pack_args: [2]Value = @splat(nilV());
    var packed_values: [1]Value = @splat(nilV());
    lualike_pushstring(&pack_args[0], null, @constCast("B"), 1);
    lualike_pushnumber(&pack_args[1], 65);
    var packed_count: i32 = 0;
    string_lib.stdStringPack(state, &pack_args, 2, &packed_values, 1, &packed_count);
    defer release(pack_args[0]);
    defer release(packed_values[0]);
    try testing.expectEqual(@as(i32, 1), packed_count);
    try testing.expectEqual(@as(usize, 1), packed_values[0].payload.s.?.len);
    try testing.expectEqual(@as(u8, 65), packed_values[0].payload.s.?.data[0]);

    var unpack_args: [2]Value = @splat(nilV());
    var unpacked: [2]Value = @splat(nilV());
    lualike_copy(&unpack_args[0], &packed_values[0]);
    lualike_pushstring(&unpack_args[1], null, @constCast("B"), 1);
    var unpacked_count: i32 = 0;
    string_lib.stdStringUnpack(state, &unpack_args, 2, &unpacked, 2, &unpacked_count);
    defer release(unpack_args[0]);
    defer release(unpack_args[1]);
    defer release(unpacked[0]);
    defer release(unpacked[1]);
    try testing.expectEqual(@as(i32, 2), unpacked_count);
    try testing.expectEqual(@as(f64, 65), unpacked[0].payload.n);
    try testing.expectEqual(@as(f64, 1), unpacked[1].payload.n);
}

test "session executes and preserves scalar results" {
    const handle = rt_session_create() orelse return error.OutOfMemory;
    defer rt_session_destroy(handle);
    const source = "return 6 * 7";
    try testing.expectEqual(@as(i32, 0), rt_session_execute(handle, source.ptr, source.len));
    try testing.expectEqual(@as(u32, 2), rt_session_result_type(handle));
    try testing.expectEqual(@as(f64, 42), rt_session_number(handle));
}

test "source sessions return distinct temporary pathnames" {
    const session = rt_session_create() orelse return error.OutOfMemory;
    defer rt_session_destroy(session);
    const source = "return os.tmpname()";
    try testing.expectEqual(0, rt_session_execute(session, source.ptr, source.len));
    const first = try testing.allocator.dupe(u8, rt_session_string(session).?[0..rt_session_string_length(session)]);
    defer testing.allocator.free(first);
    try testing.expectEqual(0, rt_session_execute(session, source.ptr, source.len));
    const second = rt_session_string(session).?[0..rt_session_string_length(session)];
    try testing.expect(std.mem.startsWith(u8, std.fs.path.basename(first), "lualike_"));
    try testing.expect(!std.mem.eql(u8, first, second));
}

test "session does not silently ignore parsed declaration attributes" {
    const handle = rt_session_create() orelse return error.OutOfMemory;
    defer rt_session_destroy(handle);
    for ([_][]const u8{
        "global<const> *",
        "local x<const> = 1",
        "local t = {}; function t.f() end",
        "local function f(...args) end",
        "return function(...args) end",
        "for k in next, {} do end",
        "goto finish; ::finish::",
    }) |source| {
        try testing.expectEqual(@as(i32, 1), rt_session_execute(handle, source.ptr, source.len));
        try testing.expect(mem.indexOf(u8, mem.span(rt_session_error(handle)), "unsupported") != null);
    }
}

test "session propagates native call errors before evaluating outer calls" {
    const handle = rt_session_create() orelse return error.OutOfMemory;
    defer rt_session_destroy(handle);
    const source = "assert(error('original'))";
    try testing.expectEqual(@as(i32, 1), rt_session_execute(handle, source.ptr, source.len));
    try testing.expectEqualStrings("original", mem.span(rt_session_error(handle)));
    const protected = "return pcall(function() error('expected') end)";
    try testing.expectEqual(@as(i32, 0), rt_session_execute(handle, protected.ptr, protected.len));
    try testing.expectEqual(false, rt_session_boolean(handle));
}

test "equality compares values and object identity rather than tags" {
    var result = nilV();
    const yes = Value{ .type = .boolean, .payload = .{ .b = true } };
    const no = Value{ .type = .boolean, .payload = .{ .b = false } };
    lualike_eq(null, &result, &yes, &no);
    try testing.expect(!result.payload.b);
    const one = Value{ .type = .number, .payload = .{ .n = 1 } };
    const two = Value{ .type = .number, .payload = .{ .n = 2 } };
    lualike_rawequal(&result, &one, &two);
    try testing.expect(!result.payload.b);
    const nan = Value{ .type = .number, .payload = .{ .n = std.math.nan(f64) } };
    try testing.expect(!rawEqual(&nan, &nan));

    var left = nilV();
    var right = nilV();
    defer release(left);
    defer release(right);
    lualike_pushcstring(&left, null, @ptrCast(@constCast("same")));
    lualike_pushcstring(&right, null, @ptrCast(@constCast("different")));
    try testing.expect(!rawEqual(&left, &right));
    lualike_pushcstring(&right, null, @ptrCast(@constCast("same")));
    try testing.expect(rawEqual(&left, &right));
    lualike_newtable(&left);
    lualike_newtable(&right);
    try testing.expect(!rawEqual(&left, &right));
    var alias = nilV();
    defer release(alias);
    lualike_copy(&alias, &left);
    try testing.expect(rawEqual(&left, &alias));
}

test "copy retains a nested source before releasing its owning table" {
    var root = nilV();
    var child = nilV();
    defer release(root);
    lualike_newtable(&root);
    lualike_pushcstring(&child, null, @ptrCast(@constCast("payload")));
    lualike_setfield_c(null, &root, @ptrCast(@constCast("key")), &child);
    lualike_release(&child);
    const table: *Table = @ptrFromInt(root.payload.t);
    lualike_copy(&root, table.map.getPtr("key").?);
    try testing.expectEqualStrings("payload", root.payload.s.?.data[0..root.payload.s.?.len]);
    try testing.expectEqual(@as(u32, 1), root.payload.s.?.refcount);
}

test "table assignment supports an aliased source entry" {
    var root = nilV();
    var child = nilV();
    var key = nilV();
    defer release(root);
    defer release(key);
    lualike_newtable(&root);
    lualike_pushcstring(&child, null, @ptrCast(@constCast("payload")));
    lualike_pushcstring(&key, null, @ptrCast(@constCast("key")));
    lualike_settable(null, &root, &key, &child);
    lualike_release(&child);
    const table: *Table = @ptrFromInt(root.payload.t);
    lualike_settable(null, &root, &key, table.map.getPtr("key").?);
    const value = table.map.get("key").?;
    try testing.expectEqualStrings("payload", value.payload.s.?.data[0..value.payload.s.?.len]);
    try testing.expectEqual(@as(u32, 1), value.payload.s.?.refcount);
}

test "session executes long-bracket strings" {
    const handle = rt_session_create() orelse return error.OutOfMemory;
    defer rt_session_destroy(handle);
    const source = "return [=[\r\nfirst\r\nsecond]=]";
    try testing.expectEqual(@as(i32, 0), rt_session_execute(handle, source.ptr, source.len));
    const text = rt_session_string(handle).?;
    try testing.expectEqualStrings("first\nsecond", text[0..rt_session_string_length(handle)]);
}

test "session retains globals and closures across executions" {
    const handle = rt_session_create() orelse return error.OutOfMemory;
    defer rt_session_destroy(handle);
    const define = "function later() return 42 end";
    try testing.expectEqual(@as(i32, 0), rt_session_execute(handle, define.ptr, define.len));
    const invoke = "return later()";
    try testing.expectEqual(@as(i32, 0), rt_session_execute(handle, invoke.ptr, invoke.len));
    try testing.expectEqual(@as(f64, 42), rt_session_number(handle));
}

test "session preserves globals between numeric loop chunks" {
    const handle = rt_session_create() orelse return error.OutOfMemory;
    defer rt_session_destroy(handle);
    const first = "counter = 0; for i = 1, 3 do counter = counter + i end; return counter";
    try testing.expectEqual(@as(i32, 0), rt_session_execute(handle, first.ptr, first.len));
    try testing.expectEqual(@as(f64, 6), rt_session_number(handle));
    const second = "counter = counter + 1; return counter";
    try testing.expectEqual(@as(i32, 0), rt_session_execute(handle, second.ptr, second.len));
    try testing.expectEqual(@as(f64, 7), rt_session_number(handle));
}

test "session reports parse errors and remains usable" {
    const handle = rt_session_create() orelse return error.OutOfMemory;
    defer rt_session_destroy(handle);
    const invalid = "return (";
    try testing.expectEqual(@as(i32, 1), rt_session_execute(handle, invalid.ptr, invalid.len));
    try testing.expect(rt_session_error(handle)[0] != 0);
    const valid = "return true";
    try testing.expectEqual(@as(i32, 0), rt_session_execute(handle, valid.ptr, valid.len));
    try testing.expectEqual(@as(u32, 1), rt_session_result_type(handle));
    try testing.expect(rt_session_boolean(handle));
}

test "session copies returned strings and rejects compound results" {
    const handle = rt_session_create() orelse return error.OutOfMemory;
    defer rt_session_destroy(handle);
    const text = "return 'persist'";
    try testing.expectEqual(@as(i32, 0), rt_session_execute(handle, text.ptr, text.len));
    const data = rt_session_string(handle).?;
    try testing.expectEqualStrings("persist", data[0..rt_session_string_length(handle)]);
    const compound = "return {}";
    try testing.expectEqual(@as(i32, 2), rt_session_execute(handle, compound.ptr, compound.len));
}

test "session supports repeated execution and closure cleanup" {
    var iteration: usize = 0;
    while (iteration < 80) : (iteration += 1) {
        const handle = rt_session_create() orelse return error.OutOfMemory;
        const define = "function later() return 9 end";
        try testing.expectEqual(@as(i32, 0), rt_session_execute(handle, define.ptr, define.len));
        const invoke = "return later()";
        try testing.expectEqual(@as(i32, 0), rt_session_execute(handle, invoke.ptr, invoke.len));
        try testing.expectEqual(@as(f64, 9), rt_session_number(handle));
        rt_session_destroy(handle);
    }
}

// Test that lualike_newstate creates a valid state and lualike_freestate cleans it up
test "state lifecycle" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    try testing.expect(L.err == 0);
}

test "value creation and queries" {
    var v: Value = undefined;
    lualike_pushnil(&v);
    try testing.expectEqual(v.type, Type.nil);
    try testing.expect(!lualike_istruthy(&v));

    lualike_pushboolean(&v, true);
    try testing.expectEqual(v.type, Type.boolean);
    try testing.expect(lualike_toboolean(&v));

    lualike_pushnumber(&v, 3.14);
    try testing.expectEqual(v.type, Type.number);
    try testing.expectEqual(lualike_tonumber(&v), 3.14);

    lualike_pushinteger(&v, 42);
    try testing.expectEqual(lualike_tonumber(&v), 42.0);

    lualike_pushcstring(&v, null, @ptrCast(@constCast("hello")));
    try testing.expectEqual(v.type, Type.string);
    try testing.expect(lualike_isstring(&v));
    const s = v.payload.s orelse return error.NoStringing;
    try testing.expectEqual(s.len, 5);
    try testing.expect(mem.eql(u8, s.data[0..s.len], "hello"));
    release(v);
}

test "copy and retain/release" {
    var v1: Value = undefined;
    lualike_pushcstring(&v1, null, @ptrCast(@constCast("test")));
    const s = v1.payload.s orelse return error.NoStringing;
    try testing.expectEqual(s.refcount, 1);
    var v2: Value = undefined;
    lualike_copy(&v2, &v1);
    try testing.expectEqual(s.refcount, 2);
    release(v2);
    try testing.expectEqual(s.refcount, 1);
    release(v1);
}

test "arithmetic" {
    var d: Value = undefined;
    const a = Value{ .type = .number, ._pad = undefined, .payload = .{ .n = 10 } };
    const b = Value{ .type = .number, ._pad = undefined, .payload = .{ .n = 3 } };
    lualike_add(null, &d, &a, &b);
    try testing.expectEqual(d.payload.n, 13);
    lualike_sub(null, &d, &a, &b);
    try testing.expectEqual(d.payload.n, 7);
    lualike_mul(null, &d, &a, &b);
    try testing.expectEqual(d.payload.n, 30);
    lualike_div(null, &d, &a, &b);
    try testing.expectApproxEqAbs(d.payload.n, 3.333, 0.01);
    lualike_mod(null, &d, &a, &b);
    try testing.expectEqual(d.payload.n, 1);
    lualike_pow(null, &d, &a, &b);
    try testing.expectEqual(d.payload.n, 1000);
    lualike_unm(null, &d, &a);
    try testing.expectEqual(d.payload.n, -10);
}

test "bitwise ops" {
    var d: Value = undefined;
    const a = Value{ .type = .number, ._pad = undefined, .payload = .{ .n = 0xFF } };
    const b = Value{ .type = .number, ._pad = undefined, .payload = .{ .n = 0x0F } };
    lualike_band(&d, &a, &b);
    try testing.expectEqual(@as(i64, @intFromFloat(d.payload.n)), 0x0F);
    lualike_bor(&d, &a, &b);
    try testing.expectEqual(@as(i64, @intFromFloat(d.payload.n)), 0xFF);
    lualike_bxor(&d, &a, &b);
    try testing.expectEqual(@as(i64, @intFromFloat(d.payload.n)), 0xF0);
}

test "string concat and len" {
    var a: Value = undefined;
    lualike_pushcstring(&a, null, @ptrCast(@constCast("hello ")));
    defer release(a);
    var b: Value = undefined;
    lualike_pushcstring(&b, null, @ptrCast(@constCast("world")));
    defer release(b);
    var r: Value = undefined;
    lualike_concat(null, &r, &a, &b);
    defer release(r);
    const s = r.payload.s orelse return error.NoString;
    try testing.expect(mem.eql(u8, s.data[0..s.len], "hello world"));
    var l: Value = undefined;
    lualike_len(null, &l, &r);
    try testing.expectEqual(l.payload.n, 11);
}

test "table — multi-field (C pairs bug regression)" {
    var t: Value = undefined;
    lualike_newtable(&t);
    defer release(t);
    var v: Value = undefined;
    const keys = [_][]const u8{ "alpha", "beta", "gamma", "delta", "epsilon", "zeta" };
    for (keys, 0..) |k, i| {
        lualike_pushnumber(&v, @as(f64, @floatFromInt(i * 10)));
        lualike_setfield_c(null, &t, @ptrCast(@constCast(k)), &v);
    }
    for (keys, 0..) |k, i| {
        var r: Value = undefined;
        lualike_getfield_c(null, &r, &t, @ptrCast(@constCast(k)));
        defer release(r);
        try testing.expectEqual(r.payload.n, @as(f64, @floatFromInt(i * 10)));
    }
}

test "table — overwrite" {
    var t: Value = undefined;
    lualike_newtable(&t);
    defer release(t);
    var v: Value = undefined;
    lualike_pushnumber(&v, 1);
    lualike_setfield_c(null, &t, @ptrCast(@constCast("k")), &v);
    lualike_pushnumber(&v, 999);
    lualike_setfield_c(null, &t, @ptrCast(@constCast("k")), &v);
    var r: Value = undefined;
    lualike_getfield_c(null, &r, &t, @ptrCast(@constCast("k")));
    defer release(r);
    try testing.expectEqual(r.payload.n, 999);
}

test "for loop — iterations count" {
    var r: [5]Value = @splat(nilV());
    r[1].payload.n = 1; // start
    r[2].payload.n = 5; // limit
    r[3].payload.n = 1; // step
    _ = lualike_forprep(&r, 1);
    var count: i32 = 0;
    while (lualike_forloop(&r, 1) != 0) {
        count += 1;
    }
    try testing.expectEqual(count, 5);
}

test "stdlib registration — all 6 functions accessible" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    for ([_][]const u8{ "print", "type", "tonumber", "next", "pairs" }) |name| {
        var v: Value = undefined;
        defer release(v);
        lualike_getfield_c(null, &v, &L.globals, @ptrCast(@constCast(name)));
        try testing.expectEqual(v.type, Type.nativefn);
    }
}

test "shared base select preserves result lists and respects C ABI capacity" {
    const state = lualike_newstate() orelse return error.OutOfMemory;
    defer lualike_freestate(state);
    var args: [4]Value = @splat(nilV());
    for ([_]f64{ 2, 10, 20, 22 }, 0..) |number, index| lualike_pushnumber(&args[index], number);
    var results: [4]Value = @splat(nilV());
    defer for (results) |value| release(value);
    var count: i32 = 0;
    base_lib.stdSelect(state, &args, args.len, &results, results.len, &count);
    try testing.expectEqual(@as(i32, 2), count);
    try testing.expectEqual(@as(f64, 20), results[0].payload.n);
    try testing.expectEqual(@as(f64, 22), results[1].payload.n);
    lualike_pushnumber(&results[1], 99);
    base_lib.stdSelect(state, &args, args.len, &results, 1, &count);
    try testing.expectEqual(@as(i32, 1), count);
    try testing.expectEqual(@as(f64, 99), results[1].payload.n);
}

test "call native function via lualike_call" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    var fn_val: Value = undefined;
    lualike_pushcfunction(&fn_val, @intFromPtr(&base_lib.stdType), @ptrCast(@constCast("type")));
    defer release(fn_val);
    var args: [1]Value = undefined;
    lualike_pushnumber(&args[0], 42);
    var result: Value = undefined;
    lualike_call(L, &result, &fn_val, &args, 1);
    defer release(result);
    if (result.payload.s) |s| {
        try testing.expect(mem.eql(u8, s.data[0..s.len], "number"));
    } else {
        return error.NoString;
    }
}

test "error handling" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    try testing.expectEqual(L.err, 0);
    lualike_error(L, @ptrCast(@constCast("test error")));
    try testing.expectEqual(L.err, 1);
    try testing.expect(mem.eql(u8, L.msg[0..10], "test error"));
}

test "load — return expression" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    lualike_openlibs(L);

    // Call load("return 42")
    var fn_args: [1]Value = undefined;
    const src_str = String.init("return 42") catch return error.NoMem;
    fn_args[0] = Value{ .type = .string, ._pad = undefined, .payload = .{ .s = src_str } };
    var r: [1]Value = @splat(nilV());
    var nr: i32 = 0;
    base_lib.stdLoad(L, &fn_args, 1, &r, 1, &nr);
    try testing.expectEqual(@as(i32, 1), nr);
    try testing.expect(r[0].type == .interpreted);

    // Call the interpreted closure
    var call_result: [1]Value = @splat(nilV());
    lualike_call(L, &call_result[0], &r[0], undefined, 0);
    try testing.expectEqual(Type.number, call_result[0].type);
    try testing.expectEqual(@as(f64, 42.0), call_result[0].payload.n);
}

test "load — arithmetic" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    lualike_openlibs(L);

    const src_str = String.init("return 2 + 3") catch return error.NoMem;
    var fn_args: [1]Value = .{Value{ .type = .string, ._pad = undefined, .payload = .{ .s = src_str } }};
    var r: [1]Value = @splat(nilV());
    var nr: i32 = 0;
    base_lib.stdLoad(L, &fn_args, 1, &r, 1, &nr);
    try testing.expectEqual(@as(i32, 1), nr);

    var call_result: [1]Value = @splat(nilV());
    lualike_call(L, &call_result[0], &r[0], undefined, 0);
    try testing.expectEqual(Type.number, call_result[0].type);
    try testing.expectEqual(@as(f64, 5.0), call_result[0].payload.n);
}

test "load — if statement" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    lualike_openlibs(L);

    const src_str = String.init("if true then return 1 else return 2 end") catch return error.NoMem;
    var fn_args: [1]Value = .{Value{ .type = .string, ._pad = undefined, .payload = .{ .s = src_str } }};
    var r: [1]Value = @splat(nilV());
    var nr: i32 = 0;
    base_lib.stdLoad(L, &fn_args, 1, &r, 1, &nr);
    try testing.expectEqual(@as(i32, 1), nr);

    var call_result: [1]Value = @splat(nilV());
    lualike_call(L, &call_result[0], &r[0], undefined, 0);
    try testing.expectEqual(Type.number, call_result[0].type);
    try testing.expectEqual(@as(f64, 1.0), call_result[0].payload.n);
}

test "load — local variables" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    lualike_openlibs(L);

    const src_str = String.init("local x = 10\nreturn x + 5") catch return error.NoMem;
    var fn_args: [1]Value = .{Value{ .type = .string, ._pad = undefined, .payload = .{ .s = src_str } }};
    var r: [1]Value = @splat(nilV());
    var nr: i32 = 0;
    base_lib.stdLoad(L, &fn_args, 1, &r, 1, &nr);
    try testing.expectEqual(@as(i32, 1), nr);

    var call_result: [1]Value = @splat(nilV());
    lualike_call(L, &call_result[0], &r[0], undefined, 0);
    try testing.expectEqual(Type.number, call_result[0].type);
    try testing.expectEqual(@as(f64, 15.0), call_result[0].payload.n);
}

test "load — while loop" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    lualike_openlibs(L);

    const src_str = String.init("local i = 0\nwhile i < 5 do i = i + 1 end\nreturn i") catch return error.NoMem;
    var fn_args: [1]Value = .{Value{ .type = .string, ._pad = undefined, .payload = .{ .s = src_str } }};
    var r: [1]Value = @splat(nilV());
    var nr: i32 = 0;
    base_lib.stdLoad(L, &fn_args, 1, &r, 1, &nr);
    try testing.expectEqual(@as(i32, 1), nr);

    var call_result: [1]Value = @splat(nilV());
    lualike_call(L, &call_result[0], &r[0], undefined, 0);
    try testing.expectEqual(Type.number, call_result[0].type);
    try testing.expectEqual(@as(f64, 5.0), call_result[0].payload.n);
}

test "load — table constructor" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    lualike_openlibs(L);

    const src_str = String.init("return {1, 2, 3}") catch return error.NoMem;
    var fn_args: [1]Value = .{Value{ .type = .string, ._pad = undefined, .payload = .{ .s = src_str } }};
    var r: [1]Value = @splat(nilV());
    var nr: i32 = 0;
    base_lib.stdLoad(L, &fn_args, 1, &r, 1, &nr);
    try testing.expectEqual(@as(i32, 1), nr);

    var call_result: [1]Value = @splat(nilV());
    lualike_call(L, &call_result[0], &r[0], undefined, 0);
    try testing.expectEqual(Type.table, call_result[0].type);
}

test "load — print call" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    lualike_openlibs(L);

    const Capture = struct {
        var output: std.Io.Writer.Allocating = undefined;
        fn write(_: *State, bytes: [*:0]u8) callconv(.c) void {
            output.writer.writeAll(mem.span(bytes)) catch unreachable;
        }
    };
    Capture.output = .init(testing.allocator);
    defer Capture.output.deinit();
    L.print_fn = &Capture.write;

    const src_str = String.init("print(\"hello\")") catch return error.NoMem;
    var fn_args: [1]Value = .{Value{ .type = .string, ._pad = undefined, .payload = .{ .s = src_str } }};
    var r: [1]Value = @splat(nilV());
    var nr: i32 = 0;
    base_lib.stdLoad(L, &fn_args, 1, &r, 1, &nr);
    try testing.expectEqual(@as(i32, 1), nr);

    var call_result: [1]Value = @splat(nilV());
    lualike_call(L, &call_result[0], &r[0], undefined, 0);
    try testing.expectEqualStrings("hello\n", Capture.output.written());
    // print returns nil
    try testing.expectEqual(Type.nil, call_result[0].type);
}

test "load — generic for pairs" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    lualike_openlibs(L);

    const src_str = String.init("local t = {a=1, b=2}; local n = 0; for k, v in pairs(t) do n = n + 1 end; return n") catch return error.NoMem;
    var fn_args: [1]Value = .{Value{ .type = .string, ._pad = undefined, .payload = .{ .s = src_str } }};
    var r: [1]Value = @splat(nilV());
    var nr: i32 = 0;
    base_lib.stdLoad(L, &fn_args, 1, &r, 1, &nr);
    try testing.expectEqual(@as(i32, 1), nr);
    try testing.expect(r[0].type == .interpreted);

    var call_result: [1]Value = @splat(nilV());
    lualike_call(L, &call_result[0], &r[0], undefined, 0);
    try testing.expectEqual(Type.number, call_result[0].type);
    try testing.expectEqual(@as(f64, 2.0), call_result[0].payload.n);
}

test "load — string.gmatch" {
    const L = lualike_newstate() orelse return error.NoState;
    defer lualike_freestate(L);
    lualike_openlibs(L);

    const src_str = String.init("local s = 'hello world'; local n = 0; for w in string.gmatch(s, '%a+') do n = n + 1 end; return n") catch return error.NoMem;
    var fn_args: [1]Value = .{Value{ .type = .string, ._pad = undefined, .payload = .{ .s = src_str } }};
    var r: [1]Value = @splat(nilV());
    var nr: i32 = 0;
    base_lib.stdLoad(L, &fn_args, 1, &r, 1, &nr);
    try testing.expectEqual(@as(i32, 1), nr);

    var call_result: [1]Value = @splat(nilV());
    lualike_call(L, &call_result[0], &r[0], undefined, 0);
    try testing.expectEqual(Type.number, call_result[0].type);
    // 'hello' and 'world' → 2 words
    try testing.expectEqual(@as(f64, 2.0), call_result[0].payload.n);
}

export fn rt_session_set_virtual_file(handle: *anyopaque, callback: ?*const anyopaque) void {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    session.bytecode_globals.host.virtual_file = @ptrCast(@alignCast(callback));
}

export fn rt_session_release_handle(handle: *anyopaque, id: i64) void {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    _ = session.bytecode_globals.host_handles.remove(id);
}

export fn rt_session_get_global(handle: *anyopaque, key: [*]const u8, len: usize) i32 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    resetHostResult(session);
    const table = session.bytecode_globals.globalTable() catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    return storeBytecodeResult(session, table.get(.{ .string = key[0..len] }), true);
}

export fn rt_session_set_global(handle: *anyopaque, key: [*]const u8, len: usize, tag: u32, integer: i64, number: f64, bytes: [*]const u8, size: usize) i32 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    const value = decodeHostValue(session, tag, integer, number, bytes, size) catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    session.bytecode_globals.set(key[0..len], value) catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    return 0;
}

fn resetHostResult(session: *RtSession) void {
    release(session.result);
    session.result = nilV();
    session.handle_tag = 0;
    session.has_exact_integer = false;
}

fn handleTag(value: bytecode.Constant) ?u32 {
    return switch (value) {
        .table => 5,
        .function, .native => 6,
        .userdata, .light_userdata => 7,
        .thread => 8,
        .nil, .boolean, .number, .string, .integer => null,
    };
}

fn decodeHostValue(session: *RtSession, tag: u32, integer: i64, number: f64, bytes: [*]const u8, size: usize) !bytecode.Constant {
    return switch (tag) {
        0 => .nil,
        1 => .{ .boolean = integer != 0 },
        2 => .{ .number = number },
        3 => .{ .string = bytes[0..size] },
        4 => .{ .integer = integer },
        5...8 => blk: {
            const value = session.bytecode_globals.host_handles.get(integer) orelse return error.InvalidSessionHandle;
            if (handleTag(value) != tag) return error.InvalidSessionHandle;
            break :blk value;
        },
        else => {
            return error.InvalidHostValue;
        },
    };
}

fn dispatchHost(ctx: *bytecode.NativeContext, args: []const bytecode.Constant) anyerror![]const bytecode.Constant {
    const session: *RtSession = @ptrCast(@alignCast(ctx.environment.host.context orelse return error.MissingHost));
    const result = try invokeHost(session, args[0].integer, args[1..]);
    try ctx.output.append(ctx.environment.heap(), result);
    return ctx.output.items;
}

fn serviceCall(raw: *anyopaque, op: bytecode.Environment.Service, args: []const bytecode.Constant) anyerror!bytecode.Constant {
    const session: *RtSession = @ptrCast(@alignCast(raw));
    return invokeHost(session, -1 - @as(i64, @intFromEnum(op)), args);
}

fn invokeHost(session: *RtSession, id: i64, args: []const bytecode.Constant) !bytecode.Constant {
    const dispatch = session.host_dispatch orelse return error.MissingHost;
    if (session.callback_args != null) return error.ReentrantHostCall;
    session.callback_args = args;
    session.callback_result = .nil;
    defer session.callback_args = null;
    const Request = struct {
        callback: @TypeOf(dispatch),
        id: i64,
        count: usize,
        result: i32 = 1,
        fn invoke(raw: *anyopaque) void {
            const req: *@This() = @ptrCast(@alignCast(raw));
            req.result = req.callback(req.id, req.count);
        }
    };
    var request: Request = .{ .callback = dispatch, .id = id, .count = args.len };
    HostRun.invokeOnCaller(&request, Request.invoke);
    const status = if (request.result == 2) blk: {
        const run = session.run orelse return error.AsyncExecutionRequired;
        if (!run.allow_suspend) return error.AsyncExecutionRequired;
        session.request_id = try std.math.add(i64, session.request_id, 1);
        run.waiting = true;
        run.stack.suspendRun();
        break :blk run.reply;
    } else request.result;
    if (status != 0) {
        try session.bytecode_globals.setError(if (session.callback_result == .string) session.callback_result else .{ .string = "host callback failed" });
        return error.LuaError;
    }
    return session.callback_result;
}

export fn rt_session_bind_function(handle: *anyopaque, key: [*]const u8, len: usize, id: i64, callback: *const anyopaque) i32 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    session.bytecode_globals.host.context = handle;
    session.host_dispatch = @ptrCast(@alignCast(callback));
    const function = bytecode.boundNative(&session.bytecode_globals, dispatchHost, .{ .integer = id }, true) catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    session.bytecode_globals.set(key[0..len], function) catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    return 0;
}

export fn rt_session_callback_arg(handle: *anyopaque, index: usize) i32 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    const args = session.callback_args orelse return 1;
    if (index >= args.len) return 1;
    resetHostResult(session);
    return storeBytecodeResult(session, args[index], true);
}

export fn rt_session_callback_result(handle: *anyopaque, tag: u32, integer: i64, number: f64, bytes: [*]const u8, size: usize) i32 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    if (session.callback_args == null) return 1;
    const value = decodeHostValue(session, tag, integer, number, bytes, size) catch return 1;
    session.callback_result = session.bytecode_globals.ownValue(value) catch return 1;
    return 0;
}

export fn rt_session_begin_call(handle: *anyopaque) void {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    session.call_args.clearRetainingCapacity();
}
export fn rt_session_add_argument(handle: *anyopaque, tag: u32, integer: i64, number: f64, bytes: [*]const u8, size: usize) i32 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    if (session.call_args.items.len >= 253) {
        session.setError("ResultLimitExceeded");
        return 1;
    }
    const value = decodeHostValue(session, tag, integer, number, bytes, size) catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    const owned = session.bytecode_globals.ownValue(value) catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    session.call_args.append(Alloc, owned) catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    return 0;
}
export fn rt_session_call(handle: *anyopaque, key: [*]const u8, len: usize) i32 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    const env = &session.bytecode_globals;
    defer session.call_args.clearRetainingCapacity();
    var arena = std.heap.ArenaAllocator.init(Alloc);
    defer arena.deinit();
    bytecode.openLibraries(env) catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    const globals = env.globalTable() catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    const result = bytecode.callValue(arena.allocator(), env, globals.get(.{ .string = key[0..len] }), session.call_args.items) catch |err| {
        session.setError(if (err == error.LuaError and env.last_error != null and env.last_error.? == .string) env.last_error.?.string else @errorName(err));
        return 1;
    };
    resetHostResult(session);
    return storeBytecodeResult(session, result, true);
}

export fn rt_session_set_case_map(handle: *anyopaque, callback: ?*const anyopaque) void {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    session.bytecode_globals.host.case_map = @ptrCast(@alignCast(callback));
}

const HostRun = struct {
    const Driver = @import("../bytecode/host_continuation.zig").Driver;
    const Stack = @import("../bytecode/host_continuation.zig").Continuation;
    const Host = @import("../bytecode/host_services.zig").HostServices;
    const driver_failure = @import("../testing/tripwire.zig").module(enum { enter }, error{SystemResources});

    session: *RtSession,
    input: []u8,
    is_call: bool,
    retain_complex: bool,
    allow_suspend: bool,
    stack: Stack,
    providers: Host,
    result: i32 = 1,
    reply: i32 = 0,
    waiting: bool = false,
    awaiting_reply: bool = false,
    service: ?struct { arg: *anyopaque, invoke: *const fn (*anyopaque) void } = null,
    threadlocal var active: ?*HostRun = null;

    fn enterDriver() !Driver {
        try driver_failure.check(.enter);
        return Driver.enter();
    }

    fn entry(raw: *anyopaque) void {
        const self: *HostRun = @ptrCast(@alignCast(raw));
        self.result = if (self.is_call) rt_session_call(self.session, self.input.ptr, self.input.len) else executeSessionBytecode(self.session, self.input.ptr, self.input.len, self.retain_complex);
    }

    fn invokeOnCaller(arg: *anyopaque, invoke: *const fn (*anyopaque) void) void {
        const self = active orelse return invoke(arg);
        self.service = .{ .arg = arg, .invoke = invoke };
        self.stack.suspendRun();
    }

    fn drive(self: *HostRun) i32 {
        while (true) {
            const previous = active;
            active = self;
            const done = self.stack.resumeRun();
            active = previous;
            if (done) {
                const result = self.result;
                self.session.run = null;
                self.session.bytecode_globals.host = self.providers;
                self.stack.deinit();
                Alloc.free(self.input);
                Alloc.destroy(self);
                return result;
            }
            if (self.service) |service| {
                self.service = null;
                if (!self.session.bytecode_globals.host.cancelled) service.invoke(service.arg);
            } else if (self.waiting) {
                self.waiting = false;
                if (!self.session.bytecode_globals.host.cancelled) {
                    self.awaiting_reply = true;
                    return 3;
                }
            } else unreachable;
        }
    }

    fn lookup(path: [*]const u8, len: usize, size: *usize) callconv(.c) ?[*]const u8 {
        const Request = struct {
            run: *HostRun,
            path: [*]const u8,
            len: usize,
            size: *usize,
            result: ?[*]const u8 = null,
            fn invoke(raw: *anyopaque) void {
                const req: *@This() = @ptrCast(@alignCast(raw));
                req.result = req.run.providers.virtual_file.?(req.path, req.len, req.size);
            }
        };
        var req: Request = .{ .run = active.?, .path = path, .len = len, .size = size };
        invokeOnCaller(&req, Request.invoke);
        return req.result;
    }

    fn map(upper: c_int, out: ?[*]u16, cap: c_int, input: [*]const u16, len: c_int) callconv(.c) c_int {
        const Request = struct {
            run: *HostRun,
            upper: c_int,
            out: ?[*]u16,
            cap: c_int,
            input: [*]const u16,
            len: c_int,
            result: c_int = -1,
            fn invoke(raw: *anyopaque) void {
                const req: *@This() = @ptrCast(@alignCast(raw));
                req.result = req.run.providers.case_map.?(req.upper, req.out, req.cap, req.input, req.len);
            }
        };
        var req: Request = .{ .run = active.?, .upper = upper, .out = out, .cap = cap, .input = input, .len = len };
        invokeOnCaller(&req, Request.invoke);
        return req.result;
    }
};

export fn rt_session_start(handle: *anyopaque, bytes: [*]const u8, size: usize, is_call: bool) i32 {
    return startHostRun(handle, bytes, size, is_call, true, true);
}

// Synchronous FFI calls also need a bounded VM stack: an embedder worker's
// stack can be much smaller than the space needed for nested coroutine resumes.
fn startHostRun(handle: *anyopaque, bytes: [*]const u8, size: usize, is_call: bool, retain_complex: bool, allow_suspend: bool) i32 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    if (session.run != null or size > bytecode.max_chunk_bytes) {
        session.setError(if (!allow_suspend and size > bytecode.max_chunk_bytes) "ChunkLimitExceeded" else "invalid execution request");
        return 1;
    }
    if (!@import("../bytecode/host_continuation.zig").supported) {
        return if (is_call) rt_session_call(handle, bytes, size) else executeSessionBytecode(handle, bytes, size, retain_complex);
    }
    const driver = HostRun.enterDriver() catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    defer driver.leave();
    const run = Alloc.create(HostRun) catch {
        session.setError("out of memory");
        return 1;
    };
    const input = Alloc.dupe(u8, bytes[0..size]) catch {
        Alloc.destroy(run);
        session.setError("out of memory");
        return 1;
    };
    const stack = HostRun.Stack.init(run, HostRun.entry) catch |err| {
        Alloc.free(input);
        Alloc.destroy(run);
        session.setError(@errorName(err));
        return 1;
    };
    run.* = .{ .session = session, .input = input, .is_call = is_call, .retain_complex = retain_complex, .allow_suspend = allow_suspend, .stack = stack, .providers = session.bytecode_globals.host };
    session.run = run;
    if (run.providers.virtual_file != null) session.bytecode_globals.host.virtual_file = HostRun.lookup;
    if (run.providers.case_map != null) session.bytecode_globals.host.case_map = HostRun.map;
    return run.drive();
}
export fn rt_session_request_id(handle: *anyopaque) i64 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    return session.request_id;
}
export fn rt_session_resume(handle: *anyopaque, id: i64, failed: bool) i32 {
    return resumeWithReason(handle, id, failed, null);
}

fn resumeWithReason(handle: *anyopaque, id: i64, failed: bool, reason: ?[]const u8) i32 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    const run = session.run orelse return 1;
    if (session.request_id != id or !run.awaiting_reply or session.callback_args == null) return 1;
    const driver = HostRun.enterDriver() catch |err| {
        session.setError(@errorName(err));
        return 1;
    };
    defer driver.leave();
    if (reason) |message| {
        if (rt_session_callback_result(handle, 3, 0, 0, message.ptr, message.len) != 0) return 1;
    }
    run.awaiting_reply = false;
    run.reply = @intFromBool(failed);
    return run.drive();
}

/// Dart bridge reply-kind values. A value chunk is followed by a terminal end;
/// failures carry UTF-8 text. Only the suspended request may accept replies.
export fn rt_session_reply(handle: *anyopaque, id: i64, kind: u32, bytes: [*]const u8, len: usize) i32 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    const run = session.run orelse return 1;
    if (!run.awaiting_reply or session.request_id != id) return 1;
    switch (kind) {
        0 => {
            if (len < 1) return 1;
            const tag = bytes[0];
            const body = bytes[1..len];
            const integer = if (body.len == 8) std.mem.readInt(i64, body[0..8], .little) else 0;
            if ((tag == 0 and body.len != 0) or (tag != 0 and tag != 3 and body.len != 8)) return 1;
            return rt_session_callback_result(handle, tag, integer, @bitCast(integer), body.ptr, body.len);
        },
        1 => return if (len == 0) rt_session_resume(handle, id, false) else 1,
        2 => return resumeWithReason(handle, id, true, bytes[0..len]),
        3 => return resumeWithReason(handle, id, true, if (len == 0) "host request cancelled" else bytes[0..len]),
        else => return 1,
    }
}

export fn rt_session_services(handle: *anyopaque, mask: u32, callback: *const anyopaque) void {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    session.host_dispatch = @ptrCast(@alignCast(callback));
    session.bytecode_globals.host.context = handle;
    session.bytecode_globals.service_mask = mask;
    session.bytecode_globals.service_call = serviceCall;
}

export fn rt_session_take_retired_file(handle: *anyopaque) i64 {
    const session: *RtSession = @ptrCast(@alignCast(handle));
    return session.bytecode_globals.takeRetiredFile();
}

test "a host reply belongs to one suspended request and resumes it once" {
    if (!@import("../bytecode/host_continuation.zig").supported) return error.SkipZigTest;
    const Host = struct {
        threadlocal var caller = false;
        fn dispatch(_: i64, _: usize) callconv(.c) i32 {
            return if (caller) 2 else 1;
        }
    };
    Host.caller = true;
    defer Host.caller = false;
    const session = rt_session_create() orelse return error.OutOfMemory;
    defer rt_session_destroy(session);
    try testing.expectEqual(0, rt_session_bind_function(session, "later", 5, 1, @ptrCast(&Host.dispatch)));
    defer HostRun.driver_failure.reset();
    HostRun.driver_failure.errorAlways(.enter, error.SystemResources);
    try testing.expectEqual(1, rt_session_start(session, "later", 5, true));
    try HostRun.driver_failure.end(.reset);
    try testing.expectEqual(3, rt_session_start(session, "later", 5, true));
    const first = rt_session_request_id(session);
    const integer = [_]u8{ 4, 42, 0, 0, 0, 0, 0, 0, 0 };
    try testing.expectEqual(1, rt_session_reply(session, first + 1, 0, &integer, integer.len));
    try testing.expectEqual(1, rt_session_reply(session, first, 0, &integer, 2));
    try testing.expectEqual(0, rt_session_reply(session, first, 0, &integer, integer.len));
    try testing.expectEqual(1, rt_session_reply(session, first, 1, "extra", 5));
    for ([_]u32{ 2, 3 }) |kind| {
        HostRun.driver_failure.errorAlways(.enter, error.SystemResources);
        try testing.expectEqual(1, rt_session_reply(session, first, kind, "discarded", 9));
        try HostRun.driver_failure.end(.reset);
    }
    HostRun.driver_failure.errorAlways(.enter, error.SystemResources);
    try testing.expectEqual(1, rt_session_reply(session, first, 1, "", 0));
    try HostRun.driver_failure.end(.reset);
    try testing.expectEqual(0, rt_session_reply(session, first, 1, "", 0));
    try testing.expectEqual(42, rt_session_integer(session));
    try testing.expectEqual(1, rt_session_reply(session, first, 1, "", 0));

    try testing.expectEqual(3, rt_session_start(session, "later", 5, true));
    const next = rt_session_request_id(session);
    try testing.expect(next > first);
    try testing.expectEqual(1, rt_session_reply(session, first, 2, "stale", 5));
    try testing.expectEqual(1, rt_session_reply(session, next, 2, "provider failed", 15));
    try testing.expectEqualStrings("provider failed", std.mem.span(rt_session_error(session)));

    // The Dart bridge sends an empty body for cancellation. Lua receives a reason
    // and can issue another host request in the same protected execution.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const proto = try @import("../bytecode/compiler.zig").compile(arena.allocator(),
        \\local ok, reason = pcall(later)
        \\assert(not ok and reason == "host request cancelled")
        \\return later()
    );
    const chunk = try @import("../bytecode/dump.zig").encode(arena.allocator(), proto.*, false);
    try testing.expectEqual(3, rt_session_start(session, chunk.ptr, chunk.len, false));
    const cancelled = rt_session_request_id(session);
    try testing.expectEqual(3, rt_session_reply(session, cancelled, 3, "", 0));
    const recovered = rt_session_request_id(session);
    try testing.expect(recovered > cancelled);
    try testing.expectEqual(1, rt_session_reply(session, cancelled, 3, "", 0));
    try testing.expectEqual(0, rt_session_reply(session, recovered, 0, &integer, integer.len));
    try testing.expectEqual(0, rt_session_reply(session, recovered, 1, "", 0));
    try testing.expectEqual(42, rt_session_integer(session));

    // Destroying the session must also unwind a pending host call.
    try testing.expectEqual(3, rt_session_start(session, "later", 5, true));
    HostRun.driver_failure.errorAlways(.enter, error.SystemResources);
    try testing.expectEqual(1, rt_session_try_destroy(session));
    try testing.expectEqualStrings("SystemResources", std.mem.span(rt_session_error(session)));
    try HostRun.driver_failure.end(.reset);
}
