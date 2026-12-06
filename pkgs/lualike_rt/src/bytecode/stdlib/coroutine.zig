//! Real thread identities and isolated execution ownership. Yield suspension
//! and closing suspended frames are deliberately not implemented yet.
pub fn Library(comptime Core: type) type {
    return struct {
        const Value = Core.Constant;
        const Context = Core.NativeContext;

        fn fail(ctx: *Context, message: []const u8) anyerror {
            try ctx.environment.setError(.{ .string = message });
            return error.LuaError;
        }
        fn threadArgument(ctx: *Context, args: []const Value) !*Core.Thread {
            if (args.len == 0 or args[0] != .thread) return fail(ctx, "thread expected");
            return args[0].thread;
        }
        fn entryArgument(ctx: *Context, args: []const Value) !Value {
            if (args.len == 0 or (args[0] != .function and args[0] != .native))
                return fail(ctx, "function expected");
            return args[0];
        }
        fn running(ctx: *Context, _: []const Value) anyerror![]const Value {
            const thread = ctx.environment.current_thread orelse try ctx.environment.mainThread();
            try ctx.output.appendSlice(ctx.environment.heap(), &.{
                .{ .thread = thread }, .{ .boolean = thread.is_main },
            });
            return ctx.output.items;
        }
        fn create(ctx: *Context, args: []const Value) anyerror![]const Value {
            const thread = try ctx.environment.newThread(try entryArgument(ctx, args));
            try ctx.output.append(ctx.environment.heap(), .{ .thread = thread });
            return ctx.output.items;
        }
        fn status(ctx: *Context, args: []const Value) anyerror![]const Value {
            const thread = try threadArgument(ctx, args);
            try ctx.output.append(ctx.environment.heap(), .{ .string = @tagName(thread.status) });
            return ctx.output.items;
        }
        fn resumeCoroutine(ctx: *Context, args: []const Value) anyerror![]const Value {
            const thread = try threadArgument(ctx, args);
            try ctx.output.append(ctx.environment.heap(), .{ .boolean = true });
            ctx.resumeThread(thread, args[1..]) catch |err| {
                const message = if (err == error.LuaError and ctx.environment.last_error != null)
                    try ctx.environment.ownValue(ctx.environment.last_error.?)
                else
                    Value{ .string = @errorName(err) };
                ctx.output.clearRetainingCapacity();
                try ctx.output.appendSlice(ctx.environment.heap(), &.{ .{ .boolean = false }, message });
                ctx.environment.clearError();
            };
            return ctx.output.items;
        }
        fn wrapped(ctx: *Context, args: []const Value) anyerror![]const Value {
            const thread = try threadArgument(ctx, args);
            try ctx.resumeThread(thread, args[1..]);
            return ctx.output.items;
        }
        fn instruction(op: Core.Opcode, a: u8, b: u8, c: u8) u32 {
            return @as(u32, @intFromEnum(op)) | (@as(u32, a) << 7) |
                (@as(u32, b) << 16) | (@as(u32, c) << 24);
        }
        fn wrap(ctx: *Context, args: []const Value) anyerror![]const Value {
            const thread = try ctx.environment.newThread(try entryArgument(ctx, args));
            const Definition = struct {
                const code = [_]u32{
                    instruction(.vararg_prep, 0, 0, 0),
                    instruction(.load_k, 0, 0, 0),
                    instruction(.get_upvalue, 1, 0, 0),
                    instruction(.vararg, 2, 0, 0),
                    instruction(.call, 0, 0, 0),
                    instruction(.ret, 0, 0, 0),
                };
                const constants = [_]Value{.{ .native = wrapped }};
                const descriptors = [_]Core.UpvalueDescriptor{.{ .in_stack = false, .index = 0, .kind = 0 }};
                const prototype: Core.Prototype = .{
                    .code = @constCast(&code),
                    .constants = @constCast(&constants),
                    .max_stack = 3,
                    .parameter_count = 0,
                    .flags = 1,
                    .upvalue_count = 1,
                    .child_count = 0,
                    .upvalues = @constCast(&descriptors),
                };
            };
            const closure = try ctx.environment.newFunction(&Definition.prototype);
            const cell = try ctx.environment.newCell();
            cell.closed = .{ .thread = thread };
            closure.upvalues[0] = cell;
            try ctx.output.append(ctx.environment.heap(), .{ .function = closure });
            return ctx.output.items;
        }
        fn yieldUnsupported(ctx: *Context, _: []const Value) anyerror![]const Value {
            const thread = ctx.environment.current_thread orelse try ctx.environment.mainThread();
            if (thread.is_main) return fail(ctx, "attempt to yield from outside a coroutine");
            return error.UnsupportedCoroutineYield;
        }
        pub fn install(env: *Core.Environment) !void {
            _ = try env.mainThread();
            const module = try env.newTable();
            try module.set(.{ .string = "running" }, .{ .native = running });
            try module.set(.{ .string = "create" }, .{ .native = create });
            try module.set(.{ .string = "status" }, .{ .native = status });
            try module.set(.{ .string = "resume" }, .{ .native = resumeCoroutine });
            try module.set(.{ .string = "wrap" }, .{ .native = wrap });
            try module.set(.{ .string = "yield" }, .{ .native = yieldUnsupported });
            try env.registerModule("coroutine", module);
        }
    };
}
