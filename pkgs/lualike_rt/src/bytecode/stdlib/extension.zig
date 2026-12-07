//! Argument and result conventions shared by the LuaLike extension libraries.
const std = @import("std");
const vm = @import("../vm.zig");
pub const Value = vm.Constant;
pub const Context = vm.NativeContext;
pub const limit = @import("string.zig").max_string_bytes;

pub fn module(env: *vm.Environment, comptime library: type, comptime names: anytype) !*vm.Table {
    const table = try env.newTable();
    inline for (names) |name| {
        const Native = struct {
            fn call(ctx: *Context, args: []const Value) anyerror![]const Value {
                const result = try @field(library, name)(ctx, args);
                try ctx.output.append(ctx.environment.heap(), result);
                return ctx.output.items;
            }
        };
        try table.set(.{ .string = name }, .{ .native = Native.call });
    }
    return table;
}
pub fn arg(args: []const Value, i: usize) !Value {
    if (args.len <= i) return error.ArgumentExpected;
    return args[i];
}
pub fn text(args: []const Value, i: usize) ![]const u8 {
    const value = try arg(args, i);
    return if (value == .string) value.string else error.StringExpected;
}
pub fn int(value: Value) !i64 {
    return switch (value) {
        .integer => |n| n,
        .number => |n| @import("../../shared/base_operations.zig").integerFromFloat(n),
        else => error.IntegerExpected,
    };
}
pub fn bytes(ctx: *Context, args: []const Value, index: usize) ![]const u8 {
    const value = try arg(args, index);
    if (value == .string) return value.string;
    if (value != .table) return error.ByteSequenceExpected;
    const len: usize = @intCast(value.table.length());
    if (len > limit or len != value.table.entries.count()) return error.InvalidByteSequence;
    const data = try ctx.allocator.alloc(u8, len);
    for (data, 1..) |*b, i| {
        const n = try int(value.table.get(.{ .integer = @intCast(i) }));
        b.* = std.math.cast(u8, n) orelse return error.InvalidByte;
    }
    return data;
}
pub fn byteTable(ctx: *Context, data: []const u8) !Value {
    const table = try ctx.environment.newTable();
    try table.reserve(data.len);
    for (data, 1..) |b, i| try table.set(.{ .integer = @intCast(i) }, .{ .integer = b });
    return .{ .table = table };
}
