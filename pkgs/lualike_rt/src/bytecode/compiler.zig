//! Initial bounded Lua-source lowering. Emits real VM instructions, never AST
//! execution. Unsupported statements/expressions are compilation errors.
const std = @import("std");
const parser = @import("../frontend/parser.zig");
const vm = @import("vm.zig");
const readonly = @import("../frontend/readonly.zig");
pub const Diagnostic = readonly.Diagnostic;

/// The initial compiler supports expressions, calls, and single global stores. This conservative
/// token bound also bounds recursion in the existing recursive-descent parser.
pub const max_source_tokens = 256;

pub fn compile(allocator: std.mem.Allocator, source: []const u8) !*vm.Prototype {
    var diagnostic: Diagnostic = .{};
    defer if (diagnostic.message) |message| allocator.free(message);
    return compileDiagnosed(allocator, source, &diagnostic);
}

pub fn compileDiagnosed(allocator: std.mem.Allocator, source: []const u8, diagnostic: *Diagnostic) !*vm.Prototype {
    if (source.len > vm.max_chunk_bytes) return error.ChunkLimitExceeded;
    var lexer = parser.Lexer.init(source);
    var tokens: usize = 0;
    while ((try lexer.next()).kind != .eof) {
        tokens += 1;
        if (tokens > max_source_tokens) return error.SourceCompileLimit;
    }
    var p = parser.Parser.init(source);
    defer p.deinit();
    const chunk = try p.parseCompleteChunk();
    try readonly.validate(p.arena.allocator(), allocator, chunk.stats, diagnostic);
    var emitter: Emitter = .{ .allocator = allocator };
    defer emitter.code.deinit(allocator);
    defer emitter.constants.deinit(allocator);
    defer emitter.locals.deinit(allocator);
    try emitter.abc(.vararg_prep, 0, 0, 0);
    if (!try emitter.block(chunk.stats)) {
        const base = try emitter.reserve(1);
        try emitter.abc(.ret, base, 1, 0);
    }
    const prototype = try allocator.create(vm.Prototype);
    const upvalues = try allocator.alloc(vm.UpvalueDescriptor, 1);
    upvalues[0] = .{ .in_stack = false, .index = 0, .kind = 0 };
    prototype.* = .{
        .code = try emitter.code.toOwnedSlice(allocator),
        .constants = try emitter.constants.toOwnedSlice(allocator),
        .max_stack = emitter.next_register,
        .parameter_count = 0,
        .flags = 1,
        .upvalue_count = 1,
        .child_count = 0,
        .upvalues = upvalues,
    };
    return prototype;
}

