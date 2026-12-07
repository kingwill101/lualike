//! In-place median-of-three quicksort with bounded partition recursion.
const std = @import("std");
const numbers = @import("../../shared/base_operations.zig");

pub fn Library(comptime Core: type) type {
    return struct {
        const Value = Core.Constant;
        const Context = Core.NativeContext;

        fn fail(ctx: *Context, message: []const u8) anyerror {
            try ctx.environment.setError(.{ .string = message });
            return error.LuaError;
        }
        fn integer(value: Value) !i64 {
            return switch (value) {
                .integer => |n| n,
                .number => |n| numbers.integerFromFloat(n),
                .string => |s| numbers.integerFromString(s),
                else => error.ExpectedNumber,
            };
        }
        pub fn create(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0) return fail(ctx, "number expected");
            const array = try integer(args[0]);
            const hash = if (args.len > 1 and args[1] != .nil) try integer(args[1]) else 0;
            if (array < 0 or hash < 0 or array > std.math.maxInt(c_int) or hash > std.math.maxInt(c_int))
                return fail(ctx, "size out of range");
            const count = @as(u64, @intCast(array)) + @as(u64, @intCast(hash));
            if (count > std.math.maxInt(usize)) return fail(ctx, "table overflow");
            const table = try ctx.environment.newTable();
            table.reserve(@intCast(count)) catch |err| {
                if (err == error.TableMemoryLimit) return fail(ctx, "table overflow");
                return err;
            };
            try ctx.output.append(ctx.environment.heap(), .{ .table = table });
            return ctx.output.items;
        }

        const Sorter = struct {
            ctx: *Context,
            table: Value,
            comparator: Value,

            fn get(self: *Sorter, position: i64) !Value {
                return self.ctx.getIndex(self.table, .{ .integer = position });
            }
            fn set(self: *Sorter, position: i64, value: Value) !void {
                try self.ctx.setIndex(self.table, .{ .integer = position }, value);
            }
            fn less(self: *Sorter, left: Value, right: Value) !bool {
                try self.ctx.charge(1);
                return if (self.comparator == .nil)
                    try self.ctx.lessThan(left, right)
                else
                    Core.truthy(try self.ctx.callOne(self.comparator, &.{ left, right }));
            }
            fn held(self: *Sorter, position: i64, roots: Core.NativeRoots, slot: usize) !Value {
                const value = try self.get(position);
                roots.set(slot, value);
                return value;
            }
            fn range(self: *Sorter, first: i64, last: i64) anyerror!void {
                var low = first;
                var high = last;
                const roots = try self.ctx.root(&.{ .nil, .nil, .nil });
                defer roots.deinit();
                while (low < high) {
                    try self.ctx.charge(1);
                    // Preserve the values actually compared. Getters and
                    // comparators can mutate the table or return fresh objects.
                    const bottom = try self.held(low, roots, 1);
                    const top = try self.held(high, roots, 2);
                    if (try self.less(top, bottom)) {
                        try self.set(low, top);
                        try self.set(high, bottom);
                    }
                    if (high - low == 1) return;
                    const middle = low + @divTrunc(high - low, 2);
                    const mid = try self.held(middle, roots, 1);
                    const lower = try self.held(low, roots, 2);
                    if (try self.less(mid, lower)) {
                        try self.set(middle, lower);
                        try self.set(low, mid);
                    } else {
                        const upper = try self.held(high, roots, 2);
                        if (try self.less(upper, mid)) {
                            try self.set(middle, upper);
                            try self.set(high, mid);
                        }
                    }
                    if (high - low == 2) return;
                    const pivot = try self.held(middle, roots, 0);
                    const before_top = try self.held(high - 1, roots, 1);
                    try self.set(middle, before_top);
                    try self.set(high - 1, pivot);
                    var i = low;
                    var j = high - 1;
                    while (true) {
                        var left: Value = .nil;
                        var right: Value = .nil;
                        while (true) {
                            i += 1;
                            left = try self.held(i, roots, 1);
                            if (!try self.less(left, pivot)) break;
                            if (i >= high - 1) return fail(self.ctx, "invalid order function for sorting");
                        }
                        while (true) {
                            j -= 1;
                            right = try self.held(j, roots, 2);
                            if (!try self.less(pivot, right)) break;
                            if (j < i) return fail(self.ctx, "invalid order function for sorting");
                        }
                        if (j < i) {
                            try self.set(high - 1, left);
                            try self.set(i, pivot);
                            break;
                        }
                        try self.set(i, right);
                        try self.set(j, left);
                    }
                    // Recurse only into the smaller side: host depth is O(log n).
                    if (i - low < high - i) {
                        try self.range(low, i - 1);
                        low = i + 1;
                    } else {
                        try self.range(i + 1, high);
                        high = i - 1;
                    }
                    roots.set(0, .nil);
                    roots.set(1, .nil);
                    roots.set(2, .nil);
                }
            }
        };

        pub fn sort(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0 or args[0] != .table) return ctx.argumentTypeError("table.sort", args, 0, "table");
            const count = integer(try ctx.length(args[0])) catch return fail(ctx, "object length is not an integer");
            if (count <= 1) return &.{};
            if (count >= std.math.maxInt(c_int)) return fail(ctx, "array too big");
            const comparator: Value = if (args.len > 1) args[1] else .nil;
            if (comparator != .nil and comparator != .function and comparator != .native)
                return ctx.argumentTypeError("table.sort", args, 1, "function");
            var sorter: Sorter = .{ .ctx = ctx, .table = args[0], .comparator = comparator };
            try sorter.range(1, count);
            return &.{};
        }
    };
}
