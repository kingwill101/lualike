const std = @import("std");
const platform = @import("../../bytecode/stdlib/platform_io.zig");

fn streamForHandle(handle: usize) ?*anyopaque {
    if (handle <= 2) return platform.standardStream(@intCast(handle));
    return @ptrFromInt(handle);
}

test "source standard handles reuse the process stream" {
    for (0..3) |fd| {
        const stream = platform.standardStream(@intCast(fd)) orelse return error.MissingStandardStream;
        try std.testing.expectEqual(stream, streamForHandle(fd).?);
        try std.testing.expectEqual(stream, streamForHandle(fd).?);
    }
}

pub fn Library(comptime Core: type) type {
    return struct {
        const State = Core.State;
        const Value = Core.Value;

        var default_input: usize = 0;
        var default_output: usize = 1;

        const c_fclose = @extern(*const fn (*anyopaque) callconv(.c) i32, .{ .name = "fclose" });
        const c_fgets = @extern(*const fn ([*]u8, i32, *anyopaque) callconv(.c) ?[*]u8, .{ .name = "fgets" });
        const c_fwrite = @extern(*const fn ([*]const u8, usize, usize, *anyopaque) callconv(.c) usize, .{ .name = "fwrite" });
        const c_fflush = @extern(*const fn (*anyopaque) callconv(.c) i32, .{ .name = "fflush" });

        fn nilResult(r: [*]Value, nr: *i32) void {
            Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }

        fn openPath(path: []const u8, mode: []const u8) ?*anyopaque {
            return switch (platform.openPath(Core.Alloc, path, mode) catch return null) {
                .stream => |stream| stream,
                .errno => null,
            };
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
            const mode: []const u8 = if (n >= 2 and args[1].type == .string) blk: {
                const ms = args[1].payload.s orelse break :blk "r";
                const requested = ms.data[0..ms.len];
                break :blk if (std.mem.eql(u8, requested, "w") or std.mem.eql(u8, requested, "a")) requested else "r";
            } else "r";
            if (openPath(s.data[0..s.len], mode)) |f| {
                Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(@intFromPtr(f))));
            } else Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }
        pub fn stdIoClose(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n >= 1 and args[0].type == .number) {
                const h = @as(usize, @intFromFloat(args[0].payload.n));
                if (h <= 2) return nilResult(r, nr);
                if (c_fclose(@ptrFromInt(h)) != 0) return nilResult(r, nr);
            }
            Core.lualike_pushboolean(&r[0], true);
            nr.* = 1;
        }
        pub fn stdIoRead(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            const h = streamForHandle(if (n >= 1 and args[0].type == .number) @as(usize, @intFromFloat(args[0].payload.n)) else 0) orelse return nilResult(r, nr);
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
            const h = streamForHandle(if (n >= 1 and args[0].type == .number) blk: {
                arg_start = 1;
                break :blk @as(usize, @intFromFloat(args[0].payload.n));
            } else 1) orelse return nilResult(r, nr);
            var written: usize = 0;
            for (arg_start..@as(usize, @intCast(n))) |i| {
                if (args[i].type == .string) {
                    if (args[i].payload.s) |s| written += c_fwrite(s.data, 1, s.len, h);
                } else if (args[i].type == .number) {
                    var fmt_buf: [64]u8 = undefined;
                    const fmt_s = std.fmt.bufPrint(&fmt_buf, "{d}", .{args[i].payload.n}) catch "";
                    written += c_fwrite(fmt_s.ptr, 1, fmt_s.len, h);
                }
            }
            Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(written)));
            nr.* = 1;
        }
        pub fn stdIoFlush(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            const h = streamForHandle(if (n >= 1 and args[0].type == .number) @as(usize, @intFromFloat(args[0].payload.n)) else 1) orelse return nilResult(r, nr);
            if (c_fflush(h) != 0) return nilResult(r, nr);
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
                if (openPath(s.data[0..s.len], "r")) |f| {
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
                if (openPath(s.data[0..s.len], "r")) |f| default_input = @intFromPtr(f);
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
                if (openPath(s.data[0..s.len], "w")) |f| default_output = @intFromPtr(f);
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
