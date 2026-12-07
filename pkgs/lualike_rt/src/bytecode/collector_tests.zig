//! Collection invariants, included by both native and standalone VM tests.
const std = @import("std");
const vm = @import("vm.zig");

test "environment collection removes unreachable table cycles" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const table = try env.newTable();
    try table.set(.{ .integer = 1 }, .{ .table = table });
    try env.collect(&.{}, &.{});
    try std.testing.expectEqual(@as(usize, 0), env.tables.items.len);
    try std.testing.expectEqual(@as(usize, 16 * 1024 * 1024), env.table_budget);
}

test "environment collection preserves roots and clears weak key-value entries" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const rooted = try env.newTable();
    try rooted.set(.{ .integer = 1 }, .{ .table = rooted });
    const weak = try env.newTable();
    const mt = try env.newTable();
    try mt.set(.{ .string = "__mode" }, .{ .string = "kv" });
    weak.metatable = mt;
    const target = try env.newTable();
    try weak.set(.{ .table = target }, .{ .table = target });
    const budget_before_collect = env.table_budget;
    const roots = [_]vm.Constant{ .{ .table = weak }, .{ .table = rooted } };
    try env.collect(&roots, &.{});
    try std.testing.expectEqual(@as(usize, 3), env.tables.items.len);
    try std.testing.expectEqual(vm.Constant.nil, weak.get(.{ .table = target }));
    try std.testing.expect(env.table_budget > budget_before_collect);
}

test "strong reference retains a weak-table target" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const weak = try env.newTable();
    const mt = try env.newTable();
    try mt.set(.{ .string = "__mode" }, .{ .string = "kv" });
    weak.metatable = mt;
    const target = try env.newTable();
    try weak.set(.{ .table = target }, .{ .table = target });
    const strong = try env.newTable();
    try strong.set(.{ .integer = 1 }, .{ .table = target });
    const roots = [_]vm.Constant{ .{ .table = weak }, .{ .table = strong } };
    try env.collect(&roots, &.{});
    try std.testing.expectEqual(@as(usize, 4), env.tables.items.len);
    try std.testing.expectEqual(vm.Constant{ .table = target }, weak.get(.{ .table = target }));
}

test "ephemeron values survive only while their keys are reachable" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const weak = try env.newTable();
    const mt = try env.newTable();
    try mt.set(.{ .string = "__mode" }, .{ .string = "k" });
    weak.metatable = mt;
    const key = try env.newTable();
    const value = try env.newTable();
    try weak.set(.{ .table = key }, .{ .table = value });
    const roots = [_]vm.Constant{ .{ .table = weak }, .{ .table = key } };
    try env.collect(&roots, &.{});
    try std.testing.expectEqual(@as(usize, 4), env.tables.items.len);
    try std.testing.expectEqual(vm.Constant{ .table = value }, weak.get(.{ .table = key }));
}

test "reachable closure retains its closed capture" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const target = try env.newTable();
    var proto: vm.Prototype = .{
        .code = &.{},
        .constants = &.{},
        .max_stack = 0,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 1,
        .child_count = 0,
    };
    const closure = try env.newFunction(&proto);
    const cell = try env.newCell();
    cell.closed = .{ .table = target };
    closure.upvalues[0] = cell;
    const sibling = try env.newFunction(&proto);
    const other_cell = try env.newCell();
    other_cell.closed = .{ .table = try env.newTable() };
    sibling.upvalues[0] = other_cell;

    const first: vm.Constant = .{ .function = closure };
    const second: vm.Constant = .{ .function = sibling };
    try env.collect(&.{ first, first, second, second, first }, &.{});
    try std.testing.expectEqual(@as(usize, 2), env.tables.items.len);
    try std.testing.expectEqual(@as(usize, 2), env.functions.items.len);
    try std.testing.expectEqual(@as(usize, 2), env.cells.items.len);

    // The next collection must trace the surviving closure again.
    try env.collect(&.{ first, first }, &.{});
    try std.testing.expectEqual(@as(usize, 1), env.functions.items.len);
    try std.testing.expectEqual(target, env.tables.items[0]);
    try std.testing.expectEqual(cell, env.cells.items[0]);
}

test "weak values are not retained by primitive keys" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const weak = try env.newTable();
    const mt = try env.newTable();
    try mt.set(.{ .string = "__mode" }, .{ .string = "kv" });
    weak.metatable = mt;
    try weak.set(.{ .integer = 1 }, .{ .table = try env.newTable() });
    try env.collect(&.{.{ .table = weak }}, &.{});
    try std.testing.expect(weak.get(.{ .integer = 1 }) == .nil);
    try std.testing.expectEqual(@as(usize, 2), env.tables.items.len);
    try std.testing.expect((try weak.next(.{ .integer = 1 })) == null);
}

