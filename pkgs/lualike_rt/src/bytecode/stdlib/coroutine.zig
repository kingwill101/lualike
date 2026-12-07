//! Thread identities, owned suspension state, and result-preserving resume/wrap.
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
        fn isYieldable(ctx: *Context, args: []const Value) anyerror![]const Value {
            const explicit = args.len != 0 and args[0] != .nil;
            const thread = if (!explicit)
                ctx.environment.current_thread orelse try ctx.environment.mainThread()
            else
                try threadArgument(ctx, args);
            const yieldable = if (explicit)
                thread.status == .suspended or
                    (thread.status == .running and ctx.isYieldable())
            else
                ctx.isYieldable();
            try ctx.output.append(ctx.environment.heap(), .{ .boolean = yieldable });
            return ctx.output.items;
        }
        fn close(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0) {
                try ctx.closeCurrent();
                unreachable;
            }
            const thread = try threadArgument(ctx, args);
            const ok = try ctx.closeThread(thread);
            try ctx.output.append(ctx.environment.heap(), .{ .boolean = ok });
            if (!ok and ctx.environment.last_error != null)
                try ctx.output.append(ctx.environment.heap(), try ctx.environment.ownValue(ctx.environment.last_error.?));
            return ctx.output.items;
        }
        fn resumeCoroutine(ctx: *Context, args: []const Value) anyerror![]const Value {
            const thread = try threadArgument(ctx, args);
            try ctx.output.append(ctx.environment.heap(), .{ .boolean = true });
            ctx.resumeThread(thread, args[1..]) catch |err| {
                const message = if (err == error.LuaError and ctx.environment.last_error != null)
                    try ctx.environment.ownValue(ctx.environment.last_error.?)
                else
                    Value{ .string = if (err == error.CallDepthExceeded)
                        "stack overflow"
                    else
                        @errorName(err) };
                ctx.output.clearRetainingCapacity();
                try ctx.output.appendSlice(ctx.environment.heap(), &.{ .{ .boolean = false }, message });
                ctx.environment.clearError();
            };
            return ctx.output.items;
        }
        fn wrapped(ctx: *Context, args: []const Value) anyerror![]const Value {
            const thread = try threadArgument(ctx, args);
            ctx.resumeThread(thread, args[1..]) catch |err| {
                if (thread.status == .dead and thread.state != null) {
                    _ = try ctx.closeThread(thread);
                    return error.LuaError;
                }
                return err;
            };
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
        pub fn install(env: *Core.Environment) !void {
            _ = try env.mainThread();
            const module = try env.newTable();
            try module.set(.{ .string = "running" }, .{ .native = running });
            try module.set(.{ .string = "create" }, .{ .native = create });
            try module.set(.{ .string = "status" }, .{ .native = status });
            try module.set(.{ .string = "isyieldable" }, .{ .native = isYieldable });
            try module.set(.{ .string = "close" }, .{ .native = close });
            try module.set(.{ .string = "resume" }, .{ .native = resumeCoroutine });
            try module.set(.{ .string = "wrap" }, .{ .native = wrap });
            try module.set(.{ .string = "yield" }, .{ .native = Core.coroutineYield });
            try env.registerModule("coroutine", module);
        }
    };
}
