const std = @import("std");

pub fn Library(comptime Core: type) type {
    return struct {
        const State = Core.State;
        const Value = Core.Value;

        pub fn stdCollectgarbage(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n >= 1 and args[0].type == .string) {
                const s = args[0].payload.s orelse {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                const opt = s.data[0..s.len];
                if (std.mem.eql(u8, opt, "count")) {
                    Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(Core.readAllocBytes())));
                } else Core.lualike_pushnil(&r[0]);
            } else Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }

        pub fn stdDofile(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = args;
            _ = n;
            Core.setErrorBytes(L, "file/module loading requires a host provider");
            Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }

        pub fn stdLoad(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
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
            var p = Core.parser.Parser.init(s.data[0..s.len]);
            const chunk = p.parseChunk() catch {
                p.deinit();
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            Core.interpMakeClosure(L, &r[0], &p, chunk);
            nr.* = 1;
        }

        pub fn stdPcall(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 1) {
                Core.lualike_pushboolean(&r[0], false);
                nr.* = 1;
                return;
            }
            const saved_err = L.err;
            L.err = 0;
            L.msg[0] = 0;
            // The C ABI call can write up to eight return values.
            var results: [8]Value = @splat(Core.nilV());
            defer for (&results) |result| Core.release(result);
            const pcall_args: [*]Value = if (n > 1) args + 1 else undefined;
            Core.lualike_call(L, &results[0], &args[0], pcall_args, @as(i32, @intCast(n - 1)));
            if (L.err != 0) {
                Core.lualike_pushboolean(&r[0], false);
                Core.lualike_pushcstring(&r[1], L, @ptrCast(@constCast(&L.msg)));
                nr.* = 2;
                L.err = 0;
            } else {
                Core.lualike_pushboolean(&r[0], true);
                Core.lualike_copy(&r[1], &results[0]);
                nr.* = 2;
            }
            _ = saved_err;
        }

        pub fn stdStub(_: *State, _: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }

        pub fn stdTostring(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 1) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            switch (args[0].type) {
                .nil => Core.pushStr(&r[0], "nil"),
                .boolean => Core.pushStr(&r[0], if (args[0].payload.b) "true" else "false"),
                .number => {
                    var buf: [64]u8 = undefined;
                    const s = std.fmt.bufPrint(buf[0..], "{d}", .{args[0].payload.n}) catch "?";
                    if (s.len > 0) Core.pushStr(&r[0], s) else Core.lualike_pushnil(&r[0]);
                },
                .string => Core.lualike_copy(&r[0], &args[0]),
                .table => Core.pushStr(&r[0], "table"),
                .function_, .nativefn, .interpreted => Core.pushStr(&r[0], "function"),
            }
            nr.* = 1;
        }

        pub fn stdError(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n >= 1 and args[0].type == .string) {
                const s = args[0].payload.s orelse {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                Core.setErrorBytes(L, s.data[0..s.len]);
            } else Core.lualike_error(L, @ptrCast(@constCast("error")));
            Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }

        pub fn stdAssert(L: *State, args: [*]Value, n: i32, r: [*]Value, max_results: i32, nr: *i32) callconv(.c) void {
            if (n < 1 or !Core.lualike_istruthy(&args[0])) {
                if (n > 1 and args[1].type == .string and args[1].payload.s != null) {
                    const message = args[1].payload.s.?;
                    Core.setErrorBytes(L, message.data[0..message.len]);
                } else Core.setErrorBytes(L, "assertion failed!");
                if (max_results > 0) Core.lualike_pushnil(&r[0]);
                nr.* = if (max_results > 0) 1 else 0;
                return;
            }
            const count: usize = @intCast(@max(0, @min(n, max_results)));
            for (0..count) |i| Core.lualike_copy(&r[i], &args[i]);
            nr.* = @intCast(count);
        }

        pub fn stdSelect(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            _ = L;
            if (n < 1) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            if (args[0].type == .number) {
                var idx = @as(i64, @intFromFloat(args[0].payload.n));
                if (idx < 0) idx = @as(i64, @intCast(n)) + idx;
                if (idx >= 1 and idx < n) Core.lualike_copy(&r[0], &args[@as(usize, @intCast(idx))]) else Core.lualike_pushnil(&r[0]);
            } else if (args[0].type == .string) Core.lualike_pushnumber(&r[0], @floatFromInt(n - 1));
            nr.* = 1;
        }

        pub fn stdRawget(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 2) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            Core.lualike_rawget(&r[0], &args[0], &args[1]);
            nr.* = 1;
        }
        pub fn stdRawset(_: *State, args: [*]Value, n: i32, _: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n >= 3) Core.lualike_rawset(&args[0], &args[1], &args[2]);
            nr.* = 0;
        }
        pub fn stdRawequal(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 2) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            Core.lualike_rawequal(&r[0], &args[0], &args[1]);
            nr.* = 1;
        }
        pub fn stdRawlen(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 1) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            Core.lualike_rawlen(&r[0], &args[0]);
            nr.* = 1;
        }
        pub fn stdGetmetatable(_: *State, _: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }
        pub fn stdSetmetatable(_: *State, args: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            Core.lualike_copy(&r[0], &args[0]);
            nr.* = 1;
        }
        pub fn stdIpairs(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 1 or args[0].type != .table) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            Core.lualike_pushcfunction(&r[0], @intFromPtr(&stdNext), @ptrCast(@constCast("ipairs")));
            Core.lualike_copy(&r[1], &args[0]);
            Core.lualike_pushnil(&r[2]);
            nr.* = 3;
        }

        pub fn stdPrint(L: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            for (0..@as(usize, @intCast(n))) |i| {
                if (i > 0) Core.lualike_print(L, @ptrCast(@constCast("\t")));
                switch (args[i].type) {
                    .string => if (args[i].payload.s) |s| Core.printBytes(L, s.data[0..s.len]),
                    .number => {
                        var buf: [128]u8 = undefined;
                        const f = std.fmt.bufPrint(&buf, "{d}", .{args[i].payload.n}) catch "?";
                        buf[f.len] = 0;
                        Core.lualike_print(L, @ptrCast(&buf));
                    },
                    .boolean => Core.lualike_print(L, if (args[i].payload.b) @ptrCast(@constCast("true")) else @ptrCast(@constCast("false"))),
                    .nil => Core.lualike_print(L, @ptrCast(@constCast("nil"))),
                    else => Core.lualike_print(L, @ptrCast(@constCast("table"))),
                }
            }
            Core.lualike_print(L, @ptrCast(@constCast("\n")));
            Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }

        pub fn stdType(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 1) {
                Core.lualike_pushcstring(&r[0], null, @ptrCast(@constCast("nil")));
                nr.* = 1;
                return;
            }
            Core.lualike_type_str(&r[0], &args[0]);
            nr.* = 1;
        }

        pub fn stdTonumber(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 1 or args[0].type == .nil) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            if (args[0].type == .number) {
                Core.lualike_copy(&r[0], &args[0]);
                nr.* = 1;
                return;
            }
            if (args[0].type == .string) {
                const s = args[0].payload.s orelse {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                const trimmed = std.mem.trim(u8, s.data[0..s.len], " \t\n\r");
                const val = std.fmt.parseFloat(f64, trimmed) catch {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                Core.lualike_pushnumber(&r[0], val);
                nr.* = 1;
                return;
            }
            Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }

        pub fn stdNext(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 1 or args[0].type != .table or args[0].payload.t == 0) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const t: *Core.Table = @ptrFromInt(args[0].payload.t);
            if (n < 2 or args[1].type == .nil) {
                var it = t.map.iterator();
                if (it.next()) |e| {
                    Core.pushStr(&r[0], e.key_ptr.*);
                    Core.lualike_copy(&r[1], e.value_ptr);
                    nr.* = 2;
                } else {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                }
            } else {
                var kbuf: [64]u8 = undefined;
                const key_slice = Core.keyToSlice(&args[1], &kbuf) catch {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                var found = false;
                var it = t.map.iterator();
                while (it.next()) |e| {
                    const ks = e.key_ptr.*;
                    if (found) {
                        Core.pushStr(&r[0], ks);
                        Core.lualike_copy(&r[1], e.value_ptr);
                        nr.* = 2;
                        return;
                    }
                    if (std.mem.eql(u8, ks, key_slice)) found = true;
                }
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
            }
        }

        pub fn stdPairs(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 1 or args[0].type != .table) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            Core.lualike_pushcfunction(&r[0], @intFromPtr(&stdNext), @ptrCast(@constCast("next")));
            Core.lualike_copy(&r[1], &args[0]);
            Core.lualike_pushnil(&r[2]);
            nr.* = 3;
        }
    };
}
