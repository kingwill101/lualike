const std = @import("std");

pub fn Library(comptime Core: type) type {
    return struct {
        const State = Core.State;
        const Value = Core.Value;

        const std_c_getenv: *const fn ([*:0]u8) callconv(.c) ?[*:0]u8 =
            @ptrCast(&@extern(*anyopaque, .{ .name = "getenv" }).*);

        pub fn stdOsClock(_: *State, _: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            var ts: std.c.timespec = undefined;
            _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.MONOTONIC, &ts);
            const sec = @as(f64, @floatFromInt(ts.sec));
            const nsec = @as(f64, @floatFromInt(ts.nsec));
            Core.lualike_pushnumber(&r[0], sec + nsec / 1000000000.0);
            nr.* = 1;
        }

        pub fn stdOsDate(_: *State, _: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            var ts: std.c.timespec = undefined;
            _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.REALTIME, &ts);
            var buf: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{}", .{ts.sec}) catch {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            Core.pushStr(&r[0], s);
            nr.* = 1;
        }

        pub fn stdOsTime(_: *State, _: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            var ts: std.c.timespec = undefined;
            _ = std.os.linux.clock_gettime(std.os.linux.CLOCK.REALTIME, &ts);
            Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(ts.sec)));
            nr.* = 1;
        }

        pub fn stdOsDifftime(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 2 or args[0].type != .number or args[1].type != .number) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            Core.lualike_pushnumber(&r[0], args[0].payload.n - args[1].payload.n);
            nr.* = 1;
        }

        pub fn stdOsExit(_: *State, args: [*]Value, n: i32, _: [*]Value, _: i32, _: *i32) callconv(.c) void {
            const code: u8 = if (n >= 1 and args[0].type == .boolean)
                (if (args[0].payload.b) 0 else 1)
            else if (n >= 1 and args[0].type == .number)
                @as(u8, @intFromFloat(args[0].payload.n))
            else
                0;
            std.process.exit(code);
        }

        pub fn stdOsGetenv(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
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
            const name = s.data[0..s.len];
            var buf: [4096]u8 = undefined;
            if (name.len >= buf.len) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            @memcpy(buf[0..name.len], name);
            buf[name.len] = 0;
            if (std_c_getenv(@ptrCast(&buf))) |val| {
                Core.lualike_pushcstring(&r[0], null, val);
            } else {
                Core.lualike_pushnil(&r[0]);
            }
            nr.* = 1;
        }

        pub fn stdOsTmpname(_: *State, _: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            Core.pushStr(&r[0], "/tmp/lualike_XXXXXX");
            nr.* = 1;
        }

        pub fn stdOsExecute(_: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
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
            var buf: [4096]u8 = undefined;
            const cmd_len = @min(s.len, buf.len - 1);
            @memcpy(buf[0..cmd_len], s.data[0..cmd_len]);
            buf[cmd_len] = 0;
            const std_c_system: *const fn ([*:0]u8) callconv(.c) i32 =
                @ptrCast(&@extern(*anyopaque, .{ .name = "system" }).*);
            const result = std_c_system(@ptrCast(&buf));
            Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(result)));
            nr.* = 1;
        }
    };
}
