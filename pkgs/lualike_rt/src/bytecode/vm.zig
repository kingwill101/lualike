//! Native Lua 5.5 bytecode execution.
const std = @import("std");
const opcodes = @import("opcodes.zig");
const field = opcodes.field;
const jumpTarget = opcodes.jumpTarget;
pub const Opcode = opcodes.Opcode;
pub const parse = @import("reader.zig").parse;
pub const deinit = @import("reader.zig").deinit;
const validateTree = @import("validation.zig").validateTree;
pub const resolveCallName = @import("call_names.zig").resolveCallName;
const registerName = @import("call_names.zig").registerName;
const scalar = @import("scalar.zig");
pub const numericOrder = scalar.numericOrder;
pub const truthy = scalar.truthy;
pub const valueText = scalar.valueText;

pub const max_chunk_bytes: usize = 16 * 1024 * 1024;
pub const max_values = @import("limits.zig").max_values;
/// Lua frames live on the heap; this is independent of host callback nesting.
pub const max_call_frames: usize = 1024;
/// Mirrors Lua's LUAI_MAXCCALLS: each nested coroutine resume consumes host
/// stack, so the chain must be bounded with a catchable error.
pub const max_resume_depth: usize = 200;
pub const Constant = union(enum) {
    nil,
    boolean: bool,
    integer: i64,
    number: f64,
    string: []const u8,
    table: *Table,
    function: *Closure,
    userdata: *Userdata,
    thread: *Thread,
    native: NativeFunction,
    /// Opaque, non-owning identity for a VM object such as an upvalue cell.
    light_userdata: usize,
};
pub const Userdata = @import("userdata.zig").FileUserdata(Table);

/// A Lua execution identity with owned frames, scratch, and a suspended call site.
pub const Thread = struct {
    pub const Status = enum { suspended, running, normal, closing, dead };
    status: Status = .suspended,
    is_main: bool = false,
    entry: Constant = .nil,
    state: ?*ExecutionState = null,
    resumer: ?*Thread = null,
    hook_mask: u8 = 0,
    hook_count: usize = 0,
    hook_countdown: usize = 0,
    in_hook: bool = false,
    pending: ?struct {
        site: Execution.CallSite,
        prefixes: usize,
        handlers: [128]?Constant = [_]?Constant{null} ** 128,
    } = null,
    last_error: ?Constant = null,
    failed_native_name: ?[]const u8 = null,

    pub fn deinit(self: *Thread, environment: *Environment) void {
        if (self.state) |state| {
            state.deinit(environment.heap(), environment);
            environment.heap().destroy(state);
            self.state = null;
        }
    }

    pub fn trace(self: *Thread, collector: anytype) anyerror!void {
        try collector.value(self.entry);
        if (self.last_error) |error_value| try collector.value(error_value);
        if (self.resumer) |parent| try collector.value(.{ .thread = parent });
        if (self.pending) |pending| {
            for (pending.handlers[0..pending.prefixes]) |handler| if (handler) |value| try collector.value(value);
        }
        if (self.state) |state| {
            for (state.stack.items) |frame| {
                try collector.value(.{ .function = @constCast(frame.function) });
                if (frame.unwind_reason) |reason| try collector.value(reason);
                for (frame.registers.items) |slot| if (slot) |value| try collector.value(value);
                for (frame.varargs.items) |value| try collector.value(value);
                for (frame.protected_handlers.items[0..frame.protected_prefixes]) |handler| if (handler) |value| try collector.value(value);
                for (frame.captures.items) |slot| if (slot) |cell| try collector.cell(cell);
            }
            for (state.transfer.items) |value| try collector.value(value);
            for (state.native_output.items) |value| try collector.value(value);
            for (state.protected_output.items) |value| try collector.value(value);
        }
    }
};
pub const CoroutineClosed = error{CoroutineClosed};

/// Synchronous typed native calls. Results may borrow arguments, static storage,
/// context.output, or context.allocator, never the native function's stack.
pub const NativeFunction = *const fn (*NativeContext, []const Constant) anyerror![]const Constant;
pub const CallName = struct { name: ?[]const u8 = null, what: []const u8 = "" };
pub const DebugInfo = struct {
    target: ?Constant = null,
    what: []const u8 = "",
    name: ?[]const u8 = null,
    namewhat: []const u8 = "",
    currentline: i64 = -1,
    linedefined: i64 = -1,
    lastlinedefined: i64 = -1,
    tail_called: bool = false,
    extra_args: usize = 0,
};
/// LIFO roots for values held by a native operation across Lua callbacks.
pub const NativeRoots = struct {
    execution: *Execution,
    start: usize,
    count: usize,

    pub fn set(self: NativeRoots, index: usize, value: Constant) void {
        std.debug.assert(index < self.count);
        self.execution.native_roots.items[self.start + index] = value;
    }
    pub fn deinit(self: NativeRoots) void {
        std.debug.assert(self.execution.native_roots.items.len == self.start + self.count);
        self.execution.native_roots.shrinkRetainingCapacity(self.start);
    }
};
pub const NativeContext = struct {
    environment: *Environment,
    allocator: std.mem.Allocator,
    output: *std.ArrayList(Constant),
    execution: ?*Execution = null,
    protected_handlers: []const ?Constant = &.{},
    call_site: ?struct { pc: usize, base: usize, protected: bool } = null,

    pub fn isYieldable(self: *NativeContext) bool {
        const thread = self.environment.current_thread orelse return false;
        if (thread.is_main or thread.state == null) return false;
        const execution = self.execution orelse return false;
        return execution.stack == &thread.state.?.stack;
    }

    pub fn closeThread(self: *NativeContext, thread: *Thread) anyerror!bool {
        if (thread.status == .closing) {
            try self.environment.setError(.{ .string = "cannot close a closing coroutine" });
            return false;
        }
        if (thread.status == .normal or thread.is_main or thread.status == .running) {
            try self.environment.setError(.{ .string = if (thread.status == .normal)
                "cannot close a normal coroutine"
            else if (thread.is_main)
                "cannot close running main coroutine"
            else
                "cannot close a non-suspended coroutine" });
            return error.LuaError;
        }
        if (thread.status == .dead and thread.state == null) {
            if (thread.last_error) |reason| {
                try self.environment.setError(reason);
                thread.last_error = null;
                return false;
            }
            return true;
        }
        const state = thread.state orelse {
            thread.status = .dead;
            return true;
        };
        // Mark it non-suspended before invoking closers. A closer may call
        // coroutine.close on its own thread; Lua reports that as non-closeable
        // rather than recursively unwinding the same frame list.
        thread.status = .closing;
        var execution: Execution = .{
            .allocator = state.scratch_arena.allocator(),
            .environment = self.environment,
            .env = self.environment,
            .stack = &state.stack,
            .pool = &state.pool,
            .transfer = &state.transfer,
            .native_output = &state.native_output,
            .protected_output = &state.protected_output,
            .parent = self.execution,
            .resume_depth = (self.execution orelse return error.CallbackRequiresVm).resume_depth,
            .thread_state_owner = thread,
            .native_depth = (self.execution orelse return error.CallbackRequiresVm).native_depth + 1,
            .scratch_heap = &state.scratch_heap,
        };
        defer execution.native_roots.deinit(self.environment.heap());
        var failure: ?anyerror = if (thread.last_error != null) error.LuaError else null;
        if (thread.last_error) |reason| try self.environment.setError(reason);
        var index = state.stack.items.len;
        while (index != 0) {
            index -= 1;
            execution.closeFrame(state.stack.items[index], 0, failure) catch |err| {
                failure = err;
            };
        }
        state.deinit(self.environment.heap(), self.environment);
        self.environment.heap().destroy(state);
        thread.state = null;
        thread.last_error = null;
        thread.failed_native_name = null;
        thread.entry = .nil;
        thread.pending = null;
        thread.status = .dead;
        if (failure) |err| {
            if (self.environment.last_error == null) try self.environment.setError(.{ .string = @errorName(err) });
            return false;
        }
        return true;
    }

    pub fn closeCurrent(self: *NativeContext) anyerror!void {
        const thread = self.environment.current_thread orelse return error.CallbackRequiresVm;
        if (thread.is_main) {
            try self.environment.setError(.{ .string = "cannot close running main coroutine" });
            return error.LuaError;
        }
        thread.status = .closing;
        return error.CoroutineClosed;
    }

    pub fn resumeThread(self: *NativeContext, thread: *Thread, args: []const Constant) anyerror!void {
        const caller = self.execution orelse return error.CallbackRequiresVm;
        if (thread.status != .suspended or thread.is_main) {
            try self.environment.setError(.{ .string = if (thread.status == .dead)
                "cannot resume dead coroutine"
            else
                "cannot resume non-suspended coroutine" });
            return error.LuaError;
        }
        if (caller.resume_depth >= max_resume_depth) {
            try self.environment.setError(.{ .string = "C stack overflow" });
            return error.LuaError;
        }
        const env = self.environment;
        const previous = env.current_thread orelse try env.mainThread();
        thread.status = .running;
        thread.resumer = previous;
        previous.status = .normal;
        env.current_thread = thread;
        var suspended = false;
        var failed = false;
        defer {
            env.current_thread = previous;
            previous.status = .running;
            thread.resumer = null;
            thread.status = if (suspended) .suspended else .dead;
            if (!suspended) {
                thread.entry = .nil;
                thread.pending = null;
                if (!failed) thread.deinit(env);
            }
        }
        errdefer |err| {
            failed = err == error.LuaError and thread.state != null;
            thread.last_error = env.ownValue(if (err == error.LuaError) env.last_error orelse .nil else .{ .string = runtimeErrorMessage(err) }) catch null;
        }
        const fresh = thread.state == null;
        const state = thread.state orelse blk: {
            const created = try env.heap().create(ExecutionState);
            created.* = .{ .scratch_heap = .{ .backing = env.allocator } };
            created.scratch_arena = std.heap.ArenaAllocator.init(created.scratch_heap.allocator());
            thread.state = created;
            break :blk created;
        };
        const Bootstrap = struct {
            const code = [_]u32{
                opcodes.vararg_prep,
                opcodes.get_upvalue,
                opcodes.vararg | (1 << 7),
                opcodes.call,
                opcodes.@"return",
            };
            const descriptors = [_]UpvalueDescriptor{.{ .in_stack = false, .index = 0, .kind = 0 }};
            const prototype: Prototype = .{
                .code = @constCast(&code),
                .constants = &.{},
                .max_stack = 2,
                .parameter_count = 0,
                .flags = 1,
                .upvalue_count = 1,
                .child_count = 0,
                .upvalues = @constCast(&descriptors),
            };
        };
        if (fresh) {
            const bootstrap = try env.newFunction(&Bootstrap.prototype);
            const cell = try env.newCell();
            cell.closed = thread.entry;
            bootstrap.upvalues[0] = cell;
            try pushFrame(env.heap(), &state.stack, &state.pool, bootstrap, args, 0, null);
            state.stack.items[0].owner = thread;
            // The bootstrap trampoline is VM scaffolding, not user code.
            state.stack.items[0].hook_suppressed = true;
            state.stack.items[0].native_frame = true;
        }
        var execution: Execution = .{
            .allocator = state.scratch_arena.allocator(),
            .environment = env,
            .env = env,
            .stack = &state.stack,
            .pool = &state.pool,
            .transfer = &state.transfer,
            .native_output = &state.native_output,
            .protected_output = &state.protected_output,
            .shared_steps = caller.shared_steps orelse &caller.steps,
            // A coroutine resume is a VM state transition, not another
            // synchronous native callback. Nested filters may legitimately
            // create hundreds of coroutine wrappers.
            .resume_depth = caller.resume_depth + 1,
            .thread_state_owner = thread,
            .native_depth = caller.native_depth,
            .parent = caller,
            .scratch_heap = &state.scratch_heap,
            .string_budget = state.string_budget,
            .literal_strings = state.literal_strings,
        };
        defer execution.native_roots.deinit(env.heap());
        defer {
            state.string_budget = execution.string_budget;
            state.literal_strings = execution.literal_strings;
        }
        var completed = false;
        var closed = false;
        if (thread.pending) |pending| {
            thread.pending = null;
            const completion = execution.deliver(pending.site, pending.prefixes, args, pending.handlers[0..pending.prefixes]) catch |err|
                (execution.callFailure(pending.site, pending.handlers[0..pending.prefixes], err) catch |unhandled|
                    try execution.recover(unhandled));
            try execution.fireHook("return", null);
            completed = completion == .root;
        }
        while (!completed) {
            _ = execution.run() catch |err| {
                if (err == error.CoroutineYield) {
                    suspended = true;
                    break;
                }
                if (err == error.CoroutineClosed) {
                    closed = true;
                    break;
                }
                const recovery = execution.recover(err) catch |failure| {
                    if (failure == error.CoroutineYield) {
                        suspended = true;
                        break;
                    }
                    return @as(anyerror!void, failure);
                };
                switch (recovery) {
                    .resumed => continue,
                    .root => break,
                }
            };
            break;
        }
        if (closed) {
            var closed_error: ?anyerror = null;
            var close_index = state.stack.items.len;
            while (close_index != 0) {
                close_index -= 1;
                execution.closeFrame(state.stack.items[close_index], 0, null) catch |err| {
                    closed_error = err;
                };
            }
            if (closed_error) |err| return @as(anyerror!void, err);
        }
        if (!closed) for (state.transfer.items) |value|
            try self.output.append(env.heap(), try env.ownValue(value));
    }

    pub fn errorLocation(self: *NativeContext, level: i64) !?[]const u8 {
        const execution = self.execution orelse return null;
        const site = self.call_site orelse return null;
        var remaining = level;
        if (site.protected) remaining -= 1;
        var pc = site.pc;
        var index = execution.stack.items.len;
        while (remaining > 0 and index != 0) {
            index -= 1;
            const frame = execution.stack.items[index];
            if (remaining == 1) {
                const proto = frame.function.prototype;
                if (frame.native_frame or proto.source_name == null or pc >= proto.lines.len) return null;
                const label = try @import("../frontend/parser.zig").shortSource(self.allocator, proto.source_name.?);
                return try std.fmt.allocPrint(self.allocator, "{s}:{d}: ", .{ label, proto.lines[pc] });
            }
            remaining -= @intCast(1 + frame.protected_prefixes);
            pc = frame.call_pc orelse return null;
        }
        return null;
    }

    pub fn argumentTypeError(self: *NativeContext, function_name: []const u8, args: []const Constant, index: usize, expected: []const u8) anyerror {
        const got = if (index < args.len) diagnosticType(self.environment, args[index]) else "no value";
        const reason = std.fmt.allocPrint(self.allocator, "{s} expected, got {s}", .{ expected, got }) catch |err| return err;
        return self.argumentError(function_name, index, reason);
    }

    pub fn argumentError(self: *NativeContext, fallback_name: []const u8, index: usize, reason: []const u8) anyerror {
        const info = (self.callName(0) catch null) orelse CallName{};
        const name = info.name orelse fallback_name;
        const method = std.mem.eql(u8, info.what, "method");
        const message = if (method and index == 0)
            std.fmt.allocPrint(self.allocator, "calling '{s}' on bad self ({s})", .{ name, reason }) catch |err| return err
        else
            std.fmt.allocPrint(self.allocator, "bad argument #{d} to '{s}' ({s})", .{ index + @intFromBool(!method), name, reason }) catch |err| return err;
        self.environment.setError(.{ .string = message }) catch |err| return err;
        return error.LuaError;
    }

    /// Resolve Lua call sites. A Lua function called by C has no Lua name;
    /// traversing unrepresented native/protected frames is unsupported.
    pub fn callName(self: *NativeContext, level: i64) !?CallName {
        if (level < 0) return null;
        const execution = self.execution orelse return error.DebugRequiresVm;

        const site = self.call_site orelse return error.DebugRequiresVm;
        if (site.protected) return error.UnsupportedDebugProtectedFrames;
        if (level == 0) {
            const stack = execution.stack.items;
            return resolveCallName(stack[stack.len - 1].function.prototype.*, site.pc, site.base);
        }
        const location = self.debugLevel(@intCast(level)) orelse return null;
        if (location.native) |native| {
            if (native.native == protectedCall or native.native == protectedCallWithHandler) {
                const frame = location.execution.stack.items[location.index];
                if (location.index > 0 and frame.call_pc != null)
                    return resolveCallName(location.execution.stack.items[location.index - 1].function.prototype.*, frame.call_pc.?, frame.return_base);
            }
            if (location.execution.hook_native_target != null) {
                const frames = location.execution.stack.items;
                const frame = frames[frames.len - 1];
                const proto = frame.function.prototype.*;
                if (frame.pc < proto.code.len)
                    return resolveCallName(proto, frame.pc, field(proto.code[frame.pc], 7, 8));
            }
            return null;
        }
        const stack = location.execution.stack.items;
        const index = location.index;
        for (stack[index + 1 ..]) |frame| {
            if (frame.protected_prefixes != 0) return error.UnsupportedDebugProtectedFrames;
        }
        const frame = stack[index];
        if (index == 1 and location.execution.has_callback_dispatch and location.execution.parent.?.dispatching_finalizer and !frame.tail_called) return .{ .name = "__gc", .what = "metamethod" };
        if (index == 1 and location.execution.has_callback_dispatch and location.execution.parent.?.dispatching_close and !frame.tail_called) return .{ .name = "close", .what = "metamethod" };
        if (frame.metamethod_name) |name| return .{ .name = name, .what = "metamethod" };
        if (index == 1 and location.execution.has_callback_dispatch and location.execution.parent.?.dispatching_hook and !frame.tail_called)
            return .{ .name = "?", .what = "hook" };
        if (index == 0 or frame.call_pc == null or frame.protected_prefixes != 0) return CallName{};
        return resolveCallName(stack[index - 1].function.prototype.*, frame.call_pc.?, frame.return_base);
    }

    pub fn debugLevel(self: *NativeContext, depth: usize) ?struct { execution: *Execution, index: usize, native: ?Constant = null } {
        var level = depth;
        if (level == 0) return null;
        var current = self.execution orelse return null;
        while (current.has_callback_dispatch) {
            // Nested callbacks enter via one synthetic dispatch frame.
            const visible = current.stack.items.len - 1;
            if (level <= visible) break;
            level -= visible;
            const parent = current.parent.?;
            if (parent.unwinding_to) |index| {
                const frame = parent.stack.items[index];
                if (level <= frame.protected_prefixes) {
                    const handler = frame.protected_handlers.items[frame.protected_prefixes - level];
                    return .{ .execution = parent, .index = index, .native = .{ .native = if (handler == null) protectedCall else protectedCallWithHandler } };
                }
                level -= frame.protected_prefixes;
                level += parent.stack.items.len - index;
            }
            if (parent.hook_native_target) |native| {
                if (level == 1) return .{ .execution = parent, .index = 0, .native = native };
                level -= 1;
            }
            current = parent;
        }
        const frames = current.stack.items;
        var index = frames.len;
        while (index != 0) {
            index -= 1;
            if (frames[index].unwind_reason != null) {
                // Error recovery already unwound the Lua body. Its closing
                // callback runs under the surviving pcall/xpcall boundary.
                while (index != 0 and frames[index].protected_prefixes == 0) index -= 1;
                const boundary = frames[index];
                if (level <= boundary.protected_prefixes) {
                    const handler = boundary.protected_handlers.items[boundary.protected_prefixes - level];
                    return .{ .execution = current, .index = index, .native = .{ .native = if (handler == null) protectedCall else protectedCallWithHandler } };
                }
                level -= boundary.protected_prefixes;
                continue;
            }
            if (level == 1) return .{ .execution = current, .index = index };
            level -= 1;
        }
        return null;
    }

    /// Debug introspection for a level or function value. Levels are 1-based
    /// from the current top frame, matching Lua's debug.getinfo.
    pub fn debugInfo(self: *NativeContext, target: Constant, thread: ?*Thread) anyerror!?DebugInfo {
        switch (target) {
            .function => |closure| return .{
                .target = target,
                .what = if (closure.prototype.line_defined == 0) "main" else "Lua",
                .linedefined = closure.prototype.line_defined,
                .lastlinedefined = closure.prototype.last_line_defined,
            },
            .native => return .{ .what = "C", .target = target },
            .integer, .number => {
                const raw: i64 = switch (target) {
                    .integer => |n| n,
                    .number => |n| @import("../shared/base_operations.zig").integerFromFloat(n) catch return error.InvalidDebugLevel,
                    else => unreachable,
                };
                if (raw < 0) return null;
                if (raw == 0) return .{ .what = "C", .name = "getinfo", .namewhat = "global" };
                const location = if (thread == null) self.debugLevel(@intCast(raw)) else null;
                if (location) |loc| if (loc.native) |native| return .{ .what = "C", .target = native };
                const stack = if (thread) |co| (co.state orelse return null).stack.items else (location orelse return null).execution.stack.items;
                if (thread != null and raw > stack.len) return null;
                const index = if (thread != null) stack.len - @as(usize, @intCast(raw)) else location.?.index;
                if (thread != null and stack[index].hook_suppressed) return null;
                const frame = stack[index];
                const proto = frame.function.prototype;
                if (frame.native_frame)
                    return .{ .what = "C", .name = "?", .namewhat = "C" };
                const line_pc = if (index == stack.len - 1) frame.pc else if (frame.pc != 0) frame.pc - 1 else 0;
                return .{
                    .what = if (proto.line_defined == 0) "main" else "Lua",
                    .target = .{ .function = @constCast(frame.function) },
                    .linedefined = proto.line_defined,
                    .lastlinedefined = proto.last_line_defined,
                    .tail_called = frame.tail_called,
                    .extra_args = frame.extra_args,
                    .currentline = if (line_pc < proto.lines.len) proto.lines[line_pc] else -1,
                };
            },
            else => return error.InvalidDebugLevel,
        }
    }

    /// Invoke a callback for a native operation that consumes one Lua result.
    pub fn callOne(self: *NativeContext, callee: Constant, args: []const Constant) anyerror!Constant {
        const execution = self.execution orelse return error.CallbackRequiresVm;
        return execution.invokeOne(callee, args);
    }
    pub fn callAll(self: *NativeContext, callee: Constant, args: []const Constant, output: *std.ArrayList(Constant)) anyerror!void {
        const execution = self.execution orelse return error.CallbackRequiresVm;
        _ = try execution.invoke(callee, args, output);
    }
    pub fn getIndex(self: *NativeContext, receiver: Constant, key: Constant) anyerror!Constant {
        const execution = self.execution orelse return error.CallbackRequiresVm;
        return self.environment.ownValue(try execution.getIndex(receiver, key));
    }
    pub fn setIndex(self: *NativeContext, receiver: Constant, key: Constant, value: Constant) anyerror!void {
        const execution = self.execution orelse return error.CallbackRequiresVm;
        try execution.setIndex(receiver, key, value);
    }
    pub fn length(self: *NativeContext, value: Constant) anyerror!Constant {
        const execution = self.execution orelse return error.CallbackRequiresVm;
        return execution.length(value);
    }
    pub fn lessThan(self: *NativeContext, left: Constant, right: Constant) anyerror!bool {
        const execution = self.execution orelse return error.CallbackRequiresVm;
        return execution.compare(opcodes.lt, left, right);
    }
    pub fn equal(self: *NativeContext, left: Constant, right: Constant) anyerror!bool {
        const execution = self.execution orelse return error.CallbackRequiresVm;
        return execution.compare(opcodes.eq, left, right);
    }
    pub fn charge(self: *NativeContext, count: usize) !void {
        const execution = self.execution orelse return error.CallbackRequiresVm;
        const steps = execution.shared_steps orelse &execution.steps;
        if (count > 10_000_000 -| steps.*) return error.InstructionLimitExceeded;
        steps.* += count;
    }
    pub fn root(self: *NativeContext, values: []const Constant) !NativeRoots {
        const execution = self.execution orelse return error.CallbackRequiresVm;
        const start = execution.native_roots.items.len;
        if (values.len > max_values -| start) return error.ResultLimitExceeded;
        try execution.native_roots.appendSlice(self.environment.heap(), values);
        return .{ .execution = execution, .start = start, .count = values.len };
    }

    pub fn collect(self: *NativeContext) !void {
        const execution = self.execution orelse return error.CollectionRequiresVm;
        _ = try execution.collect(null);
    }

    pub fn collectStep(self: *NativeContext, bytes: usize) !bool {
        const execution = self.execution orelse return error.CollectionRequiresVm;
        return execution.collect(bytes);
    }

    pub fn toString(self: *NativeContext, value: Constant) !Constant {
        if (rawMetatable(self.environment, value)) |meta| {
            const method = meta.get(.{ .string = "__tostring" });
            if (method != .nil) {
                const result = try self.callOne(method, &.{value});
                if (result != .string) return error.InvalidToStringResult;
                return result;
            }
            const name = meta.get(.{ .string = "__name" });
            if (name == .string) {
                const address: ?usize = switch (value) {
                    .table => |p| @intFromPtr(p),
                    .function => |p| @intFromPtr(p),
                    .native => |p| @intFromPtr(p),
                    .userdata => |p| @intFromPtr(p),
                    .thread => |p| @intFromPtr(p),
                    .light_userdata => |p| p,
                    else => null,
                };
                if (address) |p| return .{ .string = try std.fmt.allocPrint(self.allocator, "{s}: 0x{x}", .{ name.string, p }) };
            }
        }
        if (value == .string) return value;
        var buffer: [64]u8 = undefined;
        return .{ .string = try self.allocator.dupe(u8, try valueText(&buffer, value)) };
    }
};

