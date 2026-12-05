//! Bounded reader and small register VM for Lua 5.5 binary chunks.
const std = @import("std");

const max_chunk_bytes: usize = 16 * 1024 * 1024;
const max_items: usize = 1_000_000;
const max_saved_strings: usize = 262_144;
const max_source_line: usize = std.math.maxInt(i32);
const opcode_load_i = 1;
const opcode_load_k = 3;
const opcode_add_i = 21;
const opcode_add_k = 22;
const opcode_sub_k = 23;
const opcode_mul_k = 24;
const opcode_mod_k = 25;
const opcode_pow_k = 26;
const opcode_div_k = 27;
const opcode_idiv_k = 28;
const opcode_add = 34;
const opcode_sub = 35;
const opcode_mul = 36;
const opcode_mod = 37;
const opcode_pow = 38;
const opcode_div = 39;
const opcode_idiv = 40;
const opcode_mm_bin = 46;
const opcode_mm_bin_i = 47;
const opcode_mm_bin_k = 48;
const opcode_return = 70;
const opcode_return0 = 71;
const opcode_return1 = 72;
const opcode_vararg_prep = 83;

pub const Constant = union(enum) {
    nil,
    boolean: bool,
    integer: i64,
    number: f64,
    string: []const u8,
};

pub const Prototype = struct {
    code: []u32,
    constants: []Constant,
    max_stack: usize,
    parameter_count: usize,
    flags: u8,
    upvalue_count: usize,
    child_count: usize,
};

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
        _ = try self.varint(max_source_line); // line defined
        _ = try self.varint(max_source_line); // last line defined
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
        if (constant_count > max_items or constant_count > self.bytes.len -| self.offset)
            return error.ChunkLimitExceeded;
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
        for (0..upvalues) |_| {
            const in_stack = try self.byte();
            _ = try self.byte(); // register or enclosing upvalue index
            const kind = try self.byte();
            if (in_stack > 1 or kind > 6) return error.InvalidUpvalue;
        }
        const children = try self.varint(max_items);
        if (children > max_items) return error.ChunkLimitExceeded;
        // This VM doesn't execute closures; still validate and skip descendants.
        for (0..children) |_| {
            const child = try self.prototype(allocator, depth + 1);
            allocator.free(child.code);
            allocator.free(child.constants);
        }

        _ = try self.string(); // source
        try self.discardCount(1, code_count); // line deltas
        const absolute_lines = try self.varint(code_count);
        if (absolute_lines > max_items) return error.ChunkLimitExceeded;
        if (absolute_lines != 0) {
            try self.alignTo(4);
            _ = try self.take(absolute_lines * 8);
        }
        const locals = try self.varint(max_items);
        if (locals > max_items) return error.ChunkLimitExceeded;
        for (0..locals) |_| {
            _ = try self.string();
            _ = try self.varint(code_count);
            _ = try self.varint(code_count);
        }
        const names = try self.varint(upvalues);
        if (names != 0 and names != upvalues) return error.InvalidPrototype;
        if (names > max_items) return error.ChunkLimitExceeded;
        for (0..names) |_| _ = try self.string();
        return .{
            .code = code,
            .constants = constants,
            .max_stack = stack,
            .parameter_count = parameters,
            .flags = flags,
            .upvalue_count = upvalues,
            .child_count = children,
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
    allocator.free(proto.code);
    allocator.free(proto.constants);
}

fn field(word: u32, shift: u5, bits: u5) u32 {
    return (word >> shift) & ((@as(u32, 1) << bits) - 1);
}

