//! Bounded source-to-register-bytecode compiler.
//!
//! The compiler consumes the shared frontend AST and emits a native bytecode
//! prototype. It owns register assignment, lexical bindings, upvalue
//! resolution, jump patching, constants, and call-result conventions. It is
//! intentionally bounded; unsupported syntax or resource exhaustion returns a
//! diagnostic instead of silently selecting the source interpreter.
//!
//! Compiler scratch state may borrow AST nodes, while the emitted prototype
//! owns its instruction and constant storage. The emitter must either finish
//! and transfer the prototype to its caller or release every partially built
//! list through `deinit`.
const std = @import("std");
const parser = @import("../frontend/parser.zig");
const vm = @import("vm.zig");
const readonly = @import("../frontend/readonly.zig");
const jumps = @import("../frontend/goto.zig");
pub const Diagnostic = readonly.Diagnostic;

/// Bound parser recursion and work while allowing the checked-in suite files.
/// The compiler still enforces tighter register, constant, function, and chunk
/// limits below; this is only the lexer token budget.
pub const max_source_tokens = 65536;

/// Compiles source and returns an allocator-owned bytecode prototype.
///
/// The parser arena is temporary; the returned prototype owns its emitted
/// instruction, constant, child, and debug slices through `allocator`.
/// Compilation diagnostics are freed before returning an error.
pub fn compile(allocator: std.mem.Allocator, source: []const u8) !*vm.Prototype {
    var diagnostic: Diagnostic = .{};
    defer if (diagnostic.message) |message| allocator.free(message);
    return compileDiagnosed(allocator, source, &diagnostic);
}

/// Compiles source while preserving a caller-owned diagnostic record.
///
/// The diagnostic message, when present, is allocated from `allocator`.
/// Callers own that message after this function returns and must free it when
/// the diagnostic is no longer needed.
pub fn compileDiagnosed(allocator: std.mem.Allocator, source: []const u8, diagnostic: *Diagnostic) !*vm.Prototype {
    if (source.len > vm.max_chunk_bytes) return error.ChunkLimitExceeded;
    var lexer = parser.Lexer.init(source);
    var tokens: usize = 0;
    while (true) {
        const token = lexer.next() catch |err| {
            if (lexer.malformed_number) |number| {
                diagnostic.line = lexer.line;
                diagnostic.message = try std.fmt.allocPrint(allocator, ":{d}: malformed number near '{s}'", .{ lexer.line, number });
                return err;
            }
            if (err == error.UnexpectedChar and lexer.start < source.len and !std.ascii.isPrint(source[lexer.start])) {
                diagnostic.line = lexer.line;
                diagnostic.message = try std.fmt.allocPrint(allocator, ":{d}: unexpected symbol near '<\\{d}>'", .{ lexer.line, source[lexer.start] });
            }
            if (err == error.UnterminatedString) break;
            return err;
        };
        if (token.kind == .eof) break;
        tokens += 1;
        if (tokens > max_source_tokens) return error.SourceCompileLimit;
    }
    var parse_diagnostic: parser.Diagnostic = .{};
    var p = parser.Parser.initDiagnosed(source, &parse_diagnostic);
    defer p.deinit();
    const chunk = p.parseCompleteChunk() catch |err| {
        if (parse_diagnostic.message) |message| {
            diagnostic.message = if (parse_diagnostic.line == 0)
                try allocator.dupe(u8, message)
            else
                try std.fmt.allocPrint(allocator, ":{d}: {s}", .{ parse_diagnostic.line, message });
            diagnostic.line = parse_diagnostic.line;
        }
        return err;
    };
    try readonly.validate(p.arena.allocator(), allocator, source, chunk.stats, diagnostic);
    // Only the lookup table is scratch; its keys back the emitted constants.
    var literal_strings = std.StringHashMap(void).init(p.arena.allocator());
    var emitter: Emitter = .{
        .allocator = allocator,
        .literal_strings = &literal_strings,
        .source = source,
        .diagnostic = diagnostic,
        .statement_lines = &p.statement_lines,
    };
    defer emitter.deinit();
    const prototype = try allocator.create(vm.Prototype);
    prototype.* = try emitter.finish(chunk.stats, p.last_token_line);
    return prototype;
}