/// An interpreter-managed protected call, recognized by function identity (not
/// its global name). Aliases and calls through tables therefore work normally.
pub fn protectedCall(_: *NativeContext, _: []const Constant) anyerror![]const Constant {
    return error.ProtectedCallRequiresVm;
}
pub fn protectedCallWithHandler(_: *NativeContext, _: []const Constant) anyerror![]const Constant {
    // Dispatch compares native function pointers. Keep this body distinct
    // from protectedCall so optimized builds cannot fold the two together.
    return error.ProtectedCallWithHandlerRequiresVm;
}

pub fn coroutineYield(_: *NativeContext, _: []const Constant) anyerror![]const Constant {
    return error.YieldRequiresVm;
}

pub fn pairsCall(ctx: *NativeContext, args: []const Constant) anyerror![]const Constant {
    return @import("stdlib/base.zig").Library(@This()).pairsValues(ctx, args);
}

/// A stateful iterator uses an ordinary bytecode closure and one captured value.
pub fn statefulIterator(ctx: *NativeContext, comptime next: NativeFunction, state: Constant) !Constant {
    const Definition = struct {
        const code = [_]u32{
            opcodes.vararg_prep,
            opcodes.load_k,
            opcodes.get_upvalue | (1 << 7),
            opcodes.call | (2 << 16),
            opcodes.@"return",
        };
        const constants = [_]Constant{.{ .native = next }};
        const descriptors = [_]UpvalueDescriptor{.{ .in_stack = false, .index = 0, .kind = 0 }};
        const names = [_]?[]const u8{""};
        const prototype: Prototype = .{
            .code = @constCast(&code),
            .constants = @constCast(&constants),
            .max_stack = 2,
            .parameter_count = 0,
            .flags = 1,
            .upvalue_count = 1,
            .child_count = 0,
            .upvalues = @constCast(&descriptors),
            .upvalue_names = @constCast(&names),
        };
    };
    const closure = try ctx.environment.newFunction(&Definition.prototype);
    const cell = try ctx.environment.newCell();
    cell.closed = try ctx.environment.ownCapture(state);
    closure.upvalues[0] = cell;
    return .{ .function = closure };
}

pub const Table = @import("table.zig").Table(Constant);
pub const Environment = @import("environment.zig").Environment(Constant, Closure, Upvalue);
const Frame = @import("frame.zig").Frame(Constant, Closure, Upvalue);
const PendingOp = @import("frame.zig").PendingOp;

pub const Closure = struct {
    prototype: *const Prototype,
    upvalues: []*Upvalue,
};

pub const Upvalue = struct {
    frame: ?*Frame = null,
    index: usize = 0,
    closed: Constant = .nil,

    pub fn get(self: *Upvalue) !Constant {
        return if (self.frame) |frame| try readRegister(frame.registers.items, self.index) else self.closed;
    }

    pub fn set(self: *Upvalue, env: *Environment, value: Constant) !void {
        if (self.frame) |frame| {
            frame.registers.items[self.index] = value;
        } else {
            const owned = try env.ownCapture(value);
            env.freeCapture(self.closed);
            self.closed = owned;
        }
    }

    pub fn close(self: *Upvalue, env: *Environment) !void {
        const frame = self.frame orelse return;
        // Always detach on allocation failure: error unwinding must not leave
        // a closure pointing at a frame that is about to be reused or freed.
        self.frame = null;
        self.closed = try env.ownCapture(frame.registers.items[self.index] orelse .nil);
    }
};

pub const UpvalueDescriptor = struct { in_stack: bool, index: u8, kind: u8 };

pub const LocalVariable = struct {
    name: []const u8,
    start_pc: usize,
    end_pc: usize,
    // Imported Lua chunks use implicit active-local order. The native compiler
    // can describe sparse register layouts directly without inventing locals.
    register: ?usize = null,
};
pub const Prototype = struct {
    source_name: ?[]const u8 = null,
    code: []u32,
    constants: []Constant,
    max_stack: usize,
    parameter_count: usize,
    flags: u8,
    upvalue_count: usize,
    child_count: usize,
    upvalues: []UpvalueDescriptor = &.{},
    children: []Prototype = &.{},
    local_variables: []LocalVariable = &.{},
    upvalue_names: []?[]const u8 = &.{},
    /// Absolute source line per instruction, reconstructed from the chunk's
    /// delta/absolute debug info. Empty when the chunk carried no debug info.
    lines: []i32 = &.{},
    line_defined: i32 = 0,
    last_line_defined: i32 = 0,
};

/// Promote literals in a freshly parsed/compiled, mutable prototype tree.
/// Its code arena may later be released; runtime string storage is independent.
pub fn ownLiterals(environment: *Environment, prototype: Prototype) anyerror!void {
    const Key = struct { address: usize, length: usize };
    var seen: std.AutoHashMapUnmanaged(Key, Constant) = .empty;
    defer seen.deinit(environment.allocator);
    const Walker = struct {
        fn run(env: *Environment, proto: Prototype, cache: *@TypeOf(seen)) anyerror!void {
            for (proto.constants) |*value| {
                if (value.* != .string) continue;
                const key: Key = .{ .address = @intFromPtr(value.string.ptr), .length = value.string.len };
                if (cache.get(key)) |owned| {
                    value.* = owned;
                } else {
                    const owned = try env.ownValue(value.*);
                    try cache.put(env.allocator, key, owned);
                    value.* = owned;
                }
            }
            for (proto.children) |child| try run(env, child, cache);
        }
    };
    try Walker.run(environment, prototype, &seen);
}

