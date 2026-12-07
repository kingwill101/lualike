//! UTF-8-library functions for the source interpreter.
//!
//! This adapter validates scalar arguments and creates source-engine strings;
//! byte decoding and encoding rules come from Zig/shared helpers rather than
//! from the bytecode VM.
const std = @import("std");

pub fn Library(comptime Core: type) type {
    return struct {
        pub fn stdUtf8Char(_: *Core.State, args: [*]Core.Value, n: i32, r: [*]Core.Value, _: i32, nr: *i32) callconv(.c) void {
            if (n < 1 or args[0].type != .number) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const cp = @as(u21, @intFromFloat(args[0].payload.n));
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &buf) catch {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            Core.pushStr(&r[0], buf[0..len]);
            nr.* = 1;
        }

        pub fn stdUtf8Len(_: *Core.State, args: [*]Core.Value, n: i32, r: [*]Core.Value, _: i32, nr: *i32) callconv(.c) void {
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
            const bytes = s.data[0..s.len];
            var count: usize = 0;
            var i: usize = 0;
            while (i < bytes.len) {
                const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch break;
                i += len;
                count += 1;
            }
            if (i != bytes.len) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(count)));
            nr.* = 1;
        }

        pub fn stdUtf8Codes(_: *Core.State, args: [*]Core.Value, n: i32, r: [*]Core.Value, _: i32, nr: *i32) callconv(.c) void {
            // Existing partial implementation: returns only the first code point.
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
            const bytes = s.data[0..s.len];
            if (bytes.len == 0) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const seq_len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            if (seq_len > bytes.len) {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            }
            const cp = std.unicode.utf8Decode(bytes[0..seq_len]) catch {
                Core.lualike_pushnil(&r[0]);
                nr.* = 1;
                return;
            };
            Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(cp)));
            nr.* = 1;
        }
    };
}
