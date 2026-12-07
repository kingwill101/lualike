//! Mark-and-sweep support for the native bytecode heap.
//!
//! `Collector` is generic over the VM's value, function, cell, and table
//! representations so that the tracing algorithm stays independent of the
//! concrete value layout. The environment supplies the roots and invokes the
//! collector at safe points; this module does not decide when a collection is
//! appropriate.
//!
//! Values and cells are borrowed while tracing. The collector must finish
//! tracing before any caller mutates or frees the corresponding heap object.
//! Weak tables are handled after strong reachability has been established.
//! Failure from temporary marking structures is propagated rather than
//! publishing a partially completed collection.
const std = @import("std");

/// Produces the iterative tracer for one VM object representation.
///
/// The collector records marked values/cells in allocator-backed worklists so
/// tracing does not recurse through arbitrarily deep Lua graphs. The caller
/// owns the root set and must keep objects stable until `trace` returns.
pub fn Collector(comptime Value: type, comptime Function: type, comptime Cell: type, comptime Table: type) type {
    return struct {
        const Self = @This();
        const PrototypePtr = @FieldType(Function, "prototype");
        const Userdata = @typeInfo(@FieldType(Value, "userdata")).pointer.child;
        const Thread = @typeInfo(@FieldType(Value, "thread")).pointer.child;
        const Task = union(enum) { value: Value, cell: *Cell, prototype: PrototypePtr };
        allocator: std.mem.Allocator,
        functions: std.AutoHashMap(*Function, void),
        // Adjacent recursive frames often hold the same closure in both the
        // function slot and a register. Marks are monotonic within this trace.
        last_function: ?*Function = null,
        cells: std.AutoHashMap(*Cell, void),
        tables: std.AutoHashMap(*Table, void),
        userdatas: std.AutoHashMap(*Userdata, void),
        threads: std.AutoHashMap(*Thread, void),
        prototypes: std.AutoHashMap(PrototypePtr, void),
        pending: std.ArrayList(Task) = .empty,
        ephemerons: std.ArrayList(*Table) = .empty,
        cursor: usize = 0,
        trace_strings: bool = false,
        live_strings: std.AutoHashMap(usize, void),

        /// Creates empty marking worklists using `allocator`.
        pub fn init(allocator: std.mem.Allocator) Self {
            return .{
                .allocator = allocator,
                .live_strings = std.AutoHashMap(usize, void).init(allocator),
                .functions = std.AutoHashMap(*Function, void).init(allocator),
                .cells = std.AutoHashMap(*Cell, void).init(allocator),
                .tables = std.AutoHashMap(*Table, void).init(allocator),
                .userdatas = std.AutoHashMap(*Userdata, void).init(allocator),
                .threads = std.AutoHashMap(*Thread, void).init(allocator),
                .prototypes = std.AutoHashMap(PrototypePtr, void).init(allocator),
            };
        }
        /// Releases tracing worklists; it does not free traced VM objects.
        pub fn deinit(self: *Self) void {
            self.pending.deinit(self.allocator);
            self.ephemerons.deinit(self.allocator);
            self.functions.deinit();
            self.cells.deinit();
            self.live_strings.deinit();
            self.tables.deinit();
            self.userdatas.deinit();
            self.threads.deinit();
            self.prototypes.deinit();
        }
        /// Marks a value and queues any heap object it references.
        pub inline fn value(self: *Self, item: Value) !void {
            switch (item) {
                .function => |ptr| if (self.last_function == ptr) return,
                .string => if (!self.trace_strings) return,
                .table, .userdata, .thread => {},
                else => return,
            }
            try self.markValue(item);
            if (item == .function) self.last_function = item.function;
        }

        fn markValue(self: *Self, item: Value) !void {
            const known = switch (item) {
                .string => |bytes| {
                    try self.live_strings.put(@intFromPtr(bytes.ptr), {});
                    return;
                },
                .table => |ptr| (try self.tables.getOrPut(ptr)).found_existing,
                .function => |ptr| (try self.functions.getOrPut(ptr)).found_existing,
                .userdata => |ptr| (try self.userdatas.getOrPut(ptr)).found_existing,
                .thread => |ptr| (try self.threads.getOrPut(ptr)).found_existing,
                else => unreachable,
            };
            if (!known) try self.pending.append(self.allocator, .{ .value = item });
        }
        /// Marks a captured-local cell and queues it if newly reachable.
        pub fn cell(self: *Self, item: *Cell) !void {
            if (!(try self.cells.getOrPut(item)).found_existing)
                try self.pending.append(self.allocator, .{ .cell = item });
        }
        fn prototype(self: *Self, item: PrototypePtr) !void {
            if (!(try self.prototypes.getOrPut(item)).found_existing)
                try self.pending.append(self.allocator, .{ .prototype = item });
        }
        /// Reports whether a heap value was reached in the current trace.
        pub fn isMarked(self: *Self, item: Value) bool {
            return switch (item) {
                .table => |ptr| self.tables.contains(ptr),
                .function => |ptr| self.functions.contains(ptr),
                .userdata => |ptr| self.userdatas.contains(ptr),
                .thread => |ptr| self.threads.contains(ptr),
                else => true,
            };
        }
        /// Reads weak-key/weak-value mode from a table metatable.
        pub fn weakMode(table: *Table) struct { keys: bool = false, values: bool = false } {
            const mt = table.metatable orelse return .{};
            const mode = mt.get(.{ .string = "__mode" });
            if (mode != .string) return .{};
            return .{
                .keys = std.mem.indexOfScalar(u8, mode.string, 'k') != null,
                .values = std.mem.indexOfScalar(u8, mode.string, 'v') != null,
            };
        }
        fn drain(self: *Self) !void {
            while (self.cursor < self.pending.items.len) : (self.cursor += 1) {
                // Queue growth can relocate storage; keep a value, not a pointer.
                const task = self.pending.items[self.cursor];
                switch (task) {
                    .value => |item| switch (item) {
                        .table => |table| {
                            if (table.metatable) |mt| try self.value(.{ .table = mt });
                            const mode = weakMode(table);
                            if (mode.keys and !mode.values) try self.ephemerons.append(self.allocator, table);
                            var it = table.entries.iterator();
                            while (it.next()) |entry| {
                                if (!mode.keys) try self.value(entry.key_ptr.*);
                                if (!mode.values and (!mode.keys or self.isMarked(entry.key_ptr.*)))
                                    try self.value(entry.value_ptr.*);
                            }
                        },
                        .function => |function| {
                            for (function.upvalues) |upvalue| try self.cell(upvalue);
                            try self.prototype(function.prototype);
                        },
                        .userdata => |userdata| {
                            if (userdata.metatable) |mt| try self.value(.{ .table = mt });
                        },
                        .thread => |thread| try thread.trace(self),
                        else => unreachable,
                    },
                    .cell => |upvalue| {
                        if (upvalue.frame) |frame| {
                            if (frame.owner) |owner| try self.value(.{ .thread = owner });
                        }
                        const held = if (upvalue.frame) |frame|
                            frame.registers.items[upvalue.index] orelse .nil
                        else
                            upvalue.closed;
                        try self.value(held);
                    },
                    .prototype => |proto| {
                        for (proto.constants) |constant| try self.value(constant);
                        for (proto.children) |*child| try self.prototype(child);
                    },
                }
            }
        }
        /// Drains the marking worklists and traces reachable object edges.
        pub fn trace(self: *Self) !void {
            while (true) {
                try self.drain();
                const before = self.pending.items.len;
                // This list changes only while draining, so marking a new table
                // here cannot invalidate an iterator over the pointer mark set.
                for (self.ephemerons.items) |table| {
                    var it = table.entries.iterator();
                    while (it.next()) |entry| {
                        if (self.isMarked(entry.key_ptr.*)) try self.value(entry.value_ptr.*);
                    }
                }
                if (self.pending.items.len == before) break;
            }
        }
    };
}