/// Executes the supported register subset. Unsupported opcodes fail closed.
pub fn execute(allocator: std.mem.Allocator, proto: Prototype) !?Constant {
    return executeWithEnvironment(allocator, proto, null);
}

/// Strings borrow the prototype or are copied into the caller's execution arena.
/// Globals use a separate, explicitly owned environment, never process globals.
pub fn executeWithEnvironment(allocator: std.mem.Allocator, root_proto: Prototype, environment: ?*Environment) !?Constant {
    return executePrepared(allocator, try prepare(allocator, root_proto), environment);
}

/// Validation is separate from session ownership transfer. The prototype tree
/// and its backing code must not be mutated while this prepared view is used.
pub const PreparedPrototype = struct { root: Prototype };

pub fn prepare(allocator: std.mem.Allocator, root: Prototype) !PreparedPrototype {
    try validateTree(allocator, root, 0);
    return .{ .root = root };
}

pub fn openLibraries(environment: *Environment) !void {
    // These errors must remain representable when the string budget is full.
    _ = try environment.ownValue(.{ .string = "StringMemoryLimit" });
    _ = try environment.ownValue(.{ .string = "OutOfMemory" });
    if (environment.builtins_installed) return;
    try @import("stdlib/base.zig").Library(@This()).install(environment);
    inline for (.{ "convert", "crypto", "logging" }, .{ @import("stdlib/convert.zig"), @import("stdlib/crypto.zig"), @import("stdlib/logging.zig") }) |name, library| {
        try environment.registerModule(name, try @import("stdlib/extension.zig").module(environment, library, library.names));
    }
    try @import("stdlib/dart_string.zig").install(environment);
    try @import("stdlib/math.zig").Library(@This()).install(environment);
    try @import("stdlib/string.zig").Library(@This()).install(environment);
    try @import("stdlib/utf8.zig").Library(@This()).install(environment);
    try @import("stdlib/table.zig").Library(@This()).install(environment);
    try @import("stdlib/debug.zig").Library(@This()).install(environment);
    try @import("stdlib/io.zig").Library(@This()).install(environment);
    try @import("stdlib/os.zig").Library(@This()).install(environment);
    try @import("stdlib/coroutine.zig").Library(@This()).install(environment);
    try @import("stdlib/package.zig").Library(@This()).install(environment);
    environment.builtins_installed = true;
}

pub fn metamethod(environment: *Environment, value: Constant, name: []const u8) Constant {
    const meta = rawMetatable(environment, value) orelse return .nil;
    return meta.get(.{ .string = name });
}

pub fn rawEqual(left: Constant, right: Constant) bool {
    return scalar.comparison(opcodes.eq, left, right) catch unreachable;
}

pub fn diagnosticType(env: *Environment, value: Constant) []const u8 {
    if (value == .light_userdata) return "light userdata";
    if (value == .userdata or value == .table) {
        if (rawMetatable(env, value)) |meta| {
            const name = meta.get(.{ .string = "__name" });
            if (name == .string) return name.string;
        }
    }
    return @import("../shared/base_operations.zig").typeName(std.meta.activeTag(value));
}

pub fn rawMetatable(environment: *Environment, value: Constant) ?*Table {
    return switch (value) {
        .table => |table| table.metatable,
        .userdata => |userdata| userdata.metatable,
        .string => environment.string_metatable,
        .integer, .number => environment.number_metatable,
        .boolean => environment.boolean_metatable,
        .nil => environment.nil_metatable,
        .function, .native => environment.function_metatable,
        .thread => environment.thread_metatable,
        .light_userdata => environment.light_userdata_metatable,
    };
}

/// String results are owned copies in `allocator`; free them there or use an
/// arena. Object results require `environment` and must be rooted by a host
/// that keeps them across later collections (see Environment.external_roots).
pub fn executePrepared(allocator: std.mem.Allocator, prepared: PreparedPrototype, environment: ?*Environment) !?Constant {
    return executePreparedBudget(allocator, prepared, environment, null, 0, null, null);
}

fn executePreparedBudget(allocator: std.mem.Allocator, prepared: PreparedPrototype, environment: ?*Environment, steps: ?*usize, native_depth: usize, parent: ?*Execution, output: ?*std.ArrayList(Constant)) anyerror!?Constant {
    const root_proto = prepared.root;
    var temporary: Environment = .{ .allocator = allocator };
    defer temporary.deinit();
    const env = environment orelse &temporary;
    env.clearError();
    const heap = env.heap();
    // Count physical scratch slabs, not every temporary byte-string copy.
    // Only the returned scalar string escapes into the caller's allocator.
    var state: ExecutionState = .{ .scratch_heap = .{ .backing = env.allocator } };
    state.scratch_arena = std.heap.ArenaAllocator.init(state.scratch_heap.allocator());
    const root_cells = try heap.alloc(Upvalue, if (root_proto.child_count == 0) root_proto.upvalue_count else 0);
    defer heap.free(root_cells);
    @memset(root_cells, .{});
    defer for (root_cells) |cell| env.freeCapture(cell.closed);
    const root_pointers = try heap.alloc(*Upvalue, root_proto.upvalue_count);
    defer heap.free(root_pointers);
    for (0..root_proto.upvalue_count) |index| {
        const cell = if (root_proto.child_count != 0) try env.newCell() else &root_cells[index];
        cell.closed = if (index == 0) .{ .table = try env.globalTable() } else .nil;
        root_pointers[index] = cell;
    }
    const root = Closure{ .prototype = &root_proto, .upvalues = root_pointers[0..root_proto.upvalue_count] };
    // State cleanup closes frames before root capture storage is released.
    defer state.deinit(heap, env);
    try pushFrame(heap, &state.stack, &state.pool, &root, &.{}, 0, if (output == null) 1 else null);
    state.stack.items[0].native_frame = parent != null;
    var execution: Execution = .{
        .allocator = if (parent) |caller| caller.allocator else state.scratch_arena.allocator(),
        .environment = environment,
        .env = env,
        .stack = &state.stack,
        .pool = &state.pool,
        .transfer = &state.transfer,
        .native_output = &state.native_output,
        .protected_output = &state.protected_output,
        .shared_steps = steps,
        .native_depth = native_depth,
        .handler_depth = if (parent) |caller| caller.handler_depth else 0,
        .resume_depth = if (parent) |caller| caller.resume_depth else 0,
        .parent = parent,
        .has_callback_dispatch = parent != null,
        .scratch_heap = if (parent) |caller| caller.scratch_heap else &state.scratch_heap,
    };
    defer execution.native_roots.deinit(heap);
    defer execution.literal_strings.deinit(heap);
    while (true) {
        const result = execution.run() catch |err| result: {
            if (err == error.CoroutineClosed) return err;
            switch (try execution.recover(err)) {
                .resumed => continue,
                .root => |value| break :result try rootResult(value, environment),
            }
        };
        if (output) |list| try list.appendSlice(heap, state.transfer.items);
        return if (parent != null) result else escapeResult(allocator, result);
    }
}

/// Owns storage backing an Execution independently of its interpreter control
/// object, so a future suspended execution can retain these allocations.
const ExecutionState = struct {
    scratch_heap: @import("heap.zig").Heap,
    scratch_arena: std.heap.ArenaAllocator = undefined,
    stack: std.ArrayList(*Frame) = .empty,
    pool: std.ArrayList(*Frame) = .empty,
    transfer: std.ArrayList(Constant) = .empty,
    native_output: std.ArrayList(Constant) = .empty,
    protected_output: std.ArrayList(Constant) = .empty,
    literal_strings: std.AutoHashMapUnmanaged(usize, Constant) = .empty,
    string_budget: usize = max_chunk_bytes,

    fn deinit(self: *ExecutionState, allocator: std.mem.Allocator, env: *Environment) void {
        for (self.stack.items) |frame| {
            frame.close(env, 0) catch {};
            frame.deinit(allocator);
            allocator.destroy(frame);
        }
        for (self.pool.items) |frame| {
            frame.deinit(allocator);
            allocator.destroy(frame);
        }
        self.stack.deinit(allocator);
        self.pool.deinit(allocator);
        self.transfer.deinit(allocator);
        self.native_output.deinit(allocator);
        self.protected_output.deinit(allocator);
        self.literal_strings.deinit(allocator);
        self.scratch_arena.deinit();
    }
};

fn escapeResult(allocator: std.mem.Allocator, result: ?Constant) !?Constant {
    const value = result orelse return null;
    return if (value == .string) .{ .string = try allocator.dupe(u8, value.string) } else value;
}

const max_native_depth: usize = 16;

