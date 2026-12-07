//! Bounded reader and small register VM for Lua 5.5 binary chunks.
const std = @import("std");

// Match Lua's luai_numpow/libm behavior at overflow and underflow boundaries.
// This native runtime already links libc; a Wasm host needs the same contract.
extern "c" fn pow(f64, f64) f64;

pub const max_chunk_bytes: usize = 16 * 1024 * 1024;
pub const max_values = @import("limits.zig").max_values;
/// Lua frames live on the heap; this is independent of host callback nesting.
pub const max_call_frames: usize = 1024;
/// Mirrors Lua's LUAI_MAXCCALLS: each nested coroutine resume consumes host
/// stack, so the chain must be bounded with a catchable error.
pub const max_resume_depth: usize = 200;
const max_items: usize = 1_000_000;
const max_saved_strings: usize = 262_144;
const max_source_line: usize = std.math.maxInt(i32);
const opcode_move = 0;
const opcode_load_i = 1;
const opcode_load_f = 2;
const opcode_load_k = 3;
const opcode_load_kx = 4;
const opcode_load_false = 5;
const opcode_false_skip = 6;
const opcode_load_true = 7;
const opcode_load_nil = 8;
const opcode_get_upvalue = 9;
const opcode_set_upvalue = 10;
const opcode_get_tab_up = 11;
const opcode_get_table = 12;
const opcode_get_i = 13;
const opcode_get_field = 14;
const opcode_set_tab_up = 15;
const opcode_set_table = 16;
const opcode_set_i = 17;
const opcode_set_field = 18;
const opcode_new_table = 19;
const opcode_self = 20;
const opcode_add_i = 21;
const opcode_add_k = 22;
const opcode_sub_k = 23;
const opcode_mul_k = 24;
const opcode_mod_k = 25;
const opcode_pow_k = 26;
const opcode_div_k = 27;
const opcode_idiv_k = 28;
const opcode_band_k = 29;
const opcode_bor_k = 30;
const opcode_bxor_k = 31;
const opcode_shl_i = 32;
const opcode_shr_i = 33;
const opcode_add = 34;
const opcode_sub = 35;
const opcode_mul = 36;
const opcode_mod = 37;
const opcode_pow = 38;
const opcode_div = 39;
const opcode_idiv = 40;
const opcode_band = 41;
const opcode_bor = 42;
const opcode_bxor = 43;
const opcode_shl = 44;
const opcode_shr = 45;
const opcode_mm_bin = 46;
const opcode_mm_bin_i = 47;
const opcode_mm_bin_k = 48;
const opcode_unm = 49;
const opcode_bnot = 50;
const opcode_not = 51;
const opcode_len = 52;
const opcode_concat = 53;
const opcode_close = 54;
const opcode_tbc = 55;
const opcode_jmp = 56;
const opcode_eq = 57;
const opcode_lt = 58;
const opcode_le = 59;
const opcode_eq_k = 60;
const opcode_eq_i = 61;
const opcode_lt_i = 62;
const opcode_le_i = 63;
const opcode_gt_i = 64;
const opcode_ge_i = 65;
const opcode_test = 66;
const opcode_test_set = 67;
const opcode_call = 68;
const opcode_tail_call = 69;
const opcode_return = 70;
const opcode_return0 = 71;
const opcode_return1 = 72;
const opcode_for_loop = 73;
const opcode_for_prep = 74;
const opcode_tfor_prep = 75;
const opcode_tfor_call = 76;
const opcode_tfor_loop = 77;
const opcode_set_list = 78;
const opcode_closure = 79;
const opcode_vararg = 80;
const opcode_get_vararg = 81;
const opcode_err_nnil = 82;
const opcode_vararg_prep = 83;
const opcode_extra_arg = 84;

