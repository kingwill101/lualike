//! Lua 5.5 instruction encodings and operand decoding.
const codes = @This();

pub const move = 0;
pub const load_i = 1;
pub const load_f = 2;
pub const load_k = 3;
pub const load_kx = 4;
pub const load_false = 5;
pub const false_skip = 6;
pub const load_true = 7;
pub const load_nil = 8;
pub const get_upvalue = 9;
pub const set_upvalue = 10;
pub const get_tab_up = 11;
pub const get_table = 12;
pub const get_i = 13;
pub const get_field = 14;
pub const set_tab_up = 15;
pub const set_table = 16;
pub const set_i = 17;
pub const set_field = 18;
pub const new_table = 19;
pub const self = 20;
pub const add_i = 21;
pub const add_k = 22;
pub const sub_k = 23;
pub const mul_k = 24;
pub const mod_k = 25;
pub const pow_k = 26;
pub const div_k = 27;
pub const idiv_k = 28;
pub const band_k = 29;
pub const bor_k = 30;
pub const bxor_k = 31;
pub const shl_i = 32;
pub const shr_i = 33;
pub const add = 34;
pub const sub = 35;
pub const mul = 36;
pub const mod = 37;
pub const pow = 38;
pub const div = 39;
pub const idiv = 40;
pub const band = 41;
pub const bor = 42;
pub const bxor = 43;
pub const shl = 44;
pub const shr = 45;
pub const mm_bin = 46;
pub const mm_bin_i = 47;
pub const mm_bin_k = 48;
pub const unm = 49;
pub const bnot = 50;
pub const not = 51;
pub const len = 52;
pub const concat = 53;
pub const close = 54;
pub const tbc = 55;
pub const jmp = 56;
pub const eq = 57;
pub const lt = 58;
pub const le = 59;
pub const eq_k = 60;
pub const eq_i = 61;
pub const lt_i = 62;
pub const le_i = 63;
pub const gt_i = 64;
pub const ge_i = 65;
pub const @"test" = 66;
pub const test_set = 67;
pub const call = 68;
pub const tail_call = 69;
pub const @"return" = 70;
pub const return0 = 71;
pub const return1 = 72;
pub const for_loop = 73;
pub const for_prep = 74;
pub const tfor_prep = 75;
pub const tfor_call = 76;
pub const tfor_loop = 77;
pub const set_list = 78;
pub const closure = 79;
pub const vararg = 80;
pub const get_vararg = 81;
pub const err_nnil = 82;
pub const vararg_prep = 83;
pub const extra_arg = 84;
// Lualike extension: check for an existing binding before a global declaration.
pub const check_global = 85;

/// Instruction names emitted by the native source compiler.
pub const Opcode = enum(u7) {
    move = codes.move,
    load_k = codes.load_k,
    get_upvalue = codes.get_upvalue,
    set_upvalue = codes.set_upvalue,
    get_tab_up = codes.get_tab_up,
    get_table = codes.get_table,
    get_field = codes.get_field,
    self = codes.self,
    set_tab_up = codes.set_tab_up,
    add = codes.add,
    sub = codes.sub,
    mul = codes.mul,
    mod = codes.mod,
    pow = codes.pow,
    div = codes.div,
    idiv = codes.idiv,
    band = codes.band,
    bor = codes.bor,
    bxor = codes.bxor,
    shl = codes.shl,
    shr = codes.shr,
    mm_bin = codes.mm_bin,
    unm = codes.unm,
    bnot = codes.bnot,
    not_op = codes.not,
    len = codes.len,
    concat = codes.concat,
    call = codes.call,
    ret = codes.@"return",
    vararg = codes.vararg,
    vararg_prep = codes.vararg_prep,
    new_table = codes.new_table,
    extra_arg = codes.extra_arg,
    set_table = codes.set_table,
    set_i = codes.set_i,
    set_list = codes.set_list,
    for_prep = codes.for_prep,
    tfor_prep = codes.tfor_prep,
    tfor_call = codes.tfor_call,
    tfor_loop = codes.tfor_loop,
    for_loop = codes.for_loop,
    eq = codes.eq,
    lt = codes.lt,
    le = codes.le,
    jmp = codes.jmp,
    false_skip = codes.false_skip,
    load_true = codes.load_true,
    test_op = codes.@"test",
    closure = codes.closure,
    tail_call = codes.tail_call,
    close = codes.close,
    tbc = codes.tbc,
    err_nnil = codes.err_nnil,
};

pub fn field(word: u32, shift: u5, bits: u5) u32 {
    return (word >> shift) & ((@as(u32, 1) << bits) - 1);
}

pub fn jumpTarget(pc: usize, displacement: i64, length: usize) !usize {
    const target = @as(i64, @intCast(pc)) + 1 + displacement;
    if (target < 0 or target >= length) return error.InvalidJumpTarget;
    return @intCast(target);
}

pub fn metamethodEvent(op: u32) u32 {
    return switch (op) {
        codes.add, codes.add_k, codes.add_i => 6,
        codes.sub, codes.sub_k => 7,
        codes.mul, codes.mul_k => 8,
        codes.mod, codes.mod_k => 9,
        codes.pow, codes.pow_k => 10,
        codes.div, codes.div_k => 11,
        codes.idiv, codes.idiv_k => 12,
        codes.band, codes.band_k => 13,
        codes.bor, codes.bor_k => 14,
        codes.bxor, codes.bxor_k => 15,
        codes.shl => 16,
        codes.shr => 17,
        else => 0xffffffff,
    };
}

test "field separates the Lua ABC and k operands" {
    const testing = @import("std").testing;
    const word: u32 = 0xd3a59e47;
    try testing.expectEqual(0x47, field(word, 0, 7));
    try testing.expectEqual(0x3c, field(word, 7, 8));
    try testing.expectEqual(1, field(word, 15, 1));
    try testing.expectEqual(0xa5, field(word, 16, 8));
    try testing.expectEqual(0xd3, field(word, 24, 8));
}

test "jump offsets start at the following instruction and must stay in the prototype" {
    const testing = @import("std").testing;
    try testing.expectEqual(0, try jumpTarget(3, -4, 5));
    try testing.expectEqual(4, try jumpTarget(3, 0, 5));
    try testing.expectEqual(4, try jumpTarget(1, 2, 5));
    try testing.expectError(error.InvalidJumpTarget, jumpTarget(3, -5, 5));
    try testing.expectError(error.InvalidJumpTarget, jumpTarget(3, 1, 5));
}

test "arithmetic opcode families select Lua metamethod events" {
    const testing = @import("std").testing;
    const families = [_][]const u32{
        &.{ add, add_i, add_k }, &.{ sub, sub_k },   &.{ mul, mul_k },   &.{ mod, mod_k },
        &.{ pow, pow_k },        &.{ div, div_k },   &.{ idiv, idiv_k }, &.{ band, band_k },
        &.{ bor, bor_k },        &.{ bxor, bxor_k }, &.{shl},            &.{shr},
    };
    for (families, 6..) |family, event| {
        for (family) |op| try testing.expectEqual(@as(u32, @intCast(event)), metamethodEvent(op));
    }
    try testing.expectEqual(@as(u32, 0xffffffff), metamethodEvent(move));
}