const Execution = struct {
    allocator: std.mem.Allocator,
    environment: ?*Environment,
    env: *Environment,
    stack: *std.ArrayList(*Frame),
    pool: *std.ArrayList(*Frame),
    transfer: *std.ArrayList(Constant),
    native_output: *std.ArrayList(Constant),
    protected_output: *std.ArrayList(Constant),
    native_roots: std.ArrayList(Constant) = .empty,
    // Low-level callers can supply borrowed prototype constants. Memoize their
    // promotion for this execution without mutating possibly static arrays.
    literal_strings: std.AutoHashMapUnmanaged(usize, Constant) = .empty,
    string_budget: usize = max_chunk_bytes,
    steps: usize = 0,
    shared_steps: ?*usize = null,
    native_depth: usize = 0,
    unwinding_to: ?usize = null,
    has_callback_dispatch: bool = false,
    dispatching_finalizer: bool = false,
    dispatching_close: bool = false,
    failed_close_trace: ?[]const u8 = null,
    handler_trace: ?[]const u8 = null,
    handler_depth: usize = 0,
    dispatching_hook: bool = false,
    hook_native_target: ?Constant = null,
    hook_first_transfer: usize = 0,
    hook_transfer_count: usize = 0,
    hook_native_values: []const Constant = &.{},
    resume_depth: usize = 0,
    thread_state_owner: ?*Thread = null,
    parent: ?*Execution = null,
    scratch_heap: *@import("heap.zig").Heap,

    fn literal(self: *Execution, prototype: Prototype, index: usize) !Constant {
        const value = prototype.constants[index];
        if (value != .string) return value;
        if (self.env.string_store) |store| if (store.owns(value.string)) return value;
        const key = @intFromPtr(&prototype.constants[index]);
        if (self.literal_strings.get(key)) |owned| return owned;
        try self.literal_strings.ensureUnusedCapacity(self.env.heap(), 1);
        const owned = try self.env.ownValue(value);
        self.literal_strings.putAssumeCapacity(key, owned);
        return owned;
    }

    fn collect(self: *Execution, step_bytes: ?usize) !bool {
        // Backing allocation here is deliberate: temporary tracing roots are
        // not Lua-owned objects and must not create another collection request.
        const allocator = self.env.allocator;
        var values: std.ArrayList(Constant) = .empty;
        defer values.deinit(allocator);
        var cells: std.ArrayList(*Upvalue) = .empty;
        defer cells.deinit(allocator);
        var current: ?*Execution = self;
        while (current) |execution| : (current = execution.parent) {
            try values.appendSlice(allocator, execution.native_roots.items);
            if (execution.thread_state_owner) |thread| {
                // Thread.trace owns the frame, transfer and output roots for this execution.
                try values.append(allocator, .{ .thread = thread });
                continue;
            }
            for (execution.stack.items) |frame| {
                try values.append(allocator, .{ .function = @constCast(frame.function) });
                for (frame.registers.items) |slot| {
                    if (slot) |value| try values.append(allocator, value);
                }
                try values.appendSlice(allocator, frame.varargs.items);
                for (frame.protected_handlers.items[0..frame.protected_prefixes]) |handler| if (handler) |value| try values.append(allocator, value);
                for (frame.captures.items) |cell| {
                    if (cell) |open| try cells.append(allocator, open);
                }
            }
            try values.appendSlice(allocator, execution.transfer.items);
            try values.appendSlice(allocator, execution.native_output.items);
            try values.appendSlice(allocator, execution.protected_output.items);
        }
        const complete = if (step_bytes) |bytes|
            try self.env.collectStep(values.items, cells.items, bytes)
        else blk: {
            if (self.parent == null)
                try self.env.collectLuaHeap(values.items, cells.items)
            else
                try self.env.collect(values.items, cells.items);
            break :blk true;
        };
        if (self.env.pending_finalizers.items.len != 0) {
            self.env.finalizing = true;
            self.dispatching_finalizer = true;
            defer {
                self.env.finalizing = false;
                self.dispatching_finalizer = false;
            }
            const saved_error = self.env.last_error;
            self.env.last_error = null;
            defer {
                self.env.clearError();
                self.env.last_error = saved_error;
            }
            while (self.env.pending_finalizers.pop()) |table| {
                table.finalizer_registered = false;
                const value: Constant = .{ .table = table };
                const method = metamethod(self.env, value, "__gc");
                if (method == .nil) continue;
                _ = self.invokeOne(method, &.{value}) catch |err| {
                    if (self.env.warnings_enabled) {
                        var buffer: [64]u8 = undefined;
                        const reason = self.env.last_error orelse Constant{ .string = runtimeErrorMessage(err) };
                        const detail = valueText(&buffer, reason) catch "?";
                        const message = try std.fmt.allocPrint(allocator, "Lua warning: error in __gc ({s})\n", .{detail});
                        defer allocator.free(message);
                        try self.env.writeOutput(message);
                    }
                    self.env.clearError();
                };
            }
        }
        self.env.tracked.allocation_debt = 0;
        current = self;
        while (current) |execution| : (current = execution.parent) {
            execution.scratch_heap.allocation_debt = 0;
        }
        return complete;
    }

    /// Run a thread's debug hook. Hooks are ordinary Lua functions invoked on a
    /// nested execution so a hook cannot corrupt the interrupted frame; they are
    /// disabled while running to prevent recursion.
    fn fireTransferHook(self: *Execution, event: []const u8, first: usize, count: usize) anyerror!void {
        self.hook_first_transfer = first;
        self.hook_transfer_count = count;
        defer {
            self.hook_first_transfer = 0;
            self.hook_transfer_count = 0;
        }
        try self.fireHook(event, null);
    }

    fn fireNativeHook(self: *Execution, event: []const u8, target: Constant, values: []const Constant, first: usize) anyerror!void {
        self.hook_native_target = target;
        self.hook_native_values = values;
        defer {
            self.hook_native_target = null;
            self.hook_native_values = &.{};
        }
        try self.fireTransferHook(event, first, values.len);
    }

    fn fireHook(self: *Execution, event: []const u8, line: ?i32) anyerror!void {
        const thread = self.env.current_thread orelse self.env.main_thread orelse return;
        if (thread.in_hook) return;
        const wanted = switch (event[0]) {
            'c' => if (std.mem.eql(u8, event, "count")) thread.hook_count != 0 else thread.hook_mask & 1 != 0,
            't' => thread.hook_mask & 1 != 0,
            'r' => thread.hook_mask & 2 != 0,
            'l' => thread.hook_mask & 4 != 0,
            else => false,
        };
        if (!wanted) return;
        const hook = self.env.threadHook(thread) orelse return;
        self.dispatching_hook = true;
        defer self.dispatching_hook = false;
        thread.in_hook = true;
        defer thread.in_hook = false;
        var args: [2]Constant = .{ .{ .string = event }, .nil };
        var count: usize = 1;
        if (line) |value| {
            args[1] = .{ .integer = value };
            count = 2;
        }
        _ = try self.invokeOne(hook, args[0..count]);
    }

    fn invokeOne(self: *Execution, callee: Constant, args: []const Constant) anyerror!Constant {
        return self.invoke(callee, args, null);
    }

    fn invoke(self: *Execution, callee: Constant, args: []const Constant, output: ?*std.ArrayList(Constant)) anyerror!Constant {
        // Native callbacks re-enter synchronously; bound that host stack
        // separately from the VM's non-recursive Lua call-frame limit.
        if (self.native_depth >= max_native_depth) return error.NativeCallDepthExceeded;
        if (args.len > 253) return error.ResultLimitExceeded;
        const values = try self.allocator.alloc(Constant, args.len + 1);
        defer self.allocator.free(values);
        values[0] = callee;
        @memcpy(values[1..], args);
        const code = try self.allocator.alloc(u32, values.len + 2);
        defer self.allocator.free(code);
        for (values, 0..) |_, i| {
            const r: u32 = @intCast(i);
            code[i] = opcodes.load_k | (r << 7) | (r << 15);
        }
        code[values.len] = opcodes.call | (@as(u32, @intCast(values.len)) << 16);
        if (output == null) code[values.len] |= 2 << 24;
        code[values.len + 1] = if (output == null) opcodes.return1 | (2 << 16) else opcodes.@"return";
        const prototype: Prototype = .{
            .code = code,
            .constants = values,
            .max_stack = values.len,
            .parameter_count = 0,
            .flags = 0,
            .upvalue_count = 0,
            .child_count = 0,
        };
        return (try executePreparedBudget(self.allocator, try prepare(self.allocator, prototype), self.env, self.shared_steps orelse &self.steps, self.native_depth + 1, self, output)) orelse .nil;
    }

    fn run(self: *Execution) anyerror!?Constant {
        const allocator = self.allocator;
        const environment = self.environment;
        const env = self.env;
        const heap = env.heap();
        const stack = self.stack;
        const pool = self.pool;
        const transfer = self.transfer;
        while (stack.items.len != 0) {
            // No collection occurs inside allocators or midway through an
            // instruction/native call: every newly created value is rooted now.
            if (!env.finalizing and env.gc_running) {
                const growth = if (env.gc_mode == .generational) env.gc_params.minormul else env.gc_params.pause -| 100;
                const threshold = std.math.clamp(env.tracked.bytes *| growth / 100, 64 * 1024, 1024 * 1024);
                if (env.tracked.allocation_debt >= threshold or self.scratch_heap.allocation_debt >= 64 * 1024)
                    _ = try self.collect(env.tracked.allocation_debt);
            }
            const frame = stack.items[stack.items.len - 1];
            if (frame.unwind_reason) |reason| {
                frame.unwind_reason = null;
                try env.setError(reason);
                return error.LuaError;
            }
            const proto = frame.function.prototype.*;
            const registers = frame.registers.items;
            var pc = frame.pc;
            if (pc >= proto.code.len) return error.MissingReturn;
            if (!frame.hook_suppressed and !(self.has_callback_dispatch and stack.items.len == 1)) {
                if (env.current_thread orelse env.main_thread) |thread| {
                    if (thread.hook_count != 0 and !thread.in_hook) {
                        thread.hook_countdown -= 1;
                        if (thread.hook_countdown == 0) {
                            thread.hook_countdown = thread.hook_count;
                            try self.fireHook("count", null);
                        }
                    }
                }
            }
            if (!frame.hook_suppressed and !(self.has_callback_dispatch and stack.items.len == 1) and field(proto.code[pc], 0, 7) != opcodes.vararg_prep) {
                const line = if (proto.lines.len == 0) -1 else proto.lines[pc];
                const looped = pc <= frame.last_hook_pc;
                frame.last_hook_pc = pc;
                if (frame.last_line != line or looped) {
                    frame.last_line = line;
                    try self.fireHook("line", if (line < 0) null else line);
                }
            }
            const previous_top = frame.open_top;
            frame.open_top = null;
            const steps = self.shared_steps orelse &self.steps;
            steps.* += 1;
            if (steps.* > 10_000_000) return error.InstructionLimitExceeded;
            if (frame.owner) |thread| thread.failed_native_name = null;
            const word = proto.code[pc];
            const op = field(word, 0, 7);
            const a: usize = field(word, 7, 8);
            const b: usize = field(word, 16, 8);
            const c: usize = field(word, 24, 8);
            const k = field(word, 15, 1) != 0;
            switch (op) {
                opcodes.move => registers[a] = try readRegister(registers, b),
                opcodes.load_i => { // LOADI
                    const bx = (word >> 15) & 0x1ffff;
                    const value = @as(i32, @intCast(bx)) - 0xffff;
                    registers[a] = .{ .integer = value };
                },
                opcodes.load_f => registers[a] = .{ .number = @floatFromInt(@as(i32, @intCast(word >> 15)) - 0xffff) },
                opcodes.load_k => registers[a] = try self.literal(proto, word >> 15),
                opcodes.load_kx => {
                    pc += 1;
                    registers[a] = try self.literal(proto, proto.code[pc] >> 7);
                },
                opcodes.load_false, opcodes.false_skip => {
                    registers[a] = .{ .boolean = false };
                    if (op == opcodes.false_skip) pc += 1;
                },
                opcodes.load_true => registers[a] = .{ .boolean = true },
                opcodes.load_nil => {
                    for (registers[a .. a + b + 1]) |*slot| slot.* = .nil;
                },
                opcodes.get_upvalue => {
                    registers[a] = try env.ownValue(try frame.function.upvalues[b].get());
                },
                opcodes.set_upvalue => try frame.function.upvalues[b].set(env, try readRegister(registers, a)),
                opcodes.closure => {
                    const child = &proto.children[word >> 15];
                    const function = try env.newFunction(child);
                    for (child.upvalues, 0..) |descriptor, index| {
                        if (descriptor.in_stack) {
                            if (descriptor.index >= frame.captures.items.len) {
                                const old_len = frame.captures.items.len;
                                try frame.captures.resize(heap, @as(usize, descriptor.index) + 1);
                                @memset(frame.captures.items[old_len..], null);
                            }
                            if (frame.captures.items[descriptor.index] == null) {
                                const cell = try env.newCell();
                                cell.frame = frame;
                                cell.index = descriptor.index;
                                frame.captures.items[descriptor.index] = cell;
                            }
                            function.upvalues[index] = frame.captures.items[descriptor.index].?;
                        } else {
                            function.upvalues[index] = frame.function.upvalues[descriptor.index];
                        }
                    }
                    registers[a] = .{ .function = function };
                },
                opcodes.close => {
                    if (try self.startYieldableClose(frame, a, previous_top, null)) continue;
                    try self.closeFrame(frame, a, null);
                },
                opcodes.tbc => try self.markClosing(frame, a),
                opcodes.vararg => {
                    const table = if (k) try requireTable(try readRegister(registers, b)) else null;
                    const available = if (table) |t| blk: {
                        const n = t.get(.{ .string = "n" });
                        if (n != .integer or n.integer < 0 or n.integer > std.math.maxInt(i32) / 2) {
                            try env.setError(.{ .string = "vararg table has no proper 'n'" });
                            return error.LuaError;
                        }
                        break :blk @as(usize, @intCast(n.integer));
                    } else frame.varargs.items.len;
                    const count = if (c == 0) available else c - 1;
                    try frame.ensureRegisters(heap, a + count);
                    for (0..count) |index| {
                        const value: Constant = if (index >= available) .nil else if (table) |t|
                            t.get(.{ .integer = @intCast(index + 1) })
                        else
                            frame.varargs.items[index];
                        frame.registers.items[a + index] = if (table != null)
                            try env.ownValue(value)
                        else
                            value;
                    }
                    if (c == 0) frame.open_top = a + count;
                },
                opcodes.get_vararg => {
                    const key = try readRegister(registers, c);
                    const index: ?i64 = switch (key) {
                        .integer => |n| n,
                        .number => |n| @import("../shared/base_operations.zig").integerFromFloat(n) catch null,
                        else => null,
                    };
                    registers[a] = if (index) |n|
                        (if (n >= 1 and n <= frame.varargs.items.len) frame.varargs.items[@intCast(n - 1)] else .nil)
                    else if (key == .string and std.mem.eql(u8, key.string, "n"))
                        .{ .integer = @intCast(frame.varargs.items.len) }
                    else
                        .nil;
                },
                opcodes.err_nnil => {
                    if (try readRegister(registers, a) != .nil) {
                        const index = word >> 15;
                        const name = if (index > 0 and proto.constants[index - 1] == .string)
                            proto.constants[index - 1].string
                        else
                            "?";
                        const message = try std.fmt.allocPrint(allocator, "global '{s}' already defined", .{name});
                        defer allocator.free(message);
                        try env.setError(.{ .string = message });
                        return error.LuaError;
                    }
                },
                opcodes.call, opcodes.tail_call => {
                    switch (try self.call(frame, pc, a, b, c, previous_top, op == opcodes.tail_call)) {
                        .root => |value| return rootResult(value, environment),
                        .resumed => continue,
                    }
                },
                opcodes.not => {
                    // Snapshot before constructing a differently tagged value
                    // in the same register (Zig result-location aliasing).
                    const result = !truthy(try readRegister(registers, b));
                    registers[a] = .{ .boolean = result };
                },
                opcodes.bnot => {
                    const value = try readRegister(registers, b);
                    const integer: ?i64 = scalar.bitwiseInteger(value) catch null;
                    if (integer) |n| {
                        registers[a] = .{ .integer = ~n };
                    } else switch (try self.metaUnary(frame, pc, a, "__bnot", value)) {
                        .value => |result| registers[a] = result,
                        .suspended => continue,
                        .none => registers[a] = .{ .integer = ~try self.bitwiseOperand(frame, pc, b) },
                    }
                },
                opcodes.unm => {
                    const value = try readRegister(registers, b);
                    switch (value) {
                        .integer => |n| registers[a] = .{ .integer = 0 -% n },
                        .number => |n| registers[a] = .{ .number = -n },
                        else => switch (try self.metaUnary(frame, pc, a, "__unm", value)) {
                            .value => |result| registers[a] = result,
                            .suspended => continue,
                            .none => registers[a] = switch (scalar.arithmeticNumber(value) catch return self.arithmeticTypeError(proto, pc, value, b)) {
                                .integer => |n| .{ .integer = 0 -% n },
                                .number => |n| .{ .number = -n },
                                else => unreachable,
                            },
                        },
                    }
                },
                opcodes.new_table => {
                    registers[a] = .{ .table = try env.newTable() };
                    pc += 1; // NEWTABLE always owns its EXTRAARG, including zero.
                },
                opcodes.get_table, opcodes.get_i, opcodes.get_field, opcodes.self => {
                    const receiver = try readRegister(registers, b);
                    const key: Constant = switch (op) {
                        opcodes.get_table => try readRegister(registers, c),
                        opcodes.get_i => .{ .integer = @intCast(c) },
                        else => proto.constants[c],
                    };
                    if (op == opcodes.self) {
                        try frame.ensureRegisters(heap, a + 2);
                        frame.registers.items[a + 1] = receiver;
                    }
                    const maybe = try self.getIndexAt(frame, pc, a, receiver, key);
                    if (maybe) |value| {
                        try frame.ensureRegisters(heap, a + 1);
                        frame.registers.items[a] = try env.ownValue(value);
                    } else continue;
                },
                opcodes.set_table, opcodes.set_i, opcodes.set_field => {
                    const receiver = try readRegister(registers, a);
                    const key: Constant = switch (op) {
                        opcodes.set_table => try readRegister(registers, b),
                        opcodes.set_i => .{ .integer = @intCast(b) },
                        else => proto.constants[b],
                    };
                    const value = if (k) try self.literal(proto, c) else try readRegister(registers, c);
                    if (!try self.setIndexAt(frame, pc, receiver, key, value)) continue;
                },
                opcodes.set_list => {
                    const table = try requireTable(try readRegister(registers, a));
                    const encoded_count: usize = field(word, 16, 6);
                    const count = if (encoded_count == 0) try openCount(previous_top, a + 1) else encoded_count;
                    var offset: i64 = word >> 22;
                    if (k) {
                        pc += 1;
                        offset += @as(i64, proto.code[pc] >> 7) * 1024;
                    }
                    for (0..count) |index|
                        try table.set(.{ .integer = offset + @as(i64, @intCast(index)) + 1 }, try readRegister(registers, a + index + 1));
                },
                opcodes.len => {
                    const value = try readRegister(registers, b);
                    const maybe = try self.lengthAt(frame, pc, a, value);
                    if (maybe) |result| {
                        try frame.ensureRegisters(heap, a + 1);
                        frame.registers.items[a] = result;
                    } else continue;
                },
                opcodes.concat => {
                    const maybe = try self.concatAt(frame, pc, a, b);
                    if (maybe) |result| {
                        try frame.ensureRegisters(heap, a + 1);
                        frame.registers.items[a] = if (result == .string) .{ .string = try (try env.strings()).ownResult(result.string) } else result;
                    } else continue;
                },
                opcodes.get_tab_up => {
                    const receiver = try frame.function.upvalues[b].get();
                    const maybe = try self.getIndexAt(frame, pc, a, receiver, proto.constants[c]);
                    if (maybe) |value| {
                        try frame.ensureRegisters(heap, a + 1);
                        frame.registers.items[a] = try env.ownValue(value);
                    } else continue;
                },
                opcodes.set_tab_up => {
                    const receiver = try frame.function.upvalues[a].get();
                    const value = if (k) try self.literal(proto, c) else try readRegister(registers, c);
                    if (!try self.setIndexAt(frame, pc, receiver, proto.constants[b], value)) continue;
                },
                opcodes.jmp => {
                    frame.pc = try jumpTarget(pc, @as(i64, @intCast(word >> 7)) - 0xffffff, proto.code.len);
                    continue;
                },
                opcodes.eq...opcodes.ge_i, opcodes.@"test", opcodes.test_set => {
                    if (op == opcodes.@"test" or op == opcodes.test_set) {
                        const condition = truthy(try readRegister(registers, if (op == opcodes.@"test") a else b));
                        if (condition != k) {
                            pc += 1;
                        } else if (op == opcodes.test_set) {
                            registers[a] = try readRegister(registers, b);
                        }
                    } else {
                        const left = try readRegister(registers, a);
                        const right: Constant = if (op == opcodes.eq_k)
                            proto.constants[b]
                        else if (op >= opcodes.eq_i)
                            (if (c != 0) .{ .number = @floatFromInt(@as(i64, @intCast(b)) - 127) } else .{ .integer = @as(i64, @intCast(b)) - 127 })
                        else
                            try readRegister(registers, b);
                        const maybe = try self.compareAt(frame, pc, op, k, left, right);
                        if (maybe) |condition| {
                            if (condition != k) pc += 1;
                        } else continue;
                    }
                },
                opcodes.for_prep => {
                    const skip = forPrep(self, registers, a) catch |err| {
                        if (err == error.LuaError) {
                            if (self.env.last_error) |message| if (message == .string)
                                return self.locatedError(proto, pc, message.string);
                        }
                        return err;
                    };
                    frame.loop_ready[a] = !skip;
                    if (skip) {
                        frame.pc = try jumpTarget(pc, @as(i64, @intCast(word >> 15)) + 1, proto.code.len);
                        continue;
                    }
                },
                opcodes.for_loop => {
                    if (!frame.loop_ready[a]) return error.InvalidForState;
                    if (try forLoop(registers, a)) {
                        frame.pc = try jumpTarget(pc, -@as(i64, @intCast(word >> 15)), proto.code.len);
                        continue;
                    }
                    frame.loop_ready[a] = false;
                },
                opcodes.tfor_prep => {
                    const closing = try readRegister(registers, a + 3);
                    registers[a + 3] = try readRegister(registers, a + 2);
                    registers[a + 2] = closing;
                    try self.markClosing(frame, a + 2);
                    frame.loop_ready[a] = true;
                    frame.pc = try jumpTarget(pc, @as(i64, @intCast(word >> 15)), proto.code.len);
                    continue;
                },
                opcodes.tfor_call => {
                    if (!frame.loop_ready[a]) return error.InvalidForState;
                    const iterator = try readRegister(registers, a);
                    const state = try readRegister(registers, a + 1);
                    const control = try readRegister(registers, a + 3);
                    try frame.ensureRegisters(heap, a + 6);
                    frame.registers.items[a + 3] = iterator;
                    frame.registers.items[a + 4] = state;
                    frame.registers.items[a + 5] = control;
                    switch (try self.call(frame, pc, a + 3, 3, c + 1, null, false)) {
                        .root => |value| return rootResult(value, environment),
                        .resumed => continue,
                    }
                },
                opcodes.tfor_loop => {
                    if (!frame.loop_ready[a]) return error.InvalidForState;
                    if (try readRegister(registers, a + 3) != .nil) {
                        frame.pc = try jumpTarget(pc, -@as(i64, @intCast(word >> 15)), proto.code.len);
                        continue;
                    }
                    frame.loop_ready[a] = false;
                },
                opcodes.vararg_prep => {
                    if (proto.flags & 2 != 0) {
                        const table = try env.newTable();
                        try table.set(.{ .string = "n" }, .{ .integer = @intCast(frame.varargs.items.len) });
                        for (frame.varargs.items, 0..) |value, index|
                            try table.set(.{ .integer = @intCast(index + 1) }, value);
                        registers[proto.parameter_count] = .{ .table = table };
                        frame.varargs.clearRetainingCapacity();
                    } else if (proto.parameter_count < registers.len) {
                        registers[proto.parameter_count] = .nil;
                    }
                },
                opcodes.add_i => {
                    if (b >= registers.len) return error.InvalidRegister;
                    const immediate = @as(i32, @intCast(c)) - 127;
                    const value = try readRegister(registers, b);
                    switch (value) {
                        .integer => |v| registers[a] = .{ .integer = v +% immediate },
                        .number => |v| registers[a] = .{ .number = v + @as(f64, @floatFromInt(immediate)) },
                        else => {
                            const maybe = try self.arithmeticCompanion(frame, pc, a);
                            if (maybe) |result| registers[a] = result else continue;
                        },
                    }
                    pc += 1; // validated numeric MMBINI companion
                },
                opcodes.shl_i, opcodes.shr_i => {
                    const value = try readRegister(registers, b);
                    const operand: ?i64 = scalar.bitwiseInteger(value) catch null;
                    const immediate: i64 = @as(i64, @intCast(c)) - 127;
                    // Unlike SHRI, SHLI puts the immediate on the left.
                    if (operand) |n| {
                        registers[a] = .{ .integer = if (op == opcodes.shl_i)
                            scalar.bitwise(opcodes.shl, immediate, n)
                        else
                            scalar.bitwise(opcodes.shr, n, immediate) };
                    } else {
                        const maybe = try self.bitwiseCompanion(frame, pc, a, b, null);
                        if (maybe) |result| registers[a] = result else continue;
                    }
                    pc += 1;
                },
                opcodes.add_k...opcodes.idiv_k, opcodes.add...opcodes.idiv => {
                    if (b >= registers.len) return error.InvalidRegister;
                    const constant_rhs = op >= opcodes.add_k and op <= opcodes.idiv_k;
                    const rhs: Constant = if (constant_rhs) blk: {
                        if (c >= proto.constants.len) return error.InvalidConstant;
                        break :blk proto.constants[c];
                    } else blk: {
                        if (c >= registers.len) return error.InvalidRegister;
                        break :blk try readRegister(registers, c);
                    };
                    const left = try readRegister(registers, b);
                    // Division and power always return floats, even for two integers.
                    // Read both operands before writing: A may alias B or C.
                    if (left == .integer and rhs == .integer and
                        op != opcodes.div and op != opcodes.div_k and
                        op != opcodes.pow and op != opcodes.pow_k)
                    {
                        registers[a] = .{ .integer = scalar.integerArithmetic(op, left.integer, rhs.integer) catch |err| return self.locatedError(proto, pc, runtimeErrorMessage(err)) };
                    } else if ((left == .integer or left == .number) and (rhs == .integer or rhs == .number)) {
                        registers[a] = .{ .number = scalar.floatArithmetic(op, try scalar.numericFloat(left), try scalar.numericFloat(rhs)) };
                    } else {
                        const maybe = try self.arithmeticCompanion(frame, pc, a);
                        if (maybe) |result| registers[a] = result else continue;
                    }
                    pc += 1; // validated numeric MMBIN or MMBINK companion
                },
                opcodes.band_k...opcodes.bxor_k, opcodes.band...opcodes.shr => {
                    const left_value = try readRegister(registers, b);
                    const right_value = if (op <= opcodes.bxor_k) proto.constants[c] else try readRegister(registers, c);
                    const left: ?i64 = scalar.bitwiseInteger(left_value) catch null;
                    const right: ?i64 = scalar.bitwiseInteger(right_value) catch null;
                    if (left != null and right != null) {
                        registers[a] = .{ .integer = scalar.bitwise(op, left.?, right.?) };
                    } else {
                        const maybe = try self.bitwiseCompanion(frame, pc, a, b, if (op <= opcodes.bxor_k) null else c);
                        if (maybe) |result| registers[a] = result else continue;
                    }
                    pc += 1;
                },
                opcodes.@"return", opcodes.return0, opcodes.return1 => {
                    if (try self.startYieldableClose(frame, 0, previous_top, null)) continue;
                    const count = if (op == opcodes.return0) 0 else if (op == opcodes.return1) 1 else if (b == 0)
                        try openCount(previous_top, a)
                    else
                        b - 1;
                    try transferRegisters(heap, transfer, registers, a, count);
                    switch (try finishFrame(heap, env, stack, pool, self.protected_output, transfer, transfer.items, self)) {
                        .root => |value| return rootResult(value, environment),
                        .resumed => continue,
                    }
                },
                opcodes.mm_bin, opcodes.mm_bin_i, opcodes.mm_bin_k => return error.UnsupportedMetamethodOpcode,
                else => return error.UnsupportedOpcode,
            }
            frame.pc = pc + 1;
        }
        return error.MissingReturn;
    }

    const CallSite = struct {
        frame: *Frame,
        pc: usize,
        base: usize,
        expected: ?usize,
        tail: bool,
        argument_end: usize,
    };

    fn length(self: *Execution, value: Constant) anyerror!Constant {
        if (value == .string) return .{ .integer = @intCast(value.string.len) };
        return (try self.binaryMetamethod("__len", value, value)) orelse switch (value) {
            .table => |table| .{ .integer = table.length() },
            else => self.typeFailure("attempt to get length of a {s} value", .{diagnosticType(self.env, value)}),
        };
    }

    fn typeFailure(self: *Execution, comptime format: []const u8, args: anytype) anyerror {
        const message = std.fmt.allocPrint(self.allocator, format, args) catch |err| return err;
        defer self.allocator.free(message);
        self.env.setError(.{ .string = message }) catch |err| return err;
        return error.LuaError;
    }

    fn indexTypeError(self: *Execution, object: Constant) anyerror {
        return self.typeFailure("attempt to index a {s} value", .{diagnosticType(self.env, object)});
    }

    fn comparisonTypeError(self: *Execution, left: Constant, right: Constant) anyerror {
        const l = diagnosticType(self.env, left);
        const r = diagnosticType(self.env, right);
        return if (std.mem.eql(u8, l, r))
            self.typeFailure("attempt to compare two {s} values", .{l})
        else
            self.typeFailure("attempt to compare {s} with {s}", .{ l, r });
    }

    fn getIndex(self: *Execution, receiver: Constant, key: Constant) anyerror!Constant {
        var object = receiver;
        for (0..128) |_| {
            if (object == .table) {
                const raw = object.table.get(key);
                if (raw != .nil) return raw;
            }
            const meta = rawMetatable(self.env, object) orelse {
                if (object == .table) return .nil;
                return self.indexTypeError(object);
            };
            const method = meta.get(.{ .string = "__index" });
            if (method == .nil) {
                if (object == .table) return .nil;
                return self.indexTypeError(object);
            }
            if (method == .function or method == .native)
                return self.invokeOne(method, &.{ object, key });
            object = method;
        }
        return error.IndexChainLimit;
    }

    fn setIndex(self: *Execution, receiver: Constant, key: Constant, value: Constant) anyerror!void {
        var object = receiver;
        for (0..128) |_| {
            if (object == .table and object.table.get(key) != .nil)
                return object.table.set(key, value);
            const method = metamethod(self.env, object, "__newindex");
            if (method == .nil) {
                if (object == .table) return object.table.set(key, value);
                return self.indexTypeError(object);
            }
            if (method == .function or method == .native) {
                _ = try self.invokeOne(method, &.{ object, key, value });
                return;
            }
            object = method;
        }
        return error.NewIndexChainLimit;
    }

    fn binaryMetamethod(self: *Execution, name: []const u8, left: Constant, right: Constant) anyerror!?Constant {
        for ([_]Constant{ left, right }) |operand| {
            const method = metamethod(self.env, operand, name);
            if (method != .nil) return try self.invokeOne(method, &.{ left, right });
        }
        return null;
    }

    const MetaOutcome = union(enum) { value: Constant, none, suspended };

    fn findBinaryMetamethod(self: *Execution, name: []const u8, left: Constant, right: Constant) Constant {
        for ([_]Constant{ left, right }) |operand| {
            const method = metamethod(self.env, operand, name);
            if (method != .nil) return method;
        }
        return .nil;
    }

    /// Start a metamethod call. Lua closures run as an ordinary VM frame so a
    /// yield inside them suspends the caller with its interrupted instruction
    /// intact; native callbacks stay synchronous and non-yieldable.
    fn invokeOrPush(self: *Execution, frame: *Frame, base: usize, count: ?usize, name: []const u8, method: Constant, args: []const Constant, pending: PendingOp) anyerror!MetaOutcome {
        if (method == .function) {
            try pushFrame(self.env.heap(), self.stack, self.pool, method.function, args, base, count);
            const pushed = self.stack.items[self.stack.items.len - 1];
            pushed.owner = frame.owner;
            pushed.metamethod_name = name[2..];
            frame.pending_op = pending;
            return .suspended;
        }
        if (method != .native and metamethod(self.env, method, "__call") == .nil)
            return self.typeFailure("attempt to call a {s} value (metamethod '{s}')", .{ diagnosticType(self.env, method), name[2..] });
        return .{ .value = try self.invokeOne(method, args) };
    }

    fn metaUnary(self: *Execution, frame: *Frame, pc: usize, dest: usize, name: []const u8, value: Constant) anyerror!MetaOutcome {
        const method = metamethod(self.env, value, name);
        if (method == .nil) return .none;
        return self.invokeOrPush(frame, dest, 1, name, method, &.{ value, value }, .{ .unary = .{
            .a = @intCast(dest),
            .pc = @intCast(pc),
        } });
    }

    fn indexErrorAt(self: *Execution, proto: Prototype, pc: usize, object: Constant) anyerror {
        const word = proto.code[pc];
        const op = field(word, 0, 7);
        const is_set = op >= opcodes.set_tab_up and op <= opcodes.set_field;
        const slot = if (is_set) field(word, 7, 8) else field(word, 16, 8);
        const name: CallName = if (op == opcodes.get_tab_up or op == opcodes.set_tab_up)
            .{ .what = "upvalue", .name = if (slot < proto.upvalue_names.len) proto.upvalue_names[slot] else null }
        else
            registerName(proto, pc, slot, 0);
        return self.namedOperandError(proto, pc, "index", object, name);
    }

    fn getIndexAt(self: *Execution, frame: *Frame, pc: usize, dest: usize, receiver: Constant, key: Constant) anyerror!?Constant {
        var object = receiver;
        for (0..128) |hop| {
            if (object == .table) {
                const raw = object.table.get(key);
                if (raw != .nil) return raw;
            }
            const meta = rawMetatable(self.env, object) orelse {
                if (object == .table) return .nil;
                return if (hop == 0) self.indexErrorAt(frame.function.prototype.*, pc, object) else self.indexTypeError(object);
            };
            const method = meta.get(.{ .string = "__index" });
            if (method == .nil) {
                if (object == .table) return .nil;
                return if (hop == 0) self.indexErrorAt(frame.function.prototype.*, pc, object) else self.indexTypeError(object);
            }
            if (method == .function or method == .native) {
                const args = [_]Constant{ object, key };
                switch (try self.invokeOrPush(frame, dest, 1, "__index", method, &args, .{ .index = .{
                    .a = @intCast(dest),
                    .pc = @intCast(pc),
                } })) {
                    .value => |value| return value,
                    .suspended => return null,
                    .none => unreachable,
                }
            }
            object = method;
        }
        return error.IndexChainLimit;
    }

    fn setIndexAt(self: *Execution, frame: *Frame, pc: usize, receiver: Constant, key: Constant, value: Constant) anyerror!bool {
        var object = receiver;
        for (0..128) |hop| {
            if (object == .table and object.table.get(key) != .nil) {
                try object.table.set(key, value);
                return true;
            }
            const method = metamethod(self.env, object, "__newindex");
            if (method == .nil) {
                if (object == .table) {
                    try object.table.set(key, value);
                    return true;
                }
                return if (hop == 0) self.indexErrorAt(frame.function.prototype.*, pc, object) else self.indexTypeError(object);
            }
            if (method == .function or method == .native) {
                const args = [_]Constant{ object, key, value };
                switch (try self.invokeOrPush(frame, 0, 0, "__newindex", method, &args, .{ .newindex = .{ .pc = @intCast(pc) } })) {
                    .value => return true,
                    .suspended => return false,
                    .none => unreachable,
                }
            }
            object = method;
        }
        return error.NewIndexChainLimit;
    }

    fn lengthAt(self: *Execution, frame: *Frame, pc: usize, dest: usize, value: Constant) anyerror!?Constant {
        if (value == .string) return .{ .integer = @intCast(value.string.len) };
        switch (try self.metaUnary(frame, pc, dest, "__len", value)) {
            .value => |result| return result,
            .suspended => return null,
            .none => {},
        }
        return switch (value) {
            .table => |table| .{ .integer = table.length() },
            else => self.typeFailure("attempt to get length of a {s} value", .{diagnosticType(self.env, value)}),
        };
    }

    fn isConcatPrimitive(value: Constant) bool {
        return value == .string or value == .integer or value == .number;
    }

    fn concatAt(self: *Execution, frame: *Frame, pc: usize, a: usize, count: usize) anyerror!?Constant {
        if (count == 0) return error.UninitializedRegister;
        const last = frame.registers.items[a + count - 1] orelse return error.UninitializedRegister;
        try frame.ensureRegisters(self.env.heap(), a + count + 1);
        return self.concatContinue(frame, pc, a, count, count - 1, last);
    }

    /// Resume a possibly-yielding concat chain. Returns null after pushing the
    /// next `__concat` frame; the caller keeps waiting on that frame.
    fn concatContinue(self: *Execution, frame: *Frame, pc: usize, a: usize, count: usize, start_index: usize, initial: Constant) anyerror!?Constant {
        var result = initial;
        var index = start_index;
        while (index != 0) {
            index -= 1;
            const registers = frame.registers.items;
            const left = registers[a + index] orelse return error.UninitializedRegister;
            if (isConcatPrimitive(left) and isConcatPrimitive(result)) {
                var start = index;
                while (start > 0) {
                    const preceding = registers[a + start - 1] orelse return error.UninitializedRegister;
                    if (!isConcatPrimitive(preceding)) break;
                    start -= 1;
                }
                var operands: [255]?Constant = undefined;
                const run_length = index - start + 1;
                @memcpy(operands[0..run_length], registers[a + start .. a + index + 1]);
                operands[run_length] = result;
                result = try scalar.concatenate(self.allocator, operands[0 .. run_length + 1], &self.string_budget);
                index = start;
                continue;
            }
            const method = self.findBinaryMetamethod("__concat", left, result);
            if (method == .nil) return self.typeFailure("attempt to concatenate a {s} value", .{diagnosticType(self.env, if (isConcatPrimitive(left)) result else left)});
            const acc = a + count;
            frame.registers.items[acc] = result;
            switch (try self.invokeOrPush(frame, acc, 1, "__concat", method, &.{ left, result }, .{ .concat = .{
                .a = @intCast(a),
                .count = @intCast(count),
                .pc = @intCast(pc),
                .index = @intCast(index),
                .acc = @intCast(acc),
            } })) {
                .value => |value| {
                    result = value;
                    continue;
                },
                .suspended => return null,
                .none => unreachable,
            }
        }
        return result;
    }

    /// Finish the instruction that was waiting on a metamethod frame. The
    /// callee results are already in the caller's registers.
    fn finishPendingOp(self: *Execution, frame: *Frame) anyerror!void {
        const pending = frame.pending_op orelse return;
        frame.pending_op = null;
        switch (pending) {
            .closing => |op| {
                frame.pc = op.pc;
                frame.open_top = op.top;
            },
            .unary => |op| frame.pc = @as(usize, op.pc) + 1,
            .binary => |op| frame.pc = @as(usize, op.pc) + 2,
            .compare => |op| {
                const raw = try readRegister(frame.registers.items, op.a);
                const condition = truthy(raw);
                frame.registers.items[op.a] = .nil;
                frame.pc = @as(usize, op.pc) + 1 + @as(usize, @intFromBool(condition != op.k));
            },
            .index => |op| {
                const value = try readRegister(frame.registers.items, op.a);
                try frame.ensureRegisters(self.env.heap(), @as(usize, op.a) + 1);
                frame.registers.items[op.a] = try self.env.ownValue(value);
                frame.pc = @as(usize, op.pc) + 1;
            },
            .newindex => |op| frame.pc = @as(usize, op.pc) + 1,
            .concat => |op| {
                const value = try readRegister(frame.registers.items, op.acc);
                const result = try self.concatContinue(frame, op.pc, op.a, op.count, op.index, value);
                if (result) |final| {
                    try frame.ensureRegisters(self.env.heap(), @as(usize, op.a) + 1);
                    frame.registers.items[op.a] = if (final == .string) .{ .string = try (try self.env.strings()).ownResult(final.string) } else final;
                    frame.pc = @as(usize, op.pc) + 1;
                }
            },
        }
    }

    fn bitwiseCompanion(self: *Execution, frame: *Frame, pc: usize, dest: usize, register: usize, right_register: ?usize) anyerror!?Constant {
        const proto = frame.function.prototype;
        const word = proto.code[pc + 1]; // Validated together with the operation.
        const kind = field(word, 0, 7);
        const event = field(word, 24, 8);
        var left = try readRegister(frame.registers.items, field(word, 7, 8));
        var right: Constant = switch (kind) {
            opcodes.mm_bin => try readRegister(frame.registers.items, field(word, 16, 8)),
            opcodes.mm_bin_k => proto.constants[field(word, 16, 8)],
            opcodes.mm_bin_i => .{ .integer = @as(i64, @intCast(field(word, 16, 8))) - 127 },
            else => unreachable,
        };
        const original_right = right;
        if (field(word, 15, 1) != 0) std.mem.swap(Constant, &left, &right);
        const name: []const u8 = switch (event) {
            13 => "__band",
            14 => "__bor",
            15 => "__bxor",
            16 => "__shl",
            17 => "__shr",
            else => unreachable,
        };
        const method = self.findBinaryMetamethod(name, left, right);
        if (method != .nil) {
            switch (try self.invokeOrPush(frame, dest, 1, name, method, &.{ left, right }, .{ .binary = .{
                .a = @intCast(dest),
                .pc = @intCast(pc),
            } })) {
                .value => |result| return result,
                .suspended => return null,
                .none => unreachable,
            }
        }
        // Preserve precise conversion errors (and register provenance) when no
        // metamethod is installed. Numeric strings are not a built-in shortcut.
        _ = try self.bitwiseOperand(frame, pc, register);
        if (right_register) |reg| _ = try self.bitwiseOperand(frame, pc, reg) else _ = try scalar.bitwiseInteger(original_right);
        return error.BitwiseTypeError;
    }

    fn locatedError(self: *Execution, proto: Prototype, pc: usize, detail: []const u8) anyerror {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const allocator = scratch.allocator();
        const source = if (proto.source_name) |name| @import("../frontend/parser.zig").shortSource(allocator, name) catch |err| return err else "?";
        const message = if (pc < proto.lines.len)
            std.fmt.allocPrint(allocator, "{s}:{d}: {s}", .{ source, proto.lines[pc], detail }) catch |err| return err
        else
            std.fmt.allocPrint(allocator, "{s}:?: {s}", .{ source, detail }) catch |err| return err;
        self.env.setError(.{ .string = message }) catch |err| return err;
        return error.LuaError;
    }

    fn namedOperandError(self: *Execution, proto: Prototype, pc: usize, operation: []const u8, value: Constant, name: CallName) anyerror {
        const detail = if (name.name) |label|
            std.fmt.allocPrint(self.allocator, "attempt to {s} a {s} value ({s} '{s}')", .{ operation, diagnosticType(self.env, value), name.what, label }) catch |err| return err
        else
            std.fmt.allocPrint(self.allocator, "attempt to {s} a {s} value", .{ operation, diagnosticType(self.env, value) }) catch |err| return err;
        defer self.allocator.free(detail);
        return self.locatedError(proto, pc, detail);
    }

    fn arithmeticTypeError(self: *Execution, proto: Prototype, pc: usize, value: Constant, register: ?usize) anyerror {
        const name = if (register) |slot| registerName(proto, pc, slot, 0) else CallName{};
        return self.namedOperandError(proto, pc, "perform arithmetic on", value, name);
    }

    fn arithmeticCompanion(self: *Execution, frame: *Frame, pc: usize, dest: usize) anyerror!?Constant {
        const proto = frame.function.prototype;
        const word = proto.code[pc + 1];
        const kind = field(word, 0, 7);
        const event = field(word, 24, 8);
        var left = try readRegister(frame.registers.items, field(word, 7, 8));
        var right: Constant = switch (kind) {
            opcodes.mm_bin => try readRegister(frame.registers.items, field(word, 16, 8)),
            opcodes.mm_bin_k => proto.constants[field(word, 16, 8)],
            opcodes.mm_bin_i => .{ .integer = @as(i64, @intCast(field(word, 16, 8))) - 127 },
            else => unreachable,
        };
        if (field(word, 15, 1) != 0) std.mem.swap(Constant, &left, &right);
        const names = [_][]const u8{ "__add", "__sub", "__mul", "__mod", "__pow", "__div", "__idiv" };
        const method = self.findBinaryMetamethod(names[event - 6], left, right);
        if (method != .nil) {
            switch (try self.invokeOrPush(frame, dest, 1, names[event - 6], method, &.{ left, right }, .{ .binary = .{
                .a = @intCast(dest),
                .pc = @intCast(pc),
            } })) {
                .value => |result| return result,
                .suspended => return null,
                .none => unreachable,
            }
        }
        // Preserve numeric-string coercion after explicit metamethod lookup.
        const op: u32 = opcodes.add + event - 6;
        const first: ?usize = field(word, 7, 8);
        const second: ?usize = if (kind == opcodes.mm_bin) field(word, 16, 8) else null;
        const swapped = field(word, 15, 1) != 0;
        const l = scalar.arithmeticNumber(left) catch return self.arithmeticTypeError(proto.*, pc, left, if (swapped) second else first);
        const r = scalar.arithmeticNumber(right) catch return self.arithmeticTypeError(proto.*, pc, right, if (swapped) first else second);
        return if (l == .integer and r == .integer and op != opcodes.div and op != opcodes.pow)
            .{ .integer = try scalar.integerArithmetic(op, l.integer, r.integer) }
        else
            .{ .number = scalar.floatArithmetic(op, try scalar.numericFloat(l), try scalar.numericFloat(r)) };
    }

    /// Comparisons do not store their result in a register (the following
    /// JMP/LFALSESKIP consumes it), so deliver the metamethod result to a
    /// spare slot after the frame's live registers instead of clobbering an
    /// operand.
    fn comparisonResultSlot(self: *Execution, frame: *Frame) !u16 {
        const index = frame.registers.items.len;
        try frame.ensureRegisters(self.env.heap(), index + 1);
        return @intCast(index);
    }

    fn compareAt(self: *Execution, frame: *Frame, pc: usize, op: u32, k: bool, left: Constant, right: Constant) anyerror!?bool {
        if (op == opcodes.eq or op == opcodes.eq_k or op == opcodes.eq_i) {
            if (try scalar.comparison(op, left, right)) return true;
            if (op != opcodes.eq or std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
            if (left != .table and left != .userdata) return false;
            const method = self.findBinaryMetamethod("__eq", left, right);
            if (method == .nil) return false;
            const slot = try self.comparisonResultSlot(frame);
            switch (try self.invokeOrPush(frame, slot, 1, "__eq", method, &.{ left, right }, .{ .compare = .{
                .a = slot,
                .pc = @intCast(pc),
                .k = k,
            } })) {
                .value => |value| return truthy(value),
                .suspended => return null,
                .none => unreachable,
            }
        }
        if ((left == .string and right == .string) or
            ((left == .integer or left == .number) and (right == .integer or right == .number)))
            return @as(?bool, try scalar.comparison(op, left, right));
        const reversed = op == opcodes.gt_i or op == opcodes.ge_i;
        const use_le = op == opcodes.le or op == opcodes.le_i or op == opcodes.ge_i;
        const l = if (reversed) right else left;
        const r = if (reversed) left else right;
        const name: []const u8 = if (use_le) "__le" else "__lt";
        const method = self.findBinaryMetamethod(name, l, r);
        if (method == .nil) return self.comparisonTypeError(l, r);
        const slot = try self.comparisonResultSlot(frame);
        switch (try self.invokeOrPush(frame, slot, 1, name, method, &.{ l, r }, .{ .compare = .{
            .a = slot,
            .pc = @intCast(pc),
            .k = k,
        } })) {
            .value => |value| return truthy(value),
            .suspended => return null,
            .none => unreachable,
        }
    }

    fn compare(self: *Execution, op: u32, left: Constant, right: Constant) anyerror!bool {
        if (op == opcodes.eq or op == opcodes.eq_k or op == opcodes.eq_i) {
            if (try scalar.comparison(op, left, right)) return true;
            if (op != opcodes.eq or std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
            if (left != .table and left != .userdata) return false;
            if (try self.binaryMetamethod("__eq", left, right)) |value| return truthy(value);
            return false;
        }
        if ((left == .string and right == .string) or
            ((left == .integer or left == .number) and (right == .integer or right == .number)))
            return scalar.comparison(op, left, right);
        const reversed = op == opcodes.gt_i or op == opcodes.ge_i;
        const name: []const u8 = if (op == opcodes.le or op == opcodes.le_i or op == opcodes.ge_i) "__le" else "__lt";
        if (try self.binaryMetamethod(name, if (reversed) right else left, if (reversed) left else right)) |value|
            return truthy(value);
        return self.comparisonTypeError(if (reversed) right else left, if (reversed) left else right);
    }

    fn concat(self: *Execution, registers: []const ?Constant) anyerror!Constant {
        var all_primitive = true;
        for (registers) |slot| {
            const value = slot orelse return error.UninitializedRegister;
            if (value != .string and value != .integer and value != .number) all_primitive = false;
        }
        if (all_primitive) return scalar.concatenate(self.allocator, registers, &self.string_budget);
        var result = registers[registers.len - 1].?;
        var index = registers.len - 1;
        while (index != 0) {
            index -= 1;
            const left = registers[index].?;
            if ((left == .string or left == .integer or left == .number) and
                (result == .string or result == .integer or result == .number))
            {
                // Join the whole primitive run once, just as on the fast path.
                // Pairwise rebuilding would turn a long mixed concat quadratic.
                var start = index;
                while (start > 0) {
                    const preceding = registers[start - 1].?;
                    if (preceding != .string and preceding != .integer and preceding != .number) break;
                    start -= 1;
                }
                var operands: [255]?Constant = undefined;
                const count = index - start + 1;
                @memcpy(operands[0..count], registers[start .. index + 1]);
                operands[count] = result;
                result = try scalar.concatenate(self.allocator, operands[0 .. count + 1], &self.string_budget);
                index = start;
            } else result = (try self.binaryMetamethod("__concat", left, result)) orelse return self.typeFailure("attempt to concatenate a {s} value", .{diagnosticType(self.env, if (isConcatPrimitive(left)) result else left)});
        }
        return result;
    }

    fn bitwiseOperand(self: *Execution, frame: *Frame, pc: usize, register: usize) !i64 {
        const value = try readRegister(frame.registers.items, register);
        return scalar.bitwiseInteger(value) catch |err| {
            if (err == error.BitwiseTypeError) return self.typeFailure("attempt to perform bitwise operation on a {s} value", .{diagnosticType(self.env, value)});
            if (err != error.NotInteger) return err;
            const proto = frame.function.prototype;
            const info = registerName(proto.*, pc, register, 0);
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const allocator = scratch.allocator();
            const detail = if (info.name) |name|
                try std.fmt.allocPrint(allocator, "number ({s} '{s}') has no integer representation", .{ info.what, name })
            else
                "number has no integer representation";
            return self.locatedError(proto.*, pc, detail);
        };
    }

    fn call(self: *Execution, frame: *Frame, pc: usize, a: usize, b: usize, c: usize, top: ?usize, tail: bool) anyerror!Completion {
        const heap = self.env.heap();
        var callee = try readRegister(frame.registers.items, a);
        const count = if (b == 0) try openCount(top, a + 1) else b - 1;
        const site = CallSite{ .frame = frame, .pc = pc, .base = a, .expected = if (c == 0) null else c - 1, .tail = tail, .argument_end = a + 1 + count };
        try transferRegisters(heap, self.transfer, frame.registers.items, a + 1, count);
        // A CALL establishes the stack top. Registers left by prior expressions
        // above its argument window no longer keep weak keys or values alive.
        if (field(frame.function.prototype.code[pc], 0, 7) != opcodes.tfor_call)
            @memset(frame.registers.items[site.argument_end..], null);
        var prefixes: usize = 0;
        var handlers: [128]?Constant = undefined;
        // pcall(pcall, ...) creates nested boundaries without recursive native
        // calls. Every wrapper removes one argument, so this loop is bounded.
        var call_chain: usize = 0;
        while (true) {
            if (callee == .native and callee.native == pairsCall and self.transfer.items.len != 0) {
                const method = metamethod(self.env, self.transfer.items[0], "__pairs");
                if (method != .nil) {
                    if (call_chain >= 128) return self.callFailure(site, handlers[0..prefixes], error.CallDepthExceeded);
                    call_chain += 1;
                    self.transfer.shrinkRetainingCapacity(1);
                    callee = method;
                    continue;
                }
            }
            if (prefixes != 0) {
                var depth = self.handler_depth;
                for (self.stack.items) |active| depth += active.protected_prefixes;
                if (depth + prefixes >= max_resume_depth)
                    return self.callFailure(site, handlers[0..prefixes], error.NativeCallDepthExceeded);
            }
            if (callee != .function and callee != .native) {
                const method = metamethod(self.env, callee, "__call");
                if (method == .nil) break;
                if (call_chain >= 15) return self.callFailure(site, handlers[0..prefixes], error.CallChainLimit);
                call_chain += 1;
                if (self.transfer.items.len >= max_values) return self.callFailure(site, handlers[0..prefixes], error.ArgumentLimitExceeded);
                self.transfer.insert(heap, 0, callee) catch |err| return self.callFailure(site, handlers[0..prefixes], err);
                callee = method;
                continue;
            }
            if (callee == .native and callee.native == protectedCallWithHandler) {
                if (self.transfer.items.len < 2)
                    return self.callFailure(site, handlers[0..prefixes], error.ArgumentLimitExceeded);
                if (prefixes >= 128) return self.callFailure(site, handlers[0..prefixes], error.CallDepthExceeded);
                handlers[prefixes] = self.transfer.items[1];
                prefixes += 1;
                _ = self.transfer.orderedRemove(1);
                callee = self.transfer.orderedRemove(0);
                continue;
            }
            if (callee != .native or callee.native != protectedCall) break;
            if (self.transfer.items.len == 0) {
                self.env.setError(.{ .string = "bad argument #1 to 'pcall' (value expected)" }) catch |err|
                    return self.callFailure(site, handlers[0..prefixes], err);
                return self.callFailure(site, handlers[0..prefixes], error.LuaError);
            }
            if (prefixes >= 128) return self.callFailure(site, handlers[0..prefixes], error.CallDepthExceeded);
            handlers[prefixes] = null;
            prefixes += 1;
            callee = self.transfer.orderedRemove(0);
        }
        if (callee != .function and callee != .native) {
            const info = if (prefixes == 0 and call_chain == 0)
                resolveCallName(frame.function.prototype.*, pc, a)
            else
                CallName{};
            const message = if (info.name) |name|
                try std.fmt.allocPrint(self.allocator, "attempt to call a {s} value ({s} '{s}')", .{ diagnosticType(self.env, callee), info.what, name })
            else
                try std.fmt.allocPrint(self.allocator, "attempt to call a {s} value", .{diagnosticType(self.env, callee)});
            defer self.allocator.free(message);
            if (prefixes == 0 and (frame.function.prototype.source_name != null or frame.function.prototype.lines.len != 0))
                return self.callFailure(site, handlers[0..prefixes], self.locatedError(frame.function.prototype.*, pc, message));
            self.env.setError(.{ .string = message }) catch |err| return self.callFailure(site, handlers[0..prefixes], err);
            return self.callFailure(site, handlers[0..prefixes], error.LuaError);
        }
        const Base = @import("stdlib/base.zig").Library(@import("vm.zig"));
        const is_dofile = callee == .native and callee.native == Base.doFile;
        if (is_dofile) {
            // Keep the loaded chunk on this coroutine's stack. The native
            // loader only opens and compiles it before the second CALL.
            const Dispatcher = struct {
                const code = [_]u32{
                    opcodes.move | (1 << 7),
                    opcodes.load_k,
                    opcodes.call | (2 << 16) | (2 << 24),
                    opcodes.call | (1 << 16),
                    opcodes.@"return",
                };
                const constants = [_]Constant{.{ .native = Base.doFileLoader }};
                const prototype: Prototype = .{
                    .code = @constCast(&code),
                    .constants = @constCast(&constants),
                    .max_stack = 2,
                    .parameter_count = 1,
                    .flags = 0,
                    .upvalue_count = 0,
                    .child_count = 0,
                };
            };
            callee = .{ .function = self.env.newFunction(&Dispatcher.prototype) catch |err| return self.callFailure(site, handlers[0..prefixes], err) };
        }
        if (callee == .native) self.fireNativeHook("call", callee, self.transfer.items, 1) catch |err| return self.callFailure(site, handlers[0..prefixes], err);
        if (callee == .native and callee.native == coroutineYield) {
            const thread = self.env.current_thread;
            if (thread == null or thread.?.is_main) {
                try self.env.setError(.{ .string = "attempt to yield from outside a coroutine" });
                return self.callFailure(site, handlers[0..prefixes], error.LuaError);
            }
            if (thread.?.state == null or self.stack != &thread.?.state.?.stack) {
                try self.env.setError(.{ .string = "attempt to yield across a native-call boundary" });
                return self.callFailure(site, handlers[0..prefixes], error.LuaError);
            }
            if (tail) try self.closeFrame(frame, 0, null);
            thread.?.pending = .{ .site = site, .prefixes = prefixes };
            @memcpy(thread.?.pending.?.handlers[0..prefixes], handlers[0..prefixes]);
            return error.CoroutineYield;
        }
        if (callee == .native) {
            if (tail) try self.closeFrame(frame, 0, null);
            self.native_output.clearRetainingCapacity();
            // Native temporaries cannot accumulate after a caught failure.
            // Results are promoted before this scope releases their buffers.
            // Back this scope directly, not with the execution arena: arena
            // alignment gaps can prevent a parent arena from reclaiming blocks.
            var native_arena = std.heap.ArenaAllocator.init(self.env.allocator);
            defer native_arena.deinit();
            defer self.native_output.clearRetainingCapacity();
            var context: NativeContext = .{
                .environment = self.env,
                .allocator = native_arena.allocator(),
                .output = self.native_output,
                .execution = self,
                .protected_handlers = handlers[0..prefixes],
                .call_site = .{ .pc = pc, .base = a, .protected = prefixes != 0 },
            };
            const returned = callee.native(&context, self.transfer.items) catch |err| {
                if (err == error.CoroutineClosed) return err;
                if (frame.owner) |thread| {
                    thread.failed_native_name = resolveCallName(frame.function.prototype.*, pc, a).name;
                }
                return self.callFailure(site, handlers[0..prefixes], err);
            };
            const args_start = @intFromPtr(self.transfer.items.ptr);
            const result_start = @intFromPtr(returned.ptr);
            const first_result = if (returned.len != 0 and result_start >= args_start and
                result_start - args_start < self.transfer.items.len * @sizeOf(Constant))
                (result_start - args_start) / @sizeOf(Constant) + 1
            else
                self.transfer.items.len + 1;
            self.fireNativeHook("return", callee, returned, first_result) catch |err| return self.callFailure(site, handlers[0..prefixes], err);
            if (returned.len > max_values) return self.callFailure(site, handlers[0..prefixes], error.ResultLimitExceeded);
            // Native results may borrow temporary buffers. Publish immutable
            // session values before they reach registers, captures, or tables.
            const owned = self.allocator.alloc(Constant, returned.len) catch |err|
                return self.callFailure(site, handlers[0..prefixes], err);
            defer self.allocator.free(owned);
            for (returned, 0..) |value, index| {
                owned[index] = if (value == .string) .{
                    .string = (try self.env.strings()).ownResult(value.string) catch |err|
                        return self.callFailure(site, handlers[0..prefixes], err),
                } else value;
            }
            return self.deliver(site, prefixes, owned, handlers[0..prefixes]) catch |err|
                self.callFailure(site, handlers[0..prefixes], err);
        }
        if (tail) {
            const inherited = frame.protected_prefixes;
            if (inherited + prefixes > 128)
                return self.callFailure(site, handlers[0..prefixes], error.CallDepthExceeded);
            try self.closeFrame(frame, 0, null);
            try frame.protected_handlers.resize(heap, inherited + prefixes);
            // Reset only clears protection after all allocations succeed.
            frame.reset(heap, callee.function, self.transfer.items, frame.return_base, frame.return_count) catch |err|
                return self.callFailure(site, handlers[0..prefixes], err);
            frame.tail_called = true;
            frame.native_frame = is_dofile;
            frame.protected_prefixes = inherited + prefixes;
            @memcpy(frame.protected_handlers.items[inherited..][0..prefixes], handlers[0..prefixes]);
        } else {
            frame.pc = pc + 1;
            pushFrame(heap, self.stack, self.pool, callee.function, self.transfer.items, a, site.expected) catch |err|
                return self.callFailure(site, handlers[0..prefixes], err);
            const pushed = self.stack.items[self.stack.items.len - 1];
            pushed.protected_handlers.resize(heap, prefixes) catch |err| {
                _ = self.stack.pop();
                recycleFrame(heap, self.pool, pushed);
                return self.callFailure(site, handlers[0..prefixes], err);
            };
            pushed.native_frame = is_dofile;
            pushed.protected_prefixes = prefixes;
            @memcpy(pushed.protected_handlers.items[0..prefixes], handlers[0..prefixes]);
            pushed.call_pc = pc;
            pushed.owner = frame.owner;
        }
        try self.fireTransferHook(if (tail) "tail call" else "call", 1, callee.function.prototype.parameter_count);
        return .resumed;
    }

    fn deliver(self: *Execution, site: CallSite, prefixes: usize, returned: []const Constant, handlers: []const ?Constant) anyerror!Completion {
        const heap = self.env.heap();
        if (site.tail) {
            if (site.frame.protected_prefixes + prefixes > 128) return error.CallDepthExceeded;
            const inherited = site.frame.protected_prefixes;
            try site.frame.protected_handlers.resize(heap, inherited + prefixes);
            site.frame.protected_prefixes += prefixes;
            @memcpy(site.frame.protected_handlers.items[inherited..][0..prefixes], handlers);
            errdefer site.frame.protected_prefixes = inherited;
            return finishFrame(heap, self.env, self.stack, self.pool, self.protected_output, self.transfer, returned, self);
        }
        const values = try prefixResults(heap, self.protected_output, self.transfer, prefixes, returned, site.expected);
        try storeResults(heap, site.frame, site.base, site.expected, values);
        const first_unused = site.base + (site.expected orelse values.len);
        if (first_unused < site.argument_end)
            @memset(site.frame.registers.items[first_unused..site.argument_end], null);
        self.transfer.clearRetainingCapacity();
        self.protected_output.clearRetainingCapacity();
        site.frame.pc = site.pc + 1;
        return .resumed;
    }

    fn callFailure(self: *Execution, site: CallSite, handlers: []const ?Constant, err: anyerror) anyerror!Completion {
        if (handlers.len == 0) return err;
        return self.deliver(site, 0, try self.protectedFailure(err, handlers), &.{});
    }

    fn protectedFailure(self: *Execution, err: anyerror, handlers: []const ?Constant) ![]const Constant {
        var value = try self.errorValue(err);
        const trace = self.failed_close_trace;
        self.failed_close_trace = null;
        self.handler_trace = trace;
        defer {
            self.handler_trace = null;
            if (trace) |text| self.allocator.free(text);
        }
        if (handlers[handlers.len - 1]) |handler| {
            // Each failed handler nests another protected invocation. Dispatch
            // those invocations iteratively so they do not consume Zig stack.
            const inherited = self.handler_depth;
            defer self.handler_depth = inherited;
            var depth = inherited + self.native_depth;
            while (depth < max_resume_depth + max_resume_depth / 8) : (depth += 1) {
                self.handler_depth = depth + 1;
                if (depth == max_resume_depth) value = .{ .string = runtimeErrorMessage(error.NativeCallDepthExceeded) };
                value = self.invokeOne(handler, &.{value}) catch |handler_error| {
                    self.handler_trace = null;
                    value = try self.errorValue(handler_error);
                    continue;
                };
                break;
            } else value = .{ .string = "error in error handling" };
        }
        value = try self.env.ownValue(if (value == .nil) .{ .string = "<no error object>" } else value);
        self.env.clearError();
        self.protected_output.clearRetainingCapacity();
        try self.protected_output.ensureTotalCapacity(self.env.heap(), handlers.len + 1);
        for (0..handlers.len - 1) |_| self.protected_output.appendAssumeCapacity(.{ .boolean = true });
        self.protected_output.appendAssumeCapacity(.{ .boolean = false });
        self.protected_output.appendAssumeCapacity(value);
        return self.protected_output.items;
    }

    fn startYieldableClose(self: *Execution, frame: *Frame, base: usize, top: ?usize, cause: ?anyerror) anyerror!bool {
        const thread = self.thread_state_owner orelse return false;
        if (thread.status != .running or std.mem.indexOfScalar(bool, frame.to_be_closed[base..], true) == null) return false;
        try frame.close(self.env, base);
        var index = frame.to_be_closed.len;
        while (index > base) {
            index -= 1;
            if (!frame.to_be_closed[index]) continue;
            const value = try readRegister(frame.registers.items, index);
            const method = metamethod(self.env, value, "__close");
            const reason = if (cause) |err| try self.errorValue(err) else null;
            const args = [_]Constant{ value, reason orelse .nil };
            const count: usize = if (reason == null) 1 else 2;
            if (method == .native and method.native == coroutineYield) {
                frame.to_be_closed[index] = false;
                frame.open_top = top;
                self.transfer.clearRetainingCapacity();
                try self.transfer.appendSlice(self.env.heap(), args[0..count]);
                frame.unwind_reason = reason;
                return error.CoroutineYield;
            }
            if (method != .function) return false;
            frame.to_be_closed[index] = false;
            frame.unwind_reason = reason;
            _ = try self.invokeOrPush(frame, 0, 0, "__close", method, args[0..count], .{ .closing = .{ .pc = frame.pc, .top = top } });
            return true;
        }
        return false;
    }

    fn markClosing(self: *Execution, frame: *Frame, index: usize) !void {
        const value = try readRegister(frame.registers.items, index);
        if (!truthy(value)) return;
        if (metamethod(self.env, value, "__close") == .nil) {
            const proto = frame.function.prototype.*;
            const name = registerName(proto, @min(frame.pc + 1, proto.code.len), index, 0).name orelse "?";
            const detail = try std.fmt.allocPrint(self.allocator, "variable '{s}' got a non-closable value", .{name});
            defer self.allocator.free(detail);
            return self.locatedError(proto, frame.pc, detail);
        }
        frame.to_be_closed[index] = true;
    }

    fn errorValue(self: *Execution, err: anyerror) !Constant {
        return self.env.ownValue(if (err == error.LuaError and self.env.last_error != null)
            self.env.last_error.?
        else
            .{ .string = runtimeErrorMessage(err) });
    }

    fn closeFrame(self: *Execution, frame: *Frame, base: usize, cause: ?anyerror) anyerror!void {
        var failure: ?anyerror = null;
        frame.close(self.env, base) catch |err| {
            failure = err;
        };
        if (std.mem.indexOfScalar(bool, frame.to_be_closed[base..], true) == null) {
            if (failure) |err| return err;
            return;
        }
        const initial_error: ?anyerror = if (failure != null) failure else cause;
        var reason: Constant = if (initial_error) |err| try self.errorValue(err) else .nil;
        const start = self.native_roots.items.len;
        try self.native_roots.append(self.env.heap(), reason);
        defer self.native_roots.shrinkRetainingCapacity(start);
        var index = frame.to_be_closed.len;
        while (index > base) {
            index -= 1;
            if (!frame.to_be_closed[index]) continue;
            frame.to_be_closed[index] = false;
            const value = try readRegister(frame.registers.items, index);
            const arguments = [_]Constant{ value, reason };
            const count: usize = if (cause != null or failure != null) 2 else 1;
            const method = metamethod(self.env, value, "__close");
            self.dispatching_close = true;
            defer self.dispatching_close = false;
            if (method != .function and method != .native and metamethod(self.env, method, "__call") == .nil) {
                const detail = try std.fmt.allocPrint(self.allocator, "attempt to call a {s} value (metamethod 'close')", .{diagnosticType(self.env, method)});
                defer self.allocator.free(detail);
                failure = self.locatedError(frame.function.prototype.*, frame.pc, detail);
                reason = try self.errorValue(failure.?);
                self.native_roots.items[start] = reason;
                continue;
            }
            _ = self.invokeOne(method, arguments[0..count]) catch |err| {
                if (err == error.CoroutineYield) {
                    failure = error.LuaError;
                    reason = try self.env.ownValue(.{ .string = "attempt to yield from a closing coroutine" });
                } else {
                    failure = err;
                    reason = try self.errorValue(err);
                }
                self.native_roots.items[start] = reason;
                continue;
            };
        }
        if (cause != null or failure != null) try self.env.setError(reason);
        if (failure) |err| return err;
    }

    fn recover(self: *Execution, err: anyerror) anyerror!Completion {
        var active = err;
        var index = self.stack.items.len;
        while (index != 0) {
            index -= 1;
            const frame = self.stack.items[index];
            if (frame.protected_prefixes == 0) continue;
            self.unwinding_to = index;
            defer self.unwinding_to = null;
            while (self.stack.items.len > index + 1) {
                const discarded = self.stack.items[self.stack.items.len - 1];
                discarded.unwind_reason = null;
                if (try self.startYieldableClose(discarded, 0, null, active)) return .resumed;
                self.closeFrame(discarded, 0, active) catch |closing_error| {
                    active = closing_error;
                };
                _ = self.stack.pop();
                recycleFrame(self.env.heap(), self.pool, discarded);
            }
            frame.unwind_reason = null;
            if (try self.startYieldableClose(frame, 0, null, active)) return .resumed;
            self.closeFrame(frame, 0, active) catch |closing_error| {
                active = closing_error;
            };
            self.unwinding_to = null;
            const prefixes = frame.protected_prefixes;
            const values = try self.protectedFailure(active, frame.protected_handlers.items[0..prefixes]);
            frame.protected_prefixes = 0;
            return finishFrame(self.env.heap(), self.env, self.stack, self.pool, self.protected_output, self.transfer, values, self);
        }
        if (self.parent) |caller| {
            if (caller.dispatching_close and self.has_callback_dispatch and self.stack.items.len > 1) {
                const callback = self.stack.items[1];
                const proto = callback.function.prototype;
                const source = try @import("../frontend/parser.zig").shortSource(caller.allocator, proto.source_name orelse "?");
                const pc = callback.pc -| 1;
                const trace = try std.fmt.allocPrint(caller.allocator, "\n\t{s}:{d}: in metamethod 'close'", .{ source, if (pc < proto.lines.len) proto.lines[pc] else 0 });
                if (caller.failed_close_trace) |old| caller.allocator.free(old);
                caller.failed_close_trace = trace;
            }
        }
        if (@import("builtin").is_test and self.native_depth == 0 and self.parent == null) {
            for (self.stack.items[self.stack.items.len -| 8..]) |frame| {
                std.debug.print("Uncaught {s}: PC {d}, parameters={d}\n", .{ @errorName(err), frame.pc, frame.function.prototype.parameter_count });
                for (frame.registers.items[0..frame.function.prototype.parameter_count]) |slot| {
                    if (slot) |value| {
                        var buffer: [64]u8 = undefined;
                        std.debug.print("  argument: {s}\n", .{valueText(&buffer, value) catch "?"});
                    }
                }
            }
        }
        if (self.env.current_thread) |thread| {
            if (active == error.LuaError and thread.state != null and self.stack == &thread.state.?.stack) return active;
        }
        var remaining = self.stack.items.len;
        while (remaining != 0) {
            remaining -= 1;
            self.closeFrame(self.stack.items[remaining], 0, active) catch |closing_error| {
                active = closing_error;
            };
        }
        return active;
    }
};

const Completion = union(enum) { root: ?Constant, resumed };

fn runtimeErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.CallChainLimit => "'__call' chain too long",
        error.CallTypeError => "attempt to call a non-function value",
        error.ArithmeticTypeError => "attempt to perform arithmetic on a non-number value",
        error.IntegerDivisionByZero => "attempt to divide by zero",
        error.IntegerModuloByZero => "attempt to perform 'n%0'",
        error.NotInteger => "number has no integer representation",
        error.TableTypeError => "attempt to index a non-table value",
        error.IndexChainLimit => "'__index' chain too long; possible loop",
        error.NewIndexChainLimit => "'__newindex' chain too long; possible loop",
        error.LengthTypeError => "attempt to get length of an unsupported value",
        error.NilTableKey => "table index is nil",
        error.NaNTableKey => "table index is NaN",
        error.ForStepZero => "'for' step is zero",
        error.CallDepthExceeded => "stack overflow",
        error.NativeCallDepthExceeded => "C stack overflow",
        error.InvalidToStringResult => "'__tostring' must return a string",
        error.InvalidNextKey => "invalid key to 'next'",
        else => @errorName(err),
    };
}