/// Mutable compiler state for one function prototype.
///
/// Nested function emitters point at their parent for lexical resolution.
/// Lists are scratch state until `finish` transfers them into a prototype.
const Emitter = struct {
    allocator: std.mem.Allocator,
    literal_strings: *std.StringHashMap(void),
    source: []const u8,
    diagnostic: *Diagnostic,
    jump_plan: ?jumps.Plan = null,
    label_pcs: std.AutoHashMapUnmanaged(*const parser.Stat, usize) = .empty,
    pending_jumps: std.ArrayList(struct { pc: usize, target: *const parser.Stat }) = .empty,
    statement_lines: *const std.AutoHashMapUnmanaged(*const parser.Stat, u32),
    current_line: u32 = 1,
    lines: std.ArrayList(i32) = .empty,
    code: std.ArrayList(u32) = .empty,
    constants: std.ArrayList(vm.Constant) = .empty,
    next_register: usize = 0,
    max_register: usize = 0,
    locals: std.ArrayList(struct { name: []const u8, register: u8, debug_index: usize, closing: bool = false }) = .empty,
    globals: std.ArrayList(struct { name: []const u8, local_depth: usize }) = .empty,
    debug_locals: std.ArrayList(vm.LocalVariable) = .empty,
    loops: std.ArrayList(std.ArrayList(usize)) = .empty,
    loop_local_counts: std.ArrayList(usize) = .empty,
    children: std.ArrayList(vm.Prototype) = .empty,
    descriptors: std.ArrayList(vm.UpvalueDescriptor) = .empty,
    capture_names: std.ArrayList(?[]const u8) = .empty,
    parent: ?*Emitter = null,
    definition_line: u32 = 0,
    parameters: usize = 0,
    flags: u8 = 1,

    /// Releases all scratch lists that were not transferred by `finish`.
    fn deinit(self: *Emitter) void {
        if (self.jump_plan) |*plan| plan.deinit();
        self.label_pcs.deinit(self.allocator);
        self.pending_jumps.deinit(self.allocator);
        self.lines.deinit(self.allocator);
        self.code.deinit(self.allocator);
        self.constants.deinit(self.allocator);
        self.locals.deinit(self.allocator);
        self.globals.deinit(self.allocator);
        self.loop_local_counts.deinit(self.allocator);
        self.debug_locals.deinit(self.allocator);
        self.descriptors.deinit(self.allocator);
        self.capture_names.deinit(self.allocator);
        self.children.deinit(self.allocator);
        for (self.loops.items) |*breaks| breaks.deinit(self.allocator);
        self.loops.deinit(self.allocator);
    }

    /// Emits the function body and transfers completed lists into a prototype.
    ///
    /// The caller must not call `deinit` on transferred lists; `toOwnedSlice`
    /// leaves those lists empty while the returned prototype owns the buffers.
    fn finish(self: *Emitter, statements: []const *parser.Stat, end_line: u32) anyerror!vm.Prototype {
        if (self.parent == null) _ = try self.resolveUpvalue("_ENV");
        self.jump_plan = try jumps.analyze(self.allocator, self.allocator, self.source, statements, self.diagnostic);
        if (self.flags & 1 != 0) try self.abc(.vararg_prep, 0, 0, 0);
        if (!try self.block(statements)) {
            self.current_line = end_line;
            try self.abc(.ret, try self.reserve(1), 1, 0);
        }
        for (self.pending_jumps.items) |jump|
            self.patchJump(jump.pc, self.label_pcs.get(jump.target) orelse return error.UnresolvedSourceLabel);
        const upvalues = try self.descriptors.toOwnedSlice(self.allocator);
        const names = try self.capture_names.toOwnedSlice(self.allocator);
        const children = try self.children.toOwnedSlice(self.allocator);
        for (self.debug_locals.items) |*binding| {
            if (binding.end_pc == std.math.maxInt(usize)) binding.end_pc = self.code.items.len;
        }
        return .{
            .lines = try self.lines.toOwnedSlice(self.allocator),
            .code = try self.code.toOwnedSlice(self.allocator),
            .constants = try self.constants.toOwnedSlice(self.allocator),
            .max_stack = self.max_register,
            .parameter_count = self.parameters,
            .flags = self.flags,
            .upvalue_count = upvalues.len,
            .upvalues = upvalues,
            .upvalue_names = names,
            .child_count = children.len,
            .children = children,
            .local_variables = try self.debug_locals.toOwnedSlice(self.allocator),
        };
    }

    fn functionLimit(self: *Emitter, resource: []const u8) anyerror {
        self.diagnostic.message = std.fmt.allocPrint(self.allocator, ":{d}: too many {s} in function at line {d}", .{ self.current_line, resource, self.definition_line }) catch return error.OutOfMemory;
        return error.SourceCompileLimit;
    }

    /// Records a local binding and its debug lifetime.
    fn bind(self: *Emitter, name: []const u8, register: u8) !void {
        const owned = try self.allocator.dupe(u8, name);
        const index = self.debug_locals.items.len;
        try self.debug_locals.append(self.allocator, .{
            .name = owned,
            .start_pc = self.code.items.len,
            .end_pc = std.math.maxInt(usize),
            .register = register,
        });
        try self.locals.append(self.allocator, .{ .name = owned, .register = register, .debug_index = index });
    }

    /// Closes locals created after `saved` and restores register allocation.
    fn closeScope(self: *Emitter, saved: usize, register: usize) !void {
        try self.closeLocals(saved);
        for (self.locals.items[saved..]) |binding|
            self.debug_locals.items[binding.debug_index].end_pc = self.code.items.len;
        self.locals.shrinkRetainingCapacity(saved);
        self.next_register = register;
    }

    /// Resolves a lexical capture, recursively creating parent descriptors.
    fn resolveUpvalue(self: *Emitter, name: []const u8) !?u8 {
        const environment = std.mem.eql(u8, name, "_ENV");
        if (!environment and self.globalDepth(name) != null) return null;
        for (self.capture_names.items, 0..) |existing, i| {
            if (std.mem.eql(u8, existing.?, name)) return @intCast(i);
        }
        var descriptor = vm.UpvalueDescriptor{ .in_stack = false, .index = 0, .kind = 0 };
        if (self.parent) |outer| {
            if (outer.local(name)) |register| {
                descriptor.in_stack = true;
                descriptor.index = register;
            } else {
                descriptor.index = try outer.resolveUpvalue(name) orelse return null;
            }
        } else if (!environment) return null;
        const index = self.descriptors.items.len;
        if (index >= 255) return self.functionLimit("upvalues");
        try self.descriptors.append(self.allocator, descriptor);
        try self.capture_names.append(self.allocator, try self.allocator.dupe(u8, name));
        return @intCast(index);
    }

    fn local(self: *Emitter, name: []const u8) ?u8 {
        const global_depth = self.globalDepth(name);
        var i = self.locals.items.len;
        while (i != 0) {
            i -= 1;
            if (std.mem.eql(u8, name, self.locals.items[i].name))
                return if (global_depth != null and i < global_depth.?) null else self.locals.items[i].register;
        }
        return null;
    }
    fn globalDepth(self: *Emitter, name: []const u8) ?usize {
        var i = self.globals.items.len;
        while (i != 0) {
            i -= 1;
            if (std.mem.eql(u8, self.globals.items[i].name, name)) return self.globals.items[i].local_depth;
        }
        return null;
    }
    fn closeLocals(self: *Emitter, kept: usize) !void {
        if (kept < self.locals.items.len)
            try self.abc(.close, self.locals.items[kept].register, 0, 0);
    }
    fn hasClosing(self: *Emitter) bool {
        for (self.locals.items) |binding| if (binding.closing) return true;
        return false;
    }
    fn initializers(self: *Emitter, expressions: []const *parser.Exp, base: u8, count: usize) !void {
        const temporary_base = self.next_register;
        var expanded_last = false;
        for (expressions, 0..) |expr, i| {
            defer self.next_register = temporary_base;
            const wanted = count -| i;
            const destination: u8 = if (i < count) @intCast(@as(usize, base) + i) else try self.reserve(1);
            if (i + 1 == expressions.len and openCall(expr)) {
                if (wanted >= 255) return error.SourceCompileLimit;
                try self.call(expr, destination, @intCast(wanted + 1), 0);
                expanded_last = true;
            } else if (i + 1 == expressions.len and expr.* == .vararg) {
                if (wanted >= 255) return error.SourceCompileLimit;
                if (wanted != 0) try self.abc(.vararg, destination, @intCast(self.parameters), @intCast(wanted + 1));
                expanded_last = true;
            } else {
                const value = try self.expression(expr, 0);
                if (i < count) try self.abc(.move, destination, value, 0);
            }
        }
        if (!expanded_last and expressions.len < count)
            for (expressions.len..count) |i| try self.load(@intCast(@as(usize, base) + i), .nil);
    }
    fn expanded(self: *Emitter, expr: *const parser.Exp, target: u8, depth: usize) anyerror!bool {
        if (openCall(expr)) {
            try self.call(expr, target, 0, depth);
            return true;
        }
        if (expr.* == .vararg) {
            try self.abc(.vararg, target, @intCast(self.parameters), 0);
            return true;
        }
        return false;
    }
    fn block(self: *Emitter, statements: []const *parser.Stat) anyerror!bool {
        return self.blockScoped(statements, true);
    }
    fn blockScoped(self: *Emitter, statements: []const *parser.Stat, restore_globals: bool) anyerror!bool {
        const global_scope = self.globals.items.len;
        defer if (restore_globals) self.globals.shrinkRetainingCapacity(global_scope);
        for (statements, 0..) |statement, statement_index| {
            const previous_line = self.current_line;
            self.current_line = self.statement_lines.get(statement) orelse previous_line;
            defer self.current_line = previous_line;
            const saved_register = self.next_register;
            defer {
                self.next_register = saved_register;
                for (self.locals.items) |binding|
                    self.next_register = @max(self.next_register, @as(usize, binding.register) + 1);
            }
            switch (statement.*) {
                .label_stmt => try self.label_pcs.put(self.allocator, statement, self.code.items.len),
                .goto_stmt => {
                    const target = self.jump_plan.?.get(statement) orelse return error.UnresolvedSourceLabel;
                    try self.closeLocals(self.parameters + target.active_locals);
                    try self.pending_jumps.append(self.allocator, .{
                        .pc = try self.jumpPlaceholder(),
                        .target = target.label,
                    });
                },
                .ret_stmt => |ret| {
                    if (statement_index + 1 != statements.len) return error.UnsupportedSourceStatement;
                    if (!self.hasClosing() and ret.vals.len == 1 and openCall(ret.vals[0])) {
                        try self.call(ret.vals[0], try self.reserve(1), 0, 0);
                        const return_c: u32 = if (self.flags & 1 != 0) @intCast(self.parameters + 1) else 0;
                        const last = &self.code.items[self.code.items.len - 1];
                        last.* = (last.* & 0x00ffff80) | @as(u32, @intFromEnum(vm.Opcode.tail_call)) | (return_c << 24);
                        return true;
                    }
                    if (ret.vals.len >= 255) {
                        self.diagnostic.line = self.current_line;
                        self.diagnostic.message = try std.fmt.allocPrint(self.allocator, ":{d}: too many returns (limit is 255)", .{self.current_line});
                        return error.SourceCompileLimit;
                    }
                    const base = try self.reserve(@max(1, ret.vals.len));
                    const temporary_base = self.next_register;
                    var open = false;
                    for (ret.vals, 0..) |expr, index| {
                        defer self.next_register = temporary_base;
                        const target: u8 = @intCast(@as(usize, base) + index);
                        if (index + 1 == ret.vals.len and try self.expanded(expr, target, 0)) open = true else try self.abc(.move, target, try self.expression(expr, 0), 0);
                    }
                    try self.abc(.ret, base, if (open) 0 else @intCast(ret.vals.len + 1), 0);
                    return true;
                },
                .local_assign => |node| {
                    if (self.locals.items.len + node.names.len > 200) return self.functionLimit("local variables");
                    const base = try self.reserve(node.names.len);
                    try self.initializers(node.vals, base, node.names.len);
                    for (node.names, 0..) |name, i| {
                        const target: u8 = @intCast(@as(usize, base) + i);
                        try self.bind(name, target);
                        if (i < node.attributes.len and node.attributes[i] == .close) {
                            self.locals.items[self.locals.items.len - 1].closing = true;
                            try self.abc(.tbc, target, 0, 0);
                        }
                    }
                },
                .global_decl => |node| {
                    if (node.vals.len != 0) {
                        const base = try self.reserve(node.names.len);
                        try self.initializers(node.vals, base, node.names.len);
                        const temporary_base = self.next_register;
                        var i = node.names.len;
                        while (i != 0) {
                            i -= 1;
                            defer self.next_register = temporary_base;
                            const environment = try self.environmentRegister();
                            const key = try self.reserve(1);
                            const index = try self.constant(.{ .string = node.names[i] });
                            if (index >= 0x1ffff) return error.SourceCompileLimit;
                            try self.emit(@as(u32, @intFromEnum(vm.Opcode.load_k)) |
                                (@as(u32, key) << 7) | (index << 15));
                            const old = try self.reserve(1);
                            try self.abc(.get_table, old, environment, key);
                            try self.emit(@as(u32, @intFromEnum(vm.Opcode.err_nnil)) |
                                (@as(u32, old) << 7) | ((index + 1) << 15));
                            // The lookup may have rebound _ENV through __index.
                            const destination = try self.environmentRegister();
                            try self.abc(.set_table, destination, key, @intCast(@as(usize, base) + i));
                        }
                    }
                    for (node.names) |name| try self.globals.append(self.allocator, .{ .name = name, .local_depth = self.locals.items.len });
                },
                .local_func_def => |node| {
                    const slot = try self.reserve(1);
                    try self.bind(node.name, slot);
                    try self.emitFunction(node, slot, false);
                },
                .func_def => |node| {
                    if (node.explicit_global) try self.globals.append(self.allocator, .{ .name = node.name, .local_depth = self.locals.items.len });
                    const slot = try self.reserve(1);
                    if (node.name_fields.len == 0 and node.method_name == null) {
                        try self.emitFunction(node, slot, false);
                        try self.storeName(node.name, slot);
                    } else {
                        const root: parser.Exp = .{ .var_name = node.name };
                        const receiver = try self.expression(&root, 0);
                        const count = node.name_fields.len - @intFromBool(node.method_name == null);
                        for (node.name_fields[0..count]) |name| try self.getField(receiver, receiver, name);
                        const key = try self.reserve(1);
                        try self.load(key, .{ .string = node.method_name orelse node.name_fields[count] });
                        try self.emitFunction(node, slot, node.method_name != null);
                        try self.abc(.set_table, receiver, key, slot);
                    }
                },
                .assign => |assignment| {
                    if (assignment.vars.len != 1 or assignment.vals.len != 1) {
                        const Target = union(enum) { name: []const u8, index: struct { receiver: u8, key: u8 } };
                        const targets = try self.allocator.alloc(Target, assignment.vars.len);
                        defer self.allocator.free(targets);
                        for (assignment.vars, targets, 0..) |variable, *dest, position| {
                            dest.* = switch (variable.*) {
                                .var_name => |name| .{ .name = name },
                                .index => |node| .{ .index = .{
                                    .receiver = try self.indexOperand(node.obj),
                                    .key = try self.indexOperand(node.key),
                                } },
                                .dot => |node| blk: {
                                    const receiver = try self.indexOperand(node.obj);
                                    const key = try self.reserve(1);
                                    try self.load(key, .{ .string = node.key });
                                    break :blk .{ .index = .{ .receiver = receiver, .key = key } };
                                },
                                else => return error.UnsupportedSourceStatement,
                            };
                            if (dest.* == .name) {
                                if (self.local(dest.name)) |slot| {
                                    var snapshot: ?u8 = null;
                                    for (targets[0..position]) |*previous| {
                                        if (previous.* != .index or
                                            (previous.index.receiver != slot and previous.index.key != slot)) continue;
                                        if (snapshot == null) {
                                            snapshot = try self.reserve(1);
                                            try self.abc(.move, snapshot.?, slot, 0);
                                        }
                                        if (previous.index.receiver == slot) previous.index.receiver = snapshot.?;
                                        if (previous.index.key == slot) previous.index.key = snapshot.?;
                                    }
                                }
                            }
                        }
                        const base = try self.reserve(targets.len);
                        try self.initializers(assignment.vals, base, targets.len);
                        var i = targets.len;
                        while (i != 0) {
                            i -= 1;
                            const value: u8 = @intCast(@as(usize, base) + i);
                            switch (targets[i]) {
                                .name => |name| try self.storeName(name, value),
                                .index => |index| try self.abc(.set_table, index.receiver, index.key, value),
                            }
                        }
                        continue;
                    }
                    const target = assignment.vars[0];
                    const rhs = assignment.vals[0];
                    const store_line = if (rhs.* == .binop) rhs.binop.end_line else self.current_line;
                    switch (target.*) {
                        .var_name => |name| {
                            if (self.local(name)) |slot| {
                                const value = try self.expression(rhs, 0);
                                self.current_line = store_line;
                                try self.abc(.move, slot, value, 0);
                            } else {
                                if (try self.resolveUpvalue(name)) |capture| {
                                    const value = try self.expression(rhs, 0);
                                    self.current_line = store_line;
                                    try self.abc(.set_upvalue, value, capture, 0);
                                } else {
                                    const value = try self.expression(rhs, 0);
                                    self.current_line = store_line;
                                    const environment = try self.environmentRegister();
                                    const key = try self.reserve(1);
                                    try self.load(key, .{ .string = name });
                                    try self.abc(.set_table, environment, key, value);
                                }
                            }
                        },
                        .dot => |node| {
                            // Lua evaluates the assignment target before the RHS.
                            // Keep these registers live so RHS calls cannot redirect it.
                            const receiver = try self.reserve(1);
                            try self.abc(.move, receiver, try self.expression(node.obj, 0), 0);
                            const key = try self.reserve(1);
                            try self.load(key, .{ .string = node.key });
                            const value = try self.expression(rhs, 0);
                            self.current_line = store_line;
                            try self.abc(.set_table, receiver, key, value);
                        },
                        .index => |node| {
                            const receiver = try self.reserve(1);
                            try self.abc(.move, receiver, try self.expression(node.obj, 0), 0);
                            const key = try self.reserve(1);
                            try self.abc(.move, key, try self.expression(node.key, 0), 0);
                            const value = try self.expression(rhs, 0);
                            self.current_line = store_line;
                            try self.abc(.set_table, receiver, key, value);
                        },
                        else => return error.UnsupportedSourceStatement,
                    }
                },
                .expr_call => |expr| {
                    try self.call(expr, try self.reserve(1), 1, 0);
                },
                .block => |body| {
                    const saved = self.locals.items.len;
                    const scope_register = self.next_register;
                    _ = try self.block(body);
                    try self.closeScope(saved, scope_register);
                },
                .break_stmt => {
                    if (self.loops.items.len == 0) return error.UnsupportedSourceStatement;
                    try self.closeLocals(self.loop_local_counts.items[self.loop_local_counts.items.len - 1]);
                    const pc = self.code.items.len;
                    try self.emit(@intFromEnum(vm.Opcode.jmp) | (@as(u32, 0xffffff) << 7));
                    try self.loops.items[self.loops.items.len - 1].append(self.allocator, pc);
                },
                .if_stmt => |node| {
                    self.current_line = node.cond_line;
                    const test_value = try self.expression(node.cond, 0);
                    try self.testValue(test_value, false);
                    const otherwise = try self.jumpPlaceholder();
                    const saved = self.locals.items.len;
                    const scope_register = self.next_register;
                    _ = try self.block(node.then_block);
                    try self.closeScope(saved, scope_register);
                    self.current_line = @intCast(self.lines.items[self.lines.items.len - 1]);
                    const finish_jump = try self.jumpPlaceholder();
                    self.patchJump(otherwise, self.code.items.len);
                    if (node.else_block) |body| {
                        const else_saved = self.locals.items.len;
                        _ = try self.block(body);
                        try self.closeScope(else_saved, scope_register);
                    }
                    self.patchJump(finish_jump, self.code.items.len);
                },
                .while_stmt => |node| {
                    const start = self.code.items.len;
                    const condition = try self.expression(node.cond, 0);
                    try self.testValue(condition, false);
                    const done = try self.jumpPlaceholder();
                    try self.loops.append(self.allocator, .empty);
                    try self.loop_local_counts.append(self.allocator, self.locals.items.len);
                    defer _ = self.loop_local_counts.pop();
                    const saved = self.locals.items.len;
                    const scope_register = self.next_register;
                    _ = try self.block(node.body);
                    self.current_line = @intCast(self.lines.items[self.lines.items.len - 1]);
                    try self.closeScope(saved, scope_register);
                    self.patchJump(try self.jumpPlaceholder(), start);
                    var breaks = self.loops.pop().?;
                    self.patchJump(done, self.code.items.len);
                    for (breaks.items) |pc| self.patchJump(pc, self.code.items.len);
                    breaks.deinit(self.allocator);
                },
                .repeat_stmt => |node| {
                    const globals_saved = self.globals.items.len;
                    defer self.globals.shrinkRetainingCapacity(globals_saved);
                    const start = self.code.items.len;
                    try self.loops.append(self.allocator, .empty);
                    try self.loop_local_counts.append(self.allocator, self.locals.items.len);
                    defer _ = self.loop_local_counts.pop();
                    const saved = self.locals.items.len;
                    const scope_register = self.next_register;
                    _ = try self.blockScoped(node.body, false);
                    self.current_line = node.cond_line;
                    const condition = try self.expression(node.cond, 0);
                    try self.closeScope(saved, scope_register);
                    try self.testValue(condition, false);
                    self.patchJump(try self.jumpPlaceholder(), start);
                    var breaks = self.loops.pop().?;
                    for (breaks.items) |pc| self.patchJump(pc, self.code.items.len);
                    breaks.deinit(self.allocator);
                },
                .foreach_stmt => |node| {
                    const saved = self.locals.items.len;
                    const base = try self.reserve(3 + node.iter_vars.len);
                    try self.initializers(node.iter_exprs, base, 4);
                    for (0..3) |i| try self.bind("(for state)", base + @as(u8, @intCast(i)));
                    self.locals.items[saved + 2].closing = true;
                    const prep = self.code.items.len;
                    try self.abc(.tfor_prep, base, 0, 0);
                    for (node.iter_vars, 0..) |name, i| try self.bind(name, base + 3 + @as(u8, @intCast(i)));
                    try self.loops.append(self.allocator, .empty);
                    try self.loop_local_counts.append(self.allocator, saved);
                    defer _ = self.loop_local_counts.pop();
                    _ = try self.block(node.body);
                    try self.closeScope(saved + 3, @as(usize, base) + 3);
                    const call_pc = self.code.items.len;
                    try self.abc(.tfor_call, base, 0, @intCast(node.iter_vars.len));
                    self.lines.items[call_pc] = @intCast(node.iterator_line);
                    try self.abc(.tfor_loop, base, 0, 0);
                    if (call_pc + 1 - prep > 0x1ffff) return error.SourceCompileLimit;
                    self.code.items[prep] |= @as(u32, @intCast(call_pc - prep - 1)) << 15;
                    self.code.items[call_pc + 1] |= @as(u32, @intCast(call_pc + 1 - prep)) << 15;
                    try self.closeScope(saved, base);
                    var breaks = self.loops.pop().?;
                    for (breaks.items) |pc| self.patchJump(pc, self.code.items.len);
                    breaks.deinit(self.allocator);
                },
                .for_stmt => |node| {
                    const base = try self.reserve(3);
                    try self.abc(.move, base, try self.expression(node.start, 0), 0);
                    try self.abc(.move, base + 1, try self.expression(node.end, 0), 0);
                    if (node.step) |step| try self.abc(.move, base + 2, try self.expression(step, 0), 0) else try self.load(base + 2, .{ .integer = 1 });
                    const prep = self.code.items.len;
                    try self.abc(.for_prep, base, 0, 0);
                    try self.loops.append(self.allocator, .empty);
                    try self.loop_local_counts.append(self.allocator, self.locals.items.len);
                    defer _ = self.loop_local_counts.pop();
                    const saved = self.locals.items.len;
                    self.next_register = @as(usize, base) + 3;
                    try self.bind(node.var_name, base + 2);
                    _ = try self.block(node.body);
                    try self.closeScope(saved, @as(usize, base) + 3);
                    const loop = self.code.items.len;
                    try self.abc(.for_loop, base, 0, 0);
                    if (loop - prep > 0x1ffff) return error.SourceCompileLimit;
                    self.code.items[prep] |= @as(u32, @intCast(loop - prep - 1)) << 15;
                    self.code.items[loop] |= @as(u32, @intCast(loop - prep)) << 15;
                    var breaks = self.loops.pop().?;
                    for (breaks.items) |pc| self.patchJump(pc, self.code.items.len);
                    breaks.deinit(self.allocator);
                },
            }
        }
        return false;
    }

    fn jumpPlaceholder(self: *Emitter) !usize {
        const pc = self.code.items.len;
        try self.emit(@intFromEnum(vm.Opcode.jmp) | (@as(u32, 0xffffff) << 7));
        return pc;
    }
    fn testValue(self: *Emitter, register: u8, truthy: bool) !void {
        // TEST's predicate is k (bit 15), not C (bits 24..31).
        try self.emit(@as(u32, @intFromEnum(vm.Opcode.test_op)) |
            (@as(u32, register) << 7) | (@as(u32, @intFromBool(truthy)) << 15));
    }
    fn patchJump(self: *Emitter, pc: usize, target: usize) void {
        const offset: i64 = @as(i64, @intCast(target)) - @as(i64, @intCast(pc)) - 1;
        self.code.items[pc] = (self.code.items[pc] & 0x7f) | (@as(u32, @intCast(offset + 0xffffff)) << 7);
    }
    fn reserve(self: *Emitter, count: usize) !u8 {
        if (self.next_register + count > 255) return self.functionLimit("registers");
        const start: u8 = @intCast(self.next_register);
        self.next_register += count;
        self.max_register = @max(self.max_register, self.next_register);
        return start;
    }
    fn abc(self: *Emitter, op: vm.Opcode, a: u8, b: u8, c: u8) !void {
        const return_c: u8 = if (self.flags & 1 != 0) @intCast(self.parameters + 1) else 0;
        try self.emit(@as(u32, @intFromEnum(op)) |
            (@as(u32, a) << 7) | (@as(u32, b) << 16) | (@as(u32, if (op == .ret) return_c else c) << 24));
    }
    fn constant(self: *Emitter, value: vm.Constant) !u32 {
        if (self.constants.items.len >= 0x20000) return error.SourceCompileLimit;
        const index: u32 = @intCast(self.constants.items.len);
        var owned = value;
        if (value == .string) {
            const entry = try self.literal_strings.getOrPut(value.string);
            if (!entry.found_existing) entry.key_ptr.* = try self.allocator.dupe(u8, value.string);
            owned.string = entry.key_ptr.*;
        }
        try self.constants.append(self.allocator, owned);
        return index;
    }
    fn load(self: *Emitter, a: u8, value: vm.Constant) !void {
        const k = try self.constant(value);
        try self.emit(@as(u32, @intFromEnum(vm.Opcode.load_k)) |
            (@as(u32, a) << 7) | (@as(u32, k) << 15));
    }
    fn environmentRegister(self: *Emitter) !u8 {
        if (self.local("_ENV")) |slot| return slot;
        const capture = (try self.resolveUpvalue("_ENV")).?;
        const slot = try self.reserve(1);
        try self.abc(.get_upvalue, slot, capture, 0);
        return slot;
    }
    fn getField(self: *Emitter, destination: u8, receiver: u8, name: []const u8) !void {
        const index = try self.constant(.{ .string = name });
        if (index <= 255) return self.abc(.get_field, destination, receiver, @intCast(index));
        const key = try self.reserve(1);
        try self.emit(@as(u32, @intFromEnum(vm.Opcode.load_k)) |
            (@as(u32, key) << 7) | (index << 15));
        try self.abc(.get_table, destination, receiver, key);
    }
    fn getGlobal(self: *Emitter, destination: u8, name: []const u8) !void {
        if (self.local("_ENV")) |environment| return self.getField(destination, environment, name);
        const capture = (try self.resolveUpvalue("_ENV")).?;
        const index = try self.constant(.{ .string = name });
        if (index <= 255) return self.abc(.get_tab_up, destination, capture, @intCast(index));
        const environment = try self.environmentRegister();
        const key = try self.reserve(1);
        try self.emit(@as(u32, @intFromEnum(vm.Opcode.load_k)) |
            (@as(u32, key) << 7) | (index << 15));
        try self.abc(.get_table, destination, environment, key);
    }
    fn emit(self: *Emitter, instruction: u32) !void {
        try self.code.append(self.allocator, instruction);
        try self.lines.append(self.allocator, @intCast(self.current_line));
    }
    fn openCall(expr: *const parser.Exp) bool {
        return switch (expr.*) {
            .call => !expr.call.single_result,
            .method_call => !expr.method_call.single_result,
            else => false,
        };
    }

    fn call(self: *Emitter, expr: *const parser.Exp, a: u8, results: u8, depth: usize) anyerror!void {
        if (depth > 400) return self.functionLimit("nested expressions");
        const method = expr.* == .method_call;
        const args = if (method) expr.method_call.args else expr.call.args;
        const line = if (method) expr.method_call.line else expr.call.line;
        const first_arg: usize = if (method) 2 else 1;
        const end = @as(usize, a) + args.len + first_arg;
        if (end > 255) return self.functionLimit("registers");
        if (end > self.next_register) _ = try self.reserve(end - self.next_register);
        // Copied callee/argument temporaries are dead once placed in the call
        // window. Keep only the caller's existing live registers above it.
        const temporary_base = self.next_register;
        if (method) {
            const receiver = try self.expression(expr.method_call.obj, depth + 1);
            const key = try self.constant(.{ .string = expr.method_call.method });
            if (key <= 255) {
                try self.abc(.self, a, receiver, @intCast(key));
            } else {
                try self.abc(.move, a + 1, receiver, 0);
                try self.getField(a, receiver, expr.method_call.method);
            }
        } else try self.abc(.move, a, try self.expression(expr.call.func, depth + 1), 0);
        self.next_register = temporary_base;
        var open = false;
        for (args, 0..) |argument, index| {
            const target: u8 = @intCast(@as(usize, a) + index + first_arg);
            if (index + 1 == args.len and try self.expanded(argument, target, depth + 1)) open = true else try self.abc(.move, target, try self.expression(argument, depth + 1), 0);
            self.next_register = temporary_base;
        }
        const previous_line = self.current_line;
        self.current_line = line;
        defer self.current_line = previous_line;
        try self.abc(.call, a, if (open) 0 else @intCast(args.len + first_arg), results);
    }
    fn emitFunction(self: *Emitter, node: anytype, a: u8, method: bool) anyerror!void {
        if (node.vararg_name != null or node.params.len + @intFromBool(method) >= 255)
            return error.UnsupportedSourceFunction;
        var child: Emitter = .{
            .allocator = self.allocator,
            .literal_strings = self.literal_strings,
            .source = self.source,
            .diagnostic = self.diagnostic,
            .parent = self,
            .definition_line = node.first_line,
            .statement_lines = self.statement_lines,
            .current_line = self.current_line,
            .parameters = node.params.len + @intFromBool(method),
            .flags = if (node.is_vararg) 1 else 0,
        };
        defer child.deinit();
        if (method) try child.bind("self", try child.reserve(1));
        for (node.params) |name| {
            const slot = try child.reserve(1);
            try child.bind(name, slot);
        }
        const index = self.children.items.len;
        if (index >= 0x20000) return error.SourceCompileLimit;
        var prototype = try child.finish(node.body, node.last_line);
        prototype.line_defined = @intCast(node.first_line);
        prototype.last_line_defined = @intCast(node.last_line);
        try self.children.append(self.allocator, prototype);
        try self.emit(@as(u32, @intFromEnum(vm.Opcode.closure)) |
            (@as(u32, a) << 7) | (@as(u32, @intCast(index)) << 15));
        self.lines.items[self.lines.items.len - 1] = @intCast(node.last_line);
    }

    fn indexOperand(self: *Emitter, expr: *const parser.Exp) !u8 {
        if (expr.* == .var_name) {
            if (self.local(expr.var_name)) |slot| return slot;
        }
        return self.expression(expr, 0);
    }

    fn storeName(self: *Emitter, name: []const u8, value: u8) !void {
        if (self.local(name)) |slot| return self.abc(.move, slot, value, 0);
        if (try self.resolveUpvalue(name)) |capture| return self.abc(.set_upvalue, value, capture, 0);
        const environment = try self.environmentRegister();
        const key = try self.reserve(1);
        try self.load(key, .{ .string = name });
        try self.abc(.set_table, environment, key, value);
    }

    fn arithmeticOpcode(op: parser.BinOp) ?vm.Opcode {
        return switch (op) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            .mod => .mod,
            .pow => .pow,
            .idiv => .idiv,
            .band => .band,
            .bor => .bor,
            .bxor => .bxor,
            .shl => .shl,
            .shr => .shr,
            else => null,
        };
    }

    fn expression(self: *Emitter, exp: *const parser.Exp, depth: usize) anyerror!u8 {
        if (depth > 400) return self.functionLimit("nested expressions");
        const a = try self.reserve(1);
        // Every expression leaves only its result live. Argument/local slots
        // below this temporary range remain reserved by their callers.
        defer self.next_register = @as(usize, a) + 1;
        switch (exp.*) {
            .nil_literal => try self.load(a, .nil),
            .bool_literal => |v| try self.load(a, .{ .boolean = v }),
            .integer_literal => |v| try self.load(a, .{ .integer = v }),
            .number_literal => |v| try self.load(a, .{ .number = v }),
            .string_literal => |v| try self.load(a, .{ .string = v }),
            .call, .method_call => try self.call(exp, a, 2, depth + 1),
            .vararg, .vararg_single => try self.abc(.vararg, a, @intCast(self.parameters), 2),
            .function => |node| try self.emitFunction(node, a, false),
            .table => |node| {
                try self.abc(.new_table, a, 0, 0);
                try self.abc(.extra_arg, 0, 0, 0);
                var array_index: i64 = 1;
                for (node.fields, 0..) |field, i| {
                    defer self.next_register = @as(usize, a) + 1;
                    if (field.* == .field) {
                        try self.abc(.set_table, a, try self.expression(field.field.key, depth + 1), try self.expression(field.field.value, depth + 1));
                    } else {
                        if (i + 1 == node.fields.len and (openCall(field) or field.* == .vararg)) {
                            if (self.next_register <= @as(usize, a) + 1) _ = try self.reserve(1);
                            if (try self.expanded(field, a + 1, depth + 1)) {
                                if (array_index - 1 > 1023) return error.SourceCompileLimit;
                                try self.emit(@as(u32, @intFromEnum(vm.Opcode.set_list)) |
                                    (@as(u32, a) << 7) | (@as(u32, @intCast(array_index - 1)) << 22));
                                continue;
                            }
                        }
                        const value = try self.expression(field, depth + 1);
                        if (array_index <= 255) {
                            try self.abc(.set_i, a, @intCast(array_index), value);
                        } else {
                            const key = try self.reserve(1);
                            try self.load(key, .{ .integer = array_index });
                            try self.abc(.set_table, a, key, value);
                        }
                        array_index += 1;
                    }
                }
            },
            .var_name => |name| {
                if (self.local(name)) |slot| {
                    try self.abc(.move, a, slot, 0);
                } else {
                    if (try self.resolveUpvalue(name)) |capture| try self.abc(.get_upvalue, a, capture, 0) else try self.getGlobal(a, name);
                }
            },
            .dot => |node| try self.getField(a, try self.expression(node.obj, depth + 1), node.key),
            .index => |node| try self.abc(.get_table, a, try self.expression(node.obj, depth + 1), try self.expression(node.key, depth + 1)),
            .unop => |node| {
                const b = try self.expression(node.rhs, depth + 1);
                const op: vm.Opcode = switch (node.op) {
                    .minus => .unm,
                    .not_op => .not_op,
                    .len => .len,
                    .bnot => .bnot,
                };
                try self.abc(op, a, b, 0);
                self.lines.items[self.lines.items.len - 1] = @intCast(node.line);
            },
            .binop => |node| {
                if (node.op == .and_op or node.op == .or_op) {
                    const left = try self.expression(node.lhs, depth + 1);
                    try self.abc(.move, a, left, 0);
                    try self.testValue(a, node.op == .or_op);
                    const short_circuit = try self.jumpPlaceholder();
                    const right = try self.expression(node.rhs, depth + 1);
                    try self.abc(.move, a, right, 0);
                    self.patchJump(short_circuit, self.code.items.len);
                    return a;
                }
                if (node.op == .concat) {
                    const left = try self.expression(node.lhs, depth + 1);
                    const right = try self.expression(node.rhs, depth + 1);
                    try self.abc(.move, a, left, 0);
                    try self.abc(.move, a + 1, right, 0);
                    try self.abc(.concat, a, 2, 0);
                    return a;
                }
                if (node.op == .eq or node.op == .ne or node.op == .lt or node.op == .le or node.op == .gt or node.op == .ge) {
                    var left = try self.expression(node.lhs, depth + 1);
                    var right = try self.expression(node.rhs, depth + 1);
                    if (node.op == .gt or node.op == .ge) std.mem.swap(u8, &left, &right);
                    const op: vm.Opcode = switch (node.op) {
                        .eq, .ne => .eq,
                        .lt, .gt => .lt,
                        else => .le,
                    };
                    try self.abc(op, left, right, 0);
                    if (node.op != .ne) self.code.items[self.code.items.len - 1] |= 1 << 15;
                    try self.emit(@as(u32, @intFromEnum(vm.Opcode.jmp)) | (0x1000000 << 7));
                    try self.abc(.false_skip, a, 0, 0);
                    try self.abc(.load_true, a, 0, 0);
                    return a;
                }
                var operands: std.ArrayList(*const parser.Exp) = .empty;
                defer operands.deinit(self.allocator);
                var left = exp;
                while (left.* == .binop and arithmeticOpcode(left.binop.op) != null) {
                    try operands.append(self.allocator, left);
                    left = left.binop.lhs;
                }
                if (operands.items.len == 0) return error.UnsupportedSourceExpression;
                const previous_line = self.current_line;
                defer self.current_line = previous_line;
                self.current_line = operands.items[operands.items.len - 1].binop.line;
                try self.abc(.move, a, try self.expression(left, depth + 1), 0);
                while (operands.pop()) |operand| {
                    self.next_register = @as(usize, a) + 1;
                    self.current_line = operand.binop.end_line;
                    const right = try self.expression(operand.binop.rhs, depth + 1);
                    self.current_line = operand.binop.line;
                    const op = arithmeticOpcode(operand.binop.op).?;
                    try self.abc(op, a, a, right);
                    self.lines.items[self.lines.items.len - 1] = @intCast(operand.binop.line);
                    try self.abc(.mm_bin, a, right, @intFromEnum(op) - @intFromEnum(vm.Opcode.add) + 6);
                }
            },
            // Method calls and function expressions need further lowering;
            // never approximate their result counts or execute the AST instead.
            else => return error.UnsupportedSourceExpression,
        }
        return a;
    }
};