/// Encoding names exposed to the Zig compiler; the VM remains the source of
/// truth for Lua 5.5 instruction numbers.
pub const Opcode = enum(u7) {
    move = opcode_move,
    load_k = opcode_load_k,
    get_upvalue = opcode_get_upvalue,
    set_upvalue = opcode_set_upvalue,
    get_tab_up = opcode_get_tab_up,
    get_table = opcode_get_table,
    get_field = opcode_get_field,
    self = opcode_self,
    set_tab_up = opcode_set_tab_up,
    add = opcode_add,
    sub = opcode_sub,
    mul = opcode_mul,
    mod = opcode_mod,
    pow = opcode_pow,
    div = opcode_div,
    idiv = opcode_idiv,
    band = opcode_band,
    bor = opcode_bor,
    bxor = opcode_bxor,
    shl = opcode_shl,
    shr = opcode_shr,
    mm_bin = opcode_mm_bin,
    unm = opcode_unm,
    bnot = opcode_bnot,
    not_op = opcode_not,
    len = opcode_len,
    concat = opcode_concat,
    call = opcode_call,
    ret = opcode_return,
    vararg = opcode_vararg,
    vararg_prep = opcode_vararg_prep,
    new_table = opcode_new_table,
    extra_arg = opcode_extra_arg,
    set_table = opcode_set_table,
    set_i = opcode_set_i,
    set_list = opcode_set_list,
    for_prep = opcode_for_prep,
    tfor_prep = opcode_tfor_prep,
    tfor_call = opcode_tfor_call,
    tfor_loop = opcode_tfor_loop,
    for_loop = opcode_for_loop,
    eq = opcode_eq,
    lt = opcode_lt,
    le = opcode_le,
    jmp = opcode_jmp,
    false_skip = opcode_false_skip,
    load_true = opcode_load_true,
    test_op = opcode_test,
    closure = opcode_closure,
    tail_call = opcode_tail_call,
    close = opcode_close,
    tbc = opcode_tbc,
    err_nnil = opcode_err_nnil,
};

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
                opcode_vararg_prep,
                opcode_get_upvalue,
                opcode_vararg | (1 << 7),
                opcode_call,
                opcode_return,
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
        return execution.compare(opcode_lt, left, right);
    }
    pub fn equal(self: *NativeContext, left: Constant, right: Constant) anyerror!bool {
        const execution = self.execution orelse return error.CallbackRequiresVm;
        return execution.compare(opcode_eq, left, right);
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
            opcode_vararg_prep,
            opcode_load_k,
            opcode_get_upvalue | (1 << 7),
            opcode_call | (2 << 16),
            opcode_return,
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

const Reader = struct {
    bytes: []const u8,
    offset: usize = 0,
    allocation_remaining: usize,
    saved_strings: []?[]const u8,
    saved_string_count: usize = 0,

    fn take(self: *Reader, count: usize) ![]const u8 {
        if (count > self.bytes.len -| self.offset) return error.TruncatedChunk;
        const result = self.bytes[self.offset .. self.offset + count];
        self.offset += count;
        return result;
    }

    fn byte(self: *Reader) !u8 {
        return (try self.take(1))[0];
    }

    fn varint(self: *Reader, limit: usize) !usize {
        var value: usize = 0;
        var count: usize = 0;
        while (true) {
            const b = try self.byte();
            const group: usize = b & 0x7f;
            if (value > (limit >> 7) or
                (value == (limit >> 7) and group > (limit & 0x7f)))
                return error.ChunkLimitExceeded;
            value = (value << 7) | group;
            count += 1;
            if (count > 5) return error.InvalidVarint;
            if ((b & 0x80) == 0) return value;
        }
    }

    fn alignTo(self: *Reader, n: usize) !void {
        const padding = (n - (self.offset % n)) % n;
        _ = try self.take(padding);
    }

    fn fixed32(self: *Reader) !u32 {
        return std.mem.readInt(u32, @ptrCast(try self.take(4)), .little);
    }

    fn fixed64(self: *Reader) !u64 {
        return std.mem.readInt(u64, @ptrCast(try self.take(8)), .little);
    }

    fn string(self: *Reader) !?[]const u8 {
        const encoded_len = try self.varint(max_chunk_bytes + 1);
        if (encoded_len == 0) {
            const index = try self.varint(self.saved_string_count);
            if (index == 0) return null;
            if (index > self.saved_string_count) return error.InvalidStringReference;
            return self.saved_strings[index - 1];
        }
        const len = encoded_len - 1;
        if (len > max_chunk_bytes) return error.ChunkLimitExceeded;
        const data = try self.take(len + 1);
        if (data[len] != 0) return error.InvalidString;
        const value = data[0..len];
        if (self.saved_string_count == self.saved_strings.len)
            return error.ChunkLimitExceeded;
        self.saved_strings[self.saved_string_count] = value;
        self.saved_string_count += 1;
        return value;
    }

    fn discardCount(self: *Reader, item_size: usize, limit: usize) !void {
        const count = try self.varint(limit);
        if (item_size != 0 and count > max_chunk_bytes / item_size)
            return error.ChunkLimitExceeded;
        _ = try self.take(count * item_size);
    }

    fn prototype(self: *Reader, allocator: std.mem.Allocator, depth: usize) anyerror!Prototype {
        if (depth > 200) return error.ChunkLimitExceeded;
        const line_defined = try self.varint(max_source_line);
        const last_line_defined = try self.varint(max_source_line);
        const parameters = try self.byte();
        const flags = try self.byte();
        const stack = try self.byte();
        if (stack == 0 or parameters > stack or (flags & ~@as(u8, 0x07)) != 0)
            return error.InvalidPrototype;

        const code_count = try self.varint(max_items);
        if (code_count == 0 or code_count > max_items) return error.ChunkLimitExceeded;
        const code_padding = (4 - (self.offset % 4)) % 4;
        if (code_padding > self.bytes.len -| self.offset or
            code_count > (self.bytes.len - self.offset - code_padding) / @sizeOf(u32))
            return error.TruncatedChunk;
        try self.reserve(code_count * @sizeOf(u32));
        try self.alignTo(4);
        const code = try allocator.alloc(u32, code_count);
        for (code) |*word| word.* = try self.fixed32();

        const constant_count = try self.varint(max_items);
        if (constant_count > self.bytes.len -| self.offset) return error.TruncatedChunk;
        try self.reserve(constant_count * @sizeOf(Constant));
        const constants = try allocator.alloc(Constant, constant_count);
        for (constants) |*constant| {
            constant.* = switch (try self.byte()) {
                0x00 => .nil,
                0x01 => .{ .boolean = false },
                0x11 => .{ .boolean = true },
                0x03 => .{ .integer = try self.luaInteger() },
                0x13 => .{ .number = @bitCast(try self.fixed64()) },
                0x04, 0x14 => .{ .string = (try self.string()) orelse return error.InvalidString },
                else => return error.UnsupportedConstant,
            };
        }

        const upvalues = try self.varint(255);
        if (upvalues > max_items) return error.ChunkLimitExceeded;
        try self.reserve(upvalues * @sizeOf(UpvalueDescriptor));
        const descriptors = try allocator.alloc(UpvalueDescriptor, upvalues);
        for (descriptors) |*descriptor| {
            const in_stack = try self.byte();
            const index = try self.byte();
            const kind = try self.byte();
            if (in_stack > 1 or kind > 6) return error.InvalidUpvalue;
            descriptor.* = .{ .in_stack = in_stack == 1, .index = index, .kind = kind };
        }
        const children = try self.varint(max_items);
        if (children > max_items) return error.ChunkLimitExceeded;
        try self.reserve(children * @sizeOf(Prototype));
        const prototypes = try allocator.alloc(Prototype, children);
        for (prototypes) |*child| child.* = try self.prototype(allocator, depth + 1);

        const source_name = try self.string();
        // Reconstruct absolute line numbers like Lua's luaG_getfuncline:
        // signed byte deltas per instruction, reset by absolute checkpoints.
        const delta_count = try self.varint(code_count);
        if (delta_count > code_count) return error.InvalidPrototype;
        try self.reserve(delta_count);
        const line_deltas = try self.take(delta_count);
        const absolute_lines = try self.varint(code_count);
        if (absolute_lines > max_items) return error.ChunkLimitExceeded;
        try self.reserve(absolute_lines * 8);
        const lines = try allocator.alloc(i32, if (delta_count == 0 and absolute_lines == 0) 0 else code_count);
        var current_line: i64 = @intCast(line_defined);
        var base_pc: i64 = -1;
        var absolute_index: usize = 0;
        var absolute_pc: usize = 0;
        var absolute_line: i64 = 0;
        if (absolute_lines != 0) {
            try self.alignTo(4);
            absolute_pc = try self.fixed32();
            absolute_line = @as(i32, @bitCast(try self.fixed32()));
        }
        for (0..lines.len) |pc| {
            if (absolute_index < absolute_lines and pc == absolute_pc) {
                current_line = absolute_line;
                base_pc = @intCast(pc);
                absolute_index += 1;
                if (absolute_index < absolute_lines) {
                    absolute_pc = try self.fixed32();
                    absolute_line = @as(i32, @bitCast(try self.fixed32()));
                }
            } else if (@as(i64, @intCast(pc)) > base_pc) {
                current_line += if (pc < line_deltas.len) @as(i8, @bitCast(line_deltas[pc])) else 0;
            }
            lines[pc] = @intCast(current_line);
        }
        const locals = try self.varint(max_items);
        if (locals > max_items) return error.ChunkLimitExceeded;
        try self.reserve(locals * @sizeOf(LocalVariable));
        const local_variables = try allocator.alloc(LocalVariable, locals);
        for (local_variables) |*local| {
            const name = (try self.string()) orelse return error.InvalidString;
            const start = try self.varint(code_count);
            const end = try self.varint(code_count);
            if (start > end) return error.InvalidPrototype;
            local.* = .{ .name = name, .start_pc = start, .end_pc = end };
        }
        const names = try self.varint(upvalues);
        if (names != 0 and names != upvalues) return error.InvalidPrototype;
        if (names > max_items) return error.ChunkLimitExceeded;
        try self.reserve(names * @sizeOf(?[]const u8));
        const upvalue_names = try allocator.alloc(?[]const u8, names);
        for (upvalue_names) |*name| name.* = try self.string();
        return .{
            .code = code,
            .constants = constants,
            .max_stack = stack,
            .parameter_count = parameters,
            .flags = flags,
            .upvalue_count = upvalues,
            .child_count = children,
            .upvalues = descriptors,
            .children = prototypes,
            .local_variables = local_variables,
            .source_name = source_name,
            .upvalue_names = upvalue_names,
            .lines = lines,
            .line_defined = @intCast(line_defined),
            .last_line_defined = @intCast(last_line_defined),
        };
    }

    fn luaInteger(self: *Reader) !i64 {
        var value: u64 = 0;
        var count: usize = 0;
        while (true) {
            const b = try self.byte();
            const group = @as(u64, b & 0x7f);
            if (count >= 10 or value > (std.math.maxInt(u64) >> 7) or
                (value == (std.math.maxInt(u64) >> 7) and
                    group > (std.math.maxInt(u64) & 0x7f)))
                return error.InvalidInteger;
            value = (value << 7) | group;
            count += 1;
            if ((b & 0x80) == 0) break;
        }
        const magnitude = value >> 1;
        if ((value & 1) == 0) {
            return @intCast(magnitude);
        }
        if (magnitude == std.math.maxInt(i64)) return std.math.minInt(i64);
        return -@as(i64, @intCast(magnitude)) - 1;
    }

    fn reserve(self: *Reader, amount: usize) !void {
        if (amount > self.allocation_remaining) return error.ChunkLimitExceeded;
        self.allocation_remaining -= amount;
    }
};

/// Parses only the official little-endian Lua 5.5/64-bit numeric layout.
/// The caller must pass an arena allocator: malformed subprototypes can leave
/// partially allocated arrays behind. Returned code/constants belong to that
/// arena, while string values borrow slices from [bytes].
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Prototype {
    if (bytes.len > max_chunk_bytes) return error.ChunkLimitExceeded;
    const string_capacity = @min(bytes.len / 2, max_saved_strings);
    const string_budget = string_capacity * @sizeOf(?[]const u8);
    var reader = Reader{
        .bytes = bytes,
        .allocation_remaining = max_chunk_bytes - string_budget,
        .saved_strings = try allocator.alloc(?[]const u8, string_capacity),
    };
    defer allocator.free(reader.saved_strings);
    if (!std.mem.eql(u8, try reader.take(4), "\x1bLua")) return error.InvalidHeader;
    if (try reader.byte() != 0x55 or try reader.byte() != 0) return error.UnsupportedChunkVersion;
    if (!std.mem.eql(u8, try reader.take(6), &.{ 0x19, 0x93, 0x0d, 0x0a, 0x1a, 0x0a })) return error.InvalidHeader;
    if (try reader.byte() != 4 or try reader.fixed32() != @as(u32, @bitCast(@as(i32, -0x5678)))) return error.UnsupportedChunkLayout;
    if (try reader.byte() != 4 or try reader.fixed32() != 0x12345678) return error.UnsupportedChunkLayout;
    if (try reader.byte() != 8 or try reader.fixed64() != @as(u64, @bitCast(@as(i64, -0x5678)))) return error.UnsupportedChunkLayout;
    if (try reader.byte() != 8 or @as(f64, @bitCast(try reader.fixed64())) != -370.5) return error.UnsupportedChunkLayout;
    const root_upvalues = try reader.byte();
    const result = try reader.prototype(allocator, 0);
    if (result.upvalue_count != root_upvalues) return error.InvalidPrototype;
    if (reader.offset != bytes.len) return error.TrailingChunkData;
    return result;
}

pub fn deinit(allocator: std.mem.Allocator, proto: Prototype) void {
    for (proto.children) |child| deinit(allocator, child);
    allocator.free(proto.children);
    allocator.free(proto.upvalues);
    allocator.free(proto.code);
    allocator.free(proto.constants);
}

fn field(word: u32, shift: u5, bits: u5) u32 {
    return (word >> shift) & ((@as(u32, 1) << bits) - 1);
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
    return comparison(opcode_eq, left, right) catch unreachable;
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
            code[i] = opcode_load_k | (r << 7) | (r << 15);
        }
        code[values.len] = opcode_call | (@as(u32, @intCast(values.len)) << 16);
        if (output == null) code[values.len] |= 2 << 24;
        code[values.len + 1] = if (output == null) opcode_return1 | (2 << 16) else opcode_return;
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
            if (!frame.hook_suppressed and !(self.has_callback_dispatch and stack.items.len == 1) and field(proto.code[pc], 0, 7) != opcode_vararg_prep) {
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
                opcode_move => registers[a] = try readRegister(registers, b),
                opcode_load_i => { // LOADI
                    const bx = (word >> 15) & 0x1ffff;
                    const value = @as(i32, @intCast(bx)) - 0xffff;
                    registers[a] = .{ .integer = value };
                },
                opcode_load_f => registers[a] = .{ .number = @floatFromInt(@as(i32, @intCast(word >> 15)) - 0xffff) },
                opcode_load_k => registers[a] = try self.literal(proto, word >> 15),
                opcode_load_kx => {
                    pc += 1;
                    registers[a] = try self.literal(proto, proto.code[pc] >> 7);
                },
                opcode_load_false, opcode_false_skip => {
                    registers[a] = .{ .boolean = false };
                    if (op == opcode_false_skip) pc += 1;
                },
                opcode_load_true => registers[a] = .{ .boolean = true },
                opcode_load_nil => {
                    for (registers[a .. a + b + 1]) |*slot| slot.* = .nil;
                },
                opcode_get_upvalue => {
                    registers[a] = try env.ownValue(try frame.function.upvalues[b].get());
                },
                opcode_set_upvalue => try frame.function.upvalues[b].set(env, try readRegister(registers, a)),
                opcode_closure => {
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
                opcode_close => {
                    if (try self.startYieldableClose(frame, a, previous_top, null)) continue;
                    try self.closeFrame(frame, a, null);
                },
                opcode_tbc => try self.markClosing(frame, a),
                opcode_vararg => {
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
                opcode_get_vararg => {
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
                opcode_err_nnil => {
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
                opcode_call, opcode_tail_call => {
                    switch (try self.call(frame, pc, a, b, c, previous_top, op == opcode_tail_call)) {
                        .root => |value| return rootResult(value, environment),
                        .resumed => continue,
                    }
                },
                opcode_not => {
                    // Snapshot before constructing a differently tagged value
                    // in the same register (Zig result-location aliasing).
                    const result = !truthy(try readRegister(registers, b));
                    registers[a] = .{ .boolean = result };
                },
                opcode_bnot => {
                    const value = try readRegister(registers, b);
                    const integer: ?i64 = bitwiseInteger(value) catch null;
                    if (integer) |n| {
                        registers[a] = .{ .integer = ~n };
                    } else switch (try self.metaUnary(frame, pc, a, "__bnot", value)) {
                        .value => |result| registers[a] = result,
                        .suspended => continue,
                        .none => registers[a] = .{ .integer = ~try self.bitwiseOperand(frame, pc, b) },
                    }
                },
                opcode_unm => {
                    const value = try readRegister(registers, b);
                    switch (value) {
                        .integer => |n| registers[a] = .{ .integer = 0 -% n },
                        .number => |n| registers[a] = .{ .number = -n },
                        else => switch (try self.metaUnary(frame, pc, a, "__unm", value)) {
                            .value => |result| registers[a] = result,
                            .suspended => continue,
                            .none => registers[a] = switch (arithmeticNumber(value) catch return self.arithmeticTypeError(proto, pc, value, b)) {
                                .integer => |n| .{ .integer = 0 -% n },
                                .number => |n| .{ .number = -n },
                                else => unreachable,
                            },
                        },
                    }
                },
                opcode_new_table => {
                    registers[a] = .{ .table = try env.newTable() };
                    pc += 1; // NEWTABLE always owns its EXTRAARG, including zero.
                },
                opcode_get_table, opcode_get_i, opcode_get_field, opcode_self => {
                    const receiver = try readRegister(registers, b);
                    const key: Constant = switch (op) {
                        opcode_get_table => try readRegister(registers, c),
                        opcode_get_i => .{ .integer = @intCast(c) },
                        else => proto.constants[c],
                    };
                    if (op == opcode_self) {
                        try frame.ensureRegisters(heap, a + 2);
                        frame.registers.items[a + 1] = receiver;
                    }
                    const maybe = try self.getIndexAt(frame, pc, a, receiver, key);
                    if (maybe) |value| {
                        try frame.ensureRegisters(heap, a + 1);
                        frame.registers.items[a] = try env.ownValue(value);
                    } else continue;
                },
                opcode_set_table, opcode_set_i, opcode_set_field => {
                    const receiver = try readRegister(registers, a);
                    const key: Constant = switch (op) {
                        opcode_set_table => try readRegister(registers, b),
                        opcode_set_i => .{ .integer = @intCast(b) },
                        else => proto.constants[b],
                    };
                    const value = if (k) try self.literal(proto, c) else try readRegister(registers, c);
                    if (!try self.setIndexAt(frame, pc, receiver, key, value)) continue;
                },
                opcode_set_list => {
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
                opcode_len => {
                    const value = try readRegister(registers, b);
                    const maybe = try self.lengthAt(frame, pc, a, value);
                    if (maybe) |result| {
                        try frame.ensureRegisters(heap, a + 1);
                        frame.registers.items[a] = result;
                    } else continue;
                },
                opcode_concat => {
                    const maybe = try self.concatAt(frame, pc, a, b);
                    if (maybe) |result| {
                        try frame.ensureRegisters(heap, a + 1);
                        frame.registers.items[a] = if (result == .string) .{ .string = try (try env.strings()).ownResult(result.string) } else result;
                    } else continue;
                },
                opcode_get_tab_up => {
                    const receiver = try frame.function.upvalues[b].get();
                    const maybe = try self.getIndexAt(frame, pc, a, receiver, proto.constants[c]);
                    if (maybe) |value| {
                        try frame.ensureRegisters(heap, a + 1);
                        frame.registers.items[a] = try env.ownValue(value);
                    } else continue;
                },
                opcode_set_tab_up => {
                    const receiver = try frame.function.upvalues[a].get();
                    const value = if (k) try self.literal(proto, c) else try readRegister(registers, c);
                    if (!try self.setIndexAt(frame, pc, receiver, proto.constants[b], value)) continue;
                },
                opcode_jmp => {
                    frame.pc = try jumpTarget(pc, @as(i64, @intCast(word >> 7)) - 0xffffff, proto.code.len);
                    continue;
                },
                opcode_eq...opcode_ge_i, opcode_test, opcode_test_set => {
                    if (op == opcode_test or op == opcode_test_set) {
                        const condition = truthy(try readRegister(registers, if (op == opcode_test) a else b));
                        if (condition != k) {
                            pc += 1;
                        } else if (op == opcode_test_set) {
                            registers[a] = try readRegister(registers, b);
                        }
                    } else {
                        const left = try readRegister(registers, a);
                        const right: Constant = if (op == opcode_eq_k)
                            proto.constants[b]
                        else if (op >= opcode_eq_i)
                            (if (c != 0) .{ .number = @floatFromInt(@as(i64, @intCast(b)) - 127) } else .{ .integer = @as(i64, @intCast(b)) - 127 })
                        else
                            try readRegister(registers, b);
                        const maybe = try self.compareAt(frame, pc, op, k, left, right);
                        if (maybe) |condition| {
                            if (condition != k) pc += 1;
                        } else continue;
                    }
                },
                opcode_for_prep => {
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
                opcode_for_loop => {
                    if (!frame.loop_ready[a]) return error.InvalidForState;
                    if (try forLoop(registers, a)) {
                        frame.pc = try jumpTarget(pc, -@as(i64, @intCast(word >> 15)), proto.code.len);
                        continue;
                    }
                    frame.loop_ready[a] = false;
                },
                opcode_tfor_prep => {
                    const closing = try readRegister(registers, a + 3);
                    registers[a + 3] = try readRegister(registers, a + 2);
                    registers[a + 2] = closing;
                    try self.markClosing(frame, a + 2);
                    frame.loop_ready[a] = true;
                    frame.pc = try jumpTarget(pc, @as(i64, @intCast(word >> 15)), proto.code.len);
                    continue;
                },
                opcode_tfor_call => {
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
                opcode_tfor_loop => {
                    if (!frame.loop_ready[a]) return error.InvalidForState;
                    if (try readRegister(registers, a + 3) != .nil) {
                        frame.pc = try jumpTarget(pc, -@as(i64, @intCast(word >> 15)), proto.code.len);
                        continue;
                    }
                    frame.loop_ready[a] = false;
                },
                opcode_vararg_prep => {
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
                opcode_add_i => {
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
                opcode_shl_i, opcode_shr_i => {
                    const value = try readRegister(registers, b);
                    const operand: ?i64 = bitwiseInteger(value) catch null;
                    const immediate: i64 = @as(i64, @intCast(c)) - 127;
                    // Unlike SHRI, SHLI puts the immediate on the left.
                    if (operand) |n| {
                        registers[a] = .{ .integer = if (op == opcode_shl_i)
                            bitwise(opcode_shl, immediate, n)
                        else
                            bitwise(opcode_shr, n, immediate) };
                    } else {
                        const maybe = try self.bitwiseCompanion(frame, pc, a, b, null);
                        if (maybe) |result| registers[a] = result else continue;
                    }
                    pc += 1;
                },
                opcode_add_k...opcode_idiv_k, opcode_add...opcode_idiv => {
                    if (b >= registers.len) return error.InvalidRegister;
                    const constant_rhs = op >= opcode_add_k and op <= opcode_idiv_k;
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
                        op != opcode_div and op != opcode_div_k and
                        op != opcode_pow and op != opcode_pow_k)
                    {
                        registers[a] = .{ .integer = integerArithmetic(op, left.integer, rhs.integer) catch |err| return self.locatedError(proto, pc, runtimeErrorMessage(err)) };
                    } else if ((left == .integer or left == .number) and (rhs == .integer or rhs == .number)) {
                        registers[a] = .{ .number = floatArithmetic(op, try numericFloat(left), try numericFloat(rhs)) };
                    } else {
                        const maybe = try self.arithmeticCompanion(frame, pc, a);
                        if (maybe) |result| registers[a] = result else continue;
                    }
                    pc += 1; // validated numeric MMBIN or MMBINK companion
                },
                opcode_band_k...opcode_bxor_k, opcode_band...opcode_shr => {
                    const left_value = try readRegister(registers, b);
                    const right_value = if (op <= opcode_bxor_k) proto.constants[c] else try readRegister(registers, c);
                    const left: ?i64 = bitwiseInteger(left_value) catch null;
                    const right: ?i64 = bitwiseInteger(right_value) catch null;
                    if (left != null and right != null) {
                        registers[a] = .{ .integer = bitwise(op, left.?, right.?) };
                    } else {
                        const maybe = try self.bitwiseCompanion(frame, pc, a, b, if (op <= opcode_bxor_k) null else c);
                        if (maybe) |result| registers[a] = result else continue;
                    }
                    pc += 1;
                },
                opcode_return, opcode_return0, opcode_return1 => {
                    if (try self.startYieldableClose(frame, 0, previous_top, null)) continue;
                    const count = if (op == opcode_return0) 0 else if (op == opcode_return1) 1 else if (b == 0)
                        try openCount(previous_top, a)
                    else
                        b - 1;
                    try transferRegisters(heap, transfer, registers, a, count);
                    switch (try finishFrame(heap, env, stack, pool, self.protected_output, transfer, transfer.items, self)) {
                        .root => |value| return rootResult(value, environment),
                        .resumed => continue,
                    }
                },
                opcode_mm_bin, opcode_mm_bin_i, opcode_mm_bin_k => return error.UnsupportedMetamethodOpcode,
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
        const is_set = op >= opcode_set_tab_up and op <= opcode_set_field;
        const slot = if (is_set) field(word, 7, 8) else field(word, 16, 8);
        const name: CallName = if (op == opcode_get_tab_up or op == opcode_set_tab_up)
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
                result = try concatenate(self.allocator, operands[0 .. run_length + 1], &self.string_budget);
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
            opcode_mm_bin => try readRegister(frame.registers.items, field(word, 16, 8)),
            opcode_mm_bin_k => proto.constants[field(word, 16, 8)],
            opcode_mm_bin_i => .{ .integer = @as(i64, @intCast(field(word, 16, 8))) - 127 },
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
        if (right_register) |reg| _ = try self.bitwiseOperand(frame, pc, reg) else _ = try bitwiseInteger(original_right);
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
            opcode_mm_bin => try readRegister(frame.registers.items, field(word, 16, 8)),
            opcode_mm_bin_k => proto.constants[field(word, 16, 8)],
            opcode_mm_bin_i => .{ .integer = @as(i64, @intCast(field(word, 16, 8))) - 127 },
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
        const op: u32 = opcode_add + event - 6;
        const first: ?usize = field(word, 7, 8);
        const second: ?usize = if (kind == opcode_mm_bin) field(word, 16, 8) else null;
        const swapped = field(word, 15, 1) != 0;
        const l = arithmeticNumber(left) catch return self.arithmeticTypeError(proto.*, pc, left, if (swapped) second else first);
        const r = arithmeticNumber(right) catch return self.arithmeticTypeError(proto.*, pc, right, if (swapped) first else second);
        return if (l == .integer and r == .integer and op != opcode_div and op != opcode_pow)
            .{ .integer = try integerArithmetic(op, l.integer, r.integer) }
        else
            .{ .number = floatArithmetic(op, try numericFloat(l), try numericFloat(r)) };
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
        if (op == opcode_eq or op == opcode_eq_k or op == opcode_eq_i) {
            if (try comparison(op, left, right)) return true;
            if (op != opcode_eq or std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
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
            return @as(?bool, try comparison(op, left, right));
        const reversed = op == opcode_gt_i or op == opcode_ge_i;
        const use_le = op == opcode_le or op == opcode_le_i or op == opcode_ge_i;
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
        if (op == opcode_eq or op == opcode_eq_k or op == opcode_eq_i) {
            if (try comparison(op, left, right)) return true;
            if (op != opcode_eq or std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
            if (left != .table and left != .userdata) return false;
            if (try self.binaryMetamethod("__eq", left, right)) |value| return truthy(value);
            return false;
        }
        if ((left == .string and right == .string) or
            ((left == .integer or left == .number) and (right == .integer or right == .number)))
            return comparison(op, left, right);
        const reversed = op == opcode_gt_i or op == opcode_ge_i;
        const name: []const u8 = if (op == opcode_le or op == opcode_le_i or op == opcode_ge_i) "__le" else "__lt";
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
        if (all_primitive) return concatenate(self.allocator, registers, &self.string_budget);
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
                result = try concatenate(self.allocator, operands[0 .. count + 1], &self.string_budget);
                index = start;
            } else result = (try self.binaryMetamethod("__concat", left, result)) orelse return self.typeFailure("attempt to concatenate a {s} value", .{diagnosticType(self.env, if (isConcatPrimitive(left)) result else left)});
        }
        return result;
    }

    fn bitwiseOperand(self: *Execution, frame: *Frame, pc: usize, register: usize) !i64 {
        const value = try readRegister(frame.registers.items, register);
        return bitwiseInteger(value) catch |err| {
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
        if (field(frame.function.prototype.code[pc], 0, 7) != opcode_tfor_call)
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
                    opcode_move | (1 << 7),
                    opcode_load_k,
                    opcode_call | (2 << 16) | (2 << 24),
                    opcode_call | (1 << 16),
                    opcode_return,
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

fn validateTree(allocator: std.mem.Allocator, proto: Prototype, depth: usize) !void {
    if (depth > 200 or proto.child_count != proto.children.len or proto.upvalue_count != proto.upvalues.len)
        return error.InvalidPrototype;
    try validateInstructions(allocator, proto);
    for (proto.children) |child| {
        for (child.upvalues) |descriptor| {
            const limit = if (descriptor.in_stack) proto.max_stack else proto.upvalue_count;
            if (descriptor.index >= limit) return error.InvalidUpvalue;
        }
        try validateTree(allocator, child, depth + 1);
    }
}

fn validateInstructions(allocator: std.mem.Allocator, proto: Prototype) !void {
    if (proto.max_stack == 0 or proto.max_stack > 255 or proto.parameter_count > proto.max_stack or
        proto.upvalue_count > 255 or proto.code.len == 0 or proto.code.len > max_items)
        return error.InvalidPrototype;
    const starts = try allocator.alloc(bool, proto.code.len);
    defer allocator.free(starts);
    @memset(starts, false);
    const has_vararg_metadata = (proto.flags & 0x03) != 0;
    const has_hidden_varargs = (proto.flags & 0x01) != 0;
    if (proto.flags & 3 == 3 or (proto.flags & 2 != 0 and proto.parameter_count >= proto.max_stack))
        return error.InvalidPrototype;
    if (has_vararg_metadata and
        field(proto.code[0], 0, 7) != opcode_vararg_prep)
        return error.MissingVarargPrep;
    var pc: usize = 0;
    while (pc < proto.code.len) : (pc += 1) {
        starts[pc] = true;
        const word = proto.code[pc];
        const op = field(word, 0, 7);
        const a: usize = field(word, 7, 8);
        const b: usize = field(word, 16, 8);
        const c: usize = field(word, 24, 8);
        const k = field(word, 15, 1) != 0;
        switch (op) {
            opcode_load_i, opcode_load_f, opcode_load_k, opcode_load_kx, opcode_load_false, opcode_load_true, opcode_false_skip => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (op == opcode_load_k) {
                    const bx = word >> 15;
                    if (bx >= proto.constants.len) return error.InvalidConstant;
                }
                if (op == opcode_load_kx) {
                    if (pc + 1 >= proto.code.len or field(proto.code[pc + 1], 0, 7) != opcode_extra_arg)
                        return error.InvalidExtraArg;
                    if (proto.code[pc + 1] >> 7 >= proto.constants.len)
                        return error.InvalidConstant;
                    pc += 1;
                }
            },
            opcode_load_nil => {
                if (a + b >= proto.max_stack) return error.InvalidRegister;
            },
            opcode_move, opcode_unm, opcode_bnot, opcode_not, opcode_len, opcode_test_set => {
                if (a >= proto.max_stack or b >= proto.max_stack) return error.InvalidRegister;
            },
            opcode_concat => {
                if (b == 0 or a + b > proto.max_stack) return error.InvalidRegister;
            },
            opcode_get_upvalue, opcode_set_upvalue => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (b >= proto.upvalue_count) return error.InvalidUpvalue;
            },
            opcode_closure => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (word >> 15 >= proto.children.len) return error.InvalidPrototype;
            },
            opcode_close, opcode_tbc => {
                if (a > proto.max_stack) return error.InvalidRegister;
            },
            opcode_vararg => {
                if (k) {
                    if (proto.flags & 2 == 0 or b >= proto.max_stack) return error.InvalidVarargPrep;
                } else if (proto.flags & 1 == 0) return error.InvalidVarargPrep;
                if (a >= proto.max_stack or (c != 0 and a + c - 1 > proto.max_stack)) return error.InvalidRegister;
            },
            opcode_get_vararg => {
                if (!has_hidden_varargs or k or b != proto.parameter_count) return error.InvalidVarargPrep;
                if (a >= proto.max_stack or c >= proto.max_stack) return error.InvalidRegister;
            },
            opcode_err_nnil => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (word >> 15 > proto.constants.len) return error.InvalidConstant;
            },
            opcode_call, opcode_tail_call => {
                if (a >= proto.max_stack or (b != 0 and a + b > proto.max_stack)) return error.InvalidRegister;
                if (op == opcode_call) {
                    if (c != 0 and a + c - 1 > proto.max_stack) return error.InvalidRegister;
                } else {
                    const expected_c: usize = if (has_hidden_varargs) proto.parameter_count + 1 else 0;
                    if (c != expected_c) return error.InvalidReturnFlags;
                }
            },
            opcode_new_table => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (pc + 1 >= proto.code.len or field(proto.code[pc + 1], 0, 7) != opcode_extra_arg)
                    return error.InvalidExtraArg;
                if (!k and proto.code[pc + 1] >> 7 != 0) return error.InvalidExtraArg;
                pc += 1;
            },
            opcode_get_table, opcode_get_i, opcode_get_field, opcode_self => {
                if (a >= proto.max_stack or b >= proto.max_stack or
                    (op == opcode_self and a + 1 >= proto.max_stack))
                    return error.InvalidRegister;
                if (op == opcode_get_table and c >= proto.max_stack) return error.InvalidRegister;
                if (op == opcode_get_field or op == opcode_self) {
                    if (c >= proto.constants.len or proto.constants[c] != .string) return error.InvalidConstant;
                }
            },
            opcode_set_table, opcode_set_i, opcode_set_field => {
                if (a >= proto.max_stack or (op == opcode_set_table and b >= proto.max_stack))
                    return error.InvalidRegister;
                if (op == opcode_set_field and
                    (b >= proto.constants.len or proto.constants[b] != .string))
                    return error.InvalidConstant;
                if (k) {
                    if (c >= proto.constants.len) return error.InvalidConstant;
                } else if (c >= proto.max_stack) return error.InvalidRegister;
            },
            opcode_set_list => {
                const count = field(word, 16, 6);
                if (a + count >= proto.max_stack) return error.InvalidRegister;
                if (k) {
                    if (pc + 1 >= proto.code.len or field(proto.code[pc + 1], 0, 7) != opcode_extra_arg)
                        return error.InvalidExtraArg;
                    pc += 1;
                }
            },
            opcode_get_tab_up => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (b >= proto.upvalue_count) return error.InvalidUpvalue;
                if (c >= proto.constants.len or proto.constants[c] != .string) return error.InvalidGlobalName;
            },
            opcode_set_tab_up => {
                if (a >= proto.upvalue_count) return error.InvalidUpvalue;
                if (b >= proto.constants.len or proto.constants[b] != .string) return error.InvalidGlobalName;
                if (k) {
                    if (c >= proto.constants.len) return error.InvalidConstant;
                } else if (c >= proto.max_stack) return error.InvalidRegister;
            },
            opcode_jmp => {},
            opcode_eq...opcode_ge_i, opcode_test => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (op <= opcode_le and b >= proto.max_stack) return error.InvalidRegister;
                if (op == opcode_eq_k and b >= proto.constants.len) return error.InvalidConstant;
            },
            opcode_for_prep, opcode_for_loop => {
                if (a + 2 >= proto.max_stack) return error.InvalidRegister;
            },
            opcode_tfor_prep, opcode_tfor_loop => {
                if (a + 3 >= proto.max_stack) return error.InvalidRegister;
            },
            opcode_tfor_call => {
                if (c == 0 or a + 3 + c > proto.max_stack) return error.InvalidRegister;
            },
            opcode_vararg_prep => {
                if (pc != 0 or proto.flags & 0x03 == 0 or a != 0 or
                    b != 0 or c != 0 or k)
                    return error.InvalidVarargPrep;
            },
            opcode_return0 => {
                if (b != 1 or c != 0 or k or has_hidden_varargs)
                    return error.UnsupportedReturnClose;
            },
            opcode_return1 => {
                if (b != 2 or c != 0 or k or has_hidden_varargs)
                    return error.UnsupportedReturnClose;
                if (a >= proto.max_stack) return error.InvalidRegister;
            },
            opcode_add_i, opcode_shl_i, opcode_shr_i => {
                if (a >= proto.max_stack or b >= proto.max_stack) return error.InvalidRegister;
                try validateCompanion(proto, pc, opcode_mm_bin_i);
                pc += 1;
            },
            opcode_add_k...opcode_bxor_k, opcode_add...opcode_shr => {
                if (a >= proto.max_stack or b >= proto.max_stack)
                    return error.InvalidRegister;
                const constant_rhs = op >= opcode_add_k and op <= opcode_bxor_k;
                if (constant_rhs) {
                    if (c >= proto.constants.len) return error.InvalidConstant;
                    if (proto.constants[c] != .integer and proto.constants[c] != .number)
                        return error.UnsupportedConstant;
                } else {
                    if (c >= proto.max_stack) return error.InvalidRegister;
                }
                try validateCompanion(
                    proto,
                    pc,
                    if (constant_rhs) opcode_mm_bin_k else opcode_mm_bin,
                );
                pc += 1;
            },
            opcode_return => {
                const count = field(word, 16, 8);
                const expected_c: usize = if (proto.flags & 0x01 != 0)
                    proto.parameter_count + 1
                else
                    0;
                if (c != expected_c)
                    return error.InvalidReturnFlags;
                if (count > 1) {
                    if (a + count - 1 > proto.max_stack) return error.InvalidRegister;
                } else if (count == 0) {
                    if (a >= proto.max_stack) return error.InvalidRegister;
                } else if (a > proto.max_stack) {
                    return error.InvalidRegister;
                }
            },
            else => {
                if (@import("builtin").is_test)
                    std.debug.print("Unsupported bytecode opcode {d} at PC {d} (parameters={d})\n", .{ op, pc, proto.parameter_count });
                return error.UnsupportedOpcode;
            },
        }
    }
    // No branch may land in an EXTRAARG or arithmetic companion word. Check all
    // instructions, including unreachable ones, before executing any side effect.
    for (proto.code, 0..) |word, index| {
        if (!starts[index]) continue;
        const op = field(word, 0, 7);
        const destination: ?usize = switch (op) {
            opcode_jmp => try jumpTarget(index, @as(i64, @intCast(word >> 7)) - 0xffffff, proto.code.len),
            opcode_false_skip => try jumpTarget(index, 1, proto.code.len),
            opcode_for_loop => try jumpTarget(index, -@as(i64, @intCast(word >> 15)), proto.code.len),
            opcode_for_prep => try jumpTarget(index, @as(i64, @intCast(word >> 15)) + 1, proto.code.len),
            opcode_tfor_loop => try jumpTarget(index, -@as(i64, @intCast(word >> 15)), proto.code.len),
            opcode_tfor_prep => try jumpTarget(index, @as(i64, @intCast(word >> 15)), proto.code.len),
            else => null,
        };
        if (destination) |target| {
            if (!starts[target] or (has_vararg_metadata and target == 0)) return error.InvalidJumpTarget;
        }
        if (op >= opcode_eq and op <= opcode_test_set) {
            if (index + 2 >= proto.code.len or !starts[index + 1] or !starts[index + 2] or
                field(proto.code[index + 1], 0, 7) != opcode_jmp)
                return error.InvalidConditionalJump;
        }
        if (op == opcode_for_prep) {
            const loop_pc = (destination orelse unreachable) - 1;
            if (!starts[loop_pc] or field(proto.code[loop_pc], 0, 7) != opcode_for_loop or
                field(proto.code[loop_pc], 7, 8) != field(word, 7, 8) or
                try jumpTarget(loop_pc, -@as(i64, @intCast(proto.code[loop_pc] >> 15)), proto.code.len) != index + 1)
                return error.InvalidForState;
        }
        if (op == opcode_tfor_call) {
            if (index + 1 >= proto.code.len or !starts[index + 1] or
                field(proto.code[index + 1], 0, 7) != opcode_tfor_loop or
                field(proto.code[index + 1], 7, 8) != field(word, 7, 8))
                return error.InvalidForState;
        }
        if (op == opcode_tfor_prep) {
            const call_pc = destination.?;
            if (field(proto.code[call_pc], 0, 7) != opcode_tfor_call or
                field(proto.code[call_pc], 7, 8) != field(word, 7, 8))
                return error.InvalidForState;
        }
    }
}

pub fn resolveCallName(proto: Prototype, pc: usize, register: usize) CallName {
    if (field(proto.code[pc], 0, 7) == opcode_tfor_call)
        return .{ .name = "for iterator", .what = "for iterator" };
    return registerName(proto, pc, register, 0);
}

fn registerName(proto: Prototype, pc: usize, register: usize, depth: usize) CallName {
    if (depth > 64) return .{};
    var slot: usize = 0;
    for (proto.local_variables) |local| {
        if (local.start_pc <= pc and pc < local.end_pc) {
            if ((local.register orelse slot) == register) return .{ .name = local.name, .what = "local" };
            slot += 1;
        }
    }
    // Like Lua's symbolic name lookup, ignore writes that a forward branch can
    // skip. This is diagnostic analysis, not a second execution engine.
    var last: ?usize = null;
    var branch_end: usize = 0;
    for (proto.code[0..pc], 0..) |word, index| {
        const op = field(word, 0, 7);
        const a = field(word, 7, 8);
        const b = field(word, 16, 8);
        const c = field(word, 24, 8);
        if (op == opcode_jmp) {
            const target = jumpTarget(index, @as(i64, @intCast(word >> 7)) - 0xffffff, proto.code.len) catch continue;
            if (target <= pc) branch_end = @max(branch_end, target);
        }
        const writes = switch (op) {
            opcode_load_nil => register >= a and register <= a + b,
            opcode_call, opcode_tail_call => register >= a,
            opcode_tfor_call => register >= a + 2,
            opcode_vararg => register >= a and (c == 0 or register < a + c - 1),
            opcode_self => register == a or register == a + 1,
            opcode_for_prep, opcode_for_loop => register >= a and register <= a + 2,
            opcode_move...opcode_load_true,
            opcode_get_upvalue,
            opcode_get_tab_up...opcode_get_field,
            opcode_new_table,
            opcode_add_i...opcode_shr,
            opcode_unm...opcode_concat,
            opcode_test_set,
            opcode_closure,
            opcode_get_vararg,
            => register == a,
            else => false,
        };
        if (writes) last = if (index < branch_end) null else index;
    }
    const index = last orelse return .{};
    const word = proto.code[index];
    const op = field(word, 0, 7);
    const b = field(word, 16, 8);
    const c = field(word, 24, 8);
    switch (op) {
        // The PC strictly decreases, so higher-to-lower moves from the native
        // allocator are safe to follow as well as Lua's usual direction.
        opcode_move => return registerName(proto, index, b, depth + 1),
        opcode_get_upvalue => return .{
            .name = if (b < proto.upvalue_names.len) proto.upvalue_names[b] orelse "?" else "?",
            .what = "upvalue",
        },
        opcode_load_k, opcode_load_kx => {
            const k = if (op == opcode_load_k) word >> 15 else proto.code[index + 1] >> 7;
            return if (proto.constants[k] == .string) .{ .name = proto.constants[k].string, .what = "constant" } else .{};
        },
        opcode_get_i => return .{ .name = "integer index", .what = "field" },
        opcode_self => return .{ .name = proto.constants[c].string, .what = "method" },
        opcode_get_tab_up, opcode_get_field, opcode_get_table, opcode_get_vararg => {
            const receiver: CallName = if (op == opcode_get_tab_up) .{
                .name = if (b < proto.upvalue_names.len) proto.upvalue_names[b] else null,
                .what = "upvalue",
            } else registerName(proto, index, b, depth + 1);
            const global = receiver.name != null and std.mem.eql(u8, receiver.name.?, "_ENV") and
                (std.mem.eql(u8, receiver.what, "local") or std.mem.eql(u8, receiver.what, "upvalue"));
            const key = if (op == opcode_get_table or op == opcode_get_vararg) blk: {
                const resolved = registerName(proto, index, c, depth + 1);
                break :blk if (std.mem.eql(u8, resolved.what, "constant")) resolved.name orelse "?" else "?";
            } else proto.constants[c].string;
            return .{ .name = key, .what = if (global) "global" else "field" };
        },
        else => return .{},
    }
}

fn readRegister(registers: []const ?Constant, index: usize) !Constant {
    return registers[index] orelse error.UninitializedRegister;
}

fn requireTable(value: Constant) !*Table {
    return if (value == .table) value.table else error.TableTypeError;
}

fn bitwiseInteger(value: Constant) !i64 {
    return switch (value) {
        .integer => |n| n,
        .number => |n| try @import("../shared/base_operations.zig").integerFromFloat(n),
        else => error.BitwiseTypeError,
    };
}

fn bitwise(op: u32, left: i64, right: i64) i64 {
    return switch (op) {
        opcode_band, opcode_band_k => left & right,
        opcode_bor, opcode_bor_k => left | right,
        opcode_bxor, opcode_bxor_k => left ^ right,
        opcode_shl, opcode_shr => blk: {
            // Reverse negative counts; never negate MININT. Right shifts are logical.
            if (right <= -64 or right >= 64) break :blk 0;
            const amount: u6 = @intCast(@abs(right));
            const bits: u64 = @bitCast(left);
            break :blk @bitCast(if ((op == opcode_shl) != (right < 0)) bits << amount else bits >> amount);
        },
        else => unreachable,
    };
}

/// Default spelling shared by printing and numeric concatenation. Metamethod
/// dispatch belongs to the VM, not this representation-only conversion.
pub fn valueText(buffer: []u8, value: Constant) ![]const u8 {
    return switch (value) {
        .nil => "nil",
        .boolean => |v| if (v) "true" else "false",
        .string => |s| s,
        .integer => |n| std.fmt.bufPrint(buffer, "{d}", .{n}),
        .number => |n| @import("../shared/base_operations.zig").floatText(buffer, n),
        .table => |p| std.fmt.bufPrint(buffer, "table: 0x{x}", .{@intFromPtr(p)}),
        .function => |p| std.fmt.bufPrint(buffer, "function: 0x{x}", .{@intFromPtr(p)}),
        .native => |p| std.fmt.bufPrint(buffer, "function: 0x{x}", .{@intFromPtr(p)}),
        .thread => |p| std.fmt.bufPrint(buffer, "thread: 0x{x}", .{@intFromPtr(p)}),
        .userdata => |p| std.fmt.bufPrint(buffer, "file: 0x{x}", .{@intFromPtr(p)}),
        .light_userdata => |p| std.fmt.bufPrint(buffer, "userdata: 0x{x}", .{p}),
    };
}

fn concatenate(allocator: std.mem.Allocator, registers: []const ?Constant, budget: *usize) !Constant {
    if (registers.len == 1) return registers[0] orelse error.UninitializedRegister;
    var buffers: [255][64]u8 = undefined;
    var strings: [255][]const u8 = undefined;
    var total: usize = 0;
    for (registers, 0..) |slot, index| {
        const value = slot orelse return error.UninitializedRegister;
        const bytes = switch (value) {
            .string, .integer, .number => try valueText(&buffers[index], value),
            else => return error.ConcatTypeError,
        };
        if (bytes.len > budget.* - total) return error.ExecutionMemoryLimit;
        total += bytes.len;
        strings[index] = bytes;
    }
    const joined = try allocator.alloc(u8, total);
    budget.* -= total;
    var offset: usize = 0;
    for (strings[0..registers.len]) |bytes| {
        @memcpy(joined[offset..][0..bytes.len], bytes);
        offset += bytes.len;
    }
    return .{ .string = joined };
}

pub fn truthy(value: Constant) bool {
    return switch (value) {
        .nil => false,
        .boolean => |b| b,
        else => true,
    };
}

fn jumpTarget(pc: usize, displacement: i64, length: usize) !usize {
    const target = @as(i64, @intCast(pc)) + 1 + displacement;
    if (target < 0 or target >= length) return error.InvalidJumpTarget;
    return @intCast(target);
}

fn integerFloatOrder(integer: i64, number: f64) ?std.math.Order {
    if (std.math.isNan(number)) return null;
    if (number >= 0x1p63) return .lt;
    if (number < -0x1p63) return .gt;
    const truncated: i64 = @intFromFloat(number);
    const order = std.math.order(integer, truncated);
    if (order != .eq) return order;
    return if (number > @trunc(number)) .lt else if (number < @trunc(number)) .gt else .eq;
}

pub fn numericOrder(left: Constant, right: Constant) !?std.math.Order {
    if ((left != .integer and left != .number) or (right != .integer and right != .number))
        return error.ComparisonTypeError;
    if (left == .integer and right == .integer) return std.math.order(left.integer, right.integer);
    if (left == .integer and right == .number) return integerFloatOrder(left.integer, right.number);
    if (left == .number and right == .integer) {
        const order = integerFloatOrder(right.integer, left.number) orelse return null;
        return switch (order) {
            .lt => .gt,
            .eq => .eq,
            .gt => .lt,
        };
    }
    const l = try numericFloat(left);
    const r = try numericFloat(right);
    if (std.math.isNan(l) or std.math.isNan(r)) return null;
    return std.math.order(l, r);
}

fn comparison(op: u32, left: Constant, right: Constant) !bool {
    const is_equal = op == opcode_eq or op == opcode_eq_i or op == opcode_eq_k;
    if (is_equal) {
        if ((left == .integer or left == .number) and (right == .integer or right == .number))
            return (try numericOrder(left, right)) == .eq;
        if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
        return switch (left) {
            .nil => true,
            .boolean => |b| b == right.boolean,
            .string => |s| std.mem.eql(u8, s, right.string),
            .table => |t| t == right.table,
            .function => |f| f == right.function,
            .userdata => |p| p == right.userdata,
            .native => |f| f == right.native,
            .thread => |thread| thread == right.thread,
            .light_userdata => |p| p == right.light_userdata,
            else => false,
        };
    }
    // Byte ordering matches the default C locale; locale-aware string collation
    // and metamethod comparison are not part of this scalar VM slice.
    const order = if (left == .string and right == .string)
        std.mem.order(u8, left.string, right.string)
    else
        (try numericOrder(left, right)) orelse return false;
    return switch (op) {
        opcode_lt, opcode_lt_i => order == .lt,
        opcode_le, opcode_le_i => order != .gt,
        opcode_gt_i => order == .gt,
        opcode_ge_i => order != .lt,
        else => unreachable,
    };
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
            const n = numericFloat(limit) catch return execution.typeFailure("bad 'for' limit (number expected, got {s})", .{diagnosticType(execution.env, limit)});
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
        const start = numericFloat(initial) catch return execution.typeFailure("bad 'for' initial value (number expected, got {s})", .{diagnosticType(execution.env, initial)});
        const end = numericFloat(limit) catch return execution.typeFailure("bad 'for' limit (number expected, got {s})", .{diagnosticType(execution.env, limit)});
        const increment = numericFloat(step) catch return execution.typeFailure("bad 'for' step (number expected, got {s})", .{diagnosticType(execution.env, step)});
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

fn validateCompanion(proto: Prototype, pc: usize, expected_opcode: u32) !void {
    if (pc + 1 >= proto.code.len) return error.MissingArithmeticCompanion;
    const previous = proto.code[pc];
    const word = proto.code[pc + 1];
    const op = field(word, 0, 7);
    if (op != expected_opcode) return error.InvalidArithmeticCompanion;
    const a = field(word, 7, 8);
    const b = field(word, 16, 8);
    if (a >= proto.max_stack) return error.InvalidRegister;
    if (op == opcode_mm_bin) {
        if (b >= proto.max_stack) return error.InvalidRegister;
        if (a != field(previous, 16, 8) or b != field(previous, 24, 8))
            return error.InvalidArithmeticCompanion;
        if (field(word, 15, 1) != 0)
            return error.InvalidArithmeticCompanion;
        if (field(word, 24, 8) != metamethodEvent(field(previous, 0, 7)))
            return error.InvalidArithmeticCompanion;
    } else if (op == opcode_mm_bin_i) {
        if (a != field(previous, 16, 8))
            return error.InvalidArithmeticCompanion;
        const event = field(word, 24, 8);
        const signed_immediate = @as(i32, @intCast(field(previous, 24, 8))) - 127;
        const companion_immediate = @as(i32, @intCast(b)) - 127;
        const flipped = field(word, 15, 1) != 0;
        switch (field(previous, 0, 7)) {
            opcode_add_i => {
                if (event != 6 and event != 7) return error.InvalidArithmeticCompanion;
                const expected_immediate = if (event == 6) signed_immediate else -signed_immediate;
                if (companion_immediate != expected_immediate or (event == 7 and flipped))
                    return error.InvalidArithmeticCompanion;
            },
            opcode_shl_i => {
                if (event != 16 or !flipped or companion_immediate != signed_immediate)
                    return error.InvalidArithmeticCompanion;
            },
            opcode_shr_i => {
                if (flipped or (event != 16 and event != 17))
                    return error.InvalidArithmeticCompanion;
                const expected_immediate = if (event == 17) signed_immediate else -signed_immediate;
                if (companion_immediate != expected_immediate) return error.InvalidArithmeticCompanion;
            },
            else => return error.InvalidArithmeticCompanion,
        }
    } else if (op == opcode_mm_bin_k and b >= proto.constants.len) {
        return error.InvalidConstant;
    } else if (op == opcode_mm_bin_k) {
        const flipped = field(word, 15, 1) != 0;
        const event = field(word, 24, 8);
        if (a != field(previous, 16, 8) or b != field(previous, 24, 8))
            return error.InvalidArithmeticCompanion;
        if (event != metamethodEvent(field(previous, 0, 7)) or
            (flipped and event != 6 and event != 8 and event != 13 and event != 14 and event != 15))
            return error.InvalidArithmeticCompanion;
    }
}

fn metamethodEvent(op: u32) u32 {
    return switch (op) {
        opcode_add, opcode_add_k, opcode_add_i => 6,
        opcode_sub, opcode_sub_k => 7,
        opcode_mul, opcode_mul_k => 8,
        opcode_mod, opcode_mod_k => 9,
        opcode_pow, opcode_pow_k => 10,
        opcode_div, opcode_div_k => 11,
        opcode_idiv, opcode_idiv_k => 12,
        opcode_band, opcode_band_k => 13,
        opcode_bor, opcode_bor_k => 14,
        opcode_bxor, opcode_bxor_k => 15,
        opcode_shl => 16,
        opcode_shr => 17,
        else => 0xffffffff,
    };
}

/// Only numeric loads/arithmetic pass validation in this execution slice.
fn arithmeticNumber(value: Constant) !Constant {
    return switch (value) {
        .integer, .number => value,
        .string => |text| switch (@import("../shared/base_operations.zig").parseNumber(text) catch return error.ArithmeticTypeError) {
            .integer => |n| .{ .integer = n },
            .number => |n| .{ .number = n },
        },
        else => error.ArithmeticTypeError,
    };
}

fn numericFloat(value: Constant) !f64 {
    return switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .number => |number| number,
        .string => |s| switch (try @import("../shared/base_operations.zig").parseNumber(s)) {
            .integer => |n| @floatFromInt(n),
            .number => |n| n,
        },
        else => error.ArithmeticTypeError,
    };
}

fn floatArithmetic(op: u32, left: f64, right: f64) f64 {
    return switch (op) {
        opcode_add, opcode_add_k => left + right,
        opcode_sub, opcode_sub_k => left - right,
        opcode_mul, opcode_mul_k => left * right,
        opcode_mod, opcode_mod_k => luaFloatMod(left, right),
        opcode_pow, opcode_pow_k => pow(left, right),
        opcode_div, opcode_div_k => left / right,
        opcode_idiv, opcode_idiv_k => @floor(left / right),
        else => unreachable,
    };
}

fn integerArithmetic(op: u32, left: i64, right: i64) !i64 {
    switch (op) {
        opcode_add, opcode_add_k => {
            return left +% right;
        },
        opcode_sub, opcode_sub_k => {
            return left -% right;
        },
        opcode_mul, opcode_mul_k => {
            return left *% right;
        },
        opcode_mod, opcode_mod_k => {
            if (right == 0) return error.IntegerModuloByZero;
            if (right == -1) return 0; // Includes minInt % -1 without overflow.
            return @mod(left, right);
        },
        opcode_idiv, opcode_idiv_k => {
            if (right == 0) return error.IntegerDivisionByZero;
            if (left == std.math.minInt(i64) and right == -1) return std.math.minInt(i64);
            return @divFloor(left, right);
        },
        else => unreachable,
    }
}

fn luaFloatMod(left: f64, right: f64) f64 {
    const remainder = @rem(left, right);
    if (remainder == 0 or !std.math.isFinite(remainder))
        return remainder;
    return if ((remainder < 0) != (right < 0)) remainder + right else remainder;
}

fn testPrototype(code: []const u32, constants: []const Constant, stack: usize) Prototype {
    return .{
        .code = @constCast(code),
        .constants = @constCast(constants),
        .max_stack = stack,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
}

test "skipped register definitions cannot initialize later reads" {
    const code = [_]u32{
        opcode_false_skip,
        opcode_load_i | (@as(u32, 1) << 7) | (@as(u32, 0x10029) << 15),
        opcode_return1 | (@as(u32, 1) << 7) | (@as(u32, 2) << 16),
    };
    try std.testing.expectError(error.UninitializedRegister, execute(std.testing.allocator, testPrototype(&code, &.{}, 2)));
    const branch = [_]u32{
        opcode_jmp | (@as(u32, 0x1000000) << 7), // skip R0 definition
        opcode_load_i | (@as(u32, 0x10029) << 15),
        opcode_return1 | (@as(u32, 2) << 16),
    };
    try std.testing.expectError(error.UninitializedRegister, execute(std.testing.allocator, testPrototype(&branch, &.{}, 1)));
}

test "LOADKX pairs EXTRAARG and rejects jumps into data words" {
    const code = [_]u32{ opcode_load_kx, opcode_extra_arg, opcode_return1 | (@as(u32, 2) << 16) };
    const constants = [_]Constant{.{ .string = "bytes\x00\xff" }};
    const result = try execute(std.testing.allocator, testPrototype(&code, &constants, 1));
    defer std.testing.allocator.free(result.?.string);
    try std.testing.expectEqualDeep(@as(?Constant, constants[0]), result);
    const jump = [_]u32{
        opcode_jmp | (@as(u32, 0x1000000) << 7), // target extra word at PC 2
        opcode_load_kx,
        opcode_extra_arg,
        opcode_return1 | (@as(u32, 2) << 16),
    };
    try std.testing.expectError(error.InvalidJumpTarget, execute(std.testing.allocator, testPrototype(&jump, &constants, 1)));
    try std.testing.expectError(error.InvalidExtraArg, execute(std.testing.allocator, testPrototype(code[0..1], &constants, 1)));
    try std.testing.expectError(error.UnsupportedOpcode, execute(std.testing.allocator, testPrototype(code[1..], &constants, 1)));
}

test "computed string results outlive private execution scratch" {
    const code = [_]u32{
        opcode_load_k,
        opcode_load_k | (1 << 7) | (1 << 15),
        opcode_concat | (2 << 16),
        opcode_return1 | (2 << 16),
    };
    const constants = [_]Constant{ .{ .string = "a\x00" }, .{ .string = "\xffb" } };
    const result = (try execute(std.testing.allocator, testPrototype(&code, &constants, 2))).?;
    defer std.testing.allocator.free(result.string);
    try std.testing.expectEqualStrings("a\x00\xffb", result.string);
}

test "malformed for loop cannot use unprepared registers as a counter" {
    const code = [_]u32{
        opcode_for_loop | (@as(u32, 1) << 15),
        opcode_return0 | (@as(u32, 1) << 16),
    };
    try std.testing.expectError(error.InvalidForState, execute(std.testing.allocator, testPrototype(&code, &.{}, 3)));
}

test "backward jumps remain bounded by the instruction budget" {
    const code = [_]u32{opcode_jmp | (@as(u32, 0xfffffe) << 7)};
    try std.testing.expectError(error.InstructionLimitExceeded, execute(std.testing.allocator, testPrototype(&code, &.{}, 1)));
}

test "mixed comparisons preserve integer precision and NaN semantics" {
    const max: Constant = .{ .integer = std.math.maxInt(i64) };
    try std.testing.expect(try comparison(opcode_lt, max, .{ .number = 0x1p63 }));
    try std.testing.expect(!try comparison(opcode_eq, max, .{ .number = 0x1p63 }));
    try std.testing.expect(try comparison(opcode_eq, .{ .integer = std.math.minInt(i64) }, .{ .number = -0x1p63 }));
    try std.testing.expect(!try comparison(opcode_le, max, .{ .number = std.math.nan(f64) }));
    try std.testing.expect(try comparison(opcode_lt, .{ .integer = -2 }, .{ .number = -1.5 }));
    try std.testing.expect(try comparison(opcode_lt, .{ .number = -1.5 }, .{ .integer = -1 }));
}

test "global strings own storage and reads survive replacing a global" {
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var budget: usize = 100;
    try env.set("key", .{ .string = "old" });
    const old = try env.get(arena.allocator(), "key", &budget);
    try env.set("key", .{ .string = "new" });
    try std.testing.expectEqualStrings("old", old.string);
    try std.testing.expectEqualStrings("new", (try env.get(arena.allocator(), "key", &budget)).string);
    try env.set("key", .nil);
    try std.testing.expectEqualDeep(@as(Constant, .nil), try env.get(arena.allocator(), "key", &budget));
}

test "raw tables normalize numeric keys without stringifying their identity" {
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const table = try env.newTable();
    try table.set(.{ .integer = 1 }, .{ .integer = 10 });
    try table.set(.{ .string = "1" }, .{ .integer = 20 });
    try table.set(.{ .boolean = true }, .{ .integer = 30 });
    try std.testing.expectEqual(@as(i64, 10), table.get(.{ .number = 1.0 }).integer);
    try std.testing.expectEqual(@as(i64, 20), table.get(.{ .string = "1" }).integer);
    try std.testing.expectEqual(@as(i64, 30), table.get(.{ .boolean = true }).integer);
    try table.set(.{ .number = -0.0 }, .{ .integer = 42 });
    try std.testing.expectEqual(@as(i64, 42), table.get(.{ .integer = 0 }).integer);
    try table.set(.{ .integer = 9007199254740993 }, .{ .integer = 11 });
    try table.set(.{ .number = 9007199254740992.0 }, .{ .integer = 22 });
    try std.testing.expectEqual(@as(i64, 11), table.get(.{ .integer = 9007199254740993 }).integer);
    try std.testing.expectEqual(@as(i64, 22), table.get(.{ .integer = 9007199254740992 }).integer);
    try table.set(.{ .table = table }, .{ .table = table }); // Cycle freed at close.
    try std.testing.expect(table.get(.{ .table = table }).table == table);
    try std.testing.expectError(error.NaNTableKey, table.set(.{ .number = std.math.nan(f64) }, .nil));
    try std.testing.expectError(error.NilTableKey, table.set(.nil, .{ .integer = 1 }));
}

test "environment heap count grows for real table allocations" {
    var env: Environment = .{ .allocator = std.testing.allocator };
    _ = env.heap();
    const before = env.tracked.bytes;
    const table = try env.newTable();
    try table.set(.{ .string = "key" }, .{ .string = "value" });
    try std.testing.expect(env.tracked.bytes > before);
    env.deinit();
    try std.testing.expectEqual(@as(usize, 0), env.tracked.bytes);
}

test "table memory limits account for deletion and failed writes" {
    var budget: usize = 256;
    var table: Table = .{ .allocator = std.testing.allocator, .budget = &budget };
    {
        defer table.deinit();
        try table.set(.{ .string = "key" }, .{ .string = "value" });
        const before = budget;
        try std.testing.expectError(error.TableMemoryLimit, table.set(.{ .string = "key" }, .{ .string = "x" ** 512 }));
        try std.testing.expectEqual(before, budget);
        try std.testing.expectEqualStrings("value", table.get(.{ .string = "key" }).string);
        try table.set(.{ .string = "key" }, .nil);
        const cursor_cost = @sizeOf(Constant) + @sizeOf(usize) + "key".len;
        try std.testing.expectEqual(@as(usize, 256) - cursor_cost, budget);
        try std.testing.expect((try table.next(.{ .string = "key" })) == null);
        try table.set(.{ .string = "key" }, .{ .string = "value" });
        try std.testing.expectEqual(before, budget);
    }
    try std.testing.expectEqual(@as(usize, 256), budget);
}

test "NEWTABLE requires its data word even with zero hints" {
    const missing = [_]u32{ opcode_new_table, opcode_return0 | (@as(u32, 1) << 16) };
    try std.testing.expectError(error.InvalidExtraArg, execute(std.testing.allocator, testPrototype(&missing, &.{}, 1)));
}

test "SELF preserves its receiver when the destination aliases it" {
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const code = [_]u32{
        opcode_new_table,                                               opcode_extra_arg,
        opcode_load_i | (@as(u32, 1) << 7) | (@as(u32, 0x10029) << 15),
        opcode_set_field | (@as(u32, 1) << 24), // R0.m = R1
        opcode_self, // R1 = R0; R0 = R0.m
        opcode_return1 | (@as(u32, 1) << 7) | (@as(u32, 2) << 16),
    };
    const constants = [_]Constant{.{ .string = "m" }};
    const result = (try executeWithEnvironment(std.testing.allocator, testPrototype(&code, &constants, 2), &env)).?;
    try std.testing.expect(result.table == env.tables.items[0]);
    try std.testing.expectEqual(@as(i64, 42), result.table.get(constants[0]).integer);
}

test "SETLIST decodes Lua 5.5 vABC and extended offsets" {
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const code = [_]u32{
        opcode_new_table,                                               opcode_extra_arg,
        opcode_load_i | (@as(u32, 1) << 7) | (@as(u32, 0x10029) << 15), opcode_set_list | (@as(u32, 1) << 15) | (@as(u32, 1) << 16) | (@as(u32, 3) << 22),
        opcode_extra_arg | (@as(u32, 1) << 7),                          opcode_load_i | (@as(u32, 1) << 7) | (@as(u32, 0xffff + 1028) << 15),
        opcode_get_table | (@as(u32, 2) << 7) | (@as(u32, 1) << 24),    opcode_return1 | (@as(u32, 2) << 7) | (@as(u32, 2) << 16),
    };
    try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = 42 }), try executeWithEnvironment(std.testing.allocator, testPrototype(&code, &.{}, 3), &env));
}

test "calls share open captures and close them before recycling frames" {
    const child_code = [_]u32{
        opcode_get_upvalue,
        opcode_add_i | (@as(u32, 128) << 24),
        opcode_mm_bin_i | (@as(u32, 128) << 16) | (@as(u32, 6) << 24),
        opcode_set_upvalue,
        opcode_return1 | (@as(u32, 2) << 16),
    };
    const descriptors = [_]UpvalueDescriptor{.{ .in_stack = true, .index = 0, .kind = 0 }};
    var child = testPrototype(&child_code, &.{}, 1);
    child.upvalues = @constCast(&descriptors);
    child.upvalue_count = 1;
    var children = [_]Prototype{child};
    const code = [_]u32{
        opcode_load_i | (@as(u32, 0x10028) << 15), // 41
        opcode_closure | (@as(u32, 1) << 7),
        opcode_call | (@as(u32, 1) << 7) | (@as(u32, 1) << 16) | (@as(u32, 2) << 24),
        opcode_return1 | (@as(u32, 2) << 16), // captured R0 was updated
    };
    var proto = testPrototype(&code, &.{}, 2);
    proto.children = &children;
    proto.child_count = 1;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = 42 }), try executeWithEnvironment(std.testing.allocator, proto, &env));
    try std.testing.expect(env.cells.items[0].frame == null);
    try std.testing.expectEqual(@as(i64, 42), env.cells.items[0].closed.integer);
}

