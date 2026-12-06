//! Owned globals and table objects for a bytecode session. No host IO.
const std = @import("std");

pub fn Environment(comptime Value: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        values: std.StringHashMapUnmanaged(Value) = .empty,
        tables: std.ArrayList(*TableType) = .empty,
        table_budget: usize = 16 * 1024 * 1024,
        bytes: usize = 0,
        const limit = 16 * 1024 * 1024;
        const TableType = @import("bytecode_table.zig").Table(Value);

        pub fn deinit(self: *Self) void {
            // Objects live until session destruction. Traversing ownership,
            // rather than table references, also frees cycles exactly once.
            for (self.tables.items) |table| {
                table.deinit();
                self.allocator.destroy(table);
            }
            self.tables.deinit(self.allocator);
            var entries = self.values.iterator();
            while (entries.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                if (entry.value_ptr.* == .string)
                    self.allocator.free(entry.value_ptr.string);
            }
            self.values.deinit(self.allocator);
        }

        pub fn newTable(self: *Self) !*TableType {
            if (self.table_budget < @sizeOf(TableType)) return error.TableMemoryLimit;
            const table = try self.allocator.create(TableType);
            errdefer self.allocator.destroy(table);
            table.* = .{ .allocator = self.allocator, .budget = &self.table_budget };
            try self.tables.append(self.allocator, table);
            self.table_budget -= @sizeOf(TableType);
            return table;
        }

        /// Reads copy strings into the execution arena. A later assignment can
        /// replace a global without invalidating an earlier register value.
        pub fn get(self: *Self, arena: std.mem.Allocator, name: []const u8, budget: *usize) !Value {
            const value = self.values.get(name) orelse return .nil;
            if (value != .string) return value;
            if (value.string.len > budget.*) return error.ExecutionMemoryLimit;
            budget.* -= value.string.len;
            return .{ .string = try arena.dupe(u8, value.string) };
        }

        pub fn set(self: *Self, name: []const u8, value: Value) !void {
            const old = self.values.get(name);
            const old_size = if (old) |v| (if (v == .string) v.string.len else 0) else 0;
            const value_size = if (value == .string) value.string.len else 0;
            const key_size = if (old == null) name.len else 0;
            if (value_size > limit or key_size > limit or
                self.bytes - old_size + value_size + key_size > limit or
                (old == null and self.values.count() >= 65536))
                return error.GlobalMemoryLimit;
            const copy: Value = if (value == .string)
                .{ .string = try self.allocator.dupe(u8, value.string) }
            else
                value;
            errdefer if (copy == .string) self.allocator.free(copy.string);
            if (self.values.getPtr(name)) |entry| {
                if (entry.* == .string) self.allocator.free(entry.string);
                entry.* = copy;
            } else {
                const key = try self.allocator.dupe(u8, name);
                errdefer self.allocator.free(key);
                try self.values.put(self.allocator, key, copy);
            }
            self.bytes = self.bytes - old_size + value_size + key_size;
        }
    };
}