fn rootResult(value: ?Constant, environment: ?*Environment) !?Constant {
    if (value) |result| {
        if (environment == null and (result == .table or result == .function or result == .userdata or result == .thread))
            return error.MissingEnvironment;
    }
    return value;
}

fn storeResults(heap: std.mem.Allocator, frame: *Frame, base: usize, expected: ?usize, returned: []const Constant) !void {
    const wanted = expected orelse returned.len;
    try frame.ensureRegisters(heap, base + wanted);
    for (0..wanted) |index|
        frame.registers.items[base + index] = if (index < returned.len) returned[index] else .nil;
    frame.open_top = if (expected == null) base + wanted else null;
}

fn prefixResults(heap: std.mem.Allocator, output: *std.ArrayList(Constant), scratch: *std.ArrayList(Constant), prefixes: usize, returned: []const Constant, expected: ?usize) ![]const Constant {
    const count = @min(expected orelse max_values + 1, prefixes + returned.len);
    if (count > max_values) return error.ResultLimitExceeded;
    if (prefixes == 0) return returned[0..count];
    const used_prefixes = @min(count, prefixes);
    var values = returned[0 .. count - used_prefixes];
    if (values.len != 0 and output.items.len != 0 and values.ptr == output.items.ptr) {
        scratch.clearRetainingCapacity();
        try scratch.appendSlice(heap, values);
        values = scratch.items;
    }
    output.clearRetainingCapacity();
    try output.ensureTotalCapacity(heap, count);
    for (0..used_prefixes) |_| output.appendAssumeCapacity(.{ .boolean = true });
    output.appendSliceAssumeCapacity(values);
    return output.items;
}

