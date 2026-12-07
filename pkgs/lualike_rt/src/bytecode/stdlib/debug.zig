//! Debug inspection for bytecode frames, closures and session-owned objects.
const std = @import("std");
const numbers = @import("../../shared/base_operations.zig");

pub fn Library(comptime Core: type) type {
    return struct {
        fn shortSource(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
            if (std.mem.startsWith(u8, name, "=")) return name[1..][0..@min(59, name.len - 1)];
            if (std.mem.startsWith(u8, name, "@")) {
                if (name.len <= 60) return name[1..];
                return std.fmt.allocPrint(allocator, "...{s}", .{name[name.len - 56 ..]});
            }
            const line_end = std.mem.indexOfScalar(u8, name, '\n') orelse name.len;
            return std.fmt.allocPrint(allocator, "[string \"{s}{s}\"]", .{ name[0..@min(line_end, 45)], if (line_end != name.len or line_end >= 45) "..." else "" });
        }

        fn getInfo(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len == 0) return error.InvalidDebugLevel;
            const options: []const u8 = if (args.len > 1 and args[1] == .string) args[1].string else "nSltfu";
            for (options) |option| switch (option) {
                'n', 'S', 'l', 't', 'f', 'L', 'u' => {},
                else => return error.UnsupportedDebugOptions,
            };
            const info = try ctx.debugInfo(args[0]);
            const value: Core.Constant = if (info) |details| blk: {
                const table = try ctx.environment.newTable();
                const function = details.target orelse if (args[0] == .integer and args[0].integer == 0) Core.Constant{ .native = getInfo } else Core.Constant.nil;
                const proto = if (function == .function) function.function.prototype else null;
                if (std.mem.indexOfScalar(u8, options, 'f') != null)
                    try table.set(.{ .string = "func" }, function);
                if (std.mem.indexOfScalar(u8, options, 'L') != null and proto != null) {
                    const active = try ctx.environment.newTable();
                    for (proto.?.lines, 0..) |line, pc| {
                        if (pc == 0 and proto.?.flags & 3 != 0 and @as(u7, @truncate(proto.?.code[pc])) == @intFromEnum(Core.Opcode.vararg_prep)) continue;
                        try active.set(.{ .integer = line }, .{ .boolean = true });
                    }
                    try table.set(.{ .string = "activelines" }, .{ .table = active });
                }
                if (std.mem.indexOfScalar(u8, options, 'u') != null) {
                    try table.set(.{ .string = "nups" }, .{ .integer = if (proto) |p| @intCast(p.upvalue_count) else 0 });
                    try table.set(.{ .string = "nparams" }, .{ .integer = if (proto) |p| @intCast(p.parameter_count) else 0 });
                    try table.set(.{ .string = "isvararg" }, .{ .boolean = if (proto) |p| p.flags & 3 != 0 else true });
                }
                if (std.mem.indexOfScalar(u8, options, 'S') != null) {
                    const source = if (proto) |p| p.source_name orelse "=?" else "=[C]";
                    try table.set(.{ .string = "source" }, .{ .string = source });
                    try table.set(.{ .string = "short_src" }, .{ .string = try shortSource(ctx.allocator, source) });
                    try table.set(.{ .string = "what" }, .{ .string = details.what });
                    try table.set(.{ .string = "linedefined" }, .{ .integer = details.linedefined });
                    try table.set(.{ .string = "lastlinedefined" }, .{ .integer = details.lastlinedefined });
                }
                if (std.mem.indexOfScalar(u8, options, 't') != null) {
                    try table.set(.{ .string = "istailcall" }, .{ .boolean = details.tail_called });
                    try table.set(.{ .string = "extraargs" }, .{ .integer = @intCast(details.extra_args) });
                }
                if (std.mem.indexOfScalar(u8, options, 'l') != null)
                    try table.set(.{ .string = "currentline" }, .{ .integer = details.currentline });
                if (std.mem.indexOfScalar(u8, options, 'n') != null) {
                    try table.set(.{ .string = "namewhat" }, .{ .string = "" });
                    const name: ?Core.CallName = switch (args[0]) {
                        .integer => |level| ctx.callName(level) catch null,
                        .number => |level| ctx.callName(numbers.integerFromFloat(level) catch 0) catch null,
                        else => null,
                    };
                    if (name) |resolved| {
                        if (resolved.name) |text| try table.set(.{ .string = "name" }, .{ .string = text });
                        try table.set(.{ .string = "namewhat" }, .{ .string = resolved.what });
                    }
                }
                break :blk .{ .table = table };
            } else .nil;
            try ctx.output.append(ctx.environment.heap(), value);
            return ctx.output.items;
        }

        fn setupValue(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len < 3 or args[0] != .function) return error.LuaFunctionExpected;
            const closure = args[0].function;
            const index = try upvalueIndex(closure, args[1]);
            try closure.upvalues[index].set(ctx.environment, args[2]);
            const name: Core.Constant = if (index < closure.prototype.upvalue_names.len)
                if (closure.prototype.upvalue_names[index]) |text| .{ .string = text } else .nil
            else
                .nil;
            try ctx.output.append(ctx.environment.heap(), name);
            return ctx.output.items;
        }

        fn luaClosure(value: Core.Constant) !*Core.Closure {
            return if (value == .function) value.function else error.LuaFunctionExpected;
        }

        fn integer(value: Core.Constant) !i64 {
            return switch (value) {
                .integer => |n| n,
                .number => |n| try numbers.integerFromFloat(n),
                .string => |s| try numbers.integerFromString(s),
                else => return error.InvalidUpvalueIndex,
            };
        }

        fn upvalueIndex(closure: *Core.Closure, value: Core.Constant) !usize {
            const raw = try integer(value);
            if (raw < 1 or raw > closure.upvalues.len) return error.InvalidUpvalueIndex;
            return @intCast(raw - 1);
        }

        fn upvalueId(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len < 2) return error.InvalidUpvalueIdArguments;
            if (args[0] != .native and args[0] != .function) return error.LuaFunctionExpected;
            const raw = try integer(args[1]);
            if (args[0] == .native) {
                try ctx.output.append(ctx.environment.heap(), .nil);
                return ctx.output.items;
            }
            const closure = args[0].function;
            const result: Core.Constant = if (raw < 1 or raw > closure.upvalues.len)
                .nil
            else
                .{ .light_userdata = @intFromPtr(closure.upvalues[@intCast(raw - 1)]) };
            try ctx.output.append(ctx.environment.heap(), result);
            return ctx.output.items;
        }

        fn upvalueJoin(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len < 4) return error.InvalidUpvalueJoinArguments;
            const destination = try luaClosure(args[0]);
            const source = try luaClosure(args[2]);
            const destination_index = try upvalueIndex(destination, args[1]);
            const source_index = try upvalueIndex(source, args[3]);
            destination.upvalues[destination_index] = source.upvalues[source_index];
            _ = ctx;
            return &.{};
        }

        fn setHook(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            var target = ctx.environment.current_thread orelse try ctx.environment.mainThread();
            var index: usize = 0;
            if (args.len > 0 and args[0] == .thread) {
                target = args[0].thread;
                index = 1;
            }
            const hook: ?Core.Constant = if (args.len > index and args[index] != .nil) args[index] else null;
            var mask: u8 = 0;
            var count: usize = 0;
            if (hook != null) {
                if (args.len > index + 1 and args[index + 1] == .string) {
                    for (args[index + 1].string) |flag| switch (flag) {
                        'c' => mask |= 1,
                        'r' => mask |= 2,
                        'l' => mask |= 4,
                        else => {},
                    };
                }
                if (args.len > index + 2) count = switch (args[index + 2]) {
                    .integer => |n| @intCast(@max(0, n)),
                    .number => |n| @intCast(@max(0, numbers.integerFromFloat(n) catch 0)),
                    else => 0,
                };
            }
            target.hook = if (hook) |value| try ctx.environment.ownValue(value) else null;
            target.hook_mask = mask;
            target.hook_count = count;
            target.hook_countdown = count;
            return &.{};
        }

        fn setMetatable(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len < 2 or (args[1] != .table and args[1] != .nil))
                return error.InvalidDebugSetMetatableArguments;
            const metatable: ?*Core.Table = if (args[1] == .table) args[1].table else null;
            if (metatable) |table| {
                if (table.get(.{ .string = "__gc" }) != .nil)
                    return error.UnsupportedFinalizers;
            }
            switch (args[0]) {
                .table => |table| table.metatable = metatable,
                .userdata => |value| value.metatable = metatable,
                .string => ctx.environment.string_metatable = metatable,
                .integer, .number => ctx.environment.number_metatable = metatable,
                .boolean => ctx.environment.boolean_metatable = metatable,
                .nil => ctx.environment.nil_metatable = metatable,
                .function, .native => ctx.environment.function_metatable = metatable,
                .light_userdata => ctx.environment.light_userdata_metatable = metatable,
                .thread => ctx.environment.thread_metatable = metatable,
            }
            try ctx.output.append(ctx.environment.heap(), args[0]);
            return ctx.output.items;
        }

        fn traceback(ctx: *Context, all: []const Value) anyerror![]const Value {
            const thread = if (all.len != 0 and all[0] == .thread) all[0].thread else null;
            const args = all[@intFromBool(thread != null)..];
            const message: Value = if (args.len > 0) args[0] else .nil;
            if (message != .nil and message != .string) return one(ctx, message);
            const level = if (args.len > 1 and args[1] != .nil) try integer(args[1]) else @as(i64, @intFromBool(thread == null));
            var out = std.Io.Writer.Allocating.init(ctx.allocator);
            if (message == .string and message.string.len != 0) try out.writer.print("{s}\n", .{message.string});
            try out.writer.writeAll("stack traceback:");
            const current = ctx.environment.current_thread orelse try ctx.environment.mainThread();
            const other = thread != null and thread.? != current;
            const stack = if (other) blk: {
                const state = thread.?.state orelse return one(ctx, .{ .string = out.written() });
                break :blk state.stack.items;
            } else (ctx.execution orelse return error.DebugRequiresVm).stack.items;
            if (level <= 0) {
                if (!other) try out.writer.writeAll("\n\t[C]: in function 'traceback'") else if (thread.?.status == .suspended)
                    try out.writer.writeAll("\n\t[C]: in function 'yield'");
            }
            const first: usize = @intCast(@max(1, level));
            var depth = first;
            while (depth <= stack.len) : (depth += 1) {
                if (depth - first == 10 and stack.len - depth + 1 > 11) {
                    const skip = stack.len - depth + 1 - 11;
                    try out.writer.print("\n\t...\t(skipping {d} levels)", .{skip});
                    depth += skip;
                }
                const frame = stack[stack.len - depth];
                if (frame.native_frame) {
                    try out.writer.writeAll("\n\t[C]: in ?");
                    continue;
                }
                const proto = frame.function.prototype;
                const raw = proto.source_name orelse "?";
                const source = if (std.mem.startsWith(u8, raw, "@")) std.fs.path.basename(raw[1..]) else if (std.mem.startsWith(u8, raw, "=")) raw[1..] else raw;
                const pc = if (!other and depth == 1 and ctx.call_site != null) ctx.call_site.?.pc else frame.pc -| 1;
                try out.writer.print("\n\t{s}", .{source});
                if (pc < proto.lines.len) try out.writer.print(":{d}", .{proto.lines[pc]});
                const name = if (!other) ctx.callName(@intCast(depth)) catch null else null;
                if (name != null and name.?.name != null) {
                    try out.writer.print(": in function '{s}'", .{name.?.name.?});
                } else if (proto.line_defined == 0) {
                    try out.writer.writeAll(": in main chunk");
                } else try out.writer.print(": in function <{s}:{d}>", .{ source, proto.line_defined });
            }
            return one(ctx, .{ .string = out.written() });
        }

        const Value = Core.Constant;
        const Context = Core.NativeContext;
        fn one(ctx: *Context, value: Value) ![]const Value {
            try ctx.output.append(ctx.environment.heap(), value);
            return ctx.output.items;
        }

        fn getupvalue(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len < 2 or (args[0] != .function and args[0] != .native)) return error.LuaFunctionExpected;
            const n = try integer(args[1]);
            if (args[0] == .native) return &.{};
            const closure = args[0].function;
            if (n < 1 or n > closure.upvalues.len) return &.{};
            const i: usize = @intCast(n - 1);
            const names = closure.prototype.upvalue_names;
            try ctx.output.appendSlice(ctx.environment.heap(), &.{
                .{ .string = if (i < names.len) names[i] orelse "(no name)" else "(no name)" },
                try closure.upvalues[i].get(),
            });
            return ctx.output.items;
        }

        fn gethook(ctx: *Context, args: []const Value) anyerror![]const Value {
            const thread = if (args.len > 0 and args[0] == .thread) args[0].thread else ctx.environment.current_thread orelse try ctx.environment.mainThread();
            const hook = thread.hook orelse {
                try ctx.output.appendSlice(ctx.environment.heap(), &.{ .nil, .nil, .{ .integer = 0 } });
                return ctx.output.items;
            };
            const masks = [_][]const u8{ "", "c", "r", "cr", "l", "cl", "rl", "crl" };
            try ctx.output.appendSlice(ctx.environment.heap(), &.{ hook, .{ .string = masks[thread.hook_mask & 7] }, .{ .integer = @intCast(thread.hook_count) } });
            return ctx.output.items;
        }

        fn getregistry(ctx: *Context, _: []const Value) anyerror![]const Value {
            const env = ctx.environment;
            if (env.registry == null) {
                const registry = try env.newTable();
                try registry.set(.{ .integer = 1 }, .{ .thread = try env.mainThread() });
                try registry.set(.{ .integer = 2 }, .{ .table = try env.globalTable() });
                try registry.set(.{ .string = "_LOADED" }, .{ .table = try env.loadedModules() });
                try registry.set(.{ .string = "_PRELOAD" }, .{ .table = try env.preloadModules() });
                env.registry = registry;
            }
            return one(ctx, .{ .table = env.registry.? });
        }

        fn getmetatable(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0) return error.ValueExpected;
            return one(ctx, if (Core.rawMetatable(ctx.environment, args[0])) |mt| .{ .table = mt } else .nil);
        }

        // File handles (the VM's only full userdata) have zero uservalue slots.
        fn getuservalue(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0) return error.ValueExpected;
            if (args.len > 1 and args[1] != .nil) _ = try integer(args[1]);
            return one(ctx, .nil);
        }
        fn setuservalue(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len < 2 or args[0] != .userdata) return error.UserdataExpected;
            if (args.len > 2 and args[2] != .nil) _ = try integer(args[2]);
            return one(ctx, .nil);
        }

        fn local(ctx: *Context, all: []const Value, setting: bool) anyerror![]const Value {
            const explicit = all.len > 0 and all[0] == .thread;
            const args = all[@intFromBool(explicit)..];
            if (args.len < @as(usize, if (setting) 3 else 2)) return error.InvalidLocalArguments;
            const n = try integer(args[1]);
            if (args[0] == .function or args[0] == .native) {
                if (setting) return error.InvalidDebugLevel;
                if (args[0] == .function and n > 0) {
                    var index: i64 = 0;
                    for (args[0].function.prototype.local_variables) |v| {
                        if (v.start_pc != 0 or v.end_pc == 0) continue;
                        index += 1;
                        if (index == n) return one(ctx, .{ .string = v.name });
                    }
                }
                return one(ctx, .nil);
            }
            const level = try integer(args[0]);
            const current = ctx.environment.current_thread orelse try ctx.environment.mainThread();
            const execution = ctx.execution orelse return error.DebugRequiresVm;
            const other = explicit and all[0].thread != current;
            const stack = if (other) (all[0].thread.state orelse return error.InvalidDebugLevel).stack.items else execution.stack.items;
            const depth = if (other) level +| 1 else level;
            if (depth < 0 or depth > stack.len) return error.InvalidDebugLevel;
            if (depth == 0) return one(ctx, .nil);
            const frame = stack[stack.len - @as(usize, @intCast(depth))];
            if (n < 0) {
                const i = @abs(n) - 1;
                if (i >= frame.varargs.items.len) return one(ctx, .nil);
                if (setting) frame.varargs.items[i] = try ctx.environment.ownValue(args[2]);
                _ = try one(ctx, .{ .string = "(vararg)" });
                return if (setting) ctx.output.items else one(ctx, frame.varargs.items[i]);
            }
            const pc = if (!other and depth == 1 and ctx.call_site != null) ctx.call_site.?.pc else frame.pc -| 1;
            var index: usize = 0;
            for (frame.function.prototype.local_variables) |v| {
                if (pc < v.start_pc or pc >= v.end_pc) continue;
                const reg = v.register orelse index;
                index += 1;
                if (index != n or reg >= frame.registers.items.len) continue;
                if (setting) frame.registers.items[reg] = try ctx.environment.ownValue(args[2]);
                _ = try one(ctx, .{ .string = v.name });
                return if (setting) ctx.output.items else one(ctx, frame.registers.items[reg] orelse .nil);
            }
            return one(ctx, .nil);
        }
        fn getlocal(ctx: *Context, args: []const Value) anyerror![]const Value {
            return local(ctx, args, false);
        }
        fn setlocal(ctx: *Context, args: []const Value) anyerror![]const Value {
            return local(ctx, args, true);
        }
        fn memtrace(ctx: *Context, args: []const Value) anyerror![]const Value {
            const heap = &ctx.environment.tracked;
            if (args.len == 0) return one(ctx, .{ .boolean = heap.tracing });
            heap.tracing = args[0] == .boolean and args[0].boolean;
            return &.{};
        }
        fn memtree(ctx: *Context, _: []const Value) anyerror![]const Value {
            var buf: [128]u8 = undefined;
            try ctx.environment.writeOutput(try std.fmt.bufPrint(&buf, "VM heap: {d} live bytes\n", .{ctx.environment.tracked.bytes}));
            var sites = ctx.environment.tracked.trace.iterator();
            while (sites.next()) |site| try ctx.environment.writeOutput(try std.fmt.bufPrint(&buf, "  0x{x}: {d} allocated bytes\n", .{ site.key_ptr.*, site.value_ptr.* }));
            return &.{};
        }

        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            try table.set(.{ .string = "debug" }, .{ .native = @import("io.zig").Library(Core).debugConsole });
            inline for (.{ "getlocal", "setlocal", "getupvalue", "getmetatable", "gethook", "getregistry", "getuservalue", "setuservalue", "memtrace", "memtree" }) |name|
                try table.set(.{ .string = name }, .{ .native = @field(@This(), name) });
            try table.set(.{ .string = "getinfo" }, .{ .native = getInfo });
            try table.set(.{ .string = "traceback" }, .{ .native = traceback });
            try table.set(.{ .string = "upvalueid" }, .{ .native = upvalueId });
            try table.set(.{ .string = "upvaluejoin" }, .{ .native = upvalueJoin });
            try table.set(.{ .string = "setmetatable" }, .{ .native = setMetatable });
            try table.set(.{ .string = "sethook" }, .{ .native = setHook });
            try table.set(.{ .string = "setupvalue" }, .{ .native = setupValue });
            try env.registerModule("debug", table);
        }
    };
}
