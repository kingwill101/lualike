const std = @import("std");
const platform = @import("../../bytecode/stdlib/platform_io.zig");

pub const Files = struct {
    streams: std.AutoHashMapUnmanaged(u32, *anyopaque) = .empty,
    next: u32 = 3,
};

fn streamForHandle(context: ?*Files, id: u32) ?*anyopaque {
    if (id <= 2) return platform.standardStream(@intCast(id));
    const files = context orelse return null;
    return files.streams.get(id);
}

test "source standard handles reuse the process stream" {
    for (0..3) |fd| {
        const stream = platform.standardStream(@intCast(fd)) orelse return error.MissingStandardStream;
        try std.testing.expectEqual(stream, streamForHandle(null, @intCast(fd)).?);
        try std.testing.expectEqual(stream, streamForHandle(null, @intCast(fd)).?);
    }
}

pub fn Library(comptime Core: type) type {
    return struct {
        const State = Core.State;
        const Value = Core.Value;

        fn handle(number: f64) ?u32 {
            if (!(number >= 0 and number <= std.math.maxInt(u32)) or @trunc(number) != number) return null;
            return @intFromFloat(number);
        }

        pub fn deinit(state: *State) void {
            const files = state.io_context orelse return;
            var streams = files.streams.valueIterator();
            while (streams.next()) |stream| _ = c_fclose(stream.*);
            files.streams.deinit(Core.Alloc);
            Core.Alloc.destroy(files);
            state.io_context = null;
        }

        const c_fclose = @extern(*const fn (*anyopaque) callconv(.c) i32, .{ .name = "fclose" });
        const c_fgets = @extern(*const fn ([*]u8, i32, *anyopaque) callconv(.c) ?[*]u8, .{ .name = "fgets" });
        const c_fwrite = @extern(*const fn ([*]const u8, usize, usize, *anyopaque) callconv(.c) usize, .{ .name = "fwrite" });
        const c_fflush = @extern(*const fn (*anyopaque) callconv(.c) i32, .{ .name = "fflush" });

        fn nilResult(r: [*]Value, nr: *i32) void {
            Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }

        fn openPath(state: *State, path: []const u8, mode: []const u8) ?u32 {
            const files = state.io_context orelse blk: {
                const files = Core.Alloc.create(Files) catch return null;
                files.* = .{};
                state.io_context = files;
                break :blk files;
            };
            if (files.next == std.math.maxInt(u32)) return null;
            files.streams.ensureUnusedCapacity(Core.Alloc, 1) catch return null;
            const stream = switch (platform.openPath(Core.Alloc, path, mode) catch return null) {
                .stream => |stream| stream,
                .errno => return null,
            };
            const id = files.next;
            files.next += 1;
            files.streams.putAssumeCapacity(id, stream);
            return id;
        }

        pub fn stdIoOpen(state: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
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
            if (openPath(state, s.data[0..s.len], mode)) |f| {
                Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(f)));
            } else Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }
        pub fn stdIoClose(state: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n >= 1 and args[0].type == .number) {
                const h = handle(args[0].payload.n) orelse return nilResult(r, nr);
                const files = state.io_context orelse return nilResult(r, nr);
                const entry = files.streams.fetchRemove(h) orelse return nilResult(r, nr);
                if (state.default_input == h) state.default_input = 0;
                if (state.default_output == h) state.default_output = 1;
                if (c_fclose(entry.value) != 0) return nilResult(r, nr);
            }
            Core.lualike_pushboolean(&r[0], true);
            nr.* = 1;
        }
        pub fn stdIoRead(state: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            const h = streamForHandle(state.io_context, if (n >= 1 and args[0].type == .number) handle(args[0].payload.n) orelse return nilResult(r, nr) else state.default_input) orelse return nilResult(r, nr);
            var buf: [4096]u8 = undefined;
            if (c_fgets(@ptrCast(&buf), @as(i32, @intCast(buf.len)), h)) |_| {
                const len = std.mem.indexOfScalar(u8, buf[0..], 0) orelse buf.len;
                const trim = if (len > 0 and buf[len - 1] == 10) len - 1 else len;
                Core.pushStr(&r[0], buf[0..trim]);
            } else Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }
        pub fn stdIoWrite(state: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            var arg_start: usize = 0;
            const h = streamForHandle(state.io_context, if (n >= 1 and args[0].type == .number) blk: {
                arg_start = 1;
                break :blk handle(args[0].payload.n) orelse return nilResult(r, nr);
            } else state.default_output) orelse return nilResult(r, nr);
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
        pub fn stdIoFlush(state: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            const h = streamForHandle(state.io_context, if (n >= 1 and args[0].type == .number) handle(args[0].payload.n) orelse return nilResult(r, nr) else state.default_output) orelse return nilResult(r, nr);
            if (c_fflush(h) != 0) return nilResult(r, nr);
            Core.lualike_pushboolean(&r[0], true);
            nr.* = 1;
        }
        pub fn stdIoLines(state: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n >= 1 and args[0].type == .string) {
                const s = args[0].payload.s orelse {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                if (openPath(state, s.data[0..s.len], "r")) |f| {
                    Core.lualike_pushcfunction(&r[0], @intFromPtr(&stdIoRead), @ptrCast(@constCast("read")));
                    Core.lualike_pushnumber(&r[1], @as(f64, @floatFromInt(f)));
                    nr.* = 2;
                    return;
                }
            }
            Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }
        pub fn stdIoInput(state: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n >= 1 and args[0].type == .number) {
                const id = handle(args[0].payload.n) orelse return nilResult(r, nr);
                _ = streamForHandle(state.io_context, id) orelse return nilResult(r, nr);
                state.default_input = id;
            } else if (n >= 1 and args[0].type == .string) {
                const s = args[0].payload.s orelse {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                state.default_input = openPath(state, s.data[0..s.len], "r") orelse return nilResult(r, nr);
            }
            Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(state.default_input)));
            nr.* = 1;
        }
        pub fn stdIoOutput(state: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            if (n >= 1 and args[0].type == .number) {
                const id = handle(args[0].payload.n) orelse return nilResult(r, nr);
                _ = streamForHandle(state.io_context, id) orelse return nilResult(r, nr);
                state.default_output = id;
            } else if (n >= 1 and args[0].type == .string) {
                const s = args[0].payload.s orelse {
                    Core.lualike_pushnil(&r[0]);
                    nr.* = 1;
                    return;
                };
                state.default_output = openPath(state, s.data[0..s.len], "w") orelse return nilResult(r, nr);
            }
            Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(state.default_output)));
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