fn finishFrame(heap: std.mem.Allocator, env: *Environment, stack: *std.ArrayList(*Frame), pool: *std.ArrayList(*Frame), output: *std.ArrayList(Constant), scratch: *std.ArrayList(Constant), returned: []const Constant, execution: *Execution) !Completion {
    const frame = stack.items[stack.items.len - 1];
    const expected = frame.return_count;
    const values = try prefixResults(heap, output, scratch, frame.protected_prefixes, returned, expected);
    _ = env;
    try execution.closeFrame(frame, 0, null);
    if (!frame.hook_suppressed and !(execution.has_callback_dispatch and stack.items.len == 1)) {
        const code = frame.function.prototype.code;
        const base = if (frame.pc < code.len) field(code[frame.pc], 7, 8) else 0;
        try execution.fireTransferHook("return", base + 1, returned.len);
    }
    // Keep the callee (and its protected boundary) alive until delivery succeeds.
    if (stack.items.len > 1)
        try storeResults(heap, stack.items[stack.items.len - 2], frame.return_base, expected, values);
    if (stack.items.len == 1) {
        if (values.ptr != scratch.items.ptr) {
            try scratch.ensureTotalCapacity(heap, values.len);
            scratch.clearRetainingCapacity();
            scratch.appendSliceAssumeCapacity(values);
        } else scratch.shrinkRetainingCapacity(values.len);
    }
    _ = stack.pop();
    frame.pending_op = null;
    recycleFrame(heap, pool, frame);
    if (stack.items.len == 0)
        return .{ .root = if (scratch.items.len == 0) null else scratch.items[0] };
    // A metamethod/iterator frame just returned: finish the instruction the
    // caller had interrupted before executing its next opcode.
    const caller = stack.items[stack.items.len - 1];
    if (caller.pending_op != null) try execution.finishPendingOp(caller);
    return .resumed;
}