test "capture close failure detaches the frame during error unwinding" {
    const code = [_]u32{opcode_return0 | (@as(u32, 1) << 16)};
    const proto = testPrototype(&code, &.{}, 1);
    const function = Closure{ .prototype = &proto, .upvalues = &.{} };
    var frame: Frame = .{ .function = &function };
    defer frame.deinit(std.testing.allocator);
    try frame.reset(std.testing.allocator, &function, &.{}, 0, null);
    frame.registers.items[0] = .{ .string = "capture" };
    var cell: Upvalue = .{ .frame = &frame, .index = 0 };
    var env: Environment = .{ .allocator = std.testing.allocator, .string_budget = 0 };
    defer env.deinit();
    try std.testing.expectError(error.StringMemoryLimit, cell.close(&env));
    try std.testing.expect(cell.frame == null);
    try std.testing.expectEqualDeep(@as(Constant, .nil), try cell.get());
}

test "child capture descriptors cannot reference outside the enclosing frame" {
    const code = [_]u32{opcode_return0 | (@as(u32, 1) << 16)};
    const descriptors = [_]UpvalueDescriptor{.{ .in_stack = true, .index = 1, .kind = 0 }};
    var child = testPrototype(&code, &.{}, 1);
    child.upvalue_count = 1;
    child.upvalues = @constCast(&descriptors);
    var children = [_]Prototype{child};
    var proto = testPrototype(&code, &.{}, 1);
    proto.children = &children;
    proto.child_count = 1;
    try std.testing.expectError(error.InvalidUpvalue, execute(std.testing.allocator, proto));
}

