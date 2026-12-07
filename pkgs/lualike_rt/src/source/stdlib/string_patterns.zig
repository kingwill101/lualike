//! Pattern iterator helpers for the source interpreter's string library.
//!
//! Iterators retain their subject, pattern, and cursor in source-engine
//! upvalues. The cursor is mutable execution state and must remain alive for
//! direct iterator calls as well as generic-for expansion.
const std = @import("std");
const pattern = @import("../../shared/pattern.zig");

pub fn Library(comptime Core: type) type {
    return struct {
        // The existing compiled-closure ABI exposes one result to the interpreter.
        // Keep iteration state in owned upvalues, not the generic-for control variable:
        // the iterator must also work when called directly with no arguments.
        pub fn gmatchIterator(_: *Core.State, regs: [*]Core.Value, _: i32, up: [*]Core.Value, _: i32, _: [*]Core.Value, _: i32, _: [*]Core.Value, _: i32) callconv(.c) void {
            const subject = up[0].payload.s.?;
            const expression = up[1].payload.s.?;
            var cursor = pattern.GMatchState{
                .src = subject.data[0..subject.len],
                .pattern = expression.data[0..expression.len],
                .pos = @intFromFloat(up[2].payload.n),
            };
            const found = pattern.gmatchNext(&cursor);
            up[2].payload.n = @floatFromInt(cursor.pos);
            if (found) |match| {
                if (match.captures[0]) |capture| {
                    Core.pushStr(&regs[0], capture);
                } else {
                    Core.lualike_pushnil(&regs[0]);
                }
            } else {
                Core.lualike_pushnil(&regs[0]);
            }
        }

        pub fn stdStringGmatch(_: *Core.State, args: [*]Core.Value, n: i32, r: [*]Core.Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 2 or args[0].type != .string or args[1].type != .string) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            var up = [_]Core.Value{ args[0], args[1], .{ .type = .number, .payload = .{ .n = 0 } } };
            Core.lualike_newclosure(&r[0], &gmatchIterator, &up, up.len, null, &up, 0);
            nr.* = 1;
        }

        pub fn stdStringGsub(L: *Core.State, args: [*]Core.Value, n: i32, r: [*]Core.Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 3 or args[0].type != .string or args[1].type != .string) {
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
            const repl: []const u8 = if (n >= 3 and args[2].type == .string) blk: {
                const s = args[2].payload.s orelse {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                break :blk s.data[0..s.len];
            } else "";
            const max_repl: usize = if (n >= 4 and args[3].type == .number)
                @as(usize, @intFromFloat(args[3].payload.n))
            else
                std.math.maxInt(usize);
            if (nd.len == 0) {
                Core.pushStr(&r[0], hs);
                Core.lualike_pushnumber(&r[1], 0);
                nr.* = 2;
                return;
            }

            // Phase 1: collect match positions and captures
            const MatchPos = struct { start: usize, end: usize };
            var positions: [256]MatchPos = @splat(MatchPos{ .start = 0, .end = 0 });
            var captures: [256][32]?[]const u8 = @splat(@as([32]?[]const u8, @splat(null)));
            var cap_counts: [256]usize = @splat(0);
            var match_count: usize = 0;
            var search_pos: usize = 0;
            while (match_count < positions.len and match_count < max_repl) {
                if (pattern.strFind(hs, nd, search_pos)) |mr| {
                    positions[match_count] = .{ .start = mr.start, .end = mr.end };
                    cap_counts[match_count] = mr.capture_count;
                    for (0..@min(mr.capture_count, captures[0].len)) |ci| {
                        captures[match_count][ci] = mr.captures[ci];
                    }
                    match_count += 1;
                    search_pos = mr.end;
                    if (mr.end == mr.start) search_pos += 1; // empty match
                } else break;
            }

            if (match_count == 0) {
                Core.lualike_copy(&r[0], &args[0]);
                Core.lualike_pushnumber(&r[1], 0);
                nr.* = 2;
                return;
            }

            // Phase 2: calculate result size
            var result_len: usize = 0;
            var last_end: usize = 0;
            for (0..match_count) |mi| {
                result_len += positions[mi].start - last_end; // unchanged text
                // expansion of repl with captures
                var ri: usize = 0;
                while (ri < repl.len) {
                    if (repl[ri] == '%' and ri + 1 < repl.len) {
                        ri += 1;
                        if (repl[ri] >= '0' and repl[ri] <= '9') {
                            const cap_idx = if (repl[ri] == '0') @as(usize, 0) else repl[ri] - '1';
                            if (cap_idx < cap_counts[mi]) {
                                if (captures[mi][cap_idx]) |cap| result_len += cap.len;
                            }
                        } else if (repl[ri] == '%') {
                            result_len += 1; // literal '%'
                        }
                        ri += 1;
                    } else {
                        result_len += 1;
                        ri += 1;
                    }
                }
                last_end = positions[mi].end;
            }
            result_len += hs.len - last_end; // trailing text

            var buf = Core.Alloc.alloc(u8, result_len) catch {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            defer Core.Alloc.free(buf);
            var buf_pos: usize = 0;
            last_end = 0;
            for (0..match_count) |mi| {
                // Unchanged text before match
                const pre_len = positions[mi].start - last_end;
                @memcpy(buf[buf_pos..][0..pre_len], hs[last_end..][0..pre_len]);
                buf_pos += pre_len;
                // Replacement with capture expansion
                var ri: usize = 0;
                while (ri < repl.len) {
                    if (repl[ri] == '%' and ri + 1 < repl.len) {
                        ri += 1;
                        if (repl[ri] >= '0' and repl[ri] <= '9') {
                            const cap_idx = if (repl[ri] == '0') @as(usize, 0) else repl[ri] - '1';
                            if (cap_idx < cap_counts[mi]) {
                                if (captures[mi][cap_idx]) |cap| {
                                    @memcpy(buf[buf_pos..][0..cap.len], cap);
                                    buf_pos += cap.len;
                                }
                            }
                        } else if (repl[ri] == '%') {
                            buf[buf_pos] = '%';
                            buf_pos += 1;
                        }
                        ri += 1;
                    } else {
                        buf[buf_pos] = repl[ri];
                        buf_pos += 1;
                        ri += 1;
                    }
                }
                last_end = positions[mi].end;
            }
            // Trailing text
            const trail_len = hs.len - last_end;
            if (trail_len > 0) {
                @memcpy(buf[buf_pos..][0..trail_len], hs[last_end..][0..trail_len]);
                buf_pos += trail_len;
            }
            const remaining = hs[search_pos..];
            if (remaining.len > 0) {
                @memcpy(buf[buf_pos..][0..remaining.len], remaining);
                buf_pos += remaining.len;
            }
            Core.pushStr(&r[0], buf[0..buf_pos]);
            Core.lualike_pushnumber(&r[1], @floatFromInt(match_count));
            nr.* = 2;
        }

        pub fn stdStringMatch(L: *Core.State, args: [*]Core.Value, n: i32, r: [*]Core.Value, _: i32, nr: *i32) callconv(.c) void {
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
                Core.pushStr(&r[0], hs);
                nr.* = 1;
                return;
            }
            const start: usize = if (n >= 3 and args[2].type == .number) blk: {
                const si = @as(i64, @intFromFloat(args[2].payload.n));
                break :blk if (si > 0) @as(usize, @intCast(si - 1)) else 0;
            } else 0;
            if (start >= hs.len) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            if (pattern.strMatch(hs, nd, start)) |mr| {
                if (mr.capture_count > 0) {
                    var ci: usize = 0;
                    while (ci < mr.capture_count and ci < 8) {
                        if (mr.captures[ci]) |cap| {
                            Core.pushStr(&r[ci], cap);
                        }
                        ci += 1;
                    }
                    nr.* = @as(i32, @intCast(ci));
                } else {
                    Core.pushStr(&r[0], hs[mr.start..mr.end]);
                    nr.* = 1;
                }
            } else {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
            }
        }
    };
}