/// Executes the supported register subset. Unsupported opcodes fail closed.
pub fn execute(allocator: std.mem.Allocator, proto: Prototype) !?f64 {
    try validateInstructions(proto);
    if (proto.child_count != 0) return error.UnsupportedNestedPrototype;
    const registers = try allocator.alloc(f64, proto.max_stack);
    defer allocator.free(registers);
    @memset(registers, 0);
    const integer_registers = try allocator.alloc(bool, proto.max_stack);
    defer allocator.free(integer_registers);
    @memset(integer_registers, false);
    const integer_values = try allocator.alloc(i64, proto.max_stack);
    defer allocator.free(integer_values);
    @memset(integer_values, 0);
    var pc: usize = 0;
    var steps: usize = 0;
    while (pc < proto.code.len) : (pc += 1) {
        steps += 1;
        if (steps > 10_000_000) return error.InstructionLimitExceeded;
        const word = proto.code[pc];
        const op = field(word, 0, 7);
        const a: usize = field(word, 7, 8);
        const b: usize = field(word, 16, 8);
        const c: usize = field(word, 24, 8);
        switch (op) {
            opcode_load_i => { // LOADI
                const bx = (word >> 15) & 0x1ffff;
                const value = @as(i32, @intCast(bx)) - 0xffff;
                registers[a] = @floatFromInt(value);
                integer_values[a] = value;
                integer_registers[a] = true;
            },
            2 => return error.UnsupportedOpcode,
            opcode_load_k => { // LOADK
                const bx = word >> 15;
                if (bx >= proto.constants.len) return error.InvalidConstant;
                switch (proto.constants[bx]) {
                    .integer => |v| {
                        if (!isSafeLuaInteger(v)) return error.UnsupportedIntegerPrecision;
                        registers[a] = @floatFromInt(v);
                        integer_values[a] = v;
                        integer_registers[a] = true;
                    },
                    .number => |v| {
                        registers[a] = v;
                        integer_registers[a] = false;
                    },
                    else => return error.UnsupportedConstant,
                }
            },
            opcode_vararg_prep => {}, // VARARGPREP has no runtime effect.
            opcode_add_i => {
                if (b >= registers.len) return error.InvalidRegister;
                const immediate = @as(i32, @intCast(c)) - 127;
                if (integer_registers[b]) {
                    const sum = @addWithOverflow(integer_values[b], immediate);
                    if (sum[1] != 0 or !isSafeLuaInteger(sum[0]))
                        return error.UnsupportedIntegerPrecision;
                    integer_values[a] = sum[0];
                    registers[a] = @floatFromInt(sum[0]);
                    integer_registers[a] = true;
                } else {
                    registers[a] = registers[b] + @as(f64, @floatFromInt(immediate));
                    integer_registers[a] = false;
                }
                pc += 1; // validated numeric MMBINI companion
            },
            opcode_add_k...opcode_idiv_k, opcode_add...opcode_idiv => {
                if (b >= registers.len) return error.InvalidRegister;
                const constant_rhs = op >= opcode_add_k and op <= opcode_idiv_k;
                const rhs = if (constant_rhs) blk: {
                    if (c >= proto.constants.len) return error.InvalidConstant;
                    break :blk switch (proto.constants[c]) {
                        .integer => |v| {
                            if (!isSafeLuaInteger(v)) return error.UnsupportedIntegerPrecision;
                            break :blk @as(f64, @floatFromInt(v));
                        },
                        .number => |v| v,
                        else => return error.UnsupportedConstant,
                    };
                } else blk: {
                    if (c >= registers.len) return error.InvalidRegister;
                    break :blk registers[c];
                };
                const rhs_is_integer = if (constant_rhs) proto.constants[c] == .integer else integer_registers[c];
                const integer_result = integer_registers[b] and rhs_is_integer and
                    (op == opcode_add or op == opcode_sub or op == opcode_mul or
                        op == opcode_mod or op == opcode_idiv or op == opcode_add_k or
                        op == opcode_sub_k or op == opcode_mul_k or op == opcode_mod_k or
                        op == opcode_idiv_k);
                if (integer_result) {
                    const rhs_integer: i64 = if (constant_rhs) switch (proto.constants[c]) {
                        .integer => |v| v,
                        else => unreachable,
                    } else integer_values[c];
                    const result_integer = try integerArithmetic(op, integer_values[b], rhs_integer);
                    if (!isSafeLuaInteger(result_integer))
                        return error.UnsupportedIntegerPrecision;
                    integer_values[a] = result_integer;
                    registers[a] = @floatFromInt(result_integer);
                    integer_registers[a] = true;
                } else {
                    const result = switch (op) {
                        opcode_add, opcode_add_k => registers[b] + rhs,
                        opcode_sub, opcode_sub_k => registers[b] - rhs,
                        opcode_mul, opcode_mul_k => registers[b] * rhs,
                        opcode_mod, opcode_mod_k => luaFloatMod(registers[b], rhs),
                        opcode_pow, opcode_pow_k => std.math.pow(f64, registers[b], rhs),
                        opcode_div, opcode_div_k => registers[b] / rhs,
                        opcode_idiv, opcode_idiv_k => @floor(registers[b] / rhs),
                        else => unreachable,
                    };
                    registers[a] = result;
                    integer_registers[a] = false;
                }
                pc += 1; // validated numeric MMBIN or MMBINK companion
            },
            opcode_return => { // RETURN A B; B=0 means open-ended.
                if (b == 0 or b > 2) return error.UnsupportedReturnShape;
                if (b == 1) return null;
                return registers[a];
            },
            opcode_return0 => return null,
            opcode_return1 => return registers[a],
            opcode_mm_bin, opcode_mm_bin_i, opcode_mm_bin_k => return error.UnsupportedMetamethodOpcode,
            else => return error.UnsupportedOpcode,
        }
    }
    return error.MissingReturn;
}