test "open returns require a preceding open-result producer" {
    const code = [_]u32{opcode_return};
    try std.testing.expectError(error.MissingOpenResults, execute(std.testing.allocator, testPrototype(&code, &.{}, 1)));
}

test "protected unwinding releases frames and preserves copied error bytes" {
    const fail = struct {
        fn invoke(ctx: *NativeContext, _: []const Constant) anyerror![]const Constant {
            try ctx.environment.setError(.{ .string = "failure\x00\xff" });
            return error.LuaError;
        }
    }.invoke;
    const child_code = [_]u32{
        opcode_load_k,
        opcode_call | (@as(u32, 1) << 16) | (@as(u32, 1) << 24),
        opcode_return0 | (@as(u32, 1) << 16),
    };
    const child_constants = [_]Constant{.{ .native = fail }};
    var children = [_]Prototype{testPrototype(&child_code, &child_constants, 1)};
    const code = [_]u32{
        opcode_load_k,
        opcode_closure | (@as(u32, 1) << 7),
        opcode_call | (@as(u32, 2) << 16) | (@as(u32, 3) << 24),
        opcode_return1 | (@as(u32, 1) << 7) | (@as(u32, 2) << 16),
    };
    const constants = [_]Constant{.{ .native = protectedCall }};
    var proto = testPrototype(&code, &constants, 2);
    proto.children = &children;
    proto.child_count = 1;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = (try executeWithEnvironment(arena.allocator(), proto, &env)).?;
    try std.testing.expectEqualStrings("failure\x00\xff", result.string);
    try std.testing.expect(env.last_error == null);
}

