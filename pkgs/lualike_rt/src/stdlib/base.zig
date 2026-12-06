const std = @import("std");
const shared = @import("base_operations.zig");

/// The bytecode ABI adapts values, not the language rules in Operations.
pub fn BytecodeLibrary(comptime Core: type) type {
    return struct {
        const Adapter = struct {
            const Value = Core.Constant;
            pub const ValueType = Value;
            pub const Context = Core.NativeContext;
            pub fn truthy(value: Value) bool {
                return switch (value) {
                    .nil => false,
                    .boolean => |b| b,
                    else => true,
                };
            }
            pub fn text(value: Value) ?[]const u8 {
                return if (value == .string) value.string else null;
            }
            pub fn integer(value: Value) !i64 {
                return switch (value) {
                    .integer => |n| n,
                    .number => |n| shared.integerFromFloat(n),
                    .string => |s| shared.integerFromString(s),
                    else => error.ExpectedNumber,
                };
            }
            pub fn integerResult(_: *Context, value: i64) Value {
                return .{ .integer = value };
            }
            pub fn string(_: *Context, bytes: []const u8) Value {
                return .{ .string = bytes };
            }
            pub fn one(ctx: *Context, value: Value) ![]const Value {
                try ctx.output.append(ctx.environment.allocator, value);
                return ctx.output.items;
            }
            pub fn typeName(value: Value) []const u8 {
                return switch (value) {
                    .nil => "nil",
                    .boolean => "boolean",
                    .integer, .number => "number",
                    .string => "string",
                    .table => "table",
                    .function, .native => "function",
                };
            }
            pub fn fail(ctx: *Context, value: ?Value, fallback: []const u8) anyerror {
                ctx.environment.setError(value orelse .{ .string = fallback }) catch |err| return err;
                return error.LuaError;
            }
        };
        const Common = shared.Operations(Adapter);
        pub fn install(env: *Core.Environment) !void {
            try env.set("assert", .{ .native = Common.assertValues });
            try env.set("type", .{ .native = Common.typeValues });
            try env.set("select", .{ .native = Common.selectValues });
            try env.set("_G", .{ .table = try env.globalTable() });
            try env.set("_VERSION", .{ .string = "Lua 5.5" });
        }
    };
}

pub fn Library(comptime Core: type) type {
    return struct {
        const State = Core.State;
        const Value = Core.Value;
        const Adapter = struct {
            pub const ValueType = Core.Value;
            pub const Context = struct { state: *State, single: [1]Value = .{Core.nilV()} };
            pub fn truthy(value: Value) bool {
                return Core.lualike_istruthy(&value);
            }
            pub fn text(value: Value) ?[]const u8 {
                if (value.type != .string) return null;
                const s = value.payload.s orelse return null;
                return s.data[0..s.len];
            }
            pub fn integer(value: Value) !i64 {
                if (value.type == .number) return shared.integerFromFloat(value.payload.n);
                if (text(value)) |s| return shared.integerFromString(s);
                return error.ExpectedNumber;
            }
            pub fn integerResult(ctx: *Context, value: i64) Value {
                Core.lualike_pushnumber(&ctx.single[0], @floatFromInt(value));
                return ctx.single[0];
            }
            pub fn string(ctx: *Context, bytes: []const u8) Value {
                Core.pushStr(&ctx.single[0], bytes);
                return ctx.single[0];
            }
            pub fn one(ctx: *Context, value: Value) []const Value {
                ctx.single[0] = value;
                return &ctx.single;
            }
            pub fn typeName(value: Value) []const u8 {
                return switch (value.type) {
                    .nil => "nil",
                    .boolean => "boolean",
                    .number => "number",
                    .string => "string",
                    .table => "table",
                    .function_, .nativefn, .interpreted => "function",
                };
            }
            pub fn fail(ctx: *Context, value: ?Value, fallback: []const u8) anyerror {
                if (value) |v| {
                    if (text(v)) |s| {
                        Core.setErrorBytes(ctx.state, s);
                    } else if (v.type == .number) {
                        var buffer: [64]u8 = undefined;
                        Core.setErrorBytes(ctx.state, std.fmt.bufPrint(&buffer, "{d}", .{v.payload.n}) catch "error");
                    } else Core.setErrorBytes(ctx.state, typeName(v));
                } else Core.setErrorBytes(ctx.state, fallback);
                return error.LuaError;
            }
        };
        const Common = shared.Operations(Adapter);

        fn invokeShared(comptime operation: anytype, state: *State, args: [*]Value, n: i32, results: [*]Value, max_results: i32, count: *i32) void {
            var context: Adapter.Context = .{ .state = state };
            defer Core.release(context.single[0]);
            const values: []const Value = if (n > 0) args[0..@intCast(n)] else &.{};
            const returned = operation(&context, values) catch {
                count.* = if (max_results > 0) 1 else 0;
                if (max_results > 0) Core.lualike_pushnil(&results[0]);
                return;
            };
            const len = @min(returned.len, @as(usize, @intCast(@max(0, max_results))));
            for (returned[0..len], 0..) |*value, index| Core.lualike_copy(&results[index], value);
            count.* = @intCast(len);
        }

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
            invokeShared(Common.assertValues, L, args, n, r, max_results, nr);
        }

        pub fn stdSelect(L: *State, args: [*]Value, n: i32, r: [*]Value, max_results: i32, nr: *i32) callconv(.c) void {
            invokeShared(Common.selectValues, L, args, n, r, max_results, nr);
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

        pub fn stdType(L: *State, args: [*]Value, n: i32, r: [*]Value, max_results: i32, nr: *i32) callconv(.c) void {
            invokeShared(Common.typeValues, L, args, n, r, max_results, nr);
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
