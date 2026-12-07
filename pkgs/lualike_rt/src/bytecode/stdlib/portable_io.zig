//! In-memory `io` library for the freestanding browser VM.
//!
//! File contents are delegated to HostServices so the VM never knows whether
//! the backing store is a Dart FileManager, browser storage, or an embedder map.
pub fn Library(comptime Core: type) type {
    return struct {
        const Value = Core.Constant;
        const Context = Core.NativeContext;
        const Userdata = @typeInfo(@FieldType(Value, "userdata")).pointer.child;

        fn fail(ctx: *Context, message: []const u8) anyerror {
            try ctx.environment.setError(.{ .string = message });
            return error.LuaError;
        }

        fn one(ctx: *Context, value: Value) ![]const Value {
            try ctx.output.append(ctx.environment.heap(), value);
            return ctx.output.items;
        }

        fn file(ctx: *Context, args: []const Value) !*Userdata {
            if (args.len == 0 or args[0] != .userdata)
                return fail(ctx, "file expected");
            return args[0].userdata;
        }

        fn open(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0 or args[0] != .string) return fail(ctx, "filename expected");
            const mode: Value = if (args.len > 1) args[1] else .{ .string = "r" };
            if (mode != .string) return fail(ctx, "mode expected");
            try ctx.output.ensureUnusedCapacity(ctx.environment.heap(), 1);
            const userdata = try ctx.environment.beginFileOpen();
            defer ctx.environment.finishFileOpen(userdata);
            const result = try ctx.environment.service(.file_open, &.{ args[0], mode });
            if (result == .string) return one(ctx, .nil);
            if (result != .integer) return error.InvalidHostResult;
            userdata.host_id = result.integer;
            return one(ctx, .{ .userdata = userdata });
        }

        fn write(ctx: *Context, args: []const Value) anyerror![]const Value {
            const userdata = try file(ctx, args);
            if (userdata.closed or userdata.host_id == null) return fail(ctx, "file is closed");
            for (args[1..]) |value| {
                if (value != .string) return fail(ctx, "string expected");
                const result = try ctx.environment.service(
                    .file_write,
                    &.{ .{ .integer = userdata.host_id.? }, value },
                );
                if (result == .string) return fail(ctx, result.string);
            }
            return one(ctx, .{ .userdata = userdata });
        }

        fn read(ctx: *Context, args: []const Value) anyerror![]const Value {
            const userdata = try file(ctx, args);
            if (userdata.closed or userdata.host_id == null) return fail(ctx, "file is closed");
            const formats: []const Value = if (args.len > 1) args[1..] else &.{.{ .string = "l" }};
            try ctx.output.ensureUnusedCapacity(ctx.environment.heap(), formats.len);
            for (formats) |raw| {
                const format: Value = switch (raw) {
                    .string => raw,
                    .integer => |n| if (n >= 0) raw else return fail(ctx, "invalid format"),
                    .number => |n| blk: {
                        const count = @import("../../shared/base_operations.zig").integerFromFloat(n) catch return fail(ctx, "number has no integer representation");
                        if (count < 0) return fail(ctx, "invalid format");
                        break :blk .{ .integer = count };
                    },
                    else => return fail(ctx, "invalid format"),
                };
                const result = try ctx.environment.service(.file_read, &.{ .{ .integer = userdata.host_id.? }, format });
                ctx.output.appendAssumeCapacity(try ctx.environment.ownValue(result));
                if (result == .nil) break;
            }
            return ctx.output.items;
        }

        fn close(ctx: *Context, args: []const Value) anyerror![]const Value {
            const userdata = try file(ctx, args);
            if (userdata.closed or userdata.host_id == null) return one(ctx, .nil);
            _ = try ctx.environment.service(.file_close, &.{.{ .integer = userdata.host_id.? }});
            userdata.closed = true;
            userdata.host_id = null;
            return one(ctx, .{ .boolean = true });
        }

        fn lineIterator(ctx: *Context, args: []const Value) anyerror![]const Value {
            return read(ctx, &.{ args[0], .{ .string = "l" } });
        }

        fn lines(ctx: *Context, args: []const Value) anyerror![]const Value {
            const userdata = try file(ctx, args);
            return one(ctx, try Core.boundNative(ctx.environment, lineIterator, .{ .userdata = userdata }, false));
        }

        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            const methods = try env.newTable();
            try methods.set(.{ .string = "write" }, .{ .native = write });
            try methods.set(.{ .string = "read" }, .{ .native = read });
            try methods.set(.{ .string = "close" }, .{ .native = close });
            try methods.set(.{ .string = "lines" }, .{ .native = lines });
            const meta = try env.newTable();
            try meta.set(.{ .string = "__index" }, .{ .table = methods });
            try meta.set(.{ .string = "__name" }, .{ .string = "FILE*" });
            env.file_metatable = meta;
            try table.set(.{ .string = "open" }, .{ .native = open });
            try env.registerModule("io", table);
        }
    };
}
