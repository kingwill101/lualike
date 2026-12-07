//! Function-local lexical goto resolution, independent of register allocation.
const std = @import("std");
const parser = @import("parser.zig");
pub const Diagnostic = @import("readonly.zig").Diagnostic;
pub const Target = struct { label: *const parser.Stat, active_locals: usize };
pub const Plan = std.AutoHashMap(*const parser.Stat, Target);
const Mark = struct {
    stat: *const parser.Stat,
    name: []const u8,
    scope: usize,
    bindings: []const usize,
    locals: usize,
};

pub fn analyze(scratch: std.mem.Allocator, output: std.mem.Allocator, source: []const u8, statements: []const *parser.Stat, diagnostic: *Diagnostic) !Plan {
    var resolver: Resolver = .{ .scratch = scratch, .output = output, .source = source, .diagnostic = diagnostic };
    defer resolver.deinit();
    try resolver.block(statements, null, false, &.{});
    var plan = Plan.init(output);
    errdefer plan.deinit();
    for (resolver.jumps.items) |jump| {
        const target = resolver.find(jump) orelse
            return resolver.fail(jump.name, "no visible label '{s}' for <goto> at line {d}", .{ jump.name, resolver.lineOf(jump.name) });
        for (target.bindings) |binding| {
            if (std.mem.indexOfScalar(usize, jump.bindings, binding) == null)
                return resolver.fail(jump.name, "jump into the scope of '{s}'", .{resolver.names.items[binding]});
        }
        try plan.put(jump.stat, .{ .label = target.stat, .active_locals = target.locals });
    }
    return plan;
}

const Resolver = struct {
    scratch: std.mem.Allocator,
    output: std.mem.Allocator,
    source: []const u8,
    diagnostic: *Diagnostic,
    parents: std.ArrayList(?usize) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    active: std.ArrayList(usize) = .empty,
    local_count: usize = 0,
    labels: std.ArrayList(Mark) = .empty,
    jumps: std.ArrayList(Mark) = .empty,

    fn deinit(self: *Resolver) void {
        for (self.labels.items) |item| self.scratch.free(item.bindings);
        for (self.jumps.items) |item| self.scratch.free(item.bindings);
        self.labels.deinit(self.scratch);
        self.jumps.deinit(self.scratch);
        self.active.deinit(self.scratch);
        self.names.deinit(self.scratch);
        self.parents.deinit(self.scratch);
    }
    fn bind(self: *Resolver, name: []const u8, local_binding: bool) !void {
        const id = self.names.items.len;
        try self.names.append(self.scratch, name);
        try self.active.append(self.scratch, id);
        if (local_binding) self.local_count += 1;
    }
    fn mark(self: *Resolver, stat: *const parser.Stat, name: []const u8, scope: usize, count: usize, locals: usize) !Mark {
        return .{ .stat = stat, .name = name, .scope = scope, .bindings = try self.scratch.dupe(usize, self.active.items[0..count]), .locals = locals };
    }
    fn block(self: *Resolver, statements: []const *parser.Stat, parent: ?usize, repeat_body: bool, loop_names: []const []const u8) anyerror!void {
        const saved = self.active.items.len;
        const saved_locals = self.local_count;
        defer {
            self.active.shrinkRetainingCapacity(saved);
            self.local_count = saved_locals;
        }
        const scope = self.parents.items.len;
        try self.parents.append(self.scratch, parent);
        for (loop_names) |name| try self.bind(name, true);
        const entry = self.active.items.len;
        const entry_locals = self.local_count;
        var trailing_labels = statements.len;
        while (trailing_labels > 0 and statements[trailing_labels - 1].* == .label_stmt)
            trailing_labels -= 1;
        for (statements, 0..) |statement, index| switch (statement.*) {
            .goto_stmt => |name| {
                const item = try self.mark(statement, name, scope, self.active.items.len, self.local_count);
                errdefer self.scratch.free(item.bindings);
                try self.jumps.append(self.scratch, item);
            },
            .label_stmt => |name| {
                for (self.labels.items) |old| {
                    if (std.mem.eql(u8, old.name, name) and self.visible(scope, old.scope))
                        return self.fail(name, "label '{s}' already defined on line {d}", .{ name, self.lineOf(old.name) });
                }
                const at_end = index >= trailing_labels and !repeat_body;
                const item = try self.mark(statement, name, scope, if (at_end) entry else self.active.items.len, if (at_end) entry_locals else self.local_count);
                errdefer self.scratch.free(item.bindings);
                try self.labels.append(self.scratch, item);
            },
            .local_assign => |node| for (node.names) |name| {
                try self.bind(name, true);
            },
            .local_func_def => |node| try self.bind(node.name, true),
            .global_decl => |node| {
                if (node.is_wildcard) try self.bind("*", false);
                for (node.names) |name| try self.bind(name, false);
            },
            .func_def => |node| {
                if (node.explicit_global) try self.bind(node.name, false);
            },
            .block => |body| try self.block(body, scope, false, &.{}),
            .if_stmt => |node| {
                try self.block(node.then_block, scope, false, &.{});
                if (node.else_block) |body| try self.block(body, scope, false, &.{});
            },
            .while_stmt => |node| try self.block(node.body, scope, false, &.{}),
            .repeat_stmt => |node| try self.block(node.body, scope, true, &.{}),
            .for_stmt => |node| try self.block(node.body, scope, false, &.{node.var_name}),
            .foreach_stmt => |node| {
                const names = try self.scratch.alloc([]const u8, node.iter_vars.len + 3);
                defer self.scratch.free(names);
                @memset(names[0..3], "(for state)");
                @memcpy(names[3..], node.iter_vars);
                try self.block(node.body, scope, false, names);
            },
            else => {},
        };
    }
    fn visible(self: *Resolver, from: usize, target: usize) bool {
        var scope: ?usize = from;
        while (scope) |id| {
            if (id == target) return true;
            scope = self.parents.items[id];
        }
        return false;
    }
    fn find(self: *Resolver, jump: Mark) ?Mark {
        var scope: ?usize = jump.scope;
        while (scope) |id| {
            for (self.labels.items) |label|
                if (label.scope == id and std.mem.eql(u8, label.name, jump.name)) return label;
            scope = self.parents.items[id];
        }
        return null;
    }
    fn lineOf(self: *Resolver, location: []const u8) u32 {
        const offset = @intFromPtr(location.ptr) - @intFromPtr(self.source.ptr);
        var line: u32 = 1;
        var i: usize = 0;
        while (i < offset) : (i += 1) {
            const c = self.source[i];
            if (c == '\n' or c == '\r') {
                line += 1;
                if (i + 1 < offset and self.source[i + 1] != c and
                    (self.source[i + 1] == '\n' or self.source[i + 1] == '\r')) i += 1;
            }
        }
        return line;
    }

    fn fail(self: *Resolver, location: []const u8, comptime message: []const u8, args: anytype) anyerror {
        const line = self.lineOf(location);
        self.diagnostic.line = line;
        self.diagnostic.message = try std.fmt.allocPrint(self.output, ":{d}: " ++ message, .{line} ++ args);
        return error.GotoResolution;
    }
};