const TestOutput = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn write(context: *anyopaque, bytes: []const u8) !void {
        const self: *TestOutput = @ptrCast(@alignCast(context));
        try self.bytes.appendSlice(std.testing.allocator, bytes);
    }

    fn deinit(self: *TestOutput) void {
        self.bytes.deinit(std.testing.allocator);
    }
};

test "bytecode extension libraries operate on Lua values" {
    const source =
        \\local c = require("convert")
        \\assert(c.jsonDecode(c.jsonEncode({items={1,2,3}})).items[2] == 2)
        \\assert(c.base64UrlEncode(c.base64Decode("-_8=")) == "-_8=")
        \\local d = dart.string
        \\assert(d.indexOf("🌠z", "z") == 2 and d.substring("🌠z", 0, 2) == "🌠")
        \\assert(d.toUpperCase("straße") == "STRASSE" and d.bytes.toBytes("\255")[1] == 255)
        \\assert(crypto.sha256("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        \\local key, iv = crypto.randomBytes(24), crypto.randomBytes(16)
        \\assert(d.bytes.fromBytes(crypto.aesDecrypt(key, iv, crypto.aesEncrypt(key, iv, "abc"))) == "abc")
        \\logging.enable("warning", "vm")
        \\logging.info("below threshold", {category="vm"})
        \\logging.warning("wrong category", {category="other"})
        \\logging.warning("visible", {category="vm"})
        \\return logging.is_enabled()
    ;
    var output: TestOutput = .{};
    defer output.deinit();
    var env: Environment = .{ .allocator = std.testing.allocator, .output = .{ .context = &output, .write = TestOutput.write } };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try openLibraries(&env);
    try ownLiterals(&env, proto.*);
    const value = (try executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expect(value.boolean);
    try std.testing.expectEqualStrings("[WARNING] [vm] visible\n", output.bytes.items);
}

test "package searchers report the actual paths for dotted modules" {
    const source =
        \\package.cpath = ";?/native.so"
        \\local direct = package.searchers[3]("missing.sub")
        \\local root = package.searchers[4]("missing.sub")
        \\assert(direct == "no file ''\n\tno file 'missing/sub/native.so'")
        \\assert(root == "no file ''\n\tno file 'missing/native.so'")
        \\return select("#", package.searchers[4]("missing")) == 0
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try openLibraries(&env);
    const result = (try executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "indexing non-tables reports the receiver type on reads and writes" {
    const source =
        \\local read = function(x) return x.key end
        \\local write = function(x) x.key = 1 end
        \\local ok, message = pcall(read, false)
        \\assert(not ok and string.find(message, "index a boolean value", 1, true))
        \\local wrote, problem = pcall(write, 11)
        \\return not wrote and string.find(problem, "index a number value", 1, true) ~= nil
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try openLibraries(&env);
    const result = (try executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "Lua loaders reject fixed-buffer mode before reading files" {
    const source =
        \\local a, b = pcall(load, "", "", "tB")
        \\local c, d = pcall(loadfile, "/missing/lualike-file", "B")
        \\return not a and not c and string.find(b, "invalid mode") ~= nil and string.find(d, "invalid mode") ~= nil
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try openLibraries(&env);
    const result = (try executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "file handles close at scope exit and tolerate earlier explicit close" {
    const source =
        \\local saved
        \\do
        \\  local f <close> = io.tmpfile()
        \\  saved = f
        \\  assert(string.find(tostring(f), "file (0x", 1, true))
        \\end
        \\do
        \\  local f <close> = io.tmpfile()
        \\  assert(f.close(f))
        \\end
        \\return io.type(saved) == "closed file" and tostring(saved) == "file (closed)"
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try openLibraries(&env);
    const result = (try executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "load accepts reader fragments and returns reader failures to Lua" {
    const source =
        \\parts = {"ret", "urn ", 42, ""}
        \\local reader = function() collectgarbage(); return table.remove(parts, 1) end
        \\assert(assert(load(reader))() == 42)
        \\local chunk, message = load(function() error("reader stopped") end)
        \\assert(chunk == nil and string.find(message, "reader stopped"))
        \\local invalid, reason = load(function() return false end)
        \\return invalid == nil and string.find(reason, "reader function must return a string") ~= nil
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try openLibraries(&env);
    const result = (try executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "OS date conversions validate modifiers and time fields" {
    const source =
        \\assert(os.date("!%Y\0%m%d", 0) == "1970\x000101")
        \\assert(not pcall(os.date, "%Ea") and not pcall(os.date, "%"))
        \\local ok, msg = pcall(os.time, {year=2020, month=1})
        \\assert(not ok and string.find(msg, "field 'day' missing", 1, true))
        \\local valid, err = pcall(os.time, {year=-2147483648, month=1, day=1})
        \\assert(not valid and string.find(err, "field 'year' is out-of-bound", 1, true))
        \\return os.time({year="2000", month=1, day=2}) == os.time({year=2000, month=1, day=2})
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try openLibraries(&env);
    const result = (try executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "protected errors apply handlers to native failures and preserve nil until delivery" {
    const source =
        \\local ok, msg = pcall(error)
        \\assert(not ok and msg == "<no error object>")
        \\attempts = 0
        \\local handler = function(reason)
        \\  attempts = attempts + 1
        \\  if attempts == 1 then assert(reason == nil); error("second", 0) end
        \\  return reason
        \\end
        \\local outer, inner, result = pcall(xpcall, error, handler)
        \\assert(outer and not inner and result == "second" and attempts == 2)
        \\local failed, detail = xpcall(function() error("original") end, error)
        \\return not failed and detail == "error in error handling"
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try openLibraries(&env);
    const result = (try executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

fn expectCompiledTrue(source: []const u8) !void {
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try openLibraries(&env);
    const result = (try executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "tail frames expose extra arguments and enforce the Lua call chain limit" {
    try expectCompiledTrue(
        \\probe = function(...) return debug.getinfo(1, "t") end
        \\local caller = function() return probe(1,nil,3) end
        \\local info = caller()
        \\assert(info.istailcall and info.extraargs == 3)
        \\local a = probe
        \\for i=1,15 do a = setmetatable({}, {__call=a}) end
        \\assert(a().extraargs == 15)
        \\local ok, msg = pcall(setmetatable({}, {__call=a}))
        \\return not ok and string.find(msg, "'__call' chain too long", 1, true) ~= nil
    );
}

test "debug source information survives nested loads and reflects stripped line tables" {
    try expectCompiledTrue(
        \\local maker = assert(load("return function(x)\n return x\nend", "@some/path.lua"))
        \\local f = maker()
        \\local b = debug.getinfo(f, "SfuL")
        \\assert(b.func == f and b.what == "Lua" and b.nparams == 1)
        \\assert(b.source == "@some/path.lua" and b.short_src == "some/path.lua")
        \\assert(b.linedefined == 1 and b.lastlinedefined == 3 and b.activelines[2])
        \\local stripped = assert(load(string.dump(f, true)))
        \\local c = debug.getinfo(stripped, "SL")
        \\assert(c.short_src == "?" and next(c.activelines) == nil)
        \\return debug.getinfo(print).short_src == "[C]" and debug.getinfo(maker).what == "main"
    );
}

test "compiled calls expose their source lines in nested functions" {
    const source =
        \\local f = function()
        \\  local first = debug.getinfo(1).currentline
        \\  return first, debug
        \\    .getinfo
        \\    (1).currentline
        \\end
        \\local first, second = f()
        \\return first == 2 and second == 5
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try openLibraries(&env);
    const result = (try executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "file iterators retain formats and return the owned handle for closing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input", .data = "abc" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "input", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const source =
        \\local iter, state, control, file = io.lines(inputPath, 1, 1)
        \\assert(state == nil and control == nil and io.type(file) == "file")
        \\local a, b = iter()
        \\assert(a == "a" and b == "b")
        \\local c, d = iter()
        \\assert(c == "c" and d == nil and iter() == nil)
        \\assert(io.type(file) == "closed file" and not pcall(iter))
        \\local f <close> = io.open(inputPath, "r")
        \\local result, message, code = f.write(f, "x")
        \\return result == nil and type(message) == "string" and code > 0
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try env.set("inputPath", .{ .string = path });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try openLibraries(&env);
    const result = (try executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "dofile resumes a yielded chunk with all results and protected errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "yield.lua", .data = "local v = coroutine.yield(10); return v, nil, 3" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "yield.lua", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const source =
        \\local f = coroutine.wrap(dofile)
        \\assert(f(chunkPath) == 10)
        \\local r = table.pack(f(42))
        \\assert(r.n == 3 and r[1] == 42 and r[2] == nil and r[3] == 3)
        \\return not pcall(dofile, chunkPath .. ".missing")
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try env.set("chunkPath", .{ .string = path });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try openLibraries(&env);
    const result = (try executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "bytecode callback results survive collection and binary reload" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "module.lua", .data = "return 1, nil, 3, nil" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "module.lua", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const source =
        \\local values = table.pack(dofile(chunkPath))
        \\assert(values.n == 4 and values[1] == 1 and values[3] == 3)
        \\package.searchers = {function(n)
        \\  return function(_, data) collectgarbage(); return data end, {name=n}
        \\end}
        \\local module, data = require("custom")
        \\assert(module == data and data.name == "custom" and require("custom") == data)
        \\local f = function() return function(x) return x, nil, x+1, nil end end
        \\local check = function(f, strip)
        \\  local copy = assert(load(string.dump(f, strip), nil, "b"))
        \\  local r = table.pack(copy()(41))
        \\  assert(r.n == 4 and r[1] == 41 and r[3] == 42)
        \\end
        \\check(f,false); check(f,true)
        \\local obj = {}
        \\assert(debug.traceback(obj) == obj)
        \\local trace = debug.traceback("message")
        \\return string.find(trace,"message\nstack traceback:",1,true) == 1
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try env.set("chunkPath", .{ .string = path });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try openLibraries(&env);
    try ownLiterals(&env, proto.*);
    const value = (try executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expect(value.boolean);
}

test "io.write follows output redirection and captures explicit stdout writes" {
    const source =
        \\local f <close> = io.tmpfile()
        \\io.write("A", 12)
        \\io.output(f)
        \\io.write("in file")
        \\io.stdout.write(io.stdout, "B\0")
        \\f.seek(f, "set")
        \\return f.read(f, "a") == "in file"
    ;
    var output: TestOutput = .{};
    defer output.deinit();
    var env: Environment = .{ .allocator = std.testing.allocator, .output = .{ .context = &output, .write = TestOutput.write } };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try openLibraries(&env);
    const result = (try executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
    try std.testing.expectEqualStrings("A12B\x00", output.bytes.items);
}

test "native print preserves byte strings exact integers and zero results" {
    var output: TestOutput = .{};
    defer output.deinit();
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    env.output = .{ .context = &output, .write = TestOutput.write };
    try openLibraries(&env);
    const print = (try env.globalTable()).get(.{ .string = "print" }).native;
    var results: std.ArrayList(Constant) = .empty;
    defer results.deinit(std.testing.allocator);
    var context: NativeContext = .{
        .environment = &env,
        .allocator = std.testing.allocator,
        .output = &results,
    };
    const args = [_]Constant{
        .{ .string = "a\x00\xff" }, .{ .integer = std.math.maxInt(i64) },
        .{ .number = 1.5 },         .{ .boolean = true },
        .nil,
    };
    try std.testing.expectEqual(@as(usize, 0), (try print(&context, &args)).len);
    try std.testing.expectEqual(@as(usize, 0), (try print(&context, &.{})).len);
    try std.testing.expectEqualStrings("a\x00\xff\t9223372036854775807\t1.5\ttrue\tnil\n\n", output.bytes.items);
    const fail = struct {
        fn write(_: *anyopaque, _: []const u8) !void {
            return error.TestOutputFailure;
        }
    }.write;
    env.output.?.write = fail;
    try std.testing.expectError(error.TestOutputFailure, print(&context, &args));
}

test "suite api.lua bytecode" {
    // Deliberately pin one checked-in suite file, not the suite runner. The
    // fixture was compiled once with the existing Dart compiler. Normal reruns
    // below use only Zig. api.lua's T==nil branch skips the private C API tests;
    // reaching that branch is not evidence of C API conformance.
    try runPinnedSuite(
        "../lualike/luascripts/test/api.lua",
        "test/fixtures/checked_in_api.luac",
        "1601abc0d700cba2240c123afd513c2bb638e378b7cf11470edbbac8291efce0",
        .{ .exact = "\n >>> testC not active: skipping API tests <<<\n\n" },
        &.{},
    );
}

test "suite math.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/math.lua",
        "test/fixtures/checked_in_math.luac",
        "24b1e2a94ab2e5f70d1fca0820e0c2746deca27d7e1a6152499b033de1b463b1",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite attrib.lua bytecode" {
    try runPinnedSuiteResult(
        "../lualike/luascripts/test/attrib.lua",
        "test/fixtures/checked_in_attrib.luac",
        "dd2eb13be29628ac0268cddfafdc6a816edcba6552ae15e8637afc6a79742e52",
        .{ .suffix = "OK\n" },
        &.{},
        .{ .integer = 27 },
        .exact,
    );
}

test "suite goto.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/goto.lua",
        "test/fixtures/checked_in_goto.luac",
        "2e5168bba512878d4874398ba43d411741db0a68400a49818ec7b52ba62dc7cf",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite bwcoercion.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/bwcoercion.lua",
        "test/fixtures/checked_in_bwcoercion.luac",
        "e74cea2bb42125daca7f5536df31bb2684b74ffcbeb3b1198e31cc257aa659f6",
        .{ .exact = "" },
        &.{},
    );
}

test "suite big.lua bytecode" {
    try runPinnedSuiteResult(
        "../lualike/luascripts/test/big.lua",
        "test/fixtures/checked_in_big.luac",
        "6396916f2f7c857cf1e1bfa70e5de58bbdbcf44984357c2c4d1578d33eee12e6",
        .{ .exact = "" },
        &.{},
        .{ .string = "a" },
        .exact,
    );
}

test "suite literals.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/literals.lua",
        "test/fixtures/checked_in_literals.luac",
        "ab77f2eb07f794cbb1d704000752fee994a10b6d865c5281f0050fdc149b5af3",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite files.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/files.lua",
        "test/fixtures/checked_in_files.luac",
        "11a9cbe993bababe8613d4c79e3eec40d5a9441201f5fe5e2c3258e110d21d14",
        .{ .suffix = "Lua 5.5\n" },
        &.{},
    );
}

test "suite calls.lua bytecode" {
    try runPinnedSuiteResult(
        "../lualike/luascripts/test/calls.lua",
        "test/fixtures/checked_in_calls.luac",
        "3f31e9beb48b5b8759a7391dd996b7fd96662a9193638f91578fbd2447a84421",
        .{ .suffix = "OK\n" },
        &.{},
        null,
        .{ .global_function = "deep" },
    );
}

test "suite gc.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/gc.lua",
        "test/fixtures/checked_in_gc.luac",
        "e1768dd5a40921af0e5d24b1d61c9fd4727c45716e28bf167246a45e38735a99",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite gengc.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/gengc.lua",
        "test/fixtures/checked_in_gengc.luac",
        "5a7a6e525752c97221fbabc4ea4374692e59b3167f6f836d10ceffef16574e03",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite tracegc.lua bytecode" {
    try runPinnedSuiteAnyResult(
        "../lualike/luascripts/test/tracegc.lua",
        "test/fixtures/checked_in_tracegc.luac",
        "b064a642e2d5d22c2101ec4fe0a5d805ba633ca5b69470d20ec48b4ee5ca360b",
        .{ .exact = "" },
        &.{},
    );
}

test "suite verybig.lua bytecode" {
    try runPinnedSuiteResult(
        "../lualike/luascripts/test/verybig.lua",
        "test/fixtures/checked_in_verybig.luac",
        "2b6d30c69cbe6974068881108eae297bdedd275b429be8ec614bf5f8ee89707e",
        .{ .exact = "testing RK\n" },
        &.{},
        .{ .integer = 10 },
        .exact,
    );
}

test "suite nextvar.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/nextvar.lua",
        "test/fixtures/checked_in_nextvar.luac",
        "a49a917beb9e5c000d60baed697cefcdcb4ca985bba27b71d587cff8776b5029",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite code.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/code.lua",
        "test/fixtures/checked_in_code.luac",
        "b63335ff980dd318f1cc4aa81bbd54952afc7ac3688c7d9042ea4c45e9993663",
        .{ .exact = "\n >>> testC not active: skipping opcode tests <<<\n\n" },
        &.{},
    );
}

test "suite coroutine.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/coroutine.lua",
        "test/fixtures/checked_in_coroutine.luac",
        "d38f7fa8570abb09154d9bf0d8cea34fee08953f0880f3e9c5a641a826c6dfc9",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite locals.lua bytecode" {
    try runPinnedSuiteResult(
        "../lualike/luascripts/test/locals.lua",
        "test/fixtures/checked_in_locals.luac",
        "18ae6afd83f3380f38481735f5dc079f31ef2cd86e76f69e55be9f7f4b19fd33",
        .{ .suffix = "OK\n" },
        tracegc_dependencies,
        .{ .integer = 5 },
        .exact,
    );
}

test "suite db.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/db.lua",
        "test/fixtures/checked_in_db.luac",
        "a4e59a005a260d14929778ef422014d11bbf8560744008afc6bc133f93446d88",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite errors.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/errors.lua",
        "test/fixtures/checked_in_errors.luac",
        "9f3f3900c26a3dca32b12e3b4b21b90c9defdb5b9568cc63c3f8f8dfc8f98369",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite cstack.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/cstack.lua",
        "test/fixtures/checked_in_cstack.luac",
        "52ad964a0cf6161c58161d9dd0fcbec81bec949fb7ebd4ea1201c5c978df899c",
        .{ .suffix = "OK\n" },
        tracegc_dependencies,
    );
}

test "suite heavy.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/heavy.lua",
        "test/fixtures/checked_in_heavy.luac",
        "fe806b885b962d67a1856d65c2d5cc0d0c2aa7c105b8321ced41498bdb1e2f8d",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "compiled condition preserves locals and global side effects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try env.set("IX", .{ .boolean = false });
    const prototype = try @import("compiler.zig").compile(arena.allocator(), "local k10<const> = 10; if k10 then IX = true end; return k10");
    const value = try executeWithEnvironment(arena.allocator(), prototype.*, &env);
    try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = 10 }), value);
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, (try env.globalTable()).get(.{ .string = "IX" }));
}

test "Lua length operator handles dense, sparse, and extreme integer keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try openLibraries(&env);

    const source =
        \\local empty = {}
        \\assert(#empty == 0)
        \\local dense = {}
        \\for i = 1, 128 do
        \\  dense[i] = true
        \\  assert(#dense == i)
        \\end
        \\dense[64] = nil
        \\local hole = #dense
        \\assert(hole == 63 or hole == 128)
        \\local sparse = {}
        \\for bit = 0, 62 do sparse[1 << bit] = true end
        \\local border = #sparse
        \\assert(border > 0 and border <= 63)
        \\assert(sparse[border] and not sparse[border + 1])
        \\sparse[math.maxinteger] = true
        \\border = #sparse
        \\assert(border > 0 and border <= 64)
        \\assert(sparse[border] and not sparse[border + 1])
        \\return true
    ;
    const prototype = try @import("compiler.zig").compile(arena.allocator(), source);
    const result = try executeWithEnvironment(arena.allocator(), prototype.*, &env);
    try std.testing.expectEqualDeep(@as(?Constant, .{ .boolean = true }), result);
}

test "NOT preserves aliased nonboolean operands before writing its result" {
    for ([_]Constant{ .nil, .{ .boolean = false }, .{ .boolean = true }, .{ .integer = 10 }, .{ .integer = 0 }, .{ .number = 0.0 }, .{ .string = "" } }) |value| {
        var constants = [_]Constant{value};
        var code = [_]u32{ opcode_load_k, opcode_not, opcode_not, opcode_return1 | (2 << 16) };
        const result = try execute(std.testing.allocator, testPrototype(&code, &constants, 1));
        try std.testing.expectEqualDeep(@as(?Constant, .{ .boolean = truthy(value) }), result);
    }
}

test "userdata equality dispatch keeps operands live during collection" {
    const Callback = struct {
        fn equal(ctx: *NativeContext, args: []const Constant) anyerror![]const Constant {
            try ctx.collect();
            try std.testing.expect(args[0] == .userdata and args[1] == .userdata);
            try std.testing.expect(args[0].userdata != args[1].userdata);
            try std.testing.expectEqual(std.Io.File.stdin().handle, args[0].userdata.file.handle);
            try ctx.output.append(ctx.environment.heap(), .{ .boolean = true });
            return ctx.output.items;
        }
    };
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const first = try env.newFileUserdata(std.Io.File.stdin());
    const second = try env.newFileUserdata(std.Io.File.stdin());
    const meta = try env.newTable();
    try meta.set(.{ .string = "__eq" }, .{ .native = Callback.equal });
    first.metatable = meta;
    var constants = [_]Constant{ .{ .userdata = first }, .{ .userdata = second } };
    var code = [_]u32{
        opcode_load_k,
        testAbc(opcode_load_k, 1, 0, 0) | (1 << 15),
        testAbc(opcode_eq, 0, 1, 0) | (1 << 15),
        opcode_jmp | (0x1000000 << 7),
        opcode_false_skip,
        opcode_load_true,
        testAbc(opcode_return1, 0, 2, 0),
    };
    try std.testing.expectEqualDeep(@as(?Constant, .{ .boolean = true }), try executeWithEnvironment(std.testing.allocator, testPrototype(&code, &constants, 2), &env));
    try std.testing.expect(!rawEqual(constants[0], constants[1]));
    try std.testing.expectEqual(@as(usize, 2), env.userdatas.items.len);
    try env.collect(&.{}, &.{});
    try std.testing.expectEqual(@as(usize, 0), env.userdatas.items.len);
    try std.testing.expectEqual(@as(usize, 16 * 1024 * 1024), env.closure_budget);
}

test "native root scopes preserve values held only by native operations" {
    const Callback = struct {
        fn run(ctx: *NativeContext, _: []const Constant) anyerror![]const Constant {
            const table = try ctx.environment.newTable();
            try table.set(.{ .string = "answer" }, .{ .integer = 42 });
            {
                const roots = try ctx.root(&.{.{ .table = table }});
                defer roots.deinit();
                try ctx.collect();
                try std.testing.expectEqual(@as(i64, 42), table.get(.{ .string = "answer" }).integer);
                try std.testing.expectEqual(@as(usize, 1), ctx.environment.tables.items.len);
            }
            try ctx.collect();
            try std.testing.expectEqual(@as(usize, 0), ctx.environment.tables.items.len);
            return &.{};
        }
    };
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var constants = [_]Constant{.{ .native = Callback.run }};
    var code = [_]u32{ opcode_load_k, testAbc(opcode_call, 0, 1, 1), testAbc(opcode_return0, 0, 1, 0) };
    try std.testing.expect((try executeWithEnvironment(std.testing.allocator, testPrototype(&code, &constants, 1), &env)) == null);
}

test "caught native string admission failures release temporary buffers" {
    const Helpers = struct {
        fn produce(ctx: *NativeContext, _: []const Constant) anyerror![]const Constant {
            const bytes = try ctx.allocator.alloc(u8, 262144);
            @memset(bytes, 'x');
            try ctx.output.append(ctx.environment.heap(), .{ .string = bytes });
            return ctx.output.items;
        }
        fn probe(ctx: *NativeContext, _: []const Constant) anyerror![]const Constant {
            const backing: *@import("heap.zig").Heap = @ptrCast(@alignCast(ctx.environment.allocator.ptr));
            try ctx.output.append(ctx.environment.heap(), .{ .integer = @intCast(backing.bytes) });
            return ctx.output.items;
        }
    };
    var backing: @import("heap.zig").Heap = .{ .backing = std.testing.allocator };
    var env: Environment = .{ .allocator = backing.allocator() };
    defer env.deinit();
    try openLibraries(&env);
    try env.set("produce", .{ .native = Helpers.produce });
    try env.set("probe", .{ .native = Helpers.probe });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), "pcall(produce); local before=probe(); for i=1,8 do pcall(produce) end; return probe()-before");
    try ownLiterals(&env, proto.*);
    const store = try env.strings();
    store.byte_limit = store.bytes_used;
    const result = (try executeWithEnvironment(std.testing.allocator, proto.*, &env)).?;
    try std.testing.expect(result.integer <= 65536);
}

test "failed code admission rolls back unpublished literal strings" {
    const Probe = struct {
        fn count(ctx: *NativeContext, _: []const Constant) anyerror![]const Constant {
            try ctx.output.append(ctx.environment.heap(), .{ .integer = @intCast((try ctx.environment.strings()).bytes_used) });
            return ctx.output.items;
        }
    };
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try openLibraries(&env);
    try env.set("probe", .{ .native = Probe.count });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source = try std.fmt.allocPrint(arena.allocator(), "local source=[=[return \"{s}\"]=]; load(source); local before=probe(); for i=1,8 do load(source) end; return probe()-before", .{"x" ** 300});
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try ownLiterals(&env, proto.*);
    env.code_budget = 0;
    const result = (try executeWithEnvironment(std.testing.allocator, proto.*, &env)).?;
    try std.testing.expectEqual(@as(i64, 0), result.integer);
}

test "suite strings.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/strings.lua",
        "test/fixtures/checked_in_strings.luac",
        "29ae5d36a220f6afcb865e094806fa70c9a05effc35bb83ace0e0bf647097fa6",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite sort.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/sort.lua",
        "test/fixtures/checked_in_sort.luac",
        "5cdda9fd24d3741084489e6be4525d05a26cf37377c85918a7436e18a4d1949c",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite events.lua bytecode" {
    try runPinnedSuiteResult(
        "../lualike/luascripts/test/events.lua",
        "test/fixtures/checked_in_events.luac",
        "4b7f4996ded5196e27d181a3b9e43e04de1fe9d7ddafde82beb4c325c5237d49",
        .{ .suffix = "OK\n" },
        &.{},
        .{ .integer = 12 },
        .exact,
    );
}

test "suite closure.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/closure.lua",
        "test/fixtures/checked_in_closure.luac",
        "d03b641a7a7c4cb395762321200532f786e1554395e8499838e702b56d21880a",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite constructs.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/constructs.lua",
        "test/fixtures/checked_in_constructs.luac",
        "fd4eeece596bf53ee3a8ed015960dd34f34abcc9991a332e3c4b83a374cb5514",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite vararg.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/vararg.lua",
        "test/fixtures/checked_in_vararg.luac",
        "46405b18946c40a9c092cc63216df9a3944562ce222acfd5e63ae78f19f356be",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite pm.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/pm.lua",
        "test/fixtures/checked_in_pm.luac",
        "7e75e7f0a8a92136d96ca8584a30f4332fdd861c0edebdced6475bb727803fc3",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite utf8.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/utf8.lua",
        "test/fixtures/checked_in_utf8.luac",
        "dc9ae3bc343e8fed200e8396119951386f0c0364223dee83d6e39736368f319c",
        .{ .suffix = "ok\n" },
        &.{},
    );
}

test "suite tpack.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/tpack.lua",
        "test/fixtures/checked_in_tpack.luac",
        "43984831af8269b9f9c1be90d39880863b395e835bf094e5dc5be2025674a246",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite bitwise.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/bitwise.lua",
        "test/fixtures/checked_in_bitwise.luac",
        "ea36f2c261483e85a65dffe41b0674fb92869a6372ac744ed7fea8304e6a8a19",
        .{ .suffix = "OK\n" },
        &.{.{
            .name = "bwcoercion",
            .source_path = "../lualike/luascripts/test/bwcoercion.lua",
            .chunk_path = "test/fixtures/checked_in_bwcoercion.luac",
            .source_hash = "e74cea2bb42125daca7f5536df31bb2684b74ffcbeb3b1198e31cc257aa659f6",
        }},
    );
}

const PinnedModule = struct {
    name: []const u8,
    source_path: []const u8,
    chunk_path: []const u8,
    source_hash: []const u8,
};

const tracegc_dependencies: []const PinnedModule = &.{.{
    .name = "tracegc",
    .source_path = "../lualike/luascripts/test/tracegc.lua",
    .chunk_path = "test/fixtures/checked_in_tracegc.luac",
    .source_hash = "b064a642e2d5d22c2101ec4fe0a5d805ba633ca5b69470d20ec48b4ee5ca360b",
}};

const PinnedOutput = union(enum) { exact: []const u8, suffix: []const u8 };

fn runPinnedSuite(
    source_path: []const u8,
    chunk_path: []const u8,
    source_hash: []const u8,
    expected: PinnedOutput,
    dependencies: []const PinnedModule,
) !void {
    try runPinnedSuiteResult(source_path, chunk_path, source_hash, expected, dependencies, null, .exact);
}

fn runPinnedSuiteAnyResult(
    source_path: []const u8,
    chunk_path: []const u8,
    source_hash: []const u8,
    expected: PinnedOutput,
    dependencies: []const PinnedModule,
) !void {
    try runPinnedSuiteResult(source_path, chunk_path, source_hash, expected, dependencies, null, .any);
}

fn runPinnedSuiteResult(
    source_path: []const u8,
    chunk_path: []const u8,
    source_hash: []const u8,
    expected: PinnedOutput,
    dependencies: []const PinnedModule,
    expected_result: ?Constant,
    result_check: union(enum) { exact, any, global_function: []const u8 },
) !void {
    const bytes = try readPinnedChunk(source_path, chunk_path, source_hash);
    defer std.testing.allocator.free(bytes);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var environment: Environment = .{ .allocator = std.testing.allocator };
    defer environment.deinit();
    var output: TestOutput = .{};
    defer output.deinit();
    environment.output = .{ .context = &output, .write = TestOutput.write };
    try openLibraries(&environment);
    try environment.set("_soft", .{ .boolean = true });
    try environment.set("_port", .{ .boolean = true });
    for (dependencies) |dependency| {
        const module_bytes = try readPinnedChunk(dependency.source_path, dependency.chunk_path, dependency.source_hash);
        defer std.testing.allocator.free(module_bytes);
        var results: std.ArrayList(Constant) = .empty;
        defer results.deinit(std.testing.allocator);
        var ctx: NativeContext = .{
            .environment = &environment,
            .allocator = arena.allocator(),
            .output = &results,
        };
        const load = (try environment.globalTable()).get(.{ .string = "load" }).native;
        const loaded = try load(&ctx, &.{
            .{ .string = module_bytes }, .{ .string = dependency.source_path }, .{ .string = "b" },
        });
        try std.testing.expect(loaded.len == 1 and loaded[0] == .function);
        try (try environment.preloadModules()).set(.{ .string = dependency.name }, loaded[0]);
    }
    const prototype = try parse(arena.allocator(), bytes);
    try ownLiterals(&environment, prototype);
    const result = executeWithEnvironment(arena.allocator(), prototype, &environment) catch |err| {
        std.debug.print("Suite output before failure:\n{s}\n", .{output.bytes.items});
        if (environment.last_error) |value| {
            var buffer: [64]u8 = undefined;
            std.debug.print("Lua error: {s}\n", .{try valueText(&buffer, value)});
        }
        return err;
    };
    switch (result_check) {
        .exact => try std.testing.expectEqualDeep(expected_result, result),
        .any => {},
        .global_function => |name| {
            const global = (try environment.globalTable()).get(.{ .string = name });
            try std.testing.expect(global == .function and result != null and result.? == .function);
            try std.testing.expect(global.function == result.?.function);
        },
    }
    switch (expected) {
        .exact => |text| try std.testing.expectEqualStrings(text, output.bytes.items),
        .suffix => |text| try std.testing.expect(std.mem.endsWith(u8, output.bytes.items, text)),
    }
}

fn readPinnedChunk(source_path: []const u8, chunk_path: []const u8, source_hash: []const u8) ![]u8 {
    const source = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        source_path,
        std.testing.allocator,
        .limited(max_chunk_bytes),
    );
    defer std.testing.allocator.free(source);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    const actual = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings(source_hash, &actual);
    return std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        chunk_path,
        std.testing.allocator,
        .limited(max_chunk_bytes),
    );
}

