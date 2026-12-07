//! Lexical write checks, including captured const and named-vararg bindings.
const std = @import("std");
const parser = @import("parser.zig");
pub const Diagnostic = struct { message: ?[]const u8 = null, line: u32 = 0 };

pub fn validate(scratch: std.mem.Allocator, output: std.mem.Allocator, source: []const u8, statements: []const *parser.Stat, diagnostic: *Diagnostic) !void {
    var checker: Checker = .{ .scratch = scratch, .output = output, .source = source, .diagnostic = diagnostic };
    defer checker.bindings.deinit(scratch);
    try checker.block(statements);
}
const Checker = struct {
    scratch: std.mem.Allocator,
    output: std.mem.Allocator,
    source: []const u8,
    diagnostic: *Diagnostic,
    bindings: std.ArrayList(struct { name: []const u8, readonly: bool, global: bool = false }) = .empty,
    global_mode: bool = false,

    fn bind(self: *Checker, name: []const u8, readonly: bool) !void {
        try self.bindings.append(self.scratch, .{ .name = name, .readonly = readonly });
    }
    fn bindGlobal(self: *Checker, name: []const u8, readonly: bool) !void {
        try self.bindings.append(self.scratch, .{ .name = name, .readonly = readonly, .global = true });
    }
    fn checkEnvironment(self: *Checker, name: []const u8) !void {
        var i = self.bindings.items.len;
        while (i > 0) {
            i -= 1;
            const binding = self.bindings.items[i];
            if (!std.mem.eql(u8, binding.name, "_ENV")) continue;
            if (!binding.global) return;
            const line = self.sourceLine(name);
            self.diagnostic.line = line;
            self.diagnostic.message = try std.fmt.allocPrint(self.output, ":{d}: _ENV is global when accessing variable '{s}'", .{ line, name });
            return error.InvalidGlobalEnvironment;
        }
    }
    fn write(self: *Checker, name: []const u8) !void {
        var wildcard: ?bool = null;
        var i = self.bindings.items.len;
        while (i > 0) {
            i -= 1;
            const binding = self.bindings.items[i];
            if (std.mem.eql(u8, binding.name, name)) {
                if (binding.global) try self.checkEnvironment(name);
                if (!binding.readonly) return;
                return self.reject(name);
            }
            if (wildcard == null and std.mem.eql(u8, binding.name, "*")) wildcard = binding.readonly;
        }
        if (std.mem.eql(u8, name, "_ENV")) return;
        if (self.global_mode and wildcard == null) return self.rejectUndeclared(name);
        try self.checkEnvironment(name);
        if (wildcard orelse false) return self.reject(name);
    }
    fn read(self: *Checker, name: []const u8) !void {
        var wildcard = false;
        var i = self.bindings.items.len;
        while (i > 0) {
            i -= 1;
            const binding = self.bindings.items[i];
            if (std.mem.eql(u8, binding.name, name)) {
                if (binding.global) try self.checkEnvironment(name);
                return;
            }
            if (std.mem.eql(u8, binding.name, "*")) wildcard = true;
        }
        if (std.mem.eql(u8, name, "_ENV")) return;
        if (self.global_mode and !wildcard) return self.rejectUndeclared(name);
        try self.checkEnvironment(name);
    }
    fn rejectUndeclared(self: *Checker, name: []const u8) !void {
        const line = self.sourceLine(name);
        self.diagnostic.line = line;
        self.diagnostic.message = try std.fmt.allocPrint(self.output, ":{d}: variable '{s}' not declared", .{ line, name });
        return error.UndeclaredGlobal;
    }
    fn reject(self: *Checker, name: []const u8) !void {
        const line = self.sourceLine(name);
        self.diagnostic.line = line;
        self.diagnostic.message = try std.fmt.allocPrint(self.output, ":{d}: attempt to assign to const variable '{s}'", .{ line, name });
        return error.ConstAssignment;
    }
    fn sourceLine(self: *Checker, slice: []const u8) u32 {
        const source_start = @intFromPtr(self.source.ptr);
        const slice_start = @intFromPtr(slice.ptr);
        if (slice_start < source_start or slice_start - source_start > self.source.len) return 0;
        const offset = slice_start - source_start;
        var line: u32 = 1;
        var i: usize = 0;
        while (i < offset) : (i += 1) {
            if (self.source[i] == '\n' or self.source[i] == '\r') {
                const newline = self.source[i];
                if (i + 1 < offset and self.source[i + 1] != newline and
                    (self.source[i + 1] == '\n' or self.source[i + 1] == '\r')) i += 1;
                line += 1;
            }
        }
        return line;
    }
    fn function(self: *Checker, params: []const []const u8, vararg_name: ?[]const u8, body: []const *parser.Stat, method: bool) anyerror!void {
        const saved_mode = self.global_mode;
        defer self.global_mode = saved_mode;
        const saved = self.bindings.items.len;
        defer self.bindings.shrinkRetainingCapacity(saved);
        if (method) try self.bind("self", false);
        for (params) |name| try self.bind(name, false);
        if (vararg_name) |name| try self.bind(name, true);
        try self.block(body);
    }
    fn scoped(self: *Checker, statements: []const *parser.Stat) anyerror!void {
        const saved_mode = self.global_mode;
        defer self.global_mode = saved_mode;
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
                var has_closing = false;
                for (node.attributes, 0..) |attribute, index| {
                    if (attribute != .close) continue;
                    if (has_closing) {
                        const line = self.sourceLine(node.names[index]);
                        self.diagnostic.line = line;
                        self.diagnostic.message = try std.fmt.allocPrint(self.output, ":{d}: multiple to-be-closed variables in local list", .{line});
                        return error.InvalidCloseDeclaration;
                    }
                    has_closing = true;
                }
                for (node.vals) |v| try self.expression(v);
                for (node.names, 0..) |name, i|
                    try self.bind(name, i < node.attributes.len and node.attributes[i] != .none);
            },
            .global_decl => |node| {
                var invalid_close = node.default_attribute == .close;
                for (node.attributes) |attribute| invalid_close = invalid_close or attribute == .close;
                if (invalid_close) {
                    self.diagnostic.message = try self.output.dupe(u8, "global variables cannot be to-be-closed");
                    return error.InvalidGlobalAttribute;
                }
                for (node.vals) |v| try self.expression(v);
                if (node.vals.len != 0) for (node.names) |name| {
                    try self.checkEnvironment(name);
                };
                self.global_mode = true;
                if (node.is_wildcard) try self.bindGlobal("*", node.default_attribute != .none);
                for (node.names, 0..) |name, i|
                    try self.bindGlobal(name, node.default_attribute != .none or (i < node.attributes.len and node.attributes[i] != .none));
            },
            .local_func_def => |node| {
                try self.bind(node.name, false);
                try self.function(node.params, node.vararg_name, node.body, false);
            },
            .func_def => |node| {
                if (node.explicit_global) {
                    self.global_mode = true;
                    try self.bindGlobal(node.name, false);
                    try self.checkEnvironment(node.name);
                } else if (node.name_fields.len == 0 and node.method_name == null)
                    try self.write(node.name)
                else
                    try self.read(node.name);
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
                const saved_mode = self.global_mode;
                defer self.global_mode = saved_mode;
                const saved = self.bindings.items.len;
                defer self.bindings.shrinkRetainingCapacity(saved);
                try self.block(node.body);
                try self.expression(node.cond);
            },
            .for_stmt => |node| {
                const saved_mode = self.global_mode;
                defer self.global_mode = saved_mode;
                try self.expression(node.start);
                try self.expression(node.end);
                if (node.step) |e| try self.expression(e);
                const saved = self.bindings.items.len;
                defer self.bindings.shrinkRetainingCapacity(saved);
                try self.bind(node.var_name, true);
                try self.block(node.body);
            },
            .foreach_stmt => |node| {
                const saved_mode = self.global_mode;
                defer self.global_mode = saved_mode;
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
            .var_name => |name| try self.read(name),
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

test "readonly diagnostics report the source line for direct and captured writes" {
    const source = "local x <const> = 0\n" ++
        "local function f()\n" ++
        "  local function g()\n" ++
        "    local y = 1\n" ++
        "    y = 2\n" ++
        "    x = 3\n" ++
        "  end\n" ++
        "end";
    var diagnostic: Diagnostic = .{};
    var p = parser.Parser.init(source);
    defer p.deinit();
    const chunk = try p.parseCompleteChunk();
    try std.testing.expectError(error.ConstAssignment, validate(
        p.arena.allocator(),
        std.testing.allocator,
        source,
        chunk.stats,
        &diagnostic,
    ));
    defer std.testing.allocator.free(diagnostic.message.?);
    try std.testing.expectEqual(@as(u32, 6), diagnostic.line);
    try std.testing.expectEqualStrings(":6: attempt to assign to const variable 'x'", diagnostic.message.?);
}

test "readonly diagnostics map close binding writes to their source line" {
    const source = "local resource <close> = value\nresource = nil";
    var diagnostic: Diagnostic = .{};
    var p = parser.Parser.init(source);
    defer p.deinit();
    const chunk = try p.parseCompleteChunk();
    try std.testing.expectError(error.ConstAssignment, validate(
        p.arena.allocator(),
        std.testing.allocator,
        source,
        chunk.stats,
        &diagnostic,
    ));
    defer std.testing.allocator.free(diagnostic.message.?);
    try std.testing.expectEqual(@as(u32, 2), diagnostic.line);
    try std.testing.expectEqualStrings(":2: attempt to assign to const variable 'resource'", diagnostic.message.?);
}

test "readonly diagnostics count CR, LF, CRLF, and LFCR source lines" {
    const separators = [_][]const u8{ "\r", "\n", "\r\n", "\n\r" };
    for (separators) |newline| {
        const source = try std.fmt.allocPrint(
            std.testing.allocator,
            "local x <const> = 0{s}local function f(){s}x = 1 end",
            .{ newline, newline },
        );
        defer std.testing.allocator.free(source);
        var diagnostic: Diagnostic = .{};
        var p = parser.Parser.init(source);
        defer p.deinit();
        const chunk = try p.parseCompleteChunk();
        try std.testing.expectError(error.ConstAssignment, validate(
            p.arena.allocator(),
            std.testing.allocator,
            source,
            chunk.stats,
            &diagnostic,
        ));
        defer std.testing.allocator.free(diagnostic.message.?);
        try std.testing.expectEqual(@as(u32, 3), diagnostic.line);
    }
}