test "goto resolver distinguishes declaration identity and end labels" {
    const cases = .{
        .{ "goto done; local x=1; ::done::", true },
        .{ "goto done; local x=1; ::done:: return x", false },
        .{ "do local b,c; goto done end; local x; ::done:: return x", false },
        .{ "goto done; global *; ::done:: return x", false },
        .{ "goto done; do ::done:: end", false },
        .{ "::x:: do ::x:: end", false },
        .{ "do ::x:: end; do ::x:: end", true },
        .{ "repeat goto done; local x; ::done:: until x", false },
    };
    inline for (cases) |case| {
        var p = parser.Parser.init(case[0]);
        defer p.deinit();
        const chunk = try p.parseCompleteChunk();
        var diagnostic: Diagnostic = .{};
        defer if (diagnostic.message) |message| std.testing.allocator.free(message);
        if (case[1]) {
            var plan = try analyze(std.testing.allocator, std.testing.allocator, case[0], chunk.stats, &diagnostic);
            plan.deinit();
        } else try std.testing.expectError(error.GotoResolution, analyze(std.testing.allocator, std.testing.allocator, case[0], chunk.stats, &diagnostic));
    }
}

test "goto diagnostics identify the originating jump and earlier label" {
    inline for (.{
        .{ "::L::\r\nx=2\n::L::", "label 'L' already defined on line 1" },
        .{ "x=1\r\ngoto L\ndo ::L:: end", "no visible label 'L' for <goto> at line 2" },
    }) |case| {
        var p = parser.Parser.init(case[0]);
        defer p.deinit();
        const chunk = try p.parseCompleteChunk();
        var diagnostic: Diagnostic = .{};
        defer if (diagnostic.message) |message| std.testing.allocator.free(message);
        try std.testing.expectError(error.GotoResolution, analyze(std.testing.allocator, std.testing.allocator, case[0], chunk.stats, &diagnostic));
        try std.testing.expect(std.mem.endsWith(u8, diagnostic.message.?, case[1]));
    }
}