fn validateInstructions(proto: Prototype) !void {
    var initialized = [_]bool{false} ** 255;
    const has_vararg_metadata = (proto.flags & 0x03) != 0;
    const has_hidden_varargs = (proto.flags & 0x01) != 0;
    if (has_vararg_metadata and
        field(proto.code[0], 0, 7) != opcode_vararg_prep)
        return error.MissingVarargPrep;
    var pc: usize = 0;
    while (pc < proto.code.len) : (pc += 1) {
        const word = proto.code[pc];
        const op = field(word, 0, 7);
        const a: usize = field(word, 7, 8);
        const b: usize = field(word, 16, 8);
        const c: usize = field(word, 24, 8);
        const k = field(word, 15, 1) != 0;
        switch (op) {
            opcode_load_i, opcode_load_k => {
                if (a >= proto.max_stack) return error.InvalidRegister;
                if (op == opcode_load_k) {
                    const bx = word >> 15;
                    if (bx >= proto.constants.len) return error.InvalidConstant;
                    if (proto.constants[bx] != .integer and proto.constants[bx] != .number)
                        return error.UnsupportedConstant;
                    if (proto.constants[bx] == .integer and
                        !isSafeLuaInteger(proto.constants[bx].integer))
                        return error.UnsupportedIntegerPrecision;
                }
                initialized[a] = true;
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
                if (a >= proto.max_stack or !initialized[a])
                    return error.UninitializedRegister;
            },
            opcode_add_i => {
                if (a >= proto.max_stack or b >= proto.max_stack) return error.InvalidRegister;
                if (!initialized[b]) return error.UninitializedRegister;
                try validateCompanion(proto, pc, opcode_mm_bin_i);
                initialized[a] = true;
                pc += 1;
            },
            opcode_add_k...opcode_idiv_k, opcode_add...opcode_idiv => {
                if (a >= proto.max_stack or b >= proto.max_stack)
                    return error.InvalidRegister;
                if (!initialized[b]) return error.UninitializedRegister;
                const constant_rhs = op >= opcode_add_k and op <= opcode_idiv_k;
                if (constant_rhs) {
                    if (c >= proto.constants.len) return error.InvalidConstant;
                    if (proto.constants[c] != .integer and proto.constants[c] != .number)
                        return error.UnsupportedConstant;
                    if (proto.constants[c] == .integer and
                        !isSafeLuaInteger(proto.constants[c].integer))
                        return error.UnsupportedIntegerPrecision;
                } else {
                    if (c >= proto.max_stack) return error.InvalidRegister;
                    if (!initialized[c]) return error.UninitializedRegister;
                }
                try validateCompanion(
                    proto,
                    pc,
                    if (constant_rhs) opcode_mm_bin_k else opcode_mm_bin,
                );
                initialized[a] = true;
                pc += 1;
            },
            opcode_return => {
                if (k) return error.UnsupportedReturnClose;
                const count = field(word, 16, 8);
                if (count == 0 or count > 2) return error.UnsupportedReturnShape;
                const expected_c: usize = if (proto.flags & 0x01 != 0)
                    proto.parameter_count + 1
                else
                    0;
                if (c != expected_c)
                    return error.InvalidReturnFlags;
                if (count == 2) {
                    if (a >= proto.max_stack) return error.InvalidRegister;
                    if (!initialized[a]) return error.UninitializedRegister;
                } else if (a > proto.max_stack) {
                    return error.InvalidRegister;
                }
            },
            else => return error.UnsupportedOpcode,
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
        if (event != 6 and event != 7) return error.InvalidArithmeticCompanion;
        const signed_immediate = @as(i32, @intCast(field(previous, 24, 8))) - 127;
        const companion_immediate = @as(i32, @intCast(b)) - 127;
        const expected_immediate = if (event == 6) signed_immediate else -signed_immediate;
        const flipped = field(word, 15, 1) != 0;
        if (companion_immediate != expected_immediate or (event == 7 and flipped))
            return error.InvalidArithmeticCompanion;
    } else if (op == opcode_mm_bin_k and b >= proto.constants.len) {
        return error.InvalidConstant;
    } else if (op == opcode_mm_bin_k) {
        const flipped = field(word, 15, 1) != 0;
        const event = field(word, 24, 8);
        if (a != field(previous, 16, 8) or b != field(previous, 24, 8))
            return error.InvalidArithmeticCompanion;
        if (event != metamethodEvent(field(previous, 0, 7)) or
            (flipped and event != 6 and event != 8))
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
        else => 0xffffffff,
    };
}

fn isSafeLuaInteger(value: i64) bool {
    return value >= -9_007_199_254_740_991 and value <= 9_007_199_254_740_991;
}

fn integerArithmetic(op: u32, left: i64, right: i64) !i64 {
    switch (op) {
        opcode_add, opcode_add_k => {
            const result = @addWithOverflow(left, right);
            if (result[1] != 0) return error.UnsupportedIntegerPrecision;
            return result[0];
        },
        opcode_sub, opcode_sub_k => {
            const result = @subWithOverflow(left, right);
            if (result[1] != 0) return error.UnsupportedIntegerPrecision;
            return result[0];
        },
        opcode_mul, opcode_mul_k => {
            const result = @mulWithOverflow(left, right);
            if (result[1] != 0) return error.UnsupportedIntegerPrecision;
            return result[0];
        },
        opcode_mod, opcode_mod_k => {
            if (right == 0) return error.IntegerDivisionByZero;
            return @mod(left, right);
        },
        opcode_idiv, opcode_idiv_k => {
            if (right == 0) return error.IntegerDivisionByZero;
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
    try std.testing.expectEqual(@as(?f64, 42), try execute(std.testing.allocator, proto));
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
    try std.testing.expectEqual(@as(?f64, null), try execute(std.testing.allocator, proto));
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
    try std.testing.expectEqual(@as(?f64, null), try execute(std.testing.allocator, proto));
}

test "Lua modulo follows the divisor sign for numeric types" {
    try std.testing.expectEqual(@as(i64, -1), try integerArithmetic(opcode_mod, 5, -3));
    try std.testing.expectEqual(@as(f64, -1), luaFloatMod(5, -3));
    try std.testing.expectEqual(std.math.inf(f64), luaFloatMod(-5.5, std.math.inf(f64)));
    try std.testing.expectEqual(-std.math.inf(f64), luaFloatMod(5.5, -std.math.inf(f64)));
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
        56, // JMP is unsupported, even after the returning instruction.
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

test "register VM rejects nested prototypes explicitly" {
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
        error.UnsupportedNestedPrototype,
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
    try std.testing.expectEqual(@as(?f64, 42), try execute(std.testing.allocator, proto));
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
    try std.testing.expectEqual(@as(?f64, 42), try execute(std.testing.allocator, proto));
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