test "immediate shifts preserve operand order and companion semantics" {
    const Case = struct { op: u32, operand: i64, immediate: i32, companion: i32, event: u32, flip: bool = false, result: i64 };
    for ([_]Case{
        .{ .op = opcode_shl_i, .operand = 3, .immediate = 2, .companion = 2, .event = 16, .flip = true, .result = 16 },
        .{ .op = opcode_shl_i, .operand = -1, .immediate = 8, .companion = 8, .event = 16, .flip = true, .result = 4 },
        .{ .op = opcode_shr_i, .operand = -1, .immediate = 1, .companion = 1, .event = 17, .result = std.math.maxInt(i64) },
        .{ .op = opcode_shr_i, .operand = 3, .immediate = -2, .companion = 2, .event = 16, .result = 12 },
        .{ .op = opcode_shr_i, .operand = 3, .immediate = -2, .companion = -2, .event = 17, .result = 12 },
        .{ .op = opcode_shr_i, .operand = -1, .immediate = 64, .companion = 64, .event = 17, .result = 0 },
    }) |case| {
        var constants = [_]Constant{.{ .integer = case.operand }};
        var code = [_]u32{
            opcode_load_k,
            case.op | (@as(u32, @intCast(case.immediate + 127)) << 24),
            opcode_mm_bin_i | (@as(u32, @intCast(case.companion + 127)) << 16) |
                (case.event << 24) | (@as(u32, @intFromBool(case.flip)) << 15),
            opcode_return1 | (2 << 16),
        };
        try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = case.result }), try execute(std.testing.allocator, testPrototype(&code, &constants, 1)));
        code[2] ^= 1 << 24; // Wrong metamethod event must not be silently skipped.
        try std.testing.expectError(error.InvalidArithmeticCompanion, execute(std.testing.allocator, testPrototype(&code, &constants, 1)));
    }
}

