//! Operating-system library for the source interpreter.
//!
//! Process clocks, dates, environment access, and path operations are exposed
//! through source-engine callbacks. Platform resources are acquired for the
//! duration required by each operation and are not stored in Lua values unless
//! the API explicitly creates a file or userdata object.
const std = @import("std");

pub fn Library(comptime Core: type) type {
    return struct {
        const State = Core.State;
        const Value = Core.Value;

        pub fn stdOsClock(_: *State, _: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            const elapsed = std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io());
            Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(elapsed.nanoseconds)) / std.time.ns_per_s);
            nr.* = 1;
        }

        pub fn stdOsDate(_: *State, _: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            const now = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io());
            var buf: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{}", .{now.toSeconds()}) catch {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            Core.pushStr(&r[0], s);
            nr.* = 1;
        }

        pub fn stdOsTime(_: *State, _: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            const now = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io());
            Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(now.toSeconds())));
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
            const value = @import("../../shared/process_environment.zig").get(Core.Alloc, s.data[0..s.len]) catch null;
            if (value) |bytes| {
                defer Core.Alloc.free(bytes);
                Core.pushStr(&r[0], bytes);
            } else Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }

        pub fn stdOsTmpname(_: *State, _: [*]Value, _: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            nr.* = 1;
            const path = @import("../../shared/temp_path.zig").generate(Core.Alloc) catch {
                Core.lualike_pushnil(&r[0]);
                return;
            };
            defer Core.Alloc.free(path);
            Core.pushStr(&r[0], path);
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
            const std_c_system = @extern(*const fn ([*:0]u8) callconv(.c) i32, .{ .name = "system" });
            const result = std_c_system(@ptrCast(&buf));
            Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(result)));
            nr.* = 1;
        }
    };
}
