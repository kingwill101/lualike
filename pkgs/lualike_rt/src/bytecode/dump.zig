//! Encoder for the Lua 5.5 binary layout accepted by vm.parse.
const std = @import("std");
const vm = @import("vm.zig");

allocator: std.mem.Allocator,
bytes: std.ArrayList(u8) = .empty,
strings: std.StringHashMapUnmanaged(usize) = .empty,
strip: bool,
const Encoder = @This();

/// Serializes a prototype tree into an official Lua 5.5 binary chunk.
///
/// The returned byte slice is owned by `allocator`. `strip` removes optional
/// debug names and line information but does not change executable constants or
/// instructions.
pub fn encode(allocator: std.mem.Allocator, prototype: vm.Prototype, strip: bool) ![]u8 {
    var e: Encoder = .{ .allocator = allocator, .strip = strip };
    defer e.bytes.deinit(allocator);
    defer e.strings.deinit(allocator);
    try e.put("\x1bLua\x55\x00\x19\x93\r\n\x1a\n");
    try e.byte(4);
    try e.fixed(i32, -0x5678);
    try e.byte(4);
    try e.fixed(u32, 0x12345678);
    try e.byte(8);
    try e.fixed(i64, -0x5678);
    try e.byte(8);
    try e.fixed(u64, @bitCast(@as(f64, -370.5)));
    try e.byte(@intCast(prototype.upvalue_count));
    try e.proto(prototype);
    return e.bytes.toOwnedSlice(allocator);
}

fn put(e: *Encoder, bytes: []const u8) !void {
    if (bytes.len > vm.max_chunk_bytes - e.bytes.items.len) return error.ChunkLimitExceeded;
    try e.bytes.appendSlice(e.allocator, bytes);
}
fn byte(e: *Encoder, b: u8) !void {
    try e.put(&.{b});
}
fn fixed(e: *Encoder, comptime T: type, n: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, n, .little);
    try e.put(&buf);
}
fn varint(e: *Encoder, n: u64) !void {
    var buf: [10]u8 = undefined;
    var i = buf.len - 1;
    var rest = n;
    buf[i] = @truncate(rest & 0x7f);
    while (rest >= 128) {
        rest >>= 7;
        i -= 1;
        buf[i] = @truncate(rest | 0x80);
    }
    try e.put(buf[i..]);
}
fn alignWords(e: *Encoder) !void {
    while (e.bytes.items.len % 4 != 0) try e.byte(0);
}
fn string(e: *Encoder, s: ?[]const u8) !void {
    const bytes = s orelse return e.put(&.{ 0, 0 });
    const entry = try e.strings.getOrPut(e.allocator, bytes);
    if (entry.found_existing) {
        try e.byte(0);
        return e.varint(entry.value_ptr.*);
    }
    entry.value_ptr.* = e.strings.count();
    try e.varint(bytes.len + 1);
    try e.put(bytes);
    try e.byte(0);
}
fn proto(e: *Encoder, p: vm.Prototype) anyerror!void {
    try e.varint(@intCast(p.line_defined));
    try e.varint(@intCast(p.last_line_defined));
    try e.put(&.{ @intCast(p.parameter_count), p.flags, @intCast(p.max_stack) });
    try e.varint(p.code.len);
    try e.alignWords();
    for (p.code) |word| try e.fixed(u32, word);
    try e.varint(p.constants.len);
    for (p.constants) |v| switch (v) {
        .nil => try e.byte(0),
        .boolean => |b| try e.byte(if (b) 0x11 else 1),
        .integer => |n| {
            try e.byte(3);
            try e.varint(@bitCast((n << 1) ^ (n >> 63)));
        },
        .number => |n| {
            try e.byte(0x13);
            try e.fixed(u64, @bitCast(n));
        },
        .string => |s| {
            try e.byte(if (s.len <= 40) 4 else 0x14);
            try e.string(s);
        },
        else => return error.CannotDumpNativeFunction,
    };
    try e.varint(p.upvalues.len);
    for (p.upvalues) |uv| try e.put(&.{ @intFromBool(uv.in_stack), uv.index, uv.kind });
    try e.varint(p.children.len);
    for (p.children) |child| try e.proto(child);
    try e.string(if (e.strip) null else p.source_name);
    if (e.strip) return e.put(&.{ 0, 0, 0, 0 });
    // Absolute checkpoints avoid narrowing reconstructed line numbers and
    // keep Lua's random-access line lookup bounded for large prototypes.
    try e.varint(p.lines.len);
    for (p.lines) |_| try e.byte(0x80);
    try e.varint(p.lines.len);
    if (p.lines.len > 0) try e.alignWords();
    for (p.lines, 0..) |line, pc| {
        try e.fixed(u32, @intCast(pc));
        try e.fixed(i32, line);
    }
    try e.varint(p.local_variables.len);
    for (p.local_variables) |local| {
        try e.string(local.name);
        try e.varint(local.start_pc);
        try e.varint(local.end_pc);
    }
    try e.varint(p.upvalue_names.len);
    for (p.upvalue_names) |name| try e.string(name);
}
