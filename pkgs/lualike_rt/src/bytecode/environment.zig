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
        number_metatable: ?*TableType = null,
        boolean_metatable: ?*TableType = null,
        nil_metatable: ?*TableType = null,
        function_metatable: ?*TableType = null,
        light_userdata_metatable: ?*TableType = null,
        thread_metatable: ?*TableType = null,
        threads: std.ArrayList(*ThreadType) = .empty,
        main_thread: ?*ThreadType = null,
        current_thread: ?*ThreadType = null,
        tables: std.ArrayList(*TableType) = .empty,
        userdatas: std.ArrayList(*UserdataType) = .empty,
        table_budget: usize = 16 * 1024 * 1024,
        functions: std.ArrayList(*Function) = .empty,
        cells: std.ArrayList(*Cell) = .empty,
        closure_budget: usize = 16 * 1024 * 1024,
        code_arenas: std.ArrayList(std.heap.ArenaAllocator) = .empty,
        code_budget: usize = 64 * 1024 * 1024,
        string_store: ?*@import("strings.zig").StringStore = null,
        string_budget: usize = 64 * 1024 * 1024,
        builtins_installed: bool = false,
        warnings_enabled: bool = true,
        registry: ?*TableType = null,
        logging: @import("stdlib/logging.zig").State = .{},
        file_metatable: ?*TableType = null,
        /// Default streams for io.input/io.output. They are GC roots while set.
        io_input: ?*UserdataType = null,
        io_output: ?*UserdataType = null,
        random: @import("../shared/random.zig").Random = .init(0, 0),
        last_error: ?Value = null,
        /// Borrowed host roots that must remain live across collections.
        external_roots: []const Value = &.{},
        output: ?struct {
            context: *anyopaque,
            write: *const fn (*anyopaque, []const u8) anyerror!void,
        } = null,
        const TableType = @import("table.zig").Table(Value);
        const UserdataType = @import("userdata.zig").FileUserdata(TableType);
        const ThreadType = @typeInfo(@FieldType(Value, "thread")).pointer.child;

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
            for (self.threads.items) |thread| {
                thread.deinit(self);
                self.heap().destroy(thread);
            }
            self.threads.deinit(self.heap());
            // Objects live until session destruction. Traversing ownership,
            // rather than table references, also frees cycles exactly once.
            for (self.tables.items) |table| {
                table.deinit();
                self.heap().destroy(table);
            }
            self.tables.deinit(self.heap());
            for (self.userdatas.items) |userdata| {
                _ = userdata.close();
                self.heap().destroy(userdata);
            }
            self.userdatas.deinit(self.heap());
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
            if (self.string_store) |store| {
                store.deinit();
                self.heap().destroy(store);
            }
            self.string_store = null;
            self.tracked.trace.deinit(self.allocator);
        }

        pub fn newThread(self: *Self, entry: Value) !*ThreadType {
            if (self.closure_budget < @sizeOf(ThreadType)) return error.ClosureMemoryLimit;
            const thread = try self.heap().create(ThreadType);
            errdefer self.heap().destroy(thread);
            thread.* = .{ .entry = entry };
            try self.threads.append(self.heap(), thread);
            self.closure_budget -= @sizeOf(ThreadType);
            return thread;
        }

        pub fn mainThread(self: *Self) !*ThreadType {
            if (self.main_thread) |thread| return thread;
            const thread = try self.newThread(.nil);
            thread.is_main = true;
            thread.status = .running;
            self.main_thread = thread;
            return thread;
        }

        pub fn newTable(self: *Self) !*TableType {
            if (self.table_budget < @sizeOf(TableType)) return error.TableMemoryLimit;
            const allocator = self.heap();
            const table = try allocator.create(TableType);
            errdefer allocator.destroy(table);
            table.* = .{ .allocator = allocator, .budget = &self.table_budget, .string_store = try self.strings() };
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

        /// Owns the userdata wrapper, not the borrowed process stream.
        pub fn newFileUserdata(self: *Self, file: std.Io.File) !*UserdataType {
            if (self.closure_budget < @sizeOf(UserdataType)) return error.ClosureMemoryLimit;
            const allocator = self.heap();
            const userdata = try allocator.create(UserdataType);
            errdefer allocator.destroy(userdata);
            userdata.* = .{ .file = file, .metatable = self.file_metatable };
            try self.userdatas.append(allocator, userdata);
            self.closure_budget -= @sizeOf(UserdataType);
            return userdata;
        }

        pub fn loadedModules(self: *Self) !*TableType {
            if (self.loaded_modules) |table| return table;
            const loaded = try self.newTable();
            const preload = try self.newTable();
            const package = try self.newTable();
            try package.set(.{ .string = "loaded" }, .{ .table = loaded });
            try package.set(.{ .string = "preload" }, .{ .table = preload });
            try self.set("package", .{ .table = package });
            try loaded.set(.{ .string = "package" }, .{ .table = package });
            try loaded.set(.{ .string = "_G" }, .{ .table = try self.globalTable() });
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

        pub fn strings(self: *Self) !*@import("strings.zig").StringStore {
            if (self.string_store) |store| return store;
            const allocator = self.heap();
            const store = try allocator.create(@import("strings.zig").StringStore);
            store.* = @import("strings.zig").StringStore.init(allocator, self.string_budget);
            self.string_store = store;
            return store;
        }

        pub fn ownValue(self: *Self, value: Value) !Value {
            if (value != .string) return value;
            return .{ .string = try (try self.strings()).own(value.string) };
        }

        pub fn createString(self: *Self, bytes: []const u8) !Value {
            return .{ .string = try (try self.strings()).create(bytes) };
        }

        pub fn ownCapture(self: *Self, value: Value) !Value {
            return self.ownValue(value);
        }

        pub fn freeCapture(self: *Self, value: Value) void {
            if (value == .string) {
                if (self.string_store) |store| {
                    if (store.owns(value.string)) return;
                }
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

        /// Global values have session ownership, so reads preserve string identity.
        pub fn get(self: *Self, arena: std.mem.Allocator, name: []const u8, budget: *usize) !Value {
            _ = arena;
            _ = budget;
            const value = (try self.globalTable()).get(.{ .string = name });
            return self.ownValue(value);
        }

        pub fn set(self: *Self, name: []const u8, value: Value) !void {
            try (try self.globalTable()).set(.{ .string = name }, value);
        }

        /// Collect unreachable environment-owned tables, closures, and cells.
        /// The caller must pass every value/cell live outside the environment
        /// (VM registers, native arguments, and open captures).
        pub fn collect(self: *Self, extra_values: []const Value, extra_cells: []const *Cell) !void {
            _ = self.heap();
            const Collector = @import("collector.zig").Collector(Value, Function, Cell, TableType);
            const allocator = self.allocator;
            var marks = Collector.init(allocator);
            defer marks.deinit();
            for (extra_values) |value| try marks.value(value);
            for (self.external_roots) |value| try marks.value(value);
            for (extra_cells) |cell| try marks.cell(cell);
            if (self.globals) |table| try marks.value(.{ .table = table });
            if (self.registry) |table| try marks.value(.{ .table = table });
            if (self.logging.categories) |table| try marks.value(.{ .table = table });
            if (self.file_metatable) |table| try marks.value(.{ .table = table });
            if (self.loaded_modules) |table| try marks.value(.{ .table = table });
            if (self.preloaded_modules) |table| try marks.value(.{ .table = table });
            if (self.string_metatable) |table| try marks.value(.{ .table = table });
            if (self.number_metatable) |table| try marks.value(.{ .table = table });
            if (self.boolean_metatable) |table| try marks.value(.{ .table = table });
            if (self.nil_metatable) |table| try marks.value(.{ .table = table });
            if (self.function_metatable) |table| try marks.value(.{ .table = table });
            if (self.light_userdata_metatable) |table| try marks.value(.{ .table = table });
            if (self.thread_metatable) |table| try marks.value(.{ .table = table });
            if (self.main_thread) |thread| try marks.value(.{ .thread = thread });
            if (self.current_thread) |thread| try marks.value(.{ .thread = thread });
            if (self.io_input) |userdata| try marks.value(.{ .userdata = userdata });
            if (self.io_output) |userdata| try marks.value(.{ .userdata = userdata });
            if (self.last_error) |value| try marks.value(value);

            try marks.trace();
            // Preflight every removal before mutating anything. This also
            // handles reachable host-owned tables referencing owned objects.
            var removals: std.ArrayList(struct { table: *TableType, key: Value }) = .empty;
            defer removals.deinit(allocator);
            var tables = marks.tables.keyIterator();
            while (tables.next()) |pointer| {
                const table = pointer.*;
                const mode = Collector.weakMode(table);
                if (!mode.keys and !mode.values) continue;
                const before = removals.items.len;
                var it = table.entries.iterator();
                while (it.next()) |entry| {
                    if ((mode.keys and !marks.isMarked(entry.key_ptr.*)) or
                        (mode.values and !marks.isMarked(entry.value_ptr.*)))
                        try removals.append(allocator, .{ .table = table, .key = entry.key_ptr.* });
                }
                try table.prepareRemovals(@intCast(removals.items.len - before));
            }
            for (removals.items) |entry| try entry.table.set(entry.key, .nil);

            // Sweep only after marking completed successfully.
            var thi: usize = 0;
            while (thi < self.threads.items.len) {
                const thread = self.threads.items[thi];
                if (marks.threads.contains(thread)) {
                    thi += 1;
                    continue;
                }
                thread.deinit(self);
                self.heap().destroy(thread);
                self.closure_budget += @sizeOf(ThreadType);
                _ = self.threads.swapRemove(thi);
            }
            var ti: usize = 0;
            while (ti < self.tables.items.len) {
                const table = self.tables.items[ti];
                if (marks.tables.contains(table)) {
                    ti += 1;
                    continue;
                }
                table.deinit();
                self.heap().destroy(table);
                self.table_budget += @sizeOf(TableType);
                _ = self.tables.swapRemove(ti);
            }
            var fi: usize = 0;
            while (fi < self.functions.items.len) {
                const function = self.functions.items[fi];
                if (marks.functions.contains(function)) {
                    fi += 1;
                    continue;
                }
                const cost = @sizeOf(Function) + function.upvalues.len * @sizeOf(*Cell);
                self.heap().free(function.upvalues);
                self.heap().destroy(function);
                self.closure_budget += cost;
                _ = self.functions.swapRemove(fi);
            }
            var ci: usize = 0;
            while (ci < self.cells.items.len) {
                const cell = self.cells.items[ci];
                if (marks.cells.contains(cell)) {
                    ci += 1;
                    continue;
                }
                self.freeCapture(cell.closed);
                self.heap().destroy(cell);
                self.closure_budget += @sizeOf(Cell);
                _ = self.cells.swapRemove(ci);
            }
            var ui: usize = 0;
            while (ui < self.userdatas.items.len) {
                const userdata = self.userdatas.items[ui];
                if (marks.userdatas.contains(userdata)) {
                    ui += 1;
                    continue;
                }
                _ = userdata.close();
                self.heap().destroy(userdata);
                self.closure_budget += @sizeOf(UserdataType);
                _ = self.userdatas.swapRemove(ui);
            }
            self.tracked.allocation_debt = 0;
        }
    };
}
