//! Dart string positions and empty-pattern matches count UTF-16 code units.
const std = @import("std");
const vm = @import("../vm.zig");
const ext = @import("extension.zig");
const Value = ext.Value;
const Context = ext.Context;

pub fn install(env: *vm.Environment) !void {
    const d = try env.newTable();
    const s = try ext.module(env, @This(), .{ "split", "trim", "trimLeft", "trimRight", "toUpperCase", "toLowerCase", "contains", "startsWith", "endsWith", "indexOf", "lastIndexOf", "substring", "replaceAll", "replaceFirst", "padLeft", "padRight", "isEmpty", "fromCharCodes" });
    try s.set(.{ .string = "bytes" }, .{ .table = try ext.module(env, @This(), .{ "fromBytes", "toBytes" }) });
    try d.set(.{ .string = "string" }, .{ .table = s });
    try env.registerModule("dart", d);
}
fn units(ctx: *Context, args: []const Value, i: usize) ![]u16 {
    return std.unicode.wtf8ToWtf16LeAlloc(ctx.allocator, try ext.text(args, i));
}
fn result(ctx: *Context, s: []const u16) !Value {
    return .{ .string = try std.unicode.wtf16LeToWtf8Alloc(ctx.allocator, s) };
}
fn position(args: []const Value, i: usize, default: usize, len: usize) !usize {
    if (i >= args.len or args[i] == .nil) return default;
    const n = try ext.int(args[i]);
    if (n < 0 or n > len) return error.IndexOutOfRange;
    return @intCast(n);
}
pub fn substring(ctx: *Context, args: []const Value) !Value {
    const s = try units(ctx, args, 0);
    _ = try ext.arg(args, 1);
    const start = try position(args, 1, 0, s.len);
    const end = try position(args, 2, s.len, s.len);
    if (end < start) return error.IndexOutOfRange;
    return result(ctx, s[start..end]);
}
pub fn indexOf(ctx: *Context, args: []const Value) !Value {
    const s = try units(ctx, args, 0);
    const start = try position(args, 2, 0, s.len);
    const match = std.mem.indexOfPos(u16, s, start, try units(ctx, args, 1));
    return .{ .integer = if (match) |i| @intCast(i) else -1 };
}
pub fn lastIndexOf(ctx: *Context, args: []const Value) !Value {
    const s = try units(ctx, args, 0);
    const pattern = try units(ctx, args, 1);
    const start = try position(args, 2, s.len, s.len);
    const match = std.mem.lastIndexOf(u16, s[0..@min(start + pattern.len, s.len)], pattern);
    return .{ .integer = if (match) |i| @intCast(i) else -1 };
}
pub fn contains(ctx: *Context, args: []const Value) !Value {
    return .{ .boolean = (try indexOf(ctx, args)).integer >= 0 };
}
pub fn startsWith(ctx: *Context, args: []const Value) !Value {
    const s = try units(ctx, args, 0);
    const start = try position(args, 2, 0, s.len);
    return .{ .boolean = std.mem.startsWith(u16, s[start..], try units(ctx, args, 1)) };
}
pub fn endsWith(ctx: *Context, args: []const Value) !Value {
    return .{ .boolean = std.mem.endsWith(u16, try units(ctx, args, 0), try units(ctx, args, 1)) };
}
pub fn isEmpty(_: *Context, args: []const Value) !Value {
    return .{ .boolean = (try ext.text(args, 0)).len == 0 };
}
const spaces = [_]u16{ 9, 10, 11, 12, 13, 32, 0x85, 0xa0, 0x1680, 0x2000, 0x2001, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff };
pub fn trim(ctx: *Context, args: []const Value) !Value {
    return result(ctx, std.mem.trim(u16, try units(ctx, args, 0), &spaces));
}
pub fn trimLeft(ctx: *Context, args: []const Value) !Value {
    return result(ctx, std.mem.trimStart(u16, try units(ctx, args, 0), &spaces));
}
pub fn trimRight(ctx: *Context, args: []const Value) !Value {
    return result(ctx, std.mem.trimEnd(u16, try units(ctx, args, 0), &spaces));
}
extern fn lualike_case_map(c_int, ?[*]u16, c_int, [*]const u16, c_int) c_int;
fn caseMap(ctx: *Context, args: []const Value, upper: bool) !Value {
    const s = try units(ctx, args, 0);
    const len = lualike_case_map(@intFromBool(upper), null, 0, s.ptr, @intCast(s.len));
    if (len < 0 or len > ext.limit) return error.InvalidCaseMapping;
    const out = try ctx.allocator.alloc(u16, @intCast(len));
    if (lualike_case_map(@intFromBool(upper), out.ptr, len, s.ptr, @intCast(s.len)) != len) return error.InvalidCaseMapping;
    return result(ctx, out);
}
pub fn toUpperCase(ctx: *Context, args: []const Value) !Value {
    return caseMap(ctx, args, true);
}
pub fn toLowerCase(ctx: *Context, args: []const Value) !Value {
    return caseMap(ctx, args, false);
}
fn pad(ctx: *Context, args: []const Value, left: bool) !Value {
    const s = try units(ctx, args, 0);
    const width = try ext.int(try ext.arg(args, 1));
    if (width <= s.len) return args[0];
    const padding: []const u16 = if (args.len > 2 and args[2] != .nil) try units(ctx, args, 2) else &.{' '};
    if (padding.len == 0) return args[0];
    const repeats = @as(usize, @intCast(width)) - s.len;
    if (s.len > ext.limit or repeats > (ext.limit - s.len) / padding.len) return error.StringMemoryLimit;
    const n = repeats * padding.len;
    const out = try ctx.allocator.alloc(u16, s.len + n);
    @memcpy(out[if (left) n else 0..][0..s.len], s);
    const area = out[if (left) 0 else s.len..][0..n];
    for (0..repeats) |i| @memcpy(area[i * padding.len ..][0..padding.len], padding);
    return result(ctx, out);
}
pub fn padLeft(ctx: *Context, args: []const Value) !Value {
    return pad(ctx, args, true);
}
pub fn padRight(ctx: *Context, args: []const Value) !Value {
    return pad(ctx, args, false);
}
pub fn replaceFirst(ctx: *Context, args: []const Value) !Value {
    const s = try units(ctx, args, 0);
    const pattern = try units(ctx, args, 1);
    const replacement = try units(ctx, args, 2);
    const start = try position(args, 3, 0, s.len);
    const i = std.mem.indexOfPos(u16, s, start, pattern) orelse return args[0];
    return result(ctx, try std.mem.concat(ctx.allocator, u16, &.{ s[0..i], replacement, s[i + pattern.len ..] }));
}
pub fn replaceAll(ctx: *Context, args: []const Value) !Value {
    const s = try units(ctx, args, 0);
    const pattern = try units(ctx, args, 1);
    const replacement = try units(ctx, args, 2);
    if (pattern.len != 0) {
        if (std.mem.replacementSize(u16, s, pattern, replacement) > ext.limit) return error.StringMemoryLimit;
        return result(ctx, try std.mem.replaceOwned(u16, ctx.allocator, s, pattern, replacement));
    }
    if (s.len > ext.limit or replacement.len > (ext.limit - s.len) / (s.len + 1)) return error.StringMemoryLimit;
    var out: std.ArrayList(u16) = .empty;
    for (s) |unit| {
        try out.appendSlice(ctx.allocator, replacement);
        try out.append(ctx.allocator, unit);
    }
    try out.appendSlice(ctx.allocator, replacement);
    return result(ctx, out.items);
}
pub fn split(ctx: *Context, args: []const Value) !Value {
    const s = try units(ctx, args, 0);
    const pattern = try units(ctx, args, 1);
    const table = try ctx.environment.newTable();
    if (pattern.len == 0) {
        for (0..s.len) |i| try table.set(.{ .integer = @intCast(i + 1) }, try result(ctx, s[i..][0..1]));
    } else {
        var parts = std.mem.splitSequence(u16, s, pattern);
        var i: i64 = 1;
        while (parts.next()) |part| : (i += 1) try table.set(.{ .integer = i }, try result(ctx, part));
    }
    return .{ .table = table };
}
pub fn fromCharCodes(ctx: *Context, args: []const Value) !Value {
    const input = try ext.arg(args, 0);
    if (input != .table) return error.TableExpected;
    var out: std.ArrayList(u16) = .empty;
    for (0..@intCast(input.table.length())) |i| {
        const code = try ext.int(input.table.get(.{ .integer = @intCast(i + 1) }));
        if (code < 0 or code > 0x10ffff) return error.InvalidCodePoint;
        if (code < 0x10000) {
            try out.append(ctx.allocator, @intCast(code));
        } else {
            const n = code - 0x10000;
            try out.appendSlice(ctx.allocator, &.{ @intCast(0xd800 + (n >> 10)), @intCast(0xdc00 + (n & 1023)) });
        }
    }
    return result(ctx, out.items);
}
pub fn toBytes(ctx: *Context, args: []const Value) !Value {
    const v = try ext.arg(args, 0);
    return ext.byteTable(ctx, if (v == .string) v.string else (try ctx.toString(v)).string);
}
pub fn fromBytes(ctx: *Context, args: []const Value) !Value {
    const b = try ext.bytes(ctx, args, 0);
    if (!std.unicode.utf8ValidateSlice(b)) return error.InvalidUtf8;
    return .{ .string = b };
}