test "ephemeron chains converge and do not retain unreachable key cycles" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const mt = try env.newTable();
    try mt.set(.{ .string = "__mode" }, .{ .string = "k" });
    var weak: [3]*vm.Table = undefined;
    var keys: [3]*vm.Table = undefined;
    for (&weak, &keys) |*table, *key| {
        table.* = try env.newTable();
        table.*.metatable = mt;
        key.* = try env.newTable();
    }
    const value = try env.newTable();
    try weak[0].set(.{ .table = keys[0] }, .{ .table = keys[1] });
    try weak[1].set(.{ .table = keys[1] }, .{ .table = keys[2] });
    try weak[2].set(.{ .table = keys[2] }, .{ .table = value });
    try value.set(.{ .integer = 1 }, .{ .table = keys[0] });
    const roots = [_]vm.Constant{ .{ .table = weak[2] }, .{ .table = weak[1] }, .{ .table = weak[0] }, .{ .table = keys[0] } };
    try env.collect(&roots, &.{});
    try std.testing.expectEqual(@as(usize, 8), env.tables.items.len);
    try std.testing.expect(weak[2].get(.{ .table = keys[2] }).table == value);
    try env.collect(roots[0..3], &.{});
    try std.testing.expectEqual(@as(usize, 4), env.tables.items.len);
    for (weak) |table| try std.testing.expectEqual(@as(u32, 0), table.entries.count());
}

test "collection allocation failures leave ownership and weak entries intact" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var env: vm.Environment = .{ .allocator = allocator };
            defer env.deinit();
            const weak = try env.newTable();
            const mt = try env.newTable();
            try mt.set(.{ .string = "__mode" }, .{ .string = "v" });
            weak.metatable = mt;
            const target = try env.newTable();
            try weak.set(.{ .string = "target" }, .{ .table = target });
            const count = env.tables.items.len;
            const budget = env.table_budget;
            env.collect(&.{.{ .table = weak }}, &.{}) catch |err| {
                try std.testing.expectEqual(count, env.tables.items.len);
                try std.testing.expectEqual(budget, env.table_budget);
                try std.testing.expect(weak.get(.{ .string = "target" }).table == target);
                return err;
            };
            try std.testing.expect(weak.get(.{ .string = "target" }) == .nil);
            try std.testing.expectEqual(@as(usize, 2), env.tables.items.len);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "external roots preserve a deep graph without recursive tracing" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const root = try env.newTable();
    var current = root;
    for (0..4000) |_| {
        const next = try env.newTable();
        try current.set(.{ .integer = 1 }, .{ .table = next });
        current = next;
    }
    try current.set(.{ .integer = 1 }, .{ .table = root });
    env.external_roots = &.{.{ .table = root }};
    try env.collect(&.{}, &.{});
    try std.testing.expectEqual(@as(usize, 4001), env.tables.items.len);
    env.external_roots = &.{};
    try env.collect(&.{}, &.{});
    try std.testing.expectEqual(@as(usize, 0), env.tables.items.len);
    try std.testing.expectEqual(@as(usize, 16 * 1024 * 1024), env.table_budget);
}

test "open cells and prototype constants are traced independently of frames" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const target = try env.newTable();
    var constants = [_]vm.Constant{.{ .table = target }};
    var proto: vm.Prototype = .{
        .code = &.{},
        .constants = &constants,
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    const function = try env.newFunction(&proto);
    try env.collect(&.{.{ .function = function }}, &.{});
    try std.testing.expectEqual(@as(usize, 1), env.tables.items.len);
    const Frame = @import("frame.zig").Frame(vm.Constant, vm.Closure, vm.Upvalue);
    var frame: Frame = .{ .function = function };
    defer frame.deinit(std.testing.allocator);
    try frame.registers.append(std.testing.allocator, .{ .table = target });
    const cell = try env.newCell();
    cell.frame = &frame;
    // Only the cell is a root in this collection.
    try env.collect(&.{}, &.{cell});
    try std.testing.expectEqual(@as(usize, 1), env.tables.items.len);
    try std.testing.expectEqual(@as(usize, 1), env.cells.items.len);
    try cell.close(&env);
}

test "new insertion reclaims removed-key budget only after it succeeds" {
    const total = 2 * @sizeOf(vm.Constant) + "key".len + "value".len;
    var budget: usize = total;
    var table: vm.Table = .{ .allocator = std.testing.allocator, .budget = &budget };
    {
        defer table.deinit();
        try table.set(.{ .string = "key" }, .{ .string = "value" });
        try std.testing.expectEqual(@as(usize, 0), budget);
        try table.set(.{ .string = "key" }, .nil);
        try std.testing.expectError(error.TableMemoryLimit, table.set(.{ .string = "new" }, .{ .string = "too much data" }));
        try std.testing.expect((try table.next(.{ .string = "key" })) == null);
        try table.set(.{ .string = "new" }, .{ .string = "value" });
        try std.testing.expectEqual(@as(usize, 0), budget);
        try std.testing.expectError(error.InvalidNextKey, table.next(.{ .string = "key" }));
    }
    try std.testing.expectEqual(@as(usize, total), budget);
}

