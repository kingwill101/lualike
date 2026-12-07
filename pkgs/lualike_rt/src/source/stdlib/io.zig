const std = @import("std");
const platform = @import("../../bytecode/stdlib/platform_io.zig");

pub const tripwire = @import("../../testing/tripwire.zig").module(enum { create_registry, reserve_handle }, error{OutOfMemory});
const Input = @import("file_input.zig");
const Output = @import("file_output.zig");
const Stream = union(enum) {
    input: *Input,
    output: *Output,
    stdio: *anyopaque,
};

pub const Files = struct {
    streams: std.AutoHashMapUnmanaged(u32, Stream) = .empty,
    next: u32 = 3,
};

fn streamForHandle(context: ?*Files, id: u32) ?Stream {
    if (id <= 2) return .{ .stdio = platform.standardStream(@intCast(id)) orelse return null };
    const files = context orelse return null;
    return files.streams.get(id);
}

test "source standard handles reuse the process stream" {
    for (0..3) |fd| {
        const stream = platform.standardStream(@intCast(fd)) orelse return error.MissingStandardStream;
        try std.testing.expectEqual(stream, streamForHandle(null, @intCast(fd)).?.stdio);
        try std.testing.expectEqual(stream, streamForHandle(null, @intCast(fd)).?.stdio);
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

        fn closeStream(stream: Stream) bool {
            switch (stream) {
                .input => |input| input.close(),
                .output => |output| output.close() catch return false,
                .stdio => |file| return c_fclose(file) == 0,
            }
            return true;
        }

        pub fn deinit(state: *State) void {
            const files = state.io_context orelse return;
            var streams = files.streams.valueIterator();
            while (streams.next()) |stream| _ = closeStream(stream.*);
            files.streams.deinit(Core.Alloc);
            Core.Alloc.destroy(files);
            state.io_context = null;
        }

        const c_fclose = @extern(*const fn (*anyopaque) callconv(.c) i32, .{ .name = "fclose" });
        const c_fwrite = @extern(*const fn ([*]const u8, usize, usize, *anyopaque) callconv(.c) usize, .{ .name = "fwrite" });
        const c_fflush = @extern(*const fn (*anyopaque) callconv(.c) i32, .{ .name = "fflush" });

        fn nilResult(r: [*]Value, nr: *i32) void {
            Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }

        fn openPath(state: *State, path: []const u8, mode: []const u8) ?u32 {
            const files = state.io_context orelse blk: {
                tripwire.check(.create_registry) catch return null;
                const files = Core.Alloc.create(Files) catch return null;
                files.* = .{};
                state.io_context = files;
                break :blk files;
            };
            if (files.next == std.math.maxInt(u32)) return null;
            tripwire.check(.reserve_handle) catch return null;
            files.streams.ensureUnusedCapacity(Core.Alloc, 1) catch return null;
            const stream: Stream = switch (mode[0]) {
                'r' => .{ .input = Input.open(Core.Alloc, path) catch return null },
                'w' => .{ .output = Output.create(Core.Alloc, path) catch return null },
                else => switch (platform.openPath(Core.Alloc, path, mode) catch return null) {
                    .stream => |stream| .{ .stdio = stream },
                    .errno => return null,
                },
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
                if (!closeStream(entry.value)) return nilResult(r, nr);
            }
            Core.lualike_pushboolean(&r[0], true);
            nr.* = 1;
        }
        pub fn stdIoRead(state: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            const h = streamForHandle(state.io_context, if (n >= 1 and args[0].type == .number) handle(args[0].payload.n) orelse return nilResult(r, nr) else state.default_input) orelse return nilResult(r, nr);
            const line = switch (h) {
                .input => |input| input.readLine(),
                .output => return nilResult(r, nr),
                .stdio => |stream| platform.readLine(Core.Alloc, stream, false),
            } catch return nilResult(r, nr);
            if (line) |bytes| {
                defer Core.Alloc.free(bytes);
                if (bytes.len > std.math.maxInt(i32)) return nilResult(r, nr);
                Core.pushStr(&r[0], bytes);
            } else Core.lualike_pushnil(&r[0]);
            nr.* = 1;
        }
        pub fn stdIoWrite(state: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            var arg_start: usize = 0;
            const dest = streamForHandle(state.io_context, if (n >= 1 and args[0].type == .number) blk: {
                arg_start = 1;
                break :blk handle(args[0].payload.n) orelse return nilResult(r, nr);
            } else state.default_output) orelse return nilResult(r, nr);
            var written: usize = 0;
            for (args[arg_start..@intCast(n)]) |value| {
                var buffer: [64]u8 = undefined;
                const bytes = switch (value.type) {
                    .string => if (value.payload.s) |str| str.data[0..str.len] else continue,
                    .number => std.fmt.bufPrint(&buffer, "{d}", .{value.payload.n}) catch continue,
                    else => continue,
                };
                const count = switch (dest) {
                    .output => |output| output.write(bytes),
                    .stdio => |stream| c_fwrite(bytes.ptr, 1, bytes.len, stream),
                    .input => 0,
                };
                written += count;
                if (count != bytes.len) break;
            }
            Core.lualike_pushnumber(&r[0], @as(f64, @floatFromInt(written)));
            nr.* = 1;
        }
        pub fn stdIoFlush(state: *State, args: [*]Value, n: i32, r: [*]Value, _: i32, nr: *i32) callconv(.c) void {
            const h = streamForHandle(state.io_context, if (n >= 1 and args[0].type == .number) handle(args[0].payload.n) orelse return nilResult(r, nr) else state.default_output) orelse return nilResult(r, nr);
            switch (h) {
                .output => |output| output.flush() catch return nilResult(r, nr),
                .stdio => |stream| if (c_fflush(stream) != 0) return nilResult(r, nr),
                .input => {},
            }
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
