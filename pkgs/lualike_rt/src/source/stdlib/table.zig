//! Table-library functions for the source interpreter.
//!
//! `Library(Core)` is specialized against the source engine's table and value
//! types. Mutating operations must use the source engine's allocation and
//! ownership helpers so table entries remain visible to its collector.
pub fn Library(comptime Core: type) type {
    return struct {
        const State = Core.State;
        const Value = Core.Value;
        const Table = Core.Table;
        const std = @import("std");
        const Alloc = std.heap.c_allocator;

        fn pushStr(dst: *Value, bytes: []const u8) void {
            Core.lualike_pushstring(dst, null, @ptrCast(@constCast(bytes.ptr)), @intCast(bytes.len));
        }

        pub fn stdTableInsert(L: *State, args: [*]Value, n: i32, _: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 2 or args[0].type != .table) {
                nr.* = 0;
                return;
            }
            if (n == 3) {
                const pos = @as(i64, @intFromFloat(args[1].payload.n));
                var max_idx: i64 = 0;
                if (args[0].payload.t != 0) {
                    const t: *Table = @ptrFromInt(args[0].payload.t);
                    var it = t.map.iterator();
                    while (it.next()) |e| {
                        const key_str = e.key_ptr.*;
                        if (key_str.len > 0 and key_str.len <= 20) {
                            const val = std.fmt.parseInt(i64, key_str, 10) catch continue;
                            if (val > max_idx) max_idx = val;
                        }
                    }
                }
                var k: i64 = max_idx;
                while (k >= pos) : (k -= 1) {
                    var v: Value = undefined;
                    Core.lualike_geti(null, &v, &args[0], k);
                    if (v.type != .nil) Core.lualike_seti(null, &args[0], k + 1, &v);
                    Core.release(v);
                }
                Core.lualike_seti(null, &args[0], pos, &args[2]);
            } else {
                var max_idx: i64 = 0;
                if (args[0].payload.t != 0) {
                    const t: *Table = @ptrFromInt(args[0].payload.t);
                    var it = t.map.iterator();
                    while (it.next()) |e| {
                        const key_str = e.key_ptr.*;
                        if (key_str.len > 0 and key_str.len <= 20) {
                            const val = std.fmt.parseInt(i64, key_str, 10) catch continue;
                            if (val > max_idx) max_idx = val;
                        }
                    }
                }
                Core.lualike_seti(null, &args[0], max_idx + 1, &args[1]);
            }
            nr.* = 0;
        }

        pub fn stdTableRemove(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 1 or args[0].type != .table) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            var max_idx: i64 = 0;
            if (args[0].payload.t != 0) {
                const t: *Table = @ptrFromInt(args[0].payload.t);
                var it = t.map.iterator();
                while (it.next()) |e| {
                    const key_str = e.key_ptr.*;
                    if (key_str.len > 0 and key_str.len <= 20) {
                        const val = std.fmt.parseInt(i64, key_str, 10) catch continue;
                        if (val > max_idx) max_idx = val;
                    }
                }
            }
            if (max_idx == 0) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const pos: i64 = if (n >= 2 and args[1].type == .number)
                @as(i64, @intFromFloat(args[1].payload.n))
            else
                max_idx;
            Core.lualike_geti(null, &r[0], &args[0], pos);
            var k: i64 = pos;
            while (k < max_idx) : (k += 1) {
                var v: Value = undefined;
                Core.lualike_geti(null, &v, &args[0], k + 1);
                if (v.type != .nil) {
                    Core.lualike_seti(null, &args[0], k, &v);
                } else {
                    Core.lualike_seti(null, &args[0], k, &Value{ .type = .nil, ._pad = undefined, .payload = undefined });
                }
                Core.release(v);
            }
            var last: Value = undefined;
            Core.lualike_geti(null, &last, &args[0], max_idx);
            if (last.type != .nil) {
                Core.lualike_pushnil(&last);
                Core.lualike_seti(null, &args[0], max_idx, &last);
            }
            Core.release(last);
            nr.* = 1;
        }

        pub fn stdTableConcat(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 1 or args[0].type != .table) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const sep: []const u8 = if (n >= 2 and args[1].type == .string) blk: {
                const s = args[1].payload.s orelse {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                break :blk s.data[0..s.len];
            } else "";
            var total_len: usize = 0;
            var values: [256][]const u8 = undefined;
            var count: usize = 0;
            if (args[0].payload.t != 0) {
                _ = @as(*Table, @ptrFromInt(args[0].payload.t));
                var idx: i64 = 1;
                while (count < 256) {
                    var k = Value{ .type = .number, ._pad = undefined, .payload = .{ .n = @as(f64, @floatFromInt(idx)) } };
                    var v: Value = undefined;
                    Core.lualike_gettable(null, &v, &args[0], &k);
                    defer Core.release(v);
                    if (v.type == .nil) break;
                    if (v.type == .string) {
                        const s = v.payload.s orelse break;
                        values[count] = s.data[0..s.len];
                        total_len += s.len;
                        count += 1;
                    } else break;
                    idx += 1;
                }
            }
            if (count == 0) {
                pushStr(&r[0], "");
                nr.* = 1;
                return;
            }
            const result_len = total_len + sep.len * (count - 1);
            if (result_len > 1024 * 1024) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            var buf = Alloc.alloc(u8, result_len) catch {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            defer Alloc.free(buf);
            var pos: usize = 0;
            for (values[0..count], 0..) |v, i| {
                if (i > 0 and sep.len > 0) {
                    @memcpy(buf[pos..][0..sep.len], sep);
                    pos += sep.len;
                }
                @memcpy(buf[pos..][0..v.len], v);
                pos += v.len;
            }
            pushStr(&r[0], buf[0..result_len]);
            nr.* = 1;
        }

        pub fn stdTableSort(L: *State, args: [*]Value, n: i32, _: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 1 or args[0].type != .table) {
                nr.* = 0;
                return;
            }
            const has_comp = (n >= 2 and args[1].type == .function_);
            var count: usize = 0;
            var values: [1024]Value = @splat(Core.nilV());
            if (args[0].payload.t != 0) {
                var idx: i64 = 1;
                while (count < values.len) {
                    var k = Value{ .type = .number, ._pad = undefined, .payload = .{ .n = @as(f64, @floatFromInt(idx)) } };
                    var v: Value = undefined;
                    Core.lualike_gettable(null, &v, &args[0], &k);
                    if (v.type == .nil) {
                        Core.release(v);
                        break;
                    }
                    values[count] = v;
                    count += 1;
                    idx += 1;
                }
            }
            if (count < 2) {
                for (0..count) |i| Core.release(values[i]);
                nr.* = 0;
                return;
            }
            var i: usize = 1;
            while (i < count) : (i += 1) {
                var j: usize = i;
                while (j > 0) {
                    var less: bool = undefined;
                    if (has_comp) {
                        var comp_args: [2]Value = .{ values[j - 1], values[j] };
                        var comp_result: Value = undefined;
                        const saved_err = L.err;
                        L.err = 0;
                        Core.lualike_call(L, &comp_result, &args[1], &comp_args, 2);
                        if (L.err != 0) {
                            L.err = saved_err;
                            for (0..count) |ri| Core.release(values[ri]);
                            nr.* = 0;
                            return;
                        }
                        L.err = saved_err;
                        less = Core.lualike_istruthy(&comp_result);
                        Core.release(comp_result);
                    } else {
                        less = (values[j - 1].type == .number and values[j].type == .number and
                            values[j - 1].payload.n > values[j].payload.n);
                    }
                    if (!less) break;
                    const tmp = values[j - 1];
                    values[j - 1] = values[j];
                    values[j] = tmp;
                    j -= 1;
                }
                i += 1;
            }
            for (0..count) |idx| {
                const vi = @as(i64, @intCast(idx + 1));
                Core.lualike_seti(null, &args[0], vi, &values[idx]);
                Core.release(values[idx]);
            }
            nr.* = 0;
        }

        pub fn stdTableMove(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 4 or args[0].type != .table) {
                nr.* = 0;
                return;
            }
            const src_tbl = &args[0];
            var dst_tbl = src_tbl;
            var src_start: i64 = 1;
            var src_end: i64 = 0;
            var dst_start: i64 = 1;
            if (n >= 2 and args[1].type == .number) src_start = @as(i64, @intFromFloat(args[1].payload.n));
            if (n >= 3 and args[2].type == .number) src_end = @as(i64, @intFromFloat(args[2].payload.n));
            if (n >= 4 and args[3].type == .number) dst_start = @as(i64, @intFromFloat(args[3].payload.n));
            if (n >= 5 and args[4].type == .table) dst_tbl = &args[4];
            if (src_end >= src_start) {
                const count = src_end - src_start + 1;
                if (dst_tbl == src_tbl and dst_start < src_start) {
                    var k: i64 = count - 1;
                    while (k >= 0) : (k -= 1) {
                        var v: Value = undefined;
                        Core.lualike_geti(null, &v, src_tbl, src_start + k);
                        Core.lualike_seti(null, dst_tbl, dst_start + k, &v);
                        Core.release(v);
                    }
                } else {
                    for (0..@as(usize, @intCast(count))) |k| {
                        var v: Value = undefined;
                        Core.lualike_geti(null, &v, src_tbl, src_start + @as(i64, @intCast(k)));
                        Core.lualike_seti(null, dst_tbl, dst_start + @as(i64, @intCast(k)), &v);
                        Core.release(v);
                    }
                }
            }
            Core.lualike_copy(&r[0], dst_tbl);
            nr.* = 1;
        }

        pub fn stdTablePack(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            Core.lualike_newtable(&r[0]);
            for (0..@as(usize, @intCast(n))) |i| {
                Core.lualike_seti(null, &r[0], @as(i64, @intCast(i + 1)), &args[i]);
            }
            nr.* = 1;
        }

        pub fn stdTableUnpack(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            var start: i64 = 1;
            var end_val: i64 = -1;
            if (n >= 2 and args[1].type == .number) start = @as(i64, @intFromFloat(args[1].payload.n));
            if (n >= 3 and args[2].type == .number) end_val = @as(i64, @intFromFloat(args[2].payload.n));
            if (end_val < 0) {
                end_val = start;
                while (true) {
                    var v: Value = undefined;
                    Core.lualike_geti(null, &v, &args[0], end_val);
                    defer Core.release(v);
                    if (v.type == .nil) {
                        end_val -= 1;
                        break;
                    }
                    end_val += 1;
                    if (end_val - start > 1024) {
                        end_val = start - 1;
                        break;
                    }
                }
            }
            var count: usize = 0;
            var idx = start;
            while (idx <= end_val) : (idx += 1) {
                var v: Value = undefined;
                Core.lualike_geti(null, &v, &args[0], idx);
                if (v.type != .nil and count < 256) {
                    Core.lualike_copy(&r[count], &v);
                    count += 1;
                }
                Core.release(v);
            }
            nr.* = @as(i32, @intCast(count));
        }

        pub fn stdTableCreate(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            _ = n;
            _ = args;
            Core.lualike_newtable(&r[0]);
            nr.* = 1;
        }
    };
}
