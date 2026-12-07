//! Bytecode standard-library conversions between Lua values and host forms.
//!
//! This library owns the Lua-facing conversion functions while the VM owns
//! value representation and allocation. Returned strings and tables must be
//! created through the environment so they remain visible to the collector.
const std = @import("std");
const vm = @import("../vm.zig");
const ext = @import("extension.zig");
const Value = ext.Value;
const Context = ext.Context;
pub const names = .{ "base64Encode", "base64UrlEncode", "base64Decode", "asciiEncode", "asciiDecode", "latin1Encode", "latin1Decode", "jsonEncode", "jsonDecode" };

fn encode64(ctx: *Context, data: []const u8, codec: std.base64.Codecs) !Value {
    const n = codec.Encoder.calcSize(data.len);
    if (n > ext.limit) return error.StringMemoryLimit;
    return .{ .string = codec.Encoder.encode(try ctx.allocator.alloc(u8, n), data) };
}
pub fn base64Encode(ctx: *Context, args: []const Value) !Value {
    return encode64(ctx, try ext.bytes(ctx, args, 0), std.base64.standard);
}
pub fn base64UrlEncode(ctx: *Context, args: []const Value) !Value {
    return encode64(ctx, try ext.bytes(ctx, args, 0), std.base64.url_safe);
}
pub fn base64Decode(ctx: *Context, args: []const Value) !Value {
    const data = try ext.text(args, 0);
    const standard = std.mem.indexOfAny(u8, data, "-_") == null;
    const padded = std.mem.endsWith(u8, data, "=");
    const codec = if (standard)
        (if (padded) std.base64.standard else std.base64.standard_no_pad)
    else if (padded) std.base64.url_safe else std.base64.url_safe_no_pad;
    const output = try ctx.allocator.alloc(u8, try codec.Decoder.calcSizeForSlice(data));
    defer ctx.allocator.free(output);
    try codec.Decoder.decode(output, data);
    return ext.byteTable(ctx, output);
}
fn ascii(input: []const u8) ![]const u8 {
    for (input) |byte| if (byte > 127) return error.InvalidAscii;
    return input;
}
pub fn asciiEncode(ctx: *Context, args: []const Value) !Value {
    return ext.byteTable(ctx, try ascii(try ext.text(args, 0)));
}
pub fn asciiDecode(ctx: *Context, args: []const Value) !Value {
    return .{ .string = try ascii(try ext.bytes(ctx, args, 0)) };
}
pub fn latin1Encode(ctx: *Context, args: []const Value) !Value {
    return ext.byteTable(ctx, try ext.text(args, 0));
}
pub fn latin1Decode(ctx: *Context, args: []const Value) !Value {
    return .{ .string = try ext.bytes(ctx, args, 0) };
}

fn fromJson(ctx: *Context, v: std.json.Value, depth: usize) anyerror!Value {
    if (depth > 128) return error.JsonDepthExceeded;
    return switch (v) {
        .null => .nil,
        .bool => |b| .{ .boolean = b },
        .integer => |n| .{ .integer = n },
        .float => |n| .{ .number = n },
        .number_string => |s| .{ .number = try std.fmt.parseFloat(f64, s) },
        .string => |s| ctx.environment.ownValue(.{ .string = s }),
        .array, .object => blk: {
            const t = try ctx.environment.newTable();
            if (v == .array) {
                for (v.array.items, 1..) |item, i| try t.set(.{ .integer = @intCast(i) }, try fromJson(ctx, item, depth + 1));
            } else {
                var it = v.object.iterator();
                while (it.next()) |item| try t.set(.{ .string = item.key_ptr.* }, try fromJson(ctx, item.value_ptr.*, depth + 1));
            }
            break :blk .{ .table = t };
        },
    };
}
pub fn jsonDecode(ctx: *Context, args: []const Value) !Value {
    const parsed = try std.json.parseFromSlice(std.json.Value, ctx.allocator, try ext.text(args, 0), .{ .duplicate_field_behavior = .use_last });
    defer parsed.deinit();
    return fromJson(ctx, parsed.value, 0);
}
fn toJson(ctx: *Context, value: Value, parents: *[128]*vm.Table, depth: usize, budget: *usize) anyerror!std.json.Value {
    const cost = if (value == .string) value.string.len + 1 else 1;
    if (cost > budget.* or depth == parents.len) return error.JsonLimitExceeded;
    budget.* -= cost;
    return switch (value) {
        .nil => .null,
        .boolean => |b| .{ .bool = b },
        .integer => |n| .{ .integer = n },
        .number => |n| if (std.math.isFinite(n)) .{ .float = n } else error.InvalidJsonNumber,
        .string => |s| if (std.unicode.utf8ValidateSlice(s)) .{ .string = s } else error.InvalidUtf8,
        .table => |t| blk: {
            if (std.mem.indexOfScalar(*vm.Table, parents[0..depth], t) != null) return error.JsonCycle;
            parents[depth] = t;
            const count = t.entries.count();
            if (count != 0 and t.length() == count) {
                var array = std.json.Array.init(ctx.allocator);
                for (1..@as(usize, count) + 1) |i| try array.append(try toJson(ctx, t.get(.{ .integer = @intCast(i) }), parents, depth + 1, budget));
                break :blk .{ .array = array };
            }
            var object: std.json.ObjectMap = .empty;
            var it = t.entries.iterator();
            while (it.next()) |item| {
                const k = item.key_ptr.*;
                if (k != .string or !std.unicode.utf8ValidateSlice(k.string)) return error.InvalidJsonKey;
                try object.put(ctx.allocator, k.string, try toJson(ctx, item.value_ptr.*, parents, depth + 1, budget));
            }
            break :blk .{ .object = object };
        },
        else => error.InvalidJsonValue,
    };
}
pub fn jsonEncode(ctx: *Context, args: []const Value) !Value {
    var parents: [128]*vm.Table = undefined;
    var budget: usize = ext.limit;
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    var scratch = ctx.*;
    scratch.allocator = arena.allocator();
    const value = try toJson(&scratch, try ext.arg(args, 0), &parents, 0, &budget);
    return .{ .string = try std.json.Stringify.valueAlloc(ctx.allocator, value, .{}) };
}
