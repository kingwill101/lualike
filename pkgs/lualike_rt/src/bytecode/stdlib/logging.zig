//! Bytecode logging-library bindings.
//!
//! Logging is an embedder-visible side effect. The library validates Lua
//! arguments and delegates output to the environment's host services; it does
//! not assume that a process-wide stdout is available.
const std = @import("std");
const ext = @import("extension.zig");
const vm = @import("../vm.zig");
const Value = ext.Value;
const Context = ext.Context;
pub const names = .{ "enable", "disable", "is_enabled", "set_level", "get_level", "set_category", "set_categories", "reset_filters", "debug", "info", "warning", "error" };
const Level = enum { DEBUG, INFO, NOTICE, WARNING, ERROR, CRITICAL, ALERT, EMERGENCY };
pub const State = struct {
    enabled: bool = false,
    level: ?Level = null,
    categories: ?*vm.Table = null,
};
const yes: Value = .{ .boolean = true };
fn parseLevel(s: []const u8) !Level {
    inline for (std.meta.tags(Level)) |level| if (std.ascii.eqlIgnoreCase(s, @tagName(level))) return level;
    inline for (.{ "FINE", "FINER", "FINEST", "CONFIG", "SEVERE", "SHOUT" }, .{ Level.DEBUG, .DEBUG, .DEBUG, .INFO, .WARNING, .EMERGENCY }) |alias, level|
        if (std.ascii.eqlIgnoreCase(s, alias)) return level;
    return error.UnknownLogLevel;
}
pub fn enable(ctx: *Context, args: []const Value) !Value {
    const level = if (args.len == 0 or args[0] == .nil or (args[0] == .string and args[0].string.len == 0)) .DEBUG else try parseLevel(try ext.text(args, 0));
    _ = try set_category(ctx, if (args.len > 1) args[1..2] else &.{.nil});
    ctx.environment.logging.level = level;
    ctx.environment.logging.enabled = true;
    return yes;
}
pub fn disable(ctx: *Context, _: []const Value) !Value {
    ctx.environment.logging.enabled = false;
    return yes;
}
pub fn is_enabled(ctx: *Context, _: []const Value) !Value {
    return .{ .boolean = ctx.environment.logging.enabled };
}
pub fn get_level(ctx: *Context, _: []const Value) !Value {
    return if (ctx.environment.logging.level) |l| .{ .string = @tagName(l) } else .nil;
}
pub fn set_level(ctx: *Context, args: []const Value) !Value {
    const value = try ext.arg(args, 0);
    ctx.environment.logging.level = if (value == .nil or (value == .string and value.string.len == 0)) .INFO else try parseLevel(try ext.text(args, 0));
    return yes;
}
pub fn set_category(ctx: *Context, args: []const Value) !Value {
    const v = try ext.arg(args, 0);
    if (v == .nil or (v == .string and v.string.len == 0)) {
        ctx.environment.logging.categories = null;
    } else {
        if (v != .string) return error.StringExpected;
        const filter = try ctx.environment.newTable();
        try filter.set(v, yes);
        ctx.environment.logging.categories = filter;
    }
    return yes;
}
pub fn set_categories(ctx: *Context, args: []const Value) !Value {
    if (args.len == 0) return set_category(ctx, &.{.nil});
    const v = try ext.arg(args, 0);
    if (v != .table) return set_category(ctx, args);
    const filter = try ctx.environment.newTable();
    var it = v.table.entries.iterator();
    while (it.next()) |entry| {
        const category = entry.value_ptr.*;
        if (category != .string) return error.StringExpected;
        try filter.set(category, yes);
    }
    ctx.environment.logging.categories = if (filter.entries.count() == 0) null else filter;
    return yes;
}
pub fn reset_filters(ctx: *Context, _: []const Value) !Value {
    ctx.environment.logging.categories = null;
    ctx.environment.logging.level = null;
    return yes;
}
fn log(ctx: *Context, args: []const Value, level: Level) !Value {
    const value = try ext.arg(args, 0);
    const state = ctx.environment.logging;
    if (!state.enabled or @intFromEnum(level) < @intFromEnum(state.level orelse .DEBUG)) return yes;
    const message = try ctx.toString(value);
    const options = if (args.len > 1 and args[1] == .table) args[1].table else null;
    var category: Value = if (options) |opts| opts.get(.{ .string = "category" }) else .nil;
    if (state.categories) |filter| {
        if (filter.get(category) == .nil) {
            const list = if (options) |o| o.get(.{ .string = "categories" }) else Value.nil;
            if (list != .table) {
                if (filter.get(list) == .nil) return yes;
                category = list;
            } else {
                var it = list.table.entries.iterator();
                while (it.next()) |item| {
                    category = item.value_ptr.*;
                    if (filter.get(category) != .nil) break;
                } else return yes;
            }
        }
    }
    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer out.deinit();
    try out.writer.print("[{s}] ", .{@tagName(level)});
    if (category == .string) try out.writer.print("[{s}] ", .{category.string});
    try out.writer.writeAll(message.string);
    if (options) |opts| {
        var it = opts.entries.iterator();
        while (it.next()) |entry| {
            const k = entry.key_ptr.*;
            if (k != .string or std.mem.eql(u8, k.string, "category") or std.mem.eql(u8, k.string, "categories")) continue;
            var buffer: [64]u8 = undefined;
            try out.writer.print(" {s}={s}", .{ k.string, try vm.valueText(&buffer, entry.value_ptr.*) });
        }
    }
    try out.writer.writeByte('\n');
    try ctx.environment.writeOutput(out.written());
    return yes;
}
pub fn debug(ctx: *Context, args: []const Value) !Value {
    return log(ctx, args, .DEBUG);
}
pub fn info(ctx: *Context, args: []const Value) !Value {
    return log(ctx, args, .INFO);
}
pub fn warning(ctx: *Context, args: []const Value) !Value {
    return log(ctx, args, .WARNING);
}
pub fn @"error"(ctx: *Context, args: []const Value) !Value {
    return log(ctx, args, .ERROR);
}
