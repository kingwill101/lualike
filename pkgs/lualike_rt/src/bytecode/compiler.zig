//! Initial bounded Lua-source lowering. Emits real VM instructions, never AST
//! execution. Unsupported statements/expressions are compilation errors.
const std = @import("std");
const parser = @import("../frontend/parser.zig");
const vm = @import("vm.zig");

/// The initial compiler supports expressions, calls, and single global stores. This conservative
/// token bound also bounds recursion in the existing recursive-descent parser.
pub const max_source_tokens = 256;

pub fn compile(allocator: std.mem.Allocator, source: []const u8) !*vm.Prototype {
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
    var emitter: Emitter = .{ .allocator = allocator };
    defer emitter.code.deinit(allocator);
    defer emitter.constants.deinit(allocator);
    var returned = false;
    for (chunk.stats) |statement| switch (statement.*) {
        .ret_stmt => |ret| {
            const base = try emitter.reserve(@max(1, ret.vals.len));
            var open = false;
            for (ret.vals, 0..) |expression, index| {
                const target: u8 = @intCast(@as(usize, base) + index);
                if (index + 1 == ret.vals.len and expression.* == .call and !expression.call.single_result) {
                    const node = expression.call;
                    try emitter.call(node.func, node.args, target, 0, 0);
                    open = true;
                } else try emitter.abc(.move, target, try emitter.expression(expression, 0), 0);
            }
            try emitter.abc(.ret, base, if (open) 0 else @intCast(ret.vals.len + 1), 0);
            returned = true;
        },
        .assign => |assignment| {
            if (assignment.vars.len != 1 or assignment.vals.len != 1 or assignment.vars[0].* != .var_name)
                return error.UnsupportedSourceStatement;
            const name = assignment.vars[0].var_name;
            const value = try emitter.expression(assignment.vals[0], 0);
            if (std.mem.eql(u8, name, "_ENV"))
                try emitter.abc(.set_upvalue, value, 0, 0)
            else
                try emitter.abc(.set_tab_up, 0, try emitter.constant(.{ .string = name }), value);
        },
        .expr_call => |expression| {
            if (expression.* != .call) return error.UnsupportedSourceStatement;
            const node = expression.call;
            try emitter.call(node.func, node.args, try emitter.reserve(1), 1, 0);
        },
        else => return error.UnsupportedSourceStatement,
    };
    if (!returned) {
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
        .flags = 0,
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

    fn reserve(self: *Emitter, count: usize) !u8 {
        if (self.next_register + count > 255) return error.SourceCompileLimit;
        const start: u8 = @intCast(self.next_register);
        self.next_register += count;
        return start;
    }
    fn abc(self: *Emitter, op: vm.Opcode, a: u8, b: u8, c: u8) !void {
        try self.code.append(self.allocator, @as(u32, @intFromEnum(op)) |
            (@as(u32, a) << 7) | (@as(u32, b) << 16) | (@as(u32, c) << 24));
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
            if (index + 1 == args.len and argument.* == .call and !argument.call.single_result) {
                const nested = argument.call;
                try self.call(nested.func, nested.args, target, 0, depth + 1);
                open = true;
            } else try self.abc(.move, target, try self.expression(argument, depth + 1), 0);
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
            .var_name => |name| {
                if (std.mem.eql(u8, name, "_ENV"))
                    try self.abc(.get_upvalue, a, 0, 0)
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
            // Varargs, method calls, and structured statements need further lowering;
            // never approximate their result counts or execute the AST instead.
            else => return error.UnsupportedSourceExpression,
        }
        return a;
    }
};