fn pushFrame(heap: std.mem.Allocator, stack: *std.ArrayList(*Frame), pool: *std.ArrayList(*Frame), function: *const Closure, args: []const Constant, base: usize, count: ?usize) !void {
    if (stack.items.len >= max_call_frames) return error.CallDepthExceeded;
    if (args.len > max_values) return error.ArgumentLimitExceeded;
    const frame = pool.pop() orelse blk: {
        const created = try heap.create(Frame);
        created.* = .{ .function = function };
        break :blk created;
    };
    errdefer {
        frame.deinit(heap);
        heap.destroy(frame);
    }
    try frame.reset(heap, function, args, base, count);
    frame.owner = null;
    try stack.append(heap, frame);
}

fn recycleFrame(heap: std.mem.Allocator, pool: *std.ArrayList(*Frame), frame: *Frame) void {
    pool.append(heap, frame) catch {
        frame.deinit(heap);
        heap.destroy(frame);
    };
}

fn openCount(top: ?usize, base: usize) !usize {
    const end = top orelse return error.MissingOpenResults;
    if (end < base or end > max_values) return error.InvalidOpenResults;
    return end - base;
}

fn transferRegisters(heap: std.mem.Allocator, buffer: *std.ArrayList(Constant), registers: []const ?Constant, base: usize, count: usize) !void {
    if (count > max_values or (count != 0 and (base > registers.len or count > registers.len - base)))
        return error.InvalidRegister;
    buffer.clearRetainingCapacity();
    try buffer.ensureTotalCapacity(heap, count);
    for (0..count) |index| buffer.appendAssumeCapacity(try readRegister(registers, base + index));
}

