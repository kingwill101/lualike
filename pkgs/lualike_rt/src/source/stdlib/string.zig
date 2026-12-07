//! String-library functions for the source interpreter.
//!
//! Pattern matching is delegated to the shared Lua-pattern implementation;
//! this module converts matches, captures, and byte-oriented operations into
//! source-engine values.
const std = @import("std");
const pattern = @import("../../shared/pattern.zig");

pub fn Library(comptime Core: type) type {
    return struct {
        const Alloc = std.heap.c_allocator;
        const State = Core.State;
        const Value = Core.Value;

        pub fn stdStringByte(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 1 or args[0].type != .string) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const s = args[0].payload.s orelse {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            const start: usize = if (n >= 2 and args[1].type == .number) @as(usize, @intFromFloat(args[1].payload.n)) else 1;
            const end: usize = if (n >= 3 and args[2].type == .number) @as(usize, @intFromFloat(args[2].payload.n)) else s.len;
            if (start < 1 or start > end or end > s.len) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            Core.lualike_pushnumber(&r[0], @floatFromInt(s.data[start - 1]));
            nr.* = 1;
        }

        pub fn stdStringChar(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            var buf: [256]u8 = undefined;
            var len: usize = 0;
            for (0..@as(usize, @intCast(@min(n, 256)))) |i| {
                if (args[i].type == .number) {
                    buf[len] = @as(u8, @intFromFloat(args[i].payload.n));
                    len += 1;
                }
            }
            if (len > 0) Core.pushStr(&r[0], buf[0..len]) else Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }

        pub fn stdStringSub(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 1 or args[0].type != .string) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const s = args[0].payload.s orelse {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            const len = s.len;
            if (n < 2 or args[1].type != .number) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            var start = @as(i64, @intFromFloat(args[1].payload.n));
            if (start < 0) start = @as(i64, @intCast(len)) + start + 1;
            if (start < 1) start = 1;
            const end: usize = if (n >= 3 and args[2].type == .number) blk: {
                var e = @as(i64, @intFromFloat(args[2].payload.n));
                if (e < 0) e = @as(i64, @intCast(len)) + e + 1;
                break :blk @as(usize, @intCast(@max(0, @min(e, len))));
            } else len;
            if (start > end or start > len) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            Core.pushStr(&r[0], s.data[@as(usize, @intCast(start - 1))..end]);
            nr.* = 1;
        }

        pub fn stdStringReverse(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 1 or args[0].type != .string) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const s = args[0].payload.s orelse {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            var buf = Alloc.alloc(u8, s.len) catch {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            defer Alloc.free(buf);
            for (0..s.len) |i| buf[i] = s.data[s.len - 1 - i];
            Core.pushStr(&r[0], buf[0..s.len]);
            nr.* = 1;
        }

        pub fn stdStringRep(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 2 or args[0].type != .string or args[1].type != .number) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const s = args[0].payload.s orelse {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            const count = @as(usize, @intFromFloat(args[1].payload.n));
            const total = s.len * count;
            if (total > 1024 * 1024) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            var buf = Alloc.alloc(u8, total) catch {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            defer Alloc.free(buf);
            for (0..count) |i| @memcpy(buf[i * s.len .. (i + 1) * s.len], s.data[0..s.len]);
            Core.pushStr(&r[0], buf[0..total]);
            nr.* = 1;
        }

        pub fn stdStringUpper(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 1 or args[0].type != .string) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const s = args[0].payload.s orelse {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            var buf = Alloc.alloc(u8, s.len) catch {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            defer Alloc.free(buf);
            for (0..s.len) |i| buf[i] = std.ascii.toUpper(s.data[i]);
            Core.pushStr(&r[0], buf[0..s.len]);
            nr.* = 1;
        }

        pub fn stdStringLower(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 1 or args[0].type != .string) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const s = args[0].payload.s orelse {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            var buf = Alloc.alloc(u8, s.len) catch {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            defer Alloc.free(buf);
            for (0..s.len) |i| buf[i] = std.ascii.toLower(s.data[i]);
            Core.pushStr(&r[0], buf[0..s.len]);
            nr.* = 1;
        }

        pub fn stdStringLen(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 1 or args[0].type != .string) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const s = args[0].payload.s orelse {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            Core.lualike_pushnumber(&r[0], @floatFromInt(s.len));
            nr.* = 1;
        }

        pub fn stdStringFind(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 2 or args[0].type != .string or args[1].type != .string) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const haystack = args[0].payload.s orelse {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            const needle = args[1].payload.s orelse {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            const hs = haystack.data[0..haystack.len];
            const nd = needle.data[0..needle.len];
            if (nd.len == 0) {
                Core.lualike_pushnumber(&r[0], 1);
                nr.* = 1;
                return;
            }
            var start: usize = 0;
            if (n >= 3 and args[2].type == .number) {
                const si = @as(i64, @intFromFloat(args[2].payload.n));
                start = if (si > 0) @as(usize, @intCast(si - 1)) else 0;
            }
            if (start >= hs.len) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            if (pattern.strFind(hs, nd, start)) |mr| {
                Core.lualike_pushnumber(&r[0], @floatFromInt(mr.start + 1));
                Core.lualike_pushnumber(&r[1], @floatFromInt(mr.end));
                nr.* = 2;
                if (mr.capture_count > 0) {
                    var ci: usize = 0;
                    while (ci < mr.capture_count and ci + 2 < 8) {
                        if (mr.captures[ci]) |cap| Core.pushStr(&r[ci + 2], cap);
                        ci += 1;
                    }
                    nr.* = 2 + @as(i32, @intCast(ci));
                }
            } else {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
            }
        }

        pub fn stdStringPack(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 1 or args[0].type != .string) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const fmt = args[0].payload.s orelse {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            const fmt_str = fmt.data[0..fmt.len];
            var buf: [1024]u8 = undefined;
            var buf_pos: usize = 0;
            var arg_idx: usize = 1;
            var i: usize = 0;
            while (i < fmt_str.len and buf_pos < buf.len) {
                const spec = fmt_str[i];
                i += 1;
                if (spec == ' ') continue;
                if (spec >= '0' and spec <= '9') {
                    while (i < fmt_str.len and fmt_str[i] >= '0' and fmt_str[i] <= '9') : (i += 1) {}
                    continue;
                }
                if (spec == 'I') {
                    if (arg_idx < @as(usize, @intCast(n)) and args[arg_idx].type == .number) {
                        const val = @as(u32, @intFromFloat(args[arg_idx].payload.n));
                        if (buf_pos + 4 <= buf.len) {
                            std.mem.writeInt(u32, buf[buf_pos..][0..4], val, .little);
                            buf_pos += 4;
                        }
                    }
                    arg_idx += 1;
                } else if (spec == 'i') {
                    if (arg_idx < @as(usize, @intCast(n)) and args[arg_idx].type == .number) {
                        const val = @as(u64, @bitCast(args[arg_idx].payload.n));
                        if (buf_pos + 8 <= buf.len) {
                            std.mem.writeInt(u64, buf[buf_pos..][0..8], val, .little);
                            buf_pos += 8;
                        }
                    }
                    arg_idx += 1;
                } else if (spec == 'B') {
                    if (arg_idx < @as(usize, @intCast(n)) and args[arg_idx].type == .number) {
                        if (buf_pos < buf.len) {
                            buf[buf_pos] = @as(u8, @intFromFloat(args[arg_idx].payload.n));
                            buf_pos += 1;
                        }
                    }
                    arg_idx += 1;
                } else if (spec == 'c') {
                    if (arg_idx < @as(usize, @intCast(n)) and args[arg_idx].type == .string) {
                        if (args[arg_idx].payload.s) |s| {
                            const copy_len = @min(s.len, buf.len - buf_pos);
                            @memcpy(buf[buf_pos..][0..copy_len], s.data[0..copy_len]);
                            buf_pos += copy_len;
                        }
                    }
                    arg_idx += 1;
                } else if (spec == 's') {
                    if (arg_idx < @as(usize, @intCast(n)) and args[arg_idx].type == .string) {
                        if (args[arg_idx].payload.s) |s| {
                            const slen = @as(u32, @intCast(s.len));
                            if (buf_pos + 4 + s.len <= buf.len) {
                                std.mem.writeInt(u32, buf[buf_pos..][0..4], slen, .little);
                                buf_pos += 4;
                                @memcpy(buf[buf_pos..][0..s.len], s.data[0..s.len]);
                                buf_pos += s.len;
                            }
                        }
                    }
                    arg_idx += 1;
                } else if (spec == 'x' and buf_pos < buf.len) {
                    buf[buf_pos] = 0;
                    buf_pos += 1;
                }
            }
            if (buf_pos > 0) Core.pushStr(&r[0], buf[0..buf_pos]) else Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }

        pub fn stdStringUnpack(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 1 or args[0].type != .string) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const data = args[0].payload.s orelse {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            const fmt_str: []const u8 = if (n >= 2 and args[1].type == .string) blk: {
                const fs = args[1].payload.s orelse {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                break :blk fs.data[0..fs.len];
            } else "";
            const bytes = data.data[0..data.len];
            var res_count: usize = 0;
            var byte_pos: usize = 0;
            var i: usize = 0;
            while (i < fmt_str.len and byte_pos < bytes.len and res_count < 256) {
                const spec = fmt_str[i];
                i += 1;
                if (spec == ' ') continue;
                if (spec == 'I' and byte_pos + 4 <= bytes.len) {
                    const val = std.mem.readInt(u32, bytes[byte_pos..][0..4], .little);
                    Core.lualike_pushnumber(&r[res_count], @floatFromInt(val));
                    byte_pos += 4;
                    res_count += 1;
                } else if (spec == 'i' and byte_pos + 8 <= bytes.len) {
                    const val = std.mem.readInt(u64, bytes[byte_pos..][0..8], .little);
                    Core.lualike_pushnumber(&r[res_count], @as(f64, @bitCast(val)));
                    byte_pos += 8;
                    res_count += 1;
                } else if (spec == 'B' and byte_pos < bytes.len) {
                    Core.lualike_pushnumber(&r[res_count], @floatFromInt(bytes[byte_pos]));
                    byte_pos += 1;
                    res_count += 1;
                } else if (spec == 's' and byte_pos + 4 <= bytes.len) {
                    const slen = std.mem.readInt(u32, bytes[byte_pos..][0..4], .little);
                    byte_pos += 4;
                    if (byte_pos + slen <= bytes.len) {
                        Core.pushStr(&r[res_count], bytes[byte_pos..][0..slen]);
                        byte_pos += slen;
                        res_count += 1;
                    }
                } else if (spec == 'x' and byte_pos < bytes.len) {
                    byte_pos += 1;
                }
            }
            Core.lualike_pushnumber(&r[res_count], @floatFromInt(byte_pos));
            res_count += 1;
            nr.* = @intCast(res_count);
        }

        pub fn stdStringPacksize(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 1 or args[0].type != .string) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const fmt = args[0].payload.s orelse {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            var size: usize = 0;
            for (fmt.data[0..fmt.len]) |spec| {
                if (spec == 'I') size += 4;
                if (spec == 'i') size += 8;
                if (spec == 'B' or spec == 'x' or spec == 'c') size += 1;
                if (spec == 's') size += 4;
            }
            Core.lualike_pushnumber(&r[0], @floatFromInt(size));
            nr.* = 1;
        }

        pub fn stdStringDump(_: *State, _: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }

        pub fn stdStringFormat(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 1 or args[0].type != .string) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const fmt = args[0].payload.s orelse {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            const fmt_str = fmt.data[0..fmt.len];
            var buf: [1024]u8 = undefined;
            var buf_pos: usize = 0;
            var arg_idx: usize = 1;
            var i: usize = 0;
            while (i < fmt_str.len and buf_pos < buf.len) {
                if (fmt_str[i] == '%' and i + 1 < fmt_str.len) {
                    const spec = fmt_str[i + 1];
                    i += 2;
                    if (arg_idx < @as(usize, @intCast(n))) {
                        const arg = &args[arg_idx];
                        arg_idx += 1;
                        if (spec == 'd' and arg.type == .number) {
                            const s = std.fmt.bufPrint(buf[buf_pos..], "{d}", .{@as(i64, @intFromFloat(arg.payload.n))}) catch break;
                            buf_pos += s.len;
                        } else if (spec == 'f' and arg.type == .number) {
                            const s = std.fmt.bufPrint(buf[buf_pos..], "{d:.6}", .{arg.payload.n}) catch break;
                            buf_pos += s.len;
                        } else if (spec == 's') {
                            if (arg.type == .string) {
                                if (arg.payload.s) |value| {
                                    const copy_len = @min(value.len, buf.len - buf_pos);
                                    @memcpy(buf[buf_pos..][0..copy_len], value.data[0..copy_len]);
                                    buf_pos += copy_len;
                                }
                            } else if (arg.type == .number) {
                                const s = std.fmt.bufPrint(buf[buf_pos..], "{d}", .{arg.payload.n}) catch break;
                                buf_pos += s.len;
                            } else if (arg.type == .boolean) {
                                const text = if (arg.payload.b) "true" else "false";
                                const copy_len = @min(text.len, buf.len - buf_pos);
                                @memcpy(buf[buf_pos..][0..copy_len], text[0..copy_len]);
                                buf_pos += copy_len;
                            }
                        } else if (spec == '%' and buf_pos < buf.len) {
                            buf[buf_pos] = '%';
                            buf_pos += 1;
                        }
                    } else {
                        buf[buf_pos] = '%';
                        buf_pos += 1;
                        if (buf_pos < buf.len) {
                            buf[buf_pos] = spec;
                            buf_pos += 1;
                        }
                    }
                } else {
                    buf[buf_pos] = fmt_str[i];
                    buf_pos += 1;
                    i += 1;
                }
            }
            if (buf_pos > 0) Core.pushStr(&r[0], buf[0..buf_pos]) else Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }
    };
}
