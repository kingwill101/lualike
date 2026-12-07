//! Structural and resource validation for bytecode prototypes.
//!
//! Validation runs before execution and protects the VM from malformed
//! offsets, invalid constant references, impossible register indices, and
//! resource sizes outside the runtime limits. It does not prove that a chunk
//! is semantically equivalent to source code; it establishes the invariants
//! required by the dispatcher.
//!
//! Validation borrows the prototype tree. It must not mutate or retain
//! prototype storage, and a validation failure must not transfer ownership to
//! the execution environment.
const std = @import("std");
const opcodes = @import("opcodes.zig");
const field = opcodes.field;
const jumpTarget = opcodes.jumpTarget;
const Prototype = @import("vm.zig").Prototype;
const max_items = @import("limits.zig").max_items;
const metamethodEvent = opcodes.metamethodEvent;

pub const UnsupportedInstruction = struct { pc: usize, opcode: u32, word: u32 };

pub fn validateTree(allocator: std.mem.Allocator, proto: Prototype, depth: usize) !void {
    return validateDiagnosed(allocator, proto, depth, null);
}

pub fn validateDiagnosed(allocator: std.mem.Allocator, proto: Prototype, depth: usize, failure: ?*UnsupportedInstruction) !void {
    if (depth > 200 or proto.child_count != proto.children.len or proto.upvalue_count != proto.upvalues.len)
        return error.InvalidPrototype;
    try validateInstructions(allocator, proto, failure);
    for (proto.children) |child| {
        for (child.upvalues) |descriptor| {
            const limit = if (descriptor.in_stack) proto.max_stack else proto.upvalue_count;
            if (descriptor.index >= limit) return error.InvalidUpvalue;
        }
        try validateDiagnosed(allocator, child, depth + 1, failure);
    }
}