test "environment tables and captures retain shared string identity" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const table = try env.newTable();
    const short_a = try env.createString("same");
    const short_b = try env.createString("same");
    try std.testing.expectEqual(@intFromPtr(short_a.string.ptr), @intFromPtr(short_b.string.ptr));
    const first = try env.createString("01234567890123456789012345678901234567890");
    const first_ptr = @intFromPtr(first.string.ptr);
    const table_budget = env.table_budget;
    try table.set(.{ .string = "key" }, first);
    try std.testing.expectEqual(first_ptr, @intFromPtr(table.get(.{ .string = "key" }).string.ptr));
    try std.testing.expectEqual(table_budget - 2 * @sizeOf(vm.Constant), env.table_budget);

    const captured = try env.ownCapture(table.get(.{ .string = "key" }));
    try std.testing.expectEqual(first_ptr, @intFromPtr(captured.string.ptr));
    env.freeCapture(captured);
    try env.set("global", first);
    const global = try env.get(std.testing.allocator, "global", &env.table_budget);
    try std.testing.expectEqual(first_ptr, @intFromPtr(global.string.ptr));

    const second = try env.createString("fedcba98765432109876543210987654321098765");
    try table.set(.{ .string = "key" }, second);
    try std.testing.expectEqualStrings("01234567890123456789012345678901234567890", first.string);
    try std.testing.expect(first_ptr != @intFromPtr(table.get(.{ .string = "key" }).string.ptr));
}

test "environment string budget charges shared owned strings once" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const value = try env.createString("short");
    try env.set("one", value);
    const charged = env.string_store.?.bytes_used;
    const after_first = env.table_budget;
    try env.set("one", value);
    try std.testing.expectEqual(charged, env.string_store.?.bytes_used);
    try std.testing.expectEqual(after_first, env.table_budget);
}

test "sparse exponential keys have a cardinality-bounded sequence border" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const table = try env.newTable();
    for (0..63) |bit| try table.set(.{ .integer = @as(i64, 1) << @intCast(bit) }, .{ .boolean = true });
    const border = table.length();
    try std.testing.expect(border <= table.entries.count());
    try std.testing.expect(table.get(.{ .integer = border }) != .nil);
    try std.testing.expect(table.get(.{ .integer = border + 1 }) == .nil);
}

test "sequence length handles dense prefixes, holes, and extreme integer keys" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const table = try env.newTable();
    try std.testing.expectEqual(@as(i64, 0), table.length());

    for (1..129) |index| try table.set(.{ .integer = @intCast(index) }, .{ .boolean = true });
    try std.testing.expectEqual(@as(i64, 128), table.length());

    try table.set(.{ .integer = 64 }, .nil);
    const hole_border = table.length();
    try std.testing.expect(hole_border == 63 or hole_border == 128);
    if (hole_border == 63) {
        try std.testing.expect(table.get(.{ .integer = 63 }) != .nil);
        try std.testing.expect(table.get(.{ .integer = 64 }) == .nil);
    } else {
        try std.testing.expect(table.get(.{ .integer = 128 }) != .nil);
        try std.testing.expect(table.get(.{ .integer = 129 }) == .nil);
    }

    try table.set(.{ .integer = std.math.maxInt(i64) }, .{ .boolean = true });
    const extreme_border = table.length();
    try std.testing.expect(extreme_border == 63 or extreme_border == 128);
    try std.testing.expect(table.get(.{ .integer = extreme_border }) != .nil);
    try std.testing.expect(table.get(.{ .integer = extreme_border + 1 }) == .nil);
}

test "preallocated backing is real storage with refundable entry credits" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const original_budget = env.table_budget;
    const table = try env.newTable();
    const before = env.tracked.bytes;
    try table.reserve(10000);
    try std.testing.expect(env.tracked.bytes > before + 10000 * 4);
    try std.testing.expectEqual(@as(u32, 0), table.entries.count());
    try std.testing.expectEqual(@as(i64, 0), table.length());
    const reserved_budget = env.table_budget;
    for (1..41) |i| try table.set(.{ .integer = @intCast(i) }, .{ .integer = @intCast(i) });
    try std.testing.expectEqual(reserved_budget, env.table_budget);
    try std.testing.expectEqual(@as(usize, 9960), table.reserved_slots);
    try std.testing.expectEqual(@as(i64, 40), table.length());
    try env.collect(&.{}, &.{});
    try std.testing.expectEqual(original_budget, env.table_budget);
}

test "preallocation failure leaves entries and budgets intact" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var env: vm.Environment = .{ .allocator = allocator };
            defer env.deinit();
            const table = try env.newTable();
            const budget = env.table_budget;
            table.reserve(100) catch |err| {
                try std.testing.expectEqual(budget, env.table_budget);
                try std.testing.expectEqual(@as(usize, 0), table.reserved_slots);
                try std.testing.expectEqual(@as(u32, 0), table.entries.count());
                return err;
            };
            try std.testing.expectEqual(@as(usize, 100), table.reserved_slots);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}