test "immediate metamethod calls use original operands and direction" {
    const Check = struct {
        fn invoke(ctx: *NativeContext, args: []const Constant) anyerror![]const Constant {
            const globals = try ctx.environment.globalTable();
            try std.testing.expectEqual(@as(usize, 2), args.len);
            try std.testing.expectEqualDeep(globals.get(.{ .string = "left" }), args[0]);
            try std.testing.expectEqualDeep(globals.get(.{ .string = "right" }), args[1]);
            try ctx.output.append(ctx.environment.heap(), .{ .boolean = true });
            return ctx.output.items;
        }
    };
    const Case = struct { op: u32, immediate: i32, companion: i32, event: u32, flipped: bool };
    for ([_]Case{
        .{ .op = opcode_shl_i, .immediate = 2, .companion = 2, .event = 16, .flipped = true },
        .{ .op = opcode_shr_i, .immediate = -2, .companion = 2, .event = 16, .flipped = false },
        .{ .op = opcode_shr_i, .immediate = -2, .companion = -2, .event = 17, .flipped = false },
    }) |case| {
        var env: Environment = .{ .allocator = std.testing.allocator };
        defer env.deinit();
        const table = try env.newTable();
        const meta = try env.newTable();
        table.metatable = meta;
        try meta.set(.{ .string = if (case.event == 16) "__shl" else "__shr" }, .{ .native = Check.invoke });
        const object: Constant = .{ .table = table };
        const immediate: Constant = .{ .integer = case.companion };
        try env.set("left", if (case.flipped) immediate else object);
        try env.set("right", if (case.flipped) object else immediate);
        var constants = [_]Constant{object};
        const code = [_]u32{
            opcode_load_k,
            case.op | (@as(u32, @intCast(case.immediate + 127)) << 24),
            opcode_mm_bin_i | (@as(u32, @intCast(case.companion + 127)) << 16) |
                (case.event << 24) | (@as(u32, @intFromBool(case.flipped)) << 15),
            opcode_return1 | (2 << 16),
        };
        try std.testing.expectEqualDeep(@as(?Constant, .{ .boolean = true }), try executeWithEnvironment(std.testing.allocator, testPrototype(&code, &constants, 1), &env));
    }
}

test "loaded math module preserves exact numeric kinds" {
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try openLibraries(&env);
    var results: std.ArrayList(Constant) = .empty;
    defer results.deinit(std.testing.allocator);
    var ctx: NativeContext = .{ .environment = &env, .allocator = std.testing.allocator, .output = &results };
    const module = (try env.loadedModules()).get(.{ .string = "math" });
    const require = (try env.globalTable()).get(.{ .string = "require" }).native;
    try std.testing.expectEqualDeep(module, (try require(&ctx, &.{.{ .string = "math" }}))[0]);
    const Call = struct {
        fn invoke(context: *NativeContext, table: *Table, name: []const u8, args: []const Constant) !Constant {
            context.output.clearRetainingCapacity();
            return (try table.get(.{ .string = name }).native(context, args))[0];
        }
    };
    const max: Constant = .{ .integer = std.math.maxInt(i64) };
    const min: Constant = .{ .integer = std.math.minInt(i64) };
    try std.testing.expectEqualDeep(max, try Call.invoke(&ctx, module.table, "floor", &.{max}));
    try std.testing.expectEqualDeep(min, try Call.invoke(&ctx, module.table, "abs", &.{min}));
    try std.testing.expectEqualDeep(@as(Constant, .{ .integer = -4 }), try Call.invoke(&ctx, module.table, "floor", &.{.{ .number = -3.4 }}));
    try std.testing.expectEqualDeep(@as(Constant, .{ .integer = -3 }), try Call.invoke(&ctx, module.table, "ceil", &.{.{ .number = -3.4 }}));
    try std.testing.expectEqualDeep(@as(Constant, .{ .number = 3 }), try Call.invoke(&ctx, module.table, "log", &.{ .{ .integer = 8 }, .{ .integer = 2 } }));
    try std.testing.expectEqualDeep(max, try Call.invoke(&ctx, module.table, "tointeger", &.{.{ .string = "9223372036854775807" }}));
    try std.testing.expectEqualDeep(@as(Constant, .nil), try Call.invoke(&ctx, module.table, "tointeger", &.{.{ .number = std.math.inf(f64) }}));
    try std.testing.expectEqualStrings("integer", (try Call.invoke(&ctx, module.table, "type", &.{max})).string);
    try std.testing.expectEqualStrings("float", (try Call.invoke(&ctx, module.table, "type", &.{.{ .number = 1.0 }})).string);
    try std.testing.expectError(error.LuaError, require(&ctx, &.{.{ .string = "missing" }}));
}

test "bitwise register and constant opcodes preserve aliases and exact integers" {
    for ([_]u32{ opcode_band, opcode_bor, opcode_bxor, opcode_shl, opcode_shr, opcode_band_k, opcode_bor_k, opcode_bxor_k }) |op| {
        var constants = [_]Constant{ .{ .integer = -1 }, .{ .number = 1.0 } };
        const code = [_]u32{
            opcode_load_k,
            opcode_load_k | (1 << 7) | (1 << 15),
            op | (1 << 24), // A aliases B; C is register/constant 1.
            (if (op <= opcode_bxor_k) @as(u32, opcode_mm_bin_k) else opcode_mm_bin) |
                (1 << 16) | (metamethodEvent(op) << 24),
            opcode_return1 | (2 << 16),
        };
        const expected: i64 = switch (op) {
            opcode_band, opcode_band_k => 1,
            opcode_bor, opcode_bor_k => -1,
            opcode_bxor, opcode_bxor_k, opcode_shl => -2,
            opcode_shr => std.math.maxInt(i64),
            else => unreachable,
        };
        try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = expected }), try execute(std.testing.allocator, testPrototype(&code, &constants, 2)));
    }
    var constants = [_]Constant{.{ .integer = std.math.minInt(i64) }};
    const code = [_]u32{ opcode_load_k, opcode_bnot, opcode_return1 | (2 << 16) };
    try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = std.math.maxInt(i64) }), try execute(std.testing.allocator, testPrototype(&code, &constants, 1)));
}