fn validateInstructions(allocator: std.mem.Allocator, proto: Prototype, failure: ?*UnsupportedInstruction) !void {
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
        field(proto.code[0], 0, 7) != opcodes.vararg_prep)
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
            opcodes.load_i, opcodes.load_f, opcodes.load_k, opcodes.load_kx, opcodes.load_false, opcodes.load_true, opcodes.false_skip => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (op == opcodes.load_k) {
                    const bx = word >> 15;
                    if (bx >= proto.constants.len) return error.InvalidConstant;
                }
                if (op == opcodes.load_kx) {
                    if (pc + 1 >= proto.code.len or field(proto.code[pc + 1], 0, 7) != opcodes.extra_arg)
                        return error.InvalidExtraArg;
                    if (proto.code[pc + 1] >> 7 >= proto.constants.len)
                        return error.InvalidConstant;
                    pc += 1;
                }
            },
            opcodes.load_nil => {
                if (a + b >= proto.max_stack) return error.InvalidRegister;
            },
            opcodes.move, opcodes.unm, opcodes.bnot, opcodes.not, opcodes.len, opcodes.test_set => {
                if (a >= proto.max_stack or b >= proto.max_stack) return error.InvalidRegister;
            },
            opcodes.concat => {
                if (b == 0 or a + b > proto.max_stack) return error.InvalidRegister;
            },
            opcodes.get_upvalue, opcodes.set_upvalue => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (b >= proto.upvalue_count) return error.InvalidUpvalue;
            },
            opcodes.closure => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (word >> 15 >= proto.children.len) return error.InvalidPrototype;
            },
            opcodes.close, opcodes.tbc => {
                if (a > proto.max_stack) return error.InvalidRegister;
            },
            opcodes.vararg => {
                if (k) {
                    if (proto.flags & 2 == 0 or b >= proto.max_stack) return error.InvalidVarargPrep;
                } else if (proto.flags & 1 == 0) return error.InvalidVarargPrep;
                if (a >= proto.max_stack or (c != 0 and a + c - 1 > proto.max_stack)) return error.InvalidRegister;
            },
            opcodes.get_vararg => {
                if (!has_hidden_varargs or k or b != proto.parameter_count) return error.InvalidVarargPrep;
                if (a >= proto.max_stack or c >= proto.max_stack) return error.InvalidRegister;
            },
            opcodes.err_nnil => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (word >> 15 > proto.constants.len) return error.InvalidConstant;
            },
            opcodes.check_global => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                const index = word >> 15;
                if (index >= proto.constants.len or proto.constants[index] != .string) return error.InvalidGlobalName;
            },
            opcodes.call, opcodes.tail_call => {
                if (a >= proto.max_stack or (b != 0 and a + b > proto.max_stack)) return error.InvalidRegister;
                if (op == opcodes.call) {
                    if (c != 0 and a + c - 1 > proto.max_stack) return error.InvalidRegister;
                } else {
                    const expected_c: usize = if (has_hidden_varargs) proto.parameter_count + 1 else 0;
                    if (c != expected_c) return error.InvalidReturnFlags;
                }
            },
            opcodes.new_table => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (pc + 1 >= proto.code.len or field(proto.code[pc + 1], 0, 7) != opcodes.extra_arg)
                    return error.InvalidExtraArg;
                if (!k and proto.code[pc + 1] >> 7 != 0) return error.InvalidExtraArg;
                pc += 1;
            },
            opcodes.get_table, opcodes.get_i, opcodes.get_field, opcodes.self => {
                if (a >= proto.max_stack or b >= proto.max_stack or
                    (op == opcodes.self and a + 1 >= proto.max_stack))
                    return error.InvalidRegister;
                if (op == opcodes.get_table and c >= proto.max_stack) return error.InvalidRegister;
                if (op == opcodes.get_field or op == opcodes.self) {
                    if (c >= proto.constants.len or proto.constants[c] != .string) return error.InvalidConstant;
                }
            },
            opcodes.set_table, opcodes.set_i, opcodes.set_field => {
                if (a >= proto.max_stack or (op == opcodes.set_table and b >= proto.max_stack))
                    return error.InvalidRegister;
                if (op == opcodes.set_field and
                    (b >= proto.constants.len or proto.constants[b] != .string))
                    return error.InvalidConstant;
                if (k) {
                    if (c >= proto.constants.len) return error.InvalidConstant;
                } else if (c >= proto.max_stack) return error.InvalidRegister;
            },
            opcodes.set_list => {
                const count = field(word, 16, 6);
                if (a + count >= proto.max_stack) return error.InvalidRegister;
                if (k) {
                    if (pc + 1 >= proto.code.len or field(proto.code[pc + 1], 0, 7) != opcodes.extra_arg)
                        return error.InvalidExtraArg;
                    pc += 1;
                }
            },
            opcodes.get_tab_up => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (b >= proto.upvalue_count) return error.InvalidUpvalue;
                if (c >= proto.constants.len or proto.constants[c] != .string) return error.InvalidGlobalName;
            },
            opcodes.set_tab_up => {
                if (a >= proto.upvalue_count) return error.InvalidUpvalue;
                if (b >= proto.constants.len or proto.constants[b] != .string) return error.InvalidGlobalName;
                if (k) {
                    if (c >= proto.constants.len) return error.InvalidConstant;
                } else if (c >= proto.max_stack) return error.InvalidRegister;
            },
            opcodes.jmp => {},
            opcodes.eq...opcodes.ge_i, opcodes.@"test" => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (op <= opcodes.le and b >= proto.max_stack) return error.InvalidRegister;
                if (op == opcodes.eq_k and b >= proto.constants.len) return error.InvalidConstant;
            },
            opcodes.for_prep, opcodes.for_loop => {
                if (a + 2 >= proto.max_stack) return error.InvalidRegister;
            },
            opcodes.tfor_prep, opcodes.tfor_loop => {
                if (a + 3 >= proto.max_stack) return error.InvalidRegister;
            },
            opcodes.tfor_call => {
                if (c == 0 or a + 3 + c > proto.max_stack) return error.InvalidRegister;
            },
            opcodes.vararg_prep => {
                if (pc != 0 or proto.flags & 0x03 == 0 or a != 0 or
                    b != 0 or c != 0 or k)
                    return error.InvalidVarargPrep;
            },
            opcodes.return0 => {
                if (b != 1 or c != 0 or k or has_hidden_varargs)
                    return error.UnsupportedReturnClose;
            },
            opcodes.return1 => {
                if (b != 2 or c != 0 or k or has_hidden_varargs)
                    return error.UnsupportedReturnClose;
                if (a >= proto.max_stack) return error.InvalidRegister;
            },
            opcodes.add_i, opcodes.shl_i, opcodes.shr_i => {
                if (a >= proto.max_stack or b >= proto.max_stack) return error.InvalidRegister;
                try validateCompanion(proto, pc, opcodes.mm_bin_i);
                pc += 1;
            },
            opcodes.add_k...opcodes.bxor_k, opcodes.add...opcodes.shr => {
                if (a >= proto.max_stack or b >= proto.max_stack)
                    return error.InvalidRegister;
                const constant_rhs = op >= opcodes.add_k and op <= opcodes.bxor_k;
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
                    if (constant_rhs) opcodes.mm_bin_k else opcodes.mm_bin,
                );
                pc += 1;
            },
            opcodes.@"return" => {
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
                if (failure) |detail| detail.* = .{ .pc = pc, .opcode = op, .word = word };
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
            opcodes.jmp => try jumpTarget(index, @as(i64, @intCast(word >> 7)) - 0xffffff, proto.code.len),
            opcodes.false_skip => try jumpTarget(index, 1, proto.code.len),
            opcodes.for_loop => try jumpTarget(index, -@as(i64, @intCast(word >> 15)), proto.code.len),
            opcodes.for_prep => try jumpTarget(index, @as(i64, @intCast(word >> 15)) + 1, proto.code.len),
            opcodes.tfor_loop => try jumpTarget(index, -@as(i64, @intCast(word >> 15)), proto.code.len),
            opcodes.tfor_prep => try jumpTarget(index, @as(i64, @intCast(word >> 15)), proto.code.len),
            else => null,
        };
        if (destination) |target| {
            if (!starts[target] or (has_vararg_metadata and target == 0)) return error.InvalidJumpTarget;
        }
        if (op >= opcodes.eq and op <= opcodes.test_set) {
            if (index + 2 >= proto.code.len or !starts[index + 1] or !starts[index + 2] or
                field(proto.code[index + 1], 0, 7) != opcodes.jmp)
                return error.InvalidConditionalJump;
        }
        if (op == opcodes.for_prep) {
            const loop_pc = (destination orelse unreachable) - 1;
            if (!starts[loop_pc] or field(proto.code[loop_pc], 0, 7) != opcodes.for_loop or
                field(proto.code[loop_pc], 7, 8) != field(word, 7, 8) or
                try jumpTarget(loop_pc, -@as(i64, @intCast(proto.code[loop_pc] >> 15)), proto.code.len) != index + 1)
                return error.InvalidForState;
        }
        if (op == opcodes.tfor_call) {
            if (index + 1 >= proto.code.len or !starts[index + 1] or
                field(proto.code[index + 1], 0, 7) != opcodes.tfor_loop or
                field(proto.code[index + 1], 7, 8) != field(word, 7, 8))
                return error.InvalidForState;
        }
        if (op == opcodes.tfor_prep) {
            const call_pc = destination.?;
            if (field(proto.code[call_pc], 0, 7) != opcodes.tfor_call or
                field(proto.code[call_pc], 7, 8) != field(word, 7, 8))
                return error.InvalidForState;
        }
    }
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
    if (op == opcodes.mm_bin) {
        if (b >= proto.max_stack) return error.InvalidRegister;
        if (a != field(previous, 16, 8) or b != field(previous, 24, 8))
            return error.InvalidArithmeticCompanion;
        if (field(word, 15, 1) != 0)
            return error.InvalidArithmeticCompanion;
        if (field(word, 24, 8) != metamethodEvent(field(previous, 0, 7)))
            return error.InvalidArithmeticCompanion;
    } else if (op == opcodes.mm_bin_i) {
        if (a != field(previous, 16, 8))
            return error.InvalidArithmeticCompanion;
        const event = field(word, 24, 8);
        const signed_immediate = @as(i32, @intCast(field(previous, 24, 8))) - 127;
        const companion_immediate = @as(i32, @intCast(b)) - 127;
        const flipped = field(word, 15, 1) != 0;
        switch (field(previous, 0, 7)) {
            opcodes.add_i => {
                if (event != 6 and event != 7) return error.InvalidArithmeticCompanion;
                const expected_immediate = if (event == 6) signed_immediate else -signed_immediate;
                if (companion_immediate != expected_immediate or (event == 7 and flipped))
                    return error.InvalidArithmeticCompanion;
            },
            opcodes.shl_i => {
                if (event != 16 or !flipped or companion_immediate != signed_immediate)
                    return error.InvalidArithmeticCompanion;
            },
            opcodes.shr_i => {
                if (flipped or (event != 16 and event != 17))
                    return error.InvalidArithmeticCompanion;
                const expected_immediate = if (event == 17) signed_immediate else -signed_immediate;
                if (companion_immediate != expected_immediate) return error.InvalidArithmeticCompanion;
            },
            else => return error.InvalidArithmeticCompanion,
        }
    } else if (op == opcodes.mm_bin_k and b >= proto.constants.len) {
        return error.InvalidConstant;
    } else if (op == opcodes.mm_bin_k) {
        const flipped = field(word, 15, 1) != 0;
        const event = field(word, 24, 8);
        if (a != field(previous, 16, 8) or b != field(previous, 24, 8))
            return error.InvalidArithmeticCompanion;
        if (event != metamethodEvent(field(previous, 0, 7)) or
            (flipped and event != 6 and event != 8 and event != 13 and event != 14 and event != 15))
            return error.InvalidArithmeticCompanion;
    }
}