const Emitter = struct {
    allocator: std.mem.Allocator,
    code: std.ArrayList(u32) = .empty,
    constants: std.ArrayList(vm.Constant) = .empty,
    next_register: usize = 0,
    locals: std.ArrayList(struct { name: []const u8, register: u8 }) = .empty,

    fn local(self: *Emitter, name: []const u8) ?u8 {
        var i = self.locals.items.len;
        while (i != 0) {
            i -= 1;
            if (std.mem.eql(u8, name, self.locals.items[i].name)) return self.locals.items[i].register;
        }
        return null;
    }
    fn expanded(self: *Emitter, expr: *const parser.Exp, target: u8, depth: usize) anyerror!bool {
        if (expr.* == .call and !expr.call.single_result) {
            const node = expr.call;
            try self.call(node.func, node.args, target, 0, depth);
            return true;
        }
        if (expr.* == .vararg) {
            try self.abc(.vararg, target, 0, 0);
            return true;
        }
        return false;
    }
    fn block(self: *Emitter, statements: []const *parser.Stat) anyerror!bool {
        for (statements, 0..) |statement, statement_index| switch (statement.*) {
            .ret_stmt => |ret| {
                if (statement_index + 1 != statements.len) return error.UnsupportedSourceStatement;
                const base = try self.reserve(@max(1, ret.vals.len));
                var open = false;
                for (ret.vals, 0..) |expr, index| {
                    const target: u8 = @intCast(@as(usize, base) + index);
                    if (index + 1 == ret.vals.len and try self.expanded(expr, target, 0)) open = true else try self.abc(.move, target, try self.expression(expr, 0), 0);
                }
                try self.abc(.ret, base, if (open) 0 else @intCast(ret.vals.len + 1), 0);
                return true;
            },
            .local_assign => |node| {
                if (node.names.len != 1 or node.vals.len > 1) return error.UnsupportedSourceStatement;
                for (node.attributes) |attribute| if (attribute == .close) return error.UnsupportedSourceStatement;
                const target = try self.reserve(1);
                if (node.vals.len == 0) try self.load(target, .nil) else try self.abc(.move, target, try self.expression(node.vals[0], 0), 0);
                try self.locals.append(self.allocator, .{ .name = node.names[0], .register = target });
            },
            .assign => |assignment| {
                if (assignment.vars.len != 1 or assignment.vals.len != 1 or assignment.vars[0].* != .var_name)
                    return error.UnsupportedSourceStatement;
                const name = assignment.vars[0].var_name;
                const value = try self.expression(assignment.vals[0], 0);
                if (self.local(name)) |slot| {
                    try self.abc(.move, slot, value, 0);
                } else if (std.mem.eql(u8, name, "_ENV")) {
                    try self.abc(.set_upvalue, value, 0, 0);
                } else if (self.local("_ENV")) |environment| {
                    const key = try self.reserve(1);
                    try self.load(key, .{ .string = name });
                    try self.abc(.set_table, environment, key, value);
                } else try self.abc(.set_tab_up, 0, try self.constant(.{ .string = name }), value);
            },
            .expr_call => |expr| {
                if (expr.* != .call) return error.UnsupportedSourceStatement;
                const node = expr.call;
                try self.call(node.func, node.args, try self.reserve(1), 1, 0);
            },
            .for_stmt => |node| {
                const base = try self.reserve(3);
                try self.abc(.move, base, try self.expression(node.start, 0), 0);
                try self.abc(.move, base + 1, try self.expression(node.end, 0), 0);
                if (node.step) |step| try self.abc(.move, base + 2, try self.expression(step, 0), 0) else try self.load(base + 2, .{ .integer = 1 });
                const prep = self.code.items.len;
                try self.abc(.for_prep, base, 0, 0);
                const saved = self.locals.items.len;
                try self.locals.append(self.allocator, .{ .name = node.var_name, .register = base + 2 });
                _ = try self.block(node.body);
                self.locals.shrinkRetainingCapacity(saved);
                const loop = self.code.items.len;
                try self.abc(.for_loop, base, 0, 0);
                if (loop - prep > 0x1ffff) return error.SourceCompileLimit;
                self.code.items[prep] |= @as(u32, @intCast(loop - prep - 1)) << 15;
                self.code.items[loop] |= @as(u32, @intCast(loop - prep)) << 15;
            },
            else => return error.UnsupportedSourceStatement,
        };
        return false;
    }

    fn reserve(self: *Emitter, count: usize) !u8 {
        if (self.next_register + count > 255) return error.SourceCompileLimit;
        const start: u8 = @intCast(self.next_register);
        self.next_register += count;
        return start;
    }
    fn abc(self: *Emitter, op: vm.Opcode, a: u8, b: u8, c: u8) !void {
        try self.code.append(self.allocator, @as(u32, @intFromEnum(op)) |
            (@as(u32, a) << 7) | (@as(u32, b) << 16) | (@as(u32, if (op == .ret) @as(u8, 1) else c) << 24));
    }
    fn constant(self: *Emitter, value: vm.Constant) !u8 {
        if (self.constants.items.len >= 256) return error.SourceCompileLimit;
        const index: u8 = @intCast(self.constants.items.len);
        const owned = if (value == .string)
            vm.Constant{ .string = try self.allocator.dupe(u8, value.string) }
        else
            value;
        try self.constants.append(self.allocator, owned);
        return index;
    }
    fn load(self: *Emitter, a: u8, value: vm.Constant) !void {
        const k = try self.constant(value);
        try self.code.append(self.allocator, @as(u32, @intFromEnum(vm.Opcode.load_k)) |
            (@as(u32, a) << 7) | (@as(u32, k) << 15));
    }
    fn call(self: *Emitter, callee: *const parser.Exp, args: []const *parser.Exp, a: u8, results: u8, depth: usize) anyerror!void {
        if (depth > 64) return error.SourceCompileLimit;
        const end = @as(usize, a) + args.len + 1;
        if (end > 255) return error.SourceCompileLimit;
        if (end > self.next_register) _ = try self.reserve(end - self.next_register);
        try self.abc(.move, a, try self.expression(callee, depth + 1), 0);
        var open = false;
        for (args, 0..) |argument, index| {
            const target: u8 = @intCast(@as(usize, a) + index + 1);
            if (index + 1 == args.len and try self.expanded(argument, target, depth + 1)) open = true else try self.abc(.move, target, try self.expression(argument, depth + 1), 0);
        }
        try self.abc(.call, a, if (open) 0 else @intCast(args.len + 1), results);
    }
    fn expression(self: *Emitter, exp: *const parser.Exp, depth: usize) anyerror!u8 {
        if (depth > 64) return error.SourceCompileLimit;
        const a = try self.reserve(1);
        switch (exp.*) {
            .nil_literal => try self.load(a, .nil),
            .bool_literal => |v| try self.load(a, .{ .boolean = v }),
            .integer_literal => |v| try self.load(a, .{ .integer = v }),
            .number_literal => |v| try self.load(a, .{ .number = v }),
            .string_literal => |v| try self.load(a, .{ .string = v }),
            .call => |node| try self.call(node.func, node.args, a, 2, depth + 1),
            .vararg, .vararg_single => try self.abc(.vararg, a, 0, 2),
            .table => |node| {
                try self.abc(.new_table, a, 0, 0);
                try self.abc(.extra_arg, 0, 0, 0);
                var array_index: i64 = 1;
                for (node.fields, 0..) |field, i| {
                    if (field.* == .field) {
                        try self.abc(.set_table, a, try self.expression(field.field.key, depth + 1), try self.expression(field.field.value, depth + 1));
                    } else {
                        if (i + 1 == node.fields.len) {
                            if (self.next_register <= @as(usize, a) + 1) _ = try self.reserve(1);
                            if (try self.expanded(field, a + 1, depth + 1)) {
                                if (array_index - 1 > 1023) return error.SourceCompileLimit;
                                try self.code.append(self.allocator, @as(u32, @intFromEnum(vm.Opcode.set_list)) |
                                    (@as(u32, a) << 7) | (@as(u32, @intCast(array_index - 1)) << 22));
                                continue;
                            }
                        }
                        const key = try self.reserve(1);
                        try self.load(key, .{ .integer = array_index });
                        try self.abc(.set_table, a, key, try self.expression(field, depth + 1));
                        array_index += 1;
                    }
                }
            },
            .var_name => |name| {
                if (self.local(name)) |slot|
                    try self.abc(.move, a, slot, 0)
                else if (std.mem.eql(u8, name, "_ENV"))
                    try self.abc(.get_upvalue, a, 0, 0)
                else if (self.local("_ENV")) |environment|
                    try self.abc(.get_field, a, environment, try self.constant(.{ .string = name }))
                else
                    try self.abc(.get_tab_up, a, 0, try self.constant(.{ .string = name }));
            },
            .dot => |node| try self.abc(.get_field, a, try self.expression(node.obj, depth + 1), try self.constant(.{ .string = node.key })),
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
            },
            .binop => |node| {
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
                    try self.code.append(self.allocator, @as(u32, @intFromEnum(vm.Opcode.jmp)) | (0x1000000 << 7));
                    try self.abc(.false_skip, a, 0, 0);
                    try self.abc(.load_true, a, 0, 0);
                    return a;
                }
                const op: vm.Opcode = switch (node.op) {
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
                    else => return error.UnsupportedSourceExpression,
                };
                const b = try self.expression(node.lhs, depth + 1);
                const c = try self.expression(node.rhs, depth + 1);
                try self.abc(op, a, b, c);
                try self.abc(.mm_bin, b, c, @intFromEnum(op) - @intFromEnum(vm.Opcode.add) + 6);
            },
            // Method calls and function expressions need further lowering;
            // never approximate their result counts or execute the AST instead.
            else => return error.UnsupportedSourceExpression,
        }
        return a;
    }
};