test "bitwise conversion and shift boundaries follow Lua" {
    try std.testing.expectEqual(@as(i64, 0), try bitwiseInteger(.{ .number = -0.0 }));
    try std.testing.expectEqual(std.math.minInt(i64), try bitwiseInteger(.{ .number = -0x1p63 }));
    for ([_]f64{ 1.5, 0x1p63, std.math.inf(f64), std.math.nan(f64) }) |n|
        try std.testing.expectError(error.NotInteger, bitwiseInteger(.{ .number = n }));
    try std.testing.expectError(error.BitwiseTypeError, bitwiseInteger(.nil));
    try std.testing.expectEqual(@as(i64, 2), bitwise(opcode_shr, 1, -1));
    try std.testing.expectEqual(std.math.maxInt(i64), bitwise(opcode_shl, -1, -1));
    for ([_]i64{ -64, 64, std.math.minInt(i64), std.math.maxInt(i64) }) |count| {
        try std.testing.expectEqual(@as(i64, 0), bitwise(opcode_shl, -1, count));
        try std.testing.expectEqual(@as(i64, 0), bitwise(opcode_shr, -1, count));
    }
}

test "register VM executes LOADI and RETURN1" {
    const code = [_]u32{
        opcode_load_i | (@as(u32, 0x10029) << 15), // LOADI 0 42
        opcode_return1 | (@as(u32, 2) << 16), // RETURN1 0
    };
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = 42 }), try execute(std.testing.allocator, proto));
}

test "register VM accepts Lua 5.5 RETURN0 field widths" {
    const code = [_]u32{opcode_return0 | (@as(u32, 1) << 16)};
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectEqual(@as(?Constant, null), try execute(std.testing.allocator, proto));
}

test "empty RETURN does not read its one-past-end base register" {
    const code = [_]u32{
        opcode_load_i | (@as(u32, 0x10028) << 15), // LOADI 0 41
        opcode_load_i | (@as(u32, 0x10029) << 15) | (@as(u32, 1) << 7), // LOADI 1 42
        opcode_return | (@as(u32, 2) << 7) | (@as(u32, 1) << 16), // RETURN 2 1 0
    };
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &.{},
        .max_stack = 2,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectEqual(@as(?Constant, null), try execute(std.testing.allocator, proto));
}

test "Lua modulo follows the divisor sign for numeric types" {
    try std.testing.expectEqual(@as(i64, -1), try integerArithmetic(opcode_mod, 5, -3));
    try std.testing.expectEqual(@as(f64, -1), luaFloatMod(5, -3));
    try std.testing.expectEqual(std.math.inf(f64), luaFloatMod(-5.5, std.math.inf(f64)));
    try std.testing.expectEqual(-std.math.inf(f64), luaFloatMod(5.5, -std.math.inf(f64)));
}

test "integer arithmetic wraps at signed 64-bit boundaries" {
    const min = std.math.minInt(i64);
    const max = std.math.maxInt(i64);
    try std.testing.expectEqual(min, try integerArithmetic(opcode_add, max, 1));
    try std.testing.expectEqual(max, try integerArithmetic(opcode_sub, min, 1));
    try std.testing.expectEqual(@as(i64, -2), try integerArithmetic(opcode_mul, max, 2));
    try std.testing.expectEqual(min, try integerArithmetic(opcode_idiv, min, -1));
    try std.testing.expectEqual(@as(i64, 0), try integerArithmetic(opcode_mod, min, -1));
    try std.testing.expectEqual(@as(i64, -2), try integerArithmetic(opcode_idiv, -5, 3));
    try std.testing.expectEqual(@as(i64, -2), try integerArithmetic(opcode_idiv, 5, -3));
    try std.testing.expectError(error.IntegerDivisionByZero, integerArithmetic(opcode_idiv, min, 0));
    try std.testing.expectError(error.IntegerModuloByZero, integerArithmetic(opcode_mod, max, 0));
}

test "mixed power matches upstream libm overflow" {
    try std.testing.expectEqual(
        std.math.inf(f64),
        floatArithmetic(opcode_pow, 1.0000000000000002, @floatFromInt(@as(i64, 3196577161301000000))),
    );
}

test "register arithmetic retains integer precision and aliases its source" {
    const code = [_]u32{
        opcode_load_k,
        opcode_add_i | (@as(u32, 128) << 24), // ADDI R0 R0 +1
        opcode_mm_bin_i | (@as(u32, 128) << 16) | (@as(u32, 6) << 24),
        opcode_return1 | (@as(u32, 2) << 16),
    };
    var constants = [_]Constant{.{ .integer = std.math.maxInt(i64) }};
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &constants,
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectEqualDeep(
        @as(?Constant, .{ .integer = std.math.minInt(i64) }),
        try execute(std.testing.allocator, proto),
    );
}

test "Lua integer varints preserve the entire signed 64-bit range" {
    const max_encoded = [_]u8{ 0x81, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7e };
    var max_reader = Reader{
        .bytes = &max_encoded,
        .allocation_remaining = max_chunk_bytes,
        .saved_strings = &.{},
    };
    try std.testing.expectEqual(std.math.maxInt(i64), try max_reader.luaInteger());

    const min_encoded = [_]u8{ 0x81, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f };
    var min_reader = Reader{
        .bytes = &min_encoded,
        .allocation_remaining = max_chunk_bytes,
        .saved_strings = &.{},
    };
    try std.testing.expectEqual(std.math.minInt(i64), try min_reader.luaInteger());
}

test "whole-prototype validation rejects code after an early return" {
    const code = [_]u32{
        opcode_return0 | (@as(u32, 1) << 16),
        127, // Unknown opcode, even after the returning instruction.
    };
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(error.UnsupportedOpcode, execute(std.testing.allocator, proto));
}

test "register VM rejects inconsistent nested prototype metadata" {
    const code = [_]u32{opcode_return0 | (@as(u32, 1) << 16)};
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 1,
    };
    try std.testing.expectError(
        error.InvalidPrototype,
        execute(std.testing.allocator, proto),
    );
}

test "arithmetic companions validate immediate and noncommutative flip fields" {
    const bad_immediate = [_]u32{
        opcode_load_i | (@as(u32, 0x10009) << 15), // LOADI 0 10
        opcode_add_i | (@as(u32, 1) << 7) | (@as(u32, 129) << 24), // ADDI 1 0 2
        opcode_mm_bin_i | (@as(u32, 132) << 16) | (@as(u32, 6) << 24), // +5
        opcode_return1 | (@as(u32, 1) << 7) | (@as(u32, 2) << 16),
    };
    const immediate_proto = Prototype{
        .code = @constCast(&bad_immediate),
        .constants = &.{},
        .max_stack = 2,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(
        error.InvalidArithmeticCompanion,
        execute(std.testing.allocator, immediate_proto),
    );

    const flipped_subtraction = [_]u32{
        opcode_load_i | (@as(u32, 0x10009) << 15), // LOADI 0 10
        opcode_sub_k | (@as(u32, 1) << 7) | (@as(u32, 1) << 15), // SUBK 1 0 K[0]
        opcode_mm_bin_k | (@as(u32, 1) << 15) | (@as(u32, 7) << 24), // flipped __sub
        opcode_return1 | (@as(u32, 1) << 7) | (@as(u32, 2) << 16),
    };
    var subtraction_constants = [_]Constant{.{ .integer = 3 }};
    const subtraction_proto = Prototype{
        .code = @constCast(&flipped_subtraction),
        .constants = &subtraction_constants,
        .max_stack = 2,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(
        error.InvalidArithmeticCompanion,
        execute(std.testing.allocator, subtraction_proto),
    );
}

test "RETURN frame base and vararg flags are validated" {
    const return_far = [_]u32{
        opcode_return | (@as(u32, 255) << 7) | (@as(u32, 1) << 16),
    };
    const far_proto = Prototype{
        .code = @constCast(&return_far),
        .constants = &.{},
        .max_stack = 2,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(error.InvalidRegister, execute(std.testing.allocator, far_proto));

    const return_vararg = [_]u32{
        opcode_return | (@as(u32, 1) << 16) | (@as(u32, 1) << 24),
    };
    const non_vararg_proto = Prototype{
        .code = @constCast(&return_vararg),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(
        error.InvalidReturnFlags,
        execute(std.testing.allocator, non_vararg_proto),
    );
}

test "hidden-vararg RETURN C and VARARGPREP A follow Lua 5.5" {
    const code = [_]u32{
        opcode_vararg_prep,
        opcode_load_i | (@as(u32, 0x10029) << 15),
        opcode_return | (@as(u32, 2) << 16) | (@as(u32, 2) << 24),
    };
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 1,
        .flags = 0x01,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = 42 }), try execute(std.testing.allocator, proto));
}

test "vararg-table-only prototypes also allow VARARGPREP" {
    const code = [_]u32{
        opcode_vararg_prep,
        opcode_load_i | (@as(u32, 0x10029) << 15),
        opcode_return1 | (@as(u32, 2) << 16),
    };
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0x02,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = 42 }), try execute(std.testing.allocator, proto));
}

test "hidden-vararg prototypes require a prologue and full RETURN" {
    const missing_prep_code = [_]u32{
        opcode_load_i | (@as(u32, 0x10029) << 15),
        opcode_return1 | (@as(u32, 2) << 16),
    };
    const missing_prep = Prototype{
        .code = @constCast(&missing_prep_code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0x01,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(error.MissingVarargPrep, execute(std.testing.allocator, missing_prep));

    const short_return_code = [_]u32{
        opcode_vararg_prep,
        opcode_load_i | (@as(u32, 0x10029) << 15),
        opcode_return1 | (@as(u32, 2) << 16),
    };
    const short_return = Prototype{
        .code = @constCast(&short_return_code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0x01,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(
        error.UnsupportedReturnClose,
        execute(std.testing.allocator, short_return),
    );
}

fn testAbc(op: u32, a: u8, b: u8, c: u8) u32 {
    return op | (@as(u32, a) << 7) | (@as(u32, b) << 16) | (@as(u32, c) << 24);
}

test {
    _ = @import("heap.zig");
    _ = @import("stdlib/io.zig");
    _ = @import("stdlib/os.zig");
    _ = @import("collector_tests.zig");
    _ = @import("../frontend/readonly.zig");
}

test "retained code uses the tracked heap without double accounting" {
    var env: Environment = .{ .allocator = std.testing.allocator };
    var arena = std.heap.ArenaAllocator.init(env.heap());
    defer arena.deinit();
    _ = try arena.allocator().alloc(u8, 1000);
    const before = env.tracked.bytes;
    try env.retainCode(&arena);
    try std.testing.expect(env.tracked.bytes >= before);
    try std.testing.expectEqual(@as(usize, 0), arena.queryCapacity());
    try std.testing.expectEqual(@as(usize, 1), env.code_arenas.items.len);
    env.deinit();
    try std.testing.expectEqual(@as(usize, 0), env.tracked.bytes);

    var untracked = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer untracked.deinit();
    var other: Environment = .{ .allocator = std.testing.allocator };
    defer other.deinit();
    try std.testing.expectError(error.CodeAllocatorMismatch, other.retainCode(&untracked));
    try std.testing.expectEqual(@as(usize, 0), other.code_arenas.items.len);
}

test "GETVARG reads typed keys and trailing nils without a table" {
    const child_code = [_]u32{
        opcode_vararg_prep,              opcode_load_k, opcode_get_vararg,
        testAbc(opcode_return, 0, 2, 1),
    };
    const root_code = [_]u32{
        opcode_closure,
        testAbc(opcode_load_k, 1, 0, 0),
        testAbc(opcode_load_k, 2, 0, 0) | (1 << 15),
        testAbc(opcode_load_k, 3, 0, 0) | (2 << 15),
        testAbc(opcode_call, 0, 4, 2),
        testAbc(opcode_return1, 0, 2, 0),
    };
    var arguments = [_]Constant{ .{ .integer = 7 }, .{ .integer = 9 }, .nil };
    const cases = [_]struct { key: Constant, want: Constant }{
        .{ .key = .{ .integer = 1 }, .want = .{ .integer = 7 } },
        .{ .key = .{ .number = 2.0 }, .want = .{ .integer = 9 } },
        .{ .key = .{ .integer = 3 }, .want = .nil },
        .{ .key = .{ .integer = 0 }, .want = .nil },
        .{ .key = .{ .integer = std.math.minInt(i64) }, .want = .nil },
        .{ .key = .{ .number = 1.1 }, .want = .nil },
        .{ .key = .{ .number = std.math.nan(f64) }, .want = .nil },
        .{ .key = .{ .number = std.math.inf(f64) }, .want = .nil },
        .{ .key = .{ .string = "n" }, .want = .{ .integer = 3 } },
        .{ .key = .{ .string = "n\x00" }, .want = .nil },
        .{ .key = .{ .string = "1" }, .want = .nil },
        .{ .key = .{ .boolean = true }, .want = .nil },
    };
    for (cases) |case| {
        var env: Environment = .{ .allocator = std.testing.allocator };
        defer env.deinit();
        var keys = [_]Constant{case.key};
        var children = [_]Prototype{.{
            .code = @constCast(&child_code),
            .constants = &keys,
            .max_stack = 1,
            .parameter_count = 0,
            .flags = 1,
            .upvalue_count = 0,
            .child_count = 0,
        }};
        const root: Prototype = .{
            .code = @constCast(&root_code),
            .constants = &arguments,
            .max_stack = 4,
            .parameter_count = 0,
            .flags = 0,
            .upvalue_count = 0,
            .child_count = 1,
            .children = &children,
        };
        try std.testing.expectEqualDeep(@as(?Constant, case.want), try executeWithEnvironment(std.testing.allocator, root, &env));
        try std.testing.expectEqual(@as(usize, 0), env.tables.items.len);
    }
}

test "named vararg invalid counts raise a Lua error without protection" {
    const code = [_]u32{
        opcode_vararg_prep,
        testAbc(opcode_load_k, 1, 0, 0) | (1 << 15),
        testAbc(opcode_set_field, 0, 0, 1),
        testAbc(opcode_vararg, 1, 0, 0) | (1 << 15),
        testAbc(opcode_return, 1, 0, 0),
    };
    for ([_]Constant{ .{ .integer = -1 }, .{ .integer = std.math.maxInt(i64) }, .{ .number = 1.0 }, .nil }) |invalid| {
        var env: Environment = .{ .allocator = std.testing.allocator };
        defer env.deinit();
        var constants = [_]Constant{ .{ .string = "n" }, invalid };
        const proto: Prototype = .{
            .code = @constCast(&code),
            .constants = &constants,
            .max_stack = 2,
            .parameter_count = 0,
            .flags = 2,
            .upvalue_count = 0,
            .child_count = 0,
        };
        try std.testing.expectError(error.LuaError, executeWithEnvironment(std.testing.allocator, proto, &env));
        try std.testing.expectEqualStrings("vararg table has no proper 'n'", env.last_error.?.string);
    }
}

test "ERRNNIL distinguishes nil from false and validates its diagnostic index" {
    var code = [_]u32{
        opcode_load_k | (1 << 15),
        opcode_err_nnil | (1 << 15),
        testAbc(opcode_return1, 0, 2, 0),
    };
    var constants = [_]Constant{ .{ .string = "answer" }, .nil };
    const proto: Prototype = .{
        .code = &code,
        .constants = &constants,
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try std.testing.expectEqualDeep(@as(?Constant, .nil), try executeWithEnvironment(std.testing.allocator, proto, &env));
    constants[1] = .{ .boolean = false };
    try std.testing.expectError(error.LuaError, executeWithEnvironment(std.testing.allocator, proto, &env));
    try std.testing.expectEqualStrings("global 'answer' already defined", env.last_error.?.string);
    code[1] = opcode_err_nnil | (3 << 15);
    try std.testing.expectError(error.InvalidConstant, prepare(std.testing.allocator, proto));
}

test "vararg validation rejects conflicting flags and prologue reentry" {
    var code = [_]u32{
        opcode_vararg_prep,
        opcode_jmp | ((0xffffff - 2) << 7),
        testAbc(opcode_return0, 0, 1, 0),
    };
    var proto: Prototype = .{
        .code = &code,
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 2,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(error.InvalidJumpTarget, prepare(std.testing.allocator, proto));
    proto.flags = 3;
    try std.testing.expectError(error.InvalidPrototype, prepare(std.testing.allocator, proto));
    proto.flags = 2;
    proto.parameter_count = 1;
    try std.testing.expectError(error.InvalidPrototype, prepare(std.testing.allocator, proto));
    proto.parameter_count = 0;
    code[1] = opcode_get_vararg;
    try std.testing.expectError(error.InvalidVarargPrep, prepare(std.testing.allocator, proto));
    proto.flags = 1;
    code[1] = testAbc(opcode_get_vararg, 0, 0, 1);
    try std.testing.expectError(error.InvalidRegister, prepare(std.testing.allocator, proto));
}
