//! Lua 5.5 binary-chunk reader and prototype ownership boundary.
//!
//! The reader validates the chunk header, limits sizes before allocation, and
//! reconstructs a tree of prototypes for the register VM. It does not execute
//! instructions and does not invoke the source parser.
//!
//! `parse` returns data owned by the supplied allocator. On any error, callers
//! must call the matching cleanup path for partially decoded prototypes. The
//! validation limits are part of the security and reliability boundary: a
//! malformed or intentionally oversized chunk must fail before it can request
//! unbounded memory.
const std = @import("std");
const vm = @import("vm.zig");
const Prototype = vm.Prototype;
const Constant = vm.Constant;
const LocalVariable = vm.LocalVariable;
const UpvalueDescriptor = vm.UpvalueDescriptor;
const max_chunk_bytes = vm.max_chunk_bytes;
const max_items = @import("limits.zig").max_items;
const max_saved_strings: usize = 262_144;
const max_source_line: usize = std.math.maxInt(i32);

const decode_tripwire = @import("../testing/tripwire.zig").module(enum { instruction_buffer }, error{OutOfMemory});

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
        try decode_tripwire.check(.instruction_buffer);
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
    const string_budget = string_capacity *% @sizeOf(?[]const u8);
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

/// Frees a prototype tree returned by `parse`.
///
/// `proto` must still own the slices allocated by the same allocator passed to
/// `parse`; after `ownLiterals` has promoted strings, this function still
/// releases the prototype metadata while the environment releases string-store
/// copies separately.
pub fn deinit(allocator: std.mem.Allocator, proto: Prototype) void {
    for (proto.children) |child| deinit(allocator, child);
    allocator.free(proto.children);
    allocator.free(proto.upvalues);
    allocator.free(proto.code);
    allocator.free(proto.constants);
    allocator.free(proto.lines);
    allocator.free(proto.local_variables);
    allocator.free(proto.upvalue_names);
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

test "reader bounds varints and leaves allocation credit intact on denial" {
    var r: Reader = .{
        .bytes = &.{ 0x81, 0x00, 0x81, 0x01, 0x80, 0x80, 0x80, 0x80, 0x80, 0 },
        .allocation_remaining = 8,
        .saved_strings = &.{},
    };
    try std.testing.expectEqual(128, try r.varint(128));
    try std.testing.expectError(error.ChunkLimitExceeded, r.varint(128));
    try std.testing.expectError(error.InvalidVarint, r.varint(128));
    try std.testing.expectError(error.TruncatedChunk, r.byte());
    try r.reserve(3);
    try std.testing.expectError(error.ChunkLimitExceeded, r.reserve(6));
    try r.reserve(5);
    try std.testing.expectEqual(0, r.allocation_remaining);
}

test "reader distinguishes absent, empty and referenced strings" {
    var slots: [2]?[]const u8 = undefined;
    var r: Reader = .{
        .bytes = &.{ 0, 0, 1, 0, 4, 'a', 0, 'b', 0, 0, 2, 0, 1 },
        .allocation_remaining = 0,
        .saved_strings = &slots,
    };
    try std.testing.expectEqual(null, try r.string());
    try std.testing.expectEqualStrings("", (try r.string()).?);
    const binary = (try r.string()).?;
    try std.testing.expectEqualStrings("a\x00b", binary);
    try std.testing.expectEqual(binary.ptr, (try r.string()).?.ptr);
    try std.testing.expectEqualStrings("", (try r.string()).?);
    try std.testing.expectEqual(2, r.saved_string_count);
}

test "reader rejects incomplete strings and exhaustion of the reference table" {
    var r: Reader = .{ .bytes = &.{ 2, 'a' }, .allocation_remaining = 0, .saved_strings = &.{} };
    try std.testing.expectError(error.TruncatedChunk, r.string());
    r.bytes = &.{ 2, 'a', 1 };
    r.offset = 0;
    try std.testing.expectError(error.InvalidString, r.string());
    r.bytes = &.{ 1, 0 };
    r.offset = 0;
    try std.testing.expectError(error.ChunkLimitExceeded, r.string());
    try std.testing.expectEqual(0, r.saved_string_count);
}

test "reader restores nested debug metadata and releases owned arrays" {
    const allocator = std.testing.allocator;
    var code = [_]u32{@import("opcodes.zig").return0 | (1 << 16)};
    var lines = [_]i32{301};
    var locals = [_]LocalVariable{.{ .name = "captured", .start_pc = 0, .end_pc = 1 }};
    var descriptors = [_]UpvalueDescriptor{.{ .in_stack = true, .index = 0, .kind = 0 }};
    var names = [_]?[]const u8{"captured"};
    const child: Prototype = .{
        .code = &code,
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 1,
        .upvalues = &descriptors,
        .upvalue_names = &names,
        .child_count = 0,
        .local_variables = &locals,
        .lines = &lines,
        .source_name = "@test.lua",
    };
    var children = [_]Prototype{child};
    var parent = child;
    parent.children = &children;
    parent.child_count = 1;
    const bytes = try @import("dump.zig").encode(allocator, parent, false);
    defer allocator.free(bytes);
    const parsed = try parse(allocator, bytes);
    defer deinit(allocator, parsed);
    try std.testing.expectEqual(1, parsed.children.len);
    for ([_]Prototype{ parsed, parsed.children[0] }) |proto| {
        try std.testing.expectEqualStrings("@test.lua", proto.source_name.?);
        try std.testing.expectEqualSlices(i32, &lines, proto.lines);
        try std.testing.expectEqualDeep(locals[0], proto.local_variables[0]);
        try std.testing.expectEqualDeep(descriptors[0], proto.upvalues[0]);
        try std.testing.expectEqualStrings("captured", proto.upvalue_names[0].?);
    }
    try std.testing.expectEqual(parsed.local_variables[0].name.ptr, parsed.children[0].upvalue_names[0].?.ptr);
}

test "parse checks the binary signature, numeric layout and end of the chunk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var code = [_]u32{@import("opcodes.zig").return0 | (1 << 16)};
    const proto: Prototype = .{ .code = &code, .constants = &.{}, .max_stack = 1, .parameter_count = 0, .flags = 0, .upvalue_count = 0, .child_count = 0 };
    const bytes = try @import("dump.zig").encode(allocator, proto, true);
    try std.testing.expectEqualSlices(u32, &code, (try parse(allocator, bytes)).code);
    const Case = struct { offset: usize, expected: anyerror };
    for ([_]Case{
        .{ .offset = 0, .expected = error.InvalidHeader },
        .{ .offset = 4, .expected = error.UnsupportedChunkVersion },
        .{ .offset = 6, .expected = error.InvalidHeader },
        .{ .offset = 12, .expected = error.UnsupportedChunkLayout },
    }) |case| {
        bytes[case.offset] ^= 1;
        defer bytes[case.offset] ^= 1;
        try std.testing.expectError(case.expected, parse(allocator, bytes));
    }
    try std.testing.expectError(error.TruncatedChunk, parse(allocator, bytes[0 .. bytes.len - 1]));
    const with_trailer = try std.mem.concat(allocator, u8, &.{ bytes, "x" });
    try std.testing.expectError(error.TrailingChunkData, parse(allocator, with_trailer));
}

test "reader frees its saved string index after an injected instruction allocation failure" {
    const allocator = std.testing.allocator;
    var code = [_]u32{@import("opcodes.zig").return0 | (1 << 16)};
    const proto: Prototype = .{ .code = &code, .constants = &.{}, .max_stack = 1, .parameter_count = 0, .flags = 0, .upvalue_count = 0, .child_count = 0 };
    const bytes = try @import("dump.zig").encode(allocator, proto, true);
    defer allocator.free(bytes);
    decode_tripwire.errorAlways(.instruction_buffer, error.OutOfMemory);
    defer decode_tripwire.reset();
    try std.testing.expectError(error.OutOfMemory, parse(allocator, bytes));
    try decode_tripwire.end(.reset);
    const parsed = try parse(allocator, bytes);
    defer deinit(allocator, parsed);
    try std.testing.expectEqualSlices(u32, &code, parsed.code);
}
