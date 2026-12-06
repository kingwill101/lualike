//! Owned globals and table objects, with an optional borrowed host output sink.
const std = @import("std");

pub fn Environment(comptime Value: type, comptime Function: type, comptime Cell: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        tracked: @import("heap.zig").Heap = undefined,
        tracking_initialized: bool = false,
        globals: ?*TableType = null,
        loaded_modules: ?*TableType = null,
        preloaded_modules: ?*TableType = null,
        string_metatable: ?*TableType = null,
        tables: std.ArrayList(*TableType) = .empty,
        table_budget: usize = 16 * 1024 * 1024,
        functions: std.ArrayList(*Function) = .empty,
        cells: std.ArrayList(*Cell) = .empty,
        closure_budget: usize = 16 * 1024 * 1024,
        code_arenas: std.ArrayList(std.heap.ArenaAllocator) = .empty,
        code_budget: usize = 64 * 1024 * 1024,
        builtins_installed: bool = false,
        random: @import("../shared/random.zig").Random = .init(0, 0),
        last_error: ?Value = null,
        output: ?struct {
            context: *anyopaque,
            write: *const fn (*anyopaque, []const u8) anyerror!void,
        } = null,
        const TableType = @import("table.zig").Table(Value);

        /// Allocator for environment-owned objects; caller allocator remains
        /// available for borrowed input and execution-arena storage.
        pub fn heap(self: *Self) std.mem.Allocator {
            if (!self.tracking_initialized) {
                self.tracked = .{ .backing = self.allocator };
                self.tracking_initialized = true;
            }
            return self.tracked.allocator();
        }

        pub fn writeOutput(self: *Self, bytes: []const u8) !void {
            if (self.output) |sink| {
                try sink.write(sink.context, bytes);
            } else {
                // Match the existing native source runtime's default sink.
                std.debug.print("{s}", .{bytes});
            }
        }

        pub fn deinit(self: *Self) void {
            self.clearError();
            // Objects live until session destruction. Traversing ownership,
            // rather than table references, also frees cycles exactly once.
            for (self.tables.items) |table| {
                table.deinit();
                self.heap().destroy(table);
            }
            self.tables.deinit(self.heap());
            for (self.functions.items) |function| {
                self.heap().free(function.upvalues);
                self.heap().destroy(function);
            }
            self.functions.deinit(self.heap());
            for (self.cells.items) |cell| {
                self.freeCapture(cell.closed);
                self.heap().destroy(cell);
            }
            self.cells.deinit(self.heap());
            for (self.code_arenas.items) |*arena| arena.deinit();
            self.code_arenas.deinit(self.heap());
        }

        pub fn newTable(self: *Self) !*TableType {
            if (self.table_budget < @sizeOf(TableType)) return error.TableMemoryLimit;
            const allocator = self.heap();
            const table = try allocator.create(TableType);
            errdefer allocator.destroy(table);
            table.* = .{ .allocator = allocator, .budget = &self.table_budget };
            try self.tables.append(allocator, table);
            self.table_budget -= @sizeOf(TableType);
            return table;
        }

        pub fn globalTable(self: *Self) !*TableType {
            if (self.globals) |table| return table;
            const table = try self.newTable();
            self.globals = table;
            return table;
        }

        pub fn loadedModules(self: *Self) !*TableType {
            if (self.loaded_modules) |table| return table;
            const loaded = try self.newTable();
            const preload = try self.newTable();
            const package = try self.newTable();
            try package.set(.{ .string = "loaded" }, .{ .table = loaded });
            try package.set(.{ .string = "preload" }, .{ .table = preload });
            try self.set("package", .{ .table = package });
            self.loaded_modules = loaded;
            self.preloaded_modules = preload;
            return loaded;
        }

        pub fn preloadModules(self: *Self) !*TableType {
            _ = try self.loadedModules();
            return self.preloaded_modules.?;
        }

        pub fn registerModule(self: *Self, name: []const u8, table: *TableType) !void {
            try (try self.loadedModules()).set(.{ .string = name }, .{ .table = table });
            try self.set(name, .{ .table = table });
        }

        pub fn newCell(self: *Self) !*Cell {
            if (self.closure_budget < @sizeOf(Cell)) return error.ClosureMemoryLimit;
            const allocator = self.heap();
            const cell = try allocator.create(Cell);
            errdefer allocator.destroy(cell);
            cell.* = .{};
            try self.cells.append(allocator, cell);
            self.closure_budget -= @sizeOf(Cell);
            return cell;
        }

        pub fn newFunction(self: *Self, prototype: anytype) !*Function {
            const cost = @sizeOf(Function) + prototype.upvalue_count * @sizeOf(*Cell);
            if (self.closure_budget < cost) return error.ClosureMemoryLimit;
            const allocator = self.heap();
            const function = try allocator.create(Function);
            errdefer allocator.destroy(function);
            const upvalues = try allocator.alloc(*Cell, prototype.upvalue_count);
            errdefer allocator.free(upvalues);
            function.* = .{ .prototype = prototype, .upvalues = upvalues };
            try self.functions.append(allocator, function);
            self.closure_budget -= cost;
            return function;
        }

        pub fn ownCapture(self: *Self, value: Value) !Value {
            if (value != .string) return value;
            if (value.string.len > self.closure_budget) return error.ClosureMemoryLimit;
            const bytes = try self.heap().dupe(u8, value.string);
            self.closure_budget -= bytes.len;
            return .{ .string = bytes };
        }

        pub fn freeCapture(self: *Self, value: Value) void {
            if (value == .string) {
                self.closure_budget += value.string.len;
                self.heap().free(value.string);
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

        /// Transfer a code arena backed by this environment's heap. Its slabs
        /// were already counted when allocated, so transfer adds no second count.
        pub fn retainCode(self: *Self, arena: *std.heap.ArenaAllocator) !void {
            const allocator = self.heap();
            if (arena.child_allocator.ptr != allocator.ptr or arena.child_allocator.vtable != allocator.vtable)
                return error.CodeAllocatorMismatch;
            const size = arena.queryCapacity();
            if (size > self.code_budget) return error.CodeMemoryLimit;
            try self.code_arenas.append(self.heap(), arena.*);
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
