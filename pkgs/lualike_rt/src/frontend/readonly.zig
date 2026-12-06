//! Lexical write checks, including captured const and named-vararg bindings.
const std = @import("std");
const parser = @import("parser.zig");
pub const Diagnostic = struct { message: ?[]const u8 = null };

pub fn validate(scratch: std.mem.Allocator, output: std.mem.Allocator, statements: []const *parser.Stat, diagnostic: *Diagnostic) !void {
    var checker: Checker = .{ .scratch = scratch, .output = output, .diagnostic = diagnostic };
    defer checker.bindings.deinit(scratch);
    try checker.block(statements);
}
const Checker = struct {
    scratch: std.mem.Allocator,
    output: std.mem.Allocator,
    diagnostic: *Diagnostic,
    bindings: std.ArrayList(struct { name: []const u8, readonly: bool }) = .empty,

    fn bind(self: *Checker, name: []const u8, readonly: bool) !void {
        try self.bindings.append(self.scratch, .{ .name = name, .readonly = readonly });
    }
    fn write(self: *Checker, name: []const u8) !void {
        var wildcard: ?bool = null;
        var i = self.bindings.items.len;
        while (i > 0) {
            i -= 1;
            const binding = self.bindings.items[i];
            if (std.mem.eql(u8, binding.name, name)) {
                if (!binding.readonly) return;
                return self.reject(name);
            }
            if (wildcard == null and std.mem.eql(u8, binding.name, "*")) wildcard = binding.readonly;
        }
        if (wildcard orelse false) return self.reject(name);
    }
    fn reject(self: *Checker, name: []const u8) !void {
        self.diagnostic.message = try std.fmt.allocPrint(self.output, "attempt to assign to const variable '{s}'", .{name});
        return error.ConstAssignment;
    }
    fn function(self: *Checker, params: []const []const u8, vararg_name: ?[]const u8, body: []const *parser.Stat, method: bool) anyerror!void {
        const saved = self.bindings.items.len;
        defer self.bindings.shrinkRetainingCapacity(saved);
        if (method) try self.bind("self", false);
        for (params) |name| try self.bind(name, false);
        if (vararg_name) |name| try self.bind(name, true);
        try self.block(body);
    }
    fn scoped(self: *Checker, statements: []const *parser.Stat) anyerror!void {
        const saved = self.bindings.items.len;
        defer self.bindings.shrinkRetainingCapacity(saved);
        try self.block(statements);
    }
    fn block(self: *Checker, statements: []const *parser.Stat) anyerror!void {
        for (statements) |s| switch (s.*) {
            .assign => |node| {
                for (node.vals) |v| try self.expression(v);
                for (node.vars) |v| {
                    if (v.* == .var_name) try self.write(v.var_name) else try self.expression(v);
                }
            },
            .local_assign => |node| {
                for (node.vals) |v| try self.expression(v);
                for (node.names, 0..) |name, i|
                    try self.bind(name, i < node.attributes.len and node.attributes[i] != .none);
            },
            .global_decl => |node| {
                for (node.vals) |v| try self.expression(v);
                if (node.is_wildcard) try self.bind("*", node.default_attribute != .none);
                for (node.names, 0..) |name, i|
                    try self.bind(name, node.default_attribute != .none or (i < node.attributes.len and node.attributes[i] != .none));
            },
            .local_func_def => |node| {
                try self.bind(node.name, false);
                try self.function(node.params, node.vararg_name, node.body, false);
            },
            .func_def => |node| {
                if (node.explicit_global) {
                    try self.bind(node.name, false);
                } else if (node.name_fields.len == 0 and node.method_name == null) try self.write(node.name);
                try self.function(node.params, node.vararg_name, node.body, node.method_name != null);
            },
            .expr_call => |e| try self.expression(e),
            .ret_stmt => |node| for (node.vals) |v| {
                try self.expression(v);
            },
            .block => |body| try self.scoped(body),
            .if_stmt => |node| {
                try self.expression(node.cond);
                try self.scoped(node.then_block);
                if (node.else_block) |body| try self.scoped(body);
            },
            .while_stmt => |node| {
                try self.expression(node.cond);
                try self.scoped(node.body);
            },
            .repeat_stmt => |node| {
                const saved = self.bindings.items.len;
                defer self.bindings.shrinkRetainingCapacity(saved);
                try self.block(node.body);
                try self.expression(node.cond);
            },
            .for_stmt => |node| {
                try self.expression(node.start);
                try self.expression(node.end);
                if (node.step) |e| try self.expression(e);
                const saved = self.bindings.items.len;
                defer self.bindings.shrinkRetainingCapacity(saved);
                try self.bind(node.var_name, true);
                try self.block(node.body);
            },
            .foreach_stmt => |node| {
                for (node.iter_exprs) |e| try self.expression(e);
                const saved = self.bindings.items.len;
                defer self.bindings.shrinkRetainingCapacity(saved);
                for (node.iter_vars) |name| try self.bind(name, true);
                try self.block(node.body);
            },
            else => {},
        };
    }
    fn expression(self: *Checker, e: *const parser.Exp) anyerror!void {
        switch (e.*) {
            .function => |node| try self.function(node.params, node.vararg_name, node.body, false),
            .unop => |node| try self.expression(node.rhs),
            .binop => |node| {
                try self.expression(node.lhs);
                try self.expression(node.rhs);
            },
            .call => |node| {
                try self.expression(node.func);
                for (node.args) |arg| try self.expression(arg);
            },
            .method_call => |node| {
                try self.expression(node.obj);
                for (node.args) |arg| try self.expression(arg);
            },
            .table => |node| for (node.fields) |field| {
                try self.expression(field);
            },
            .field => |node| {
                try self.expression(node.key);
                try self.expression(node.value);
            },
            .index => |node| {
                try self.expression(node.obj);
                try self.expression(node.key);
            },
            .dot => |node| try self.expression(node.obj),
            else => {},
        }
    }
};
