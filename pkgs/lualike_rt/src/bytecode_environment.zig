//! Owned globals and table objects for a bytecode session. No host IO.
const std = @import("std");

pub fn Environment(comptime Value: type, comptime Function: type, comptime Cell: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        globals: ?*TableType = null,
        tables: std.ArrayList(*TableType) = .empty,
        table_budget: usize = 16 * 1024 * 1024,
        functions: std.ArrayList(*Function) = .empty,
        cells: std.ArrayList(*Cell) = .empty,
        closure_budget: usize = 16 * 1024 * 1024,
        code_arenas: std.ArrayList(std.heap.ArenaAllocator) = .empty,
        code_budget: usize = 64 * 1024 * 1024,
        builtins_installed: bool = false,
        last_error: ?Value = null,
        const TableType = @import("bytecode_table.zig").Table(Value);

        pub fn deinit(self: *Self) void {
            self.clearError();
            // Objects live until session destruction. Traversing ownership,
            // rather than table references, also frees cycles exactly once.
            for (self.tables.items) |table| {
                table.deinit();
                self.allocator.destroy(table);
            }
            self.tables.deinit(self.allocator);
            for (self.functions.items) |function| {
                self.allocator.free(function.upvalues);
                self.allocator.destroy(function);
            }
            self.functions.deinit(self.allocator);
            for (self.cells.items) |cell| {
                self.freeCapture(cell.closed);
                self.allocator.destroy(cell);
            }
            self.cells.deinit(self.allocator);
            for (self.code_arenas.items) |*arena| arena.deinit();
            self.code_arenas.deinit(self.allocator);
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

        pub fn globalTable(self: *Self) !*TableType {
            if (self.globals) |table| return table;
            const table = try self.newTable();
            self.globals = table;
            return table;
        }

        pub fn newCell(self: *Self) !*Cell {
            if (self.closure_budget < @sizeOf(Cell)) return error.ClosureMemoryLimit;
            const cell = try self.allocator.create(Cell);
            errdefer self.allocator.destroy(cell);
            cell.* = .{};
            try self.cells.append(self.allocator, cell);
            self.closure_budget -= @sizeOf(Cell);
            return cell;
        }

        pub fn newFunction(self: *Self, prototype: anytype) !*Function {
            const cost = @sizeOf(Function) + prototype.upvalue_count * @sizeOf(*Cell);
            if (self.closure_budget < cost) return error.ClosureMemoryLimit;
            const function = try self.allocator.create(Function);
            errdefer self.allocator.destroy(function);
            const upvalues = try self.allocator.alloc(*Cell, prototype.upvalue_count);
            errdefer self.allocator.free(upvalues);
            function.* = .{ .prototype = prototype, .upvalues = upvalues };
            try self.functions.append(self.allocator, function);
            self.closure_budget -= cost;
            return function;
        }

        pub fn ownCapture(self: *Self, value: Value) !Value {
            if (value != .string) return value;
            if (value.string.len > self.closure_budget) return error.ClosureMemoryLimit;
            const bytes = try self.allocator.dupe(u8, value.string);
            self.closure_budget -= bytes.len;
            return .{ .string = bytes };
        }

        pub fn freeCapture(self: *Self, value: Value) void {
            if (value == .string) {
                self.closure_budget += value.string.len;
                self.allocator.free(value.string);
            }
        }

        pub fn clearError(self: *Self) void {
            if (self.last_error) |value| self.freeCapture(value);
            self.last_error = null;
        }

        pub fn setError(self: *Self, value: Value) !void {
            const owned = try self.ownCapture(value);
            self.clearError();
            self.last_error = owned;
        }

        /// Transfer ownership only for chunks whose nested prototypes can escape.
        pub fn retainCode(self: *Self, arena: *std.heap.ArenaAllocator) !void {
            const size = arena.queryCapacity();
            if (size > self.code_budget) return error.CodeMemoryLimit;
            try self.code_arenas.append(self.allocator, arena.*);
            self.code_budget -= size;
            arena.* = std.heap.ArenaAllocator.init(self.allocator);
        }

        /// Reads copy strings into the execution arena. A later assignment can
        /// replace a global without invalidating an earlier register value.
        pub fn get(self: *Self, arena: std.mem.Allocator, name: []const u8, budget: *usize) !Value {
            const value = (try self.globalTable()).get(.{ .string = name });
            if (value != .string) return value;
            if (value.string.len > budget.*) return error.ExecutionMemoryLimit;
            budget.* -= value.string.len;
            return .{ .string = try arena.dupe(u8, value.string) };
        }

        pub fn set(self: *Self, name: []const u8, value: Value) !void {
            try (try self.globalTable()).set(.{ .string = name }, value);
        }
    };
}
