//! Debug-library functions for the source interpreter.
//!
//! These callbacks read source-engine state such as the current error message
//! and call stack. They are specialized through `Library(Core)` and therefore
//! do not create bytecode VM values.
const std = @import("std");

pub fn Library(comptime Core: type) type {
    return struct {
        pub fn stdDebugTraceback(L: *Core.State, args: [*]Core.Value, n: i32, r: [*]Core.Value, _: i32, nr: *i32) callconv(.c) void {
            if (n >= 1 and args[0].type == .string) {
                const s = args[0].payload.s orelse {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                Core.pushStr(&r[0], s.data[0..s.len]);
            } else if (L.msg[0] != 0) {
                Core.pushStr(&r[0], L.msg[0 .. std.mem.indexOfScalar(u8, L.msg[0..], 0) orelse 256]);
            } else {
                Core.pushStr(&r[0], "[string \"...\"]:0: (no error)");
            }
            nr.* = 1;
        }
    };
}
