//! Resolve debug names from locals, upvalues and bytecode register writes.
const std = @import("std");
const vm = @import("vm.zig");
const opcodes = @import("opcodes.zig");
const field = opcodes.field;
const jumpTarget = opcodes.jumpTarget;
const Prototype = vm.Prototype;
const CallName = vm.CallName;

pub fn resolveCallName(proto: Prototype, pc: usize, register: usize) CallName {
    if (field(proto.code[pc], 0, 7) == opcodes.tfor_call)
        return .{ .name = "for iterator", .what = "for iterator" };
    return registerName(proto, pc, register, 0);
}

pub fn registerName(proto: Prototype, pc: usize, register: usize, depth: usize) CallName {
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
        if (op == opcodes.jmp) {
            const target = jumpTarget(index, @as(i64, @intCast(word >> 7)) - 0xffffff, proto.code.len) catch continue;
            if (target <= pc) branch_end = @max(branch_end, target);
        }
        const writes = switch (op) {
            opcodes.load_nil => register >= a and register <= a + b,
            opcodes.call, opcodes.tail_call => register >= a,
            opcodes.tfor_call => register >= a + 2,
            opcodes.vararg => register >= a and (c == 0 or register < a + c - 1),
            opcodes.self => register == a or register == a + 1,
            opcodes.for_prep, opcodes.for_loop => register >= a and register <= a + 2,
            opcodes.move...opcodes.load_true,
            opcodes.get_upvalue,
            opcodes.get_tab_up...opcodes.get_field,
            opcodes.new_table,
            opcodes.add_i...opcodes.shr,
            opcodes.unm...opcodes.concat,
            opcodes.test_set,
            opcodes.closure,
            opcodes.get_vararg,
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
        opcodes.move => return registerName(proto, index, b, depth + 1),
        opcodes.get_upvalue => return .{
            .name = if (b < proto.upvalue_names.len) proto.upvalue_names[b] orelse "?" else "?",
            .what = "upvalue",
        },
        opcodes.load_k, opcodes.load_kx => {
            const k = if (op == opcodes.load_k) word >> 15 else proto.code[index + 1] >> 7;
            return if (proto.constants[k] == .string) .{ .name = proto.constants[k].string, .what = "constant" } else .{};
        },
        opcodes.get_i => return .{ .name = "integer index", .what = "field" },
        opcodes.self => return .{ .name = proto.constants[c].string, .what = "method" },
        opcodes.get_tab_up, opcodes.get_field, opcodes.get_table, opcodes.get_vararg => {
            const receiver: CallName = if (op == opcodes.get_tab_up) .{
                .name = if (b < proto.upvalue_names.len) proto.upvalue_names[b] else null,
                .what = "upvalue",
            } else registerName(proto, index, b, depth + 1);
            const global = receiver.name != null and std.mem.eql(u8, receiver.name.?, "_ENV") and
                (std.mem.eql(u8, receiver.what, "local") or std.mem.eql(u8, receiver.what, "upvalue"));
            const key = if (op == opcodes.get_table or op == opcodes.get_vararg) blk: {
                const resolved = registerName(proto, index, c, depth + 1);
                break :blk if (std.mem.eql(u8, resolved.what, "constant")) resolved.name orelse "?" else "?";
            } else proto.constants[c].string;
            return .{ .name = key, .what = if (global) "global" else "field" };
        },
        else => return .{},
    }
}
