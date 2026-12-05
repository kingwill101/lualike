const std = @import("std");

pub fn Library(comptime Core: type) type {
    return struct {
        const State = Core.State;
        const Value = Core.Value;

        var default_input: usize = 0;
        var default_output: usize = 1;

        const c_fopen: *const fn ([*:0]u8, [*:0]u8) callconv(.c) ?*anyopaque =
            @ptrCast(&@extern(*anyopaque, .{ .name = "fopen" }).*);
        const c_fclose: *const fn (*anyopaque) callconv(.c) i32 =
            @ptrCast(&@extern(*anyopaque, .{ .name = "fclose" }).*);
        const c_fgets: *const fn ([*]u8, i32, *anyopaque) callconv(.c) ?[*]u8 =
            @ptrCast(&@extern(*anyopaque, .{ .name = "fgets" }).*);
        const c_fwrite: *const fn ([*]u8, usize, usize, *anyopaque) callconv(.c) usize =
            @ptrCast(&@extern(*anyopaque, .{ .name = "fwrite" }).*);
        const c_fprintf: *const fn (*anyopaque, [*:0]u8, ...) callconv(.c) i32 =
            @ptrCast(&@extern(*anyopaque, .{ .name = "fprintf" }).*);
        const c_fflush: *const fn (*anyopaque) callconv(.c) i32 =
            @ptrCast(&@extern(*anyopaque, .{ .name = "fflush" }).*);
        const c_fdopen: *const fn (i32, [*:0]u8) callconv(.c) ?*anyopaque =
            @ptrCast(&@extern(*anyopaque, .{ .name = "fdopen" }).*);

        fn fdopen(fd: i32) *anyopaque {
            const mode: [*:0]u8 = if (fd == 0) @ptrCast(@constCast("r")) else @ptrCast(@constCast("w"));
            return c_fdopen(fd, mode) orelse @ptrFromInt(@as(usize, @intCast(fd)));
        }
        fn get(h: usize) *anyopaque {
            if (h <= 2) return fdopen(@as(i32, @intCast(h)));
            return @ptrFromInt(h);
        }

        pub fn stdIoOpen(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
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
            var path_buf: [1024]u8 = undefined;
            const path_len = @min(s.len, path_buf.len - 1);
            @memcpy(path_buf[0..path_len], s.data[0..path_len]);
            path_buf[path_len] = 0;
            const mode_p: [*:0]u8 = if (n >= 2 and args[1].type == .string) blk: {
                const ms = args[1].payload.s orelse break :blk @ptrCast(@constCast("r"));
                if (std.mem.eql(u8, ms.data[0..ms.len], "w")) break :blk @ptrCast(@constCast("w"));
                if (std.mem.eql(u8, ms.data[0..ms.len], "a")) break :blk @ptrCast(@constCast("a"));
                break :blk @ptrCast(@constCast("r"));
            } else @ptrCast(@constCast("r"));
            if (c_fopen(@ptrCast(&path_buf), mode_p)) |f| {
                Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(@intFromPtr(f))));
            } else Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }
        pub fn stdIoClose(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n >= 1 and args[0].type == .number) {
                const h = @as(usize, @intFromFloat(args[0].payload.n));
                if (h != 0) _ = c_fclose(@ptrFromInt(h));
            }
            Core.lualike_pushboolean(&r[0], true);
            nr.* = 1;
        }
        pub fn stdIoRead(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            const h = get(if (n >= 1 and args[0].type == .number) @as(usize, @intFromFloat(args[0].payload.n)) else 0);
            var buf: [4096]u8 = undefined;
            if (c_fgets(@ptrCast(&buf), @as(i32, @intCast(buf.len)), h)) |_| {
                const len = std.mem.indexOfScalar(u8, buf[0..], 0) orelse buf.len;
                const trim = if (len > 0 and buf[len - 1] == 10) len - 1 else len;
                Core.pushStr(&r[0], buf[0..trim]);
            } else Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }
        pub fn stdIoWrite(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            var arg_start: usize = 0;
            const h = get(if (n >= 1 and args[0].type == .number) blk: {
                arg_start = 1;
                break :blk @as(usize, @intFromFloat(args[0].payload.n));
            } else 1);
            var written: usize = 0;
            for (arg_start..@as(usize, @intCast(n))) |i| {
                if (args[i].type == .string) {
                    if (args[i].payload.s) |s| written += c_fwrite(s.data, 1, s.len, h);
                } else if (args[i].type == .number) {
                    var fmt_buf: [64]u8 = undefined;
                    const fmt_s = std.fmt.bufPrint(&fmt_buf, "{d}", .{args[i].payload.n}) catch "";
                    fmt_buf[fmt_s.len] = 0;
                    _ = c_fprintf(h, @ptrCast(&fmt_buf));
                    written += fmt_s.len;
                }
            }
            Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(written)));
            nr.* = 1;
        }
        pub fn stdIoFlush(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            const h = get(if (n >= 1 and args[0].type == .number) @as(usize, @intFromFloat(args[0].payload.n)) else 1);
            _ = c_fflush(h);
            Core.lualike_pushboolean(&r[0], true);
            nr.* = 1;
        }
        pub fn stdIoLines(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n >= 1 and args[0].type == .string) {
                const s = args[0].payload.s orelse {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                var path_buf: [1024]u8 = undefined;
                const path_len = @min(s.len, path_buf.len - 1);
                @memcpy(path_buf[0..path_len], s.data[0..path_len]);
                path_buf[path_len] = 0;
                if (c_fopen(@ptrCast(&path_buf), @ptrCast(@constCast("r")))) |f| {
                    Core.lualike_pushcfunction(&r[0], @intFromPtr(&stdIoRead), @ptrCast(@constCast("read")));
                    Core.lualike_pushnumber(&r[1], @as(f64, @floatFromInt(@intFromPtr(f))));
                    nr.* = 2;
                    return;
                }
            }
            Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }
        pub fn stdIoInput(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n >= 1 and args[0].type == .number) {
                default_input = @as(usize, @intFromFloat(args[0].payload.n));
            } else if (n >= 1 and args[0].type == .string) {
                const s = args[0].payload.s orelse {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                var path_buf: [1024]u8 = undefined;
                const path_len = @min(s.len, path_buf.len - 1);
                @memcpy(path_buf[0..path_len], s.data[0..path_len]);
                path_buf[path_len] = 0;
                if (c_fopen(@ptrCast(&path_buf), @ptrCast(@constCast("r")))) |f| default_input = @intFromPtr(f);
            }
            Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(default_input)));
            nr.* = 1;
        }
        pub fn stdIoOutput(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n >= 1 and args[0].type == .number) {
                default_output = @as(usize, @intFromFloat(args[0].payload.n));
            } else if (n >= 1 and args[0].type == .string) {
                const s = args[0].payload.s orelse {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                var path_buf: [1024]u8 = undefined;
                const path_len = @min(s.len, path_buf.len - 1);
                @memcpy(path_buf[0..path_len], s.data[0..path_len]);
                path_buf[path_len] = 0;
                if (c_fopen(@ptrCast(&path_buf), @ptrCast(@constCast("w")))) |f| default_output = @intFromPtr(f);
            }
            Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(default_output)));
            nr.* = 1;
        }
        pub fn stdIoPopen(_: *State, _: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }
        pub fn stdIoTmpfile(_: *State, _: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }
        pub fn stdIoType(_: *State, _: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            Core.pushStr(&r[0], "file");
            nr.* = 1;
        }
    };
}