test "generic for validation checks both loop opcodes and their register bases" {
    var code = [_]u32{
        opcodes.tfor_prep,           opcodes.tfor_call | (1 << 24), opcodes.tfor_loop | (2 << 15),
        opcodes.return0 | (1 << 16),
    };
    const proto: Prototype = .{ .code = &code, .constants = &.{}, .max_stack = 8, .parameter_count = 0, .flags = 0, .upvalue_count = 0, .child_count = 0 };
    try validateTree(std.testing.allocator, proto, 0);
    code[2] |= 1 << 7;
    try std.testing.expectError(error.InvalidForState, validateTree(std.testing.allocator, proto, 0));
    code[2] = opcodes.return0 | (1 << 16);
    try std.testing.expectError(error.InvalidForState, validateTree(std.testing.allocator, proto, 0));
}

test "validation distinguishes register and constant operands in SETTABLE" {
    var code = [_]u32{ opcodes.set_table | (1 << 24), opcodes.return0 | (1 << 16) };
    var constants = [_]@import("vm.zig").Constant{.nil};
    const proto: Prototype = .{ .code = &code, .constants = &constants, .max_stack = 2, .parameter_count = 0, .flags = 0, .upvalue_count = 0, .child_count = 0 };
    try validateTree(std.testing.allocator, proto, 0);
    code[0] |= 1 << 15;
    try std.testing.expectError(error.InvalidConstant, validateTree(std.testing.allocator, proto, 0));
    code[0] = opcodes.set_table | (1 << 15);
    try validateTree(std.testing.allocator, proto, 0);
    code[0] = opcodes.set_table | (2 << 24);
    try std.testing.expectError(error.InvalidRegister, validateTree(std.testing.allocator, proto, 0));
}

test "unsupported instruction details identify the rejected PC" {
    var code = [_]u32{ opcodes.load_i, 127 };
    const proto: Prototype = .{ .code = &code, .constants = &.{}, .max_stack = 1, .parameter_count = 0, .flags = 0, .upvalue_count = 0, .child_count = 0 };
    var failure: UnsupportedInstruction = undefined;
    try std.testing.expectError(error.UnsupportedOpcode, validateDiagnosed(std.testing.allocator, proto, 0, &failure));
    try std.testing.expectEqual(1, failure.pc);
    try std.testing.expectEqual(127, failure.opcode);
}