fn readRegister(registers: []const ?Constant, index: usize) !Constant {
    return registers[index] orelse error.UninitializedRegister;
}

fn requireTable(value: Constant) !*Table {
    return if (value == .table) value.table else error.TableTypeError;
}

// Lua 5.5 forprep/forloop use three slots: count-or-limit, step, and index.
fn forPrep(execution: *Execution, registers: []?Constant, a: usize) !bool {
    const initial = try readRegister(registers, a);
    const limit = try readRegister(registers, a + 1);
    const step = try readRegister(registers, a + 2);
    if (initial == .integer and step == .integer) {
        const start = initial.integer;
        const increment = step.integer;
        if (increment == 0) return error.ForStepZero;
        const end: i64 = if (limit == .integer) limit.integer else blk: {
            const n = scalar.numericFloat(limit) catch return execution.typeFailure("bad 'for' limit (number expected, got {s})", .{diagnosticType(execution.env, limit)});
            const rounded = if (increment > 0) @floor(n) else @ceil(n);
            if (rounded >= -0x1p63 and rounded < 0x1p63) break :blk @intFromFloat(rounded);
            if (n > 0) {
                if (increment < 0) return true;
                break :blk std.math.maxInt(i64);
            } else {
                if (increment > 0) return true;
                break :blk std.math.minInt(i64);
            }
        };
        if (if (increment > 0) start > end else start < end) return true;
        const count: u64 = if (increment > 0)
            (@as(u64, @bitCast(end)) -% @as(u64, @bitCast(start))) / @as(u64, @intCast(increment))
        else
            (@as(u64, @bitCast(start)) -% @as(u64, @bitCast(end))) / (0 -% @as(u64, @bitCast(increment)));
        registers[a] = .{ .integer = @bitCast(count) };
        registers[a + 1] = step;
        registers[a + 2] = initial;
    } else {
        const start = scalar.numericFloat(initial) catch return execution.typeFailure("bad 'for' initial value (number expected, got {s})", .{diagnosticType(execution.env, initial)});
        const end = scalar.numericFloat(limit) catch return execution.typeFailure("bad 'for' limit (number expected, got {s})", .{diagnosticType(execution.env, limit)});
        const increment = scalar.numericFloat(step) catch return execution.typeFailure("bad 'for' step (number expected, got {s})", .{diagnosticType(execution.env, step)});
        if (increment == 0) return error.ForStepZero;
        if (if (increment > 0) end < start else start < end) return true;
        registers[a] = .{ .number = end };
        registers[a + 1] = .{ .number = increment };
        registers[a + 2] = .{ .number = start };
    }
    return false;
}

fn forLoop(registers: []?Constant, a: usize) !bool {
    const count = try readRegister(registers, a);
    const step = try readRegister(registers, a + 1);
    const index = try readRegister(registers, a + 2);
    if (step == .integer) {
        if (count != .integer or index != .integer or step.integer == 0) return error.InvalidForState;
        const remaining: u64 = @bitCast(count.integer);
        if (remaining == 0) return false;
        registers[a] = .{ .integer = @bitCast(remaining - 1) };
        registers[a + 2] = .{ .integer = index.integer +% step.integer };
        return true;
    }
    if (step != .number or count != .number or index != .number or step.number == 0) return error.InvalidForState;
    const next = index.number + step.number;
    if (if (step.number > 0) next <= count.number else next >= count.number) {
        registers[a + 2] = .{ .number = next };
        return true;
    }
    return false;
}

test {
    _ = @import("heap.zig");
    _ = @import("stdlib/io.zig");
    _ = @import("stdlib/os.zig");
    _ = @import("collector_tests.zig");
    _ = @import("../testing/tripwire.zig");
    _ = @import("environment.zig");
    _ = @import("frame.zig");
    _ = @import("table.zig");
    _ = @import("reader.zig");
    _ = @import("opcodes.zig");
    _ = @import("validation.zig");
    _ = @import("call_names.zig");
    _ = @import("scalar.zig");
    _ = @import("test_output.zig");
    _ = @import("vm_tests.zig");
    _ = @import("stdlib_tests.zig");
    _ = @import("suite_tests.zig");
    _ = @import("../frontend/readonly.zig");
}
