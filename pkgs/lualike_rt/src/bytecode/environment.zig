//! Owned globals and table objects, with an optional borrowed host output sink.
const std = @import("std");

const closure_tripwire = @import("../testing/tripwire.zig").module(enum { upvalue_slots, register_function }, error{OutOfMemory});

const code_tripwire = @import("../testing/tripwire.zig").module(enum { register_arena }, error{OutOfMemory});

const collection_tripwire = @import("../testing/tripwire.zig").module(enum { finalizer_queue, sweep_queue }, error{OutOfMemory});

pub fn Environment(comptime Value: type, comptime Function: type, comptime Cell: type) type {
    return struct {
        const Self = @This();
        const Prototype = @typeInfo(@FieldType(Function, "prototype")).pointer.child;
        const RetainedCode = struct {
            arena: std.heap.ArenaAllocator,
            root: ?*const Prototype,
            executing: ?*const bool = null,
        };

        pub const Service = @import("host_services.zig").Service;
        retired_files: ?*UserdataType = null,
        service_mask: u32 = 0,
        service_call: ?*const fn (*anyopaque, Service, []const Value) anyerror!Value = null,
        host: @import("host_services.zig").HostServices = .{},
        allocator: std.mem.Allocator,
        gc_mode: GcMode = .generational,
        gc_params: GcParams = .{},
        gc_major_bytes: usize = 0,
        generations: std.enums.EnumArray(std.meta.Tag(Dead), Cohort) = .initFill(.{}),
        sweep_queue: std.ArrayList(Dead) = .empty,
        sweep_cursor: usize = 0,
        gc_running: bool = true,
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
        finalizers: std.ArrayList(*TableType) = .empty,
        pending_finalizers: std.ArrayList(*TableType) = .empty,
        finalizing: bool = false,
        tables: std.ArrayList(*TableType) = .empty,
        userdatas: std.ArrayList(*UserdataType) = .empty,
        table_budget: usize = 16 * 1024 * 1024,
        functions: std.ArrayList(*Function) = .empty,
        cells: std.ArrayList(*Cell) = .empty,
        closure_budget: usize = 16 * 1024 * 1024,
        code_arenas: std.ArrayList(RetainedCode) = .empty,
        code_budget: usize = 64 * 1024 * 1024,
        string_store: ?*@import("strings.zig").StringStore = null,
        string_budget: usize = 64 * 1024 * 1024,
        installed_library_count: usize = 0,
        warnings_enabled: bool = false,
        registry: ?*TableType = null,
        logging: @import("stdlib/logging.zig").State = .{},
        file_metatable: ?*TableType = null,
        /// Default streams for io.input/io.output. They are GC roots while set.
        io_input: ?*UserdataType = null,
        io_output: ?*UserdataType = null,
        random: @import("../shared/random.zig").Random = .init(0, 0),
        last_error: ?Value = null,
        /// Borrowed host roots that must remain live across collections.
        host_handles: std.AutoHashMapUnmanaged(i64, Value) = .empty,
        external_roots: []const Value = &.{},
        output: ?OutputSink = null,
        stderr: ?OutputSink = null,
        const OutputSink = struct {
            context: *anyopaque,
            write: *const fn (*anyopaque, []const u8) anyerror!void,
        };
        pub const GcMode = enum { incremental, generational };
        pub const GcParams = struct { pause: usize = 250, stepmul: usize = 200, stepsize: usize = 9600, minormul: usize = 20, majorminor: usize = 50, minormajor: usize = 68 };
        const Cohort = struct { old: usize = 0, survival: usize = 0 };
        const Dead = union(enum) { thread: *ThreadType, table: *TableType, function: *Function, cell: *Cell, userdata: *UserdataType };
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

        /// Reports whether the embedder installed a callback for `op`.
        ///
        /// Capability presence is tracked separately from callback execution
        /// so a host can intentionally provide an operation that returns a
        /// Lua error.
        pub fn provides(self: *Self, op: Service) bool {
            return self.service_mask & (@as(u32, 1) << @intFromEnum(op)) != 0;
        }

        /// Calls an installed host provider with a borrowed argument slice.
        ///
        /// The returned value is borrowed until the caller retains it. Missing
        /// capabilities and missing callback context are reported as
        /// `MissingHost`; no platform fallback is attempted here.
        pub fn service(self: *Self, op: Service, args: []const Value) !Value {
            if (!self.provides(op)) return error.MissingHost;
            return (self.service_call orelse return error.MissingHost)(self.host.context orelse return error.MissingHost, op, args);
        }
        /// Reads a module through the virtual-file callback or module service.
        ///
        /// The returned bytes are copied into `allocator` ownership. A null
        /// result means that the provider does not contain the path; callers
        /// may then apply their own search-path policy.
        pub fn readHostFile(self: *Self, allocator: std.mem.Allocator, path: []const u8, limit: usize) !?[]u8 {
            if (try self.host.readVirtual(allocator, path, limit)) |contents| return contents;
            if (!self.provides(.module_file)) return null;
            const value = try self.service(.module_file, &.{.{ .string = path }});
            if (value == .nil) return null;
            if (value != .string) return error.InvalidHostFile;
            return try @import("host_services.zig").copyContents(allocator, value.string.ptr, value.string.len, limit);
        }

        fn checkStreamReply(self: *Self, reply: Value) !void {
            if (reply == .string) {
                try self.setError(reply);
                return error.LuaError;
            }
        }

        /// Writes stdout using the injected service, sink, or standalone
        /// platform fallback in that order.
        pub fn writeOutput(self: *Self, bytes: []const u8) !void {
            if (self.provides(.stdout_write)) {
                try self.checkStreamReply(try self.service(.stdout_write, &.{.{ .string = bytes }}));
            } else if (self.output) |sink| {
                try sink.write(sink.context, bytes);
            } else {
                if (comptime @import("builtin").os.tag == .freestanding)
                    return error.MissingHost;
                try @import("stdlib/platform_io.zig").writeStandardStream(1, bytes);
            }
        }

        /// Writes stderr while preserving host error replies as Lua errors.
        pub fn writeErrorOutput(self: *Self, bytes: []const u8) !void {
            if (self.provides(.stderr_write)) {
                try self.checkStreamReply(try self.service(.stderr_write, &.{.{ .string = bytes }}));
                if (self.provides(.stderr_flush)) try self.checkStreamReply(try self.service(.stderr_flush, &.{}));
            } else if (self.stderr) |sink| {
                try sink.write(sink.context, bytes);
            } else if (self.output != null or self.provides(.stdout_write)) {
                try self.writeOutput(bytes);
                if (self.provides(.stdout_flush)) try self.checkStreamReply(try self.service(.stdout_flush, &.{}));
            } else {
                if (comptime @import("builtin").os.tag == .freestanding)
                    return error.MissingHost;
                try @import("stdlib/platform_io.zig").writeStandardStream(2, bytes);
            }
        }

        /// Releases every object owned by the environment.
        ///
        /// Destruction drains finalizers and retired host handles before
        /// freeing backing arrays. It is idempotent only in the sense that
        /// callers must invoke it once; after return no environment pointer or
        /// allocator borrowed from it remains valid.
        pub fn deinit(self: *Self) void {
            self.clearError();
            _ = self.sweep(std.math.maxInt(usize));
            while (self.takeRetiredFile() != 0) {}
            self.sweep_queue.deinit(self.allocator);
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
            self.host_handles.deinit(self.heap());
            self.finalizers.deinit(self.heap());
            self.pending_finalizers.deinit(self.heap());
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
            for (self.code_arenas.items) |*code| code.arena.deinit();
            self.code_arenas.deinit(self.heap());
            if (self.string_store) |store| {
                store.deinit();
                self.heap().destroy(store);
            }
            self.string_store = null;
            self.tracked.trace.deinit(self.allocator);
        }

        /// Allocates and registers a thread that initially enters `entry`.
        ///
        /// The environment owns the returned pointer and the thread becomes a
        /// GC root while it is registered in `threads`.
        pub fn newThread(self: *Self, entry: Value) !*ThreadType {
            if (self.closure_budget < @sizeOf(ThreadType)) return error.ClosureMemoryLimit;
            const thread = try self.heap().create(ThreadType);
            errdefer self.heap().destroy(thread);
            thread.* = .{ .entry = entry };
            try self.threads.append(self.heap(), thread);
            self.closure_budget -= @sizeOf(ThreadType);
            return thread;
        }

        /// Returns the session's singleton main thread, creating it lazily.
        pub fn mainThread(self: *Self) !*ThreadType {
            if (self.main_thread) |thread| return thread;
            const thread = try self.newThread(.nil);
            thread.is_main = true;
            thread.status = .running;
            self.main_thread = thread;
            return thread;
        }

        /// Allocates and registers an environment-owned table.
        ///
        /// The table receives the environment's string store and memory
        /// budget. On failure it is not appended to the table registry.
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

        /// Installs a metatable and registers `__gc` tables for finalization.
        pub fn setTableMetatable(self: *Self, table: *TableType, meta: ?*TableType) !void {
            if (!table.finalizer_registered and meta != null and meta.?.get(.{ .string = "__gc" }) != .nil) {
                try self.finalizers.append(self.heap(), table);
                table.finalizer_registered = true;
            }
            table.metatable = meta;
        }

        /// Returns the registry table and initializes its reserved references.
        pub fn registryTable(self: *Self) !*TableType {
            if (self.registry) |registry| return registry;
            const registry = try self.newTable();
            try registry.set(.{ .integer = 1 }, .{ .thread = try self.mainThread() });
            try registry.set(.{ .integer = 2 }, .{ .table = try self.globalTable() });
            try registry.set(.{ .string = "_LOADED" }, .{ .table = try self.loadedModules() });
            try registry.set(.{ .string = "_PRELOAD" }, .{ .table = try self.preloadModules() });
            self.registry = registry;
            return registry;
        }

        pub fn threadHook(self: *Self, thread: *ThreadType) ?Value {
            const registry = self.registry orelse return null;
            const hooks = registry.get(.{ .string = "_HOOKKEY" });
            if (hooks != .table) return null;
            const hook = hooks.table.get(.{ .thread = thread });
            return if (hook == .function or hook == .native) hook else null;
        }

        /// Returns the session-global table, creating it on first access.
        pub fn globalTable(self: *Self) !*TableType {
            if (self.globals) |table| return table;
            const table = try self.newTable();
            self.globals = table;
            return table;
        }

        /// Owns the userdata wrapper, not the borrowed process stream.
        pub fn newFileUserdata(self: *Self, file: ?u64) !*UserdataType {
            if (self.closure_budget < @sizeOf(UserdataType)) return error.ClosureMemoryLimit;
            const allocator = self.heap();
            const userdata = try allocator.create(UserdataType);
            errdefer allocator.destroy(userdata);
            userdata.* = .{ .file = file, .metatable = self.file_metatable };
            try self.userdatas.append(allocator, userdata);
            self.closure_budget -= @sizeOf(UserdataType);
            return userdata;
        }

        /// Creates a provisional file userdata before a host open operation.
        ///
        /// The caller must invoke `finishFileOpen` after the provider returns,
        /// including on failure, so an unused wrapper does not remain rooted.
        pub fn beginFileOpen(self: *Self) !*UserdataType {
            const file = try self.newFileUserdata(null);
            file.open_pending = true;
            return file;
        }

        pub fn finishFileOpen(self: *Self, file: *UserdataType) void {
            std.debug.assert(file.open_pending);
            file.open_pending = false;
            if (file.stream != null or file.host_id != null) return;
            // Provider callbacks can allocate other files and run a collection.
            // Preserve generation order when returning this unused wrapper.
            const index = std.mem.lastIndexOfScalar(*UserdataType, self.userdatas.items, file).?;
            _ = self.userdatas.orderedRemove(index);
            const cohort = self.generations.getPtr(.userdata);
            if (index < cohort.old) cohort.old -= 1;
            if (index < cohort.survival) cohort.survival -= 1;
            self.heap().destroy(file);
            self.closure_budget += @sizeOf(UserdataType);
        }

        /// Transfers one retired device ID to the host without allocating during GC.
        pub fn takeRetiredFile(self: *Self) i64 {
            const file = self.retired_files orelse return 0;
            self.retired_files = file.retired_next;
            const id = file.host_id.?;
            self.heap().destroy(file);
            return id;
        }

        /// Returns `package.loaded`, initializing package tables and `_G`.
        pub fn loadedModules(self: *Self) !*TableType {
            if (self.loaded_modules) |table| return table;
            const loaded = try self.newTable();
            const preload = try self.newTable();
            const package = try self.newTable();
            try package.set(.{ .string = "loaded" }, .{ .table = loaded });
            try package.set(.{ .string = "preload" }, .{ .table = preload });
            try loaded.set(.{ .string = "package" }, .{ .table = package });
            try loaded.set(.{ .string = "_G" }, .{ .table = try self.globalTable() });
            try self.set("package", .{ .table = package });
            self.loaded_modules = loaded;
            self.preloaded_modules = preload;
            return loaded;
        }

        /// Returns the package preload table, initializing package state first.
        pub fn preloadModules(self: *Self) !*TableType {
            _ = try self.loadedModules();
            return self.preloaded_modules.?;
        }

        /// Publishes an environment-owned module under its package name.
        pub fn registerModule(self: *Self, name: []const u8, table: *TableType) !void {
            const loaded = try self.loadedModules();
            try TableType.registerModule(try self.globalTable(), loaded, name, table);
        }

        /// Allocates a captured-local cell owned by the environment.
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

        /// Allocates a closure and its upvalue slots for `prototype`.
        ///
        /// Tripwire checks occur before each ownership transfer so a failed
        /// closure allocation cannot leave a slot or function registered.
        pub fn newFunction(self: *Self, prototype: anytype) !*Function {
            const cost = @sizeOf(Function) + prototype.upvalue_count * @sizeOf(*Cell);
            if (self.closure_budget < cost) return error.ClosureMemoryLimit;
            const allocator = self.heap();
            const function = try allocator.create(Function);
            errdefer allocator.destroy(function);
            try closure_tripwire.check(.upvalue_slots);
            const upvalues = try allocator.alloc(*Cell, prototype.upvalue_count);
            errdefer allocator.free(upvalues);
            function.* = .{ .prototype = prototype, .upvalues = upvalues };
            try closure_tripwire.check(.register_function);
            try self.functions.append(allocator, function);
            self.closure_budget -= cost;
            return function;
        }

        /// Returns the session string store, creating it lazily.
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

        /// Copies bytes into the session string store and returns an owned value.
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

        /// Replaces the pending error with an environment-owned value.
        pub fn setError(self: *Self, value: Value) !void {
            const owned: Value = if (value == .string)
                .{ .string = try (try self.strings()).ownResult(value.string) }
            else
                value;
            self.clearError();
            self.last_error = owned;
        }

        /// Transfer a code arena backed by this environment's heap. Its slabs
        /// were already counted when allocated, so transfer adds no second count.
        pub fn retainCode(self: *Self, arena: *std.heap.ArenaAllocator) !void {
            return self.retainPrototype(arena, null);
        }

        /// The VM executes a copy of the root prototype. Keep its arena alive
        /// during that call, then let reachable child closures determine its lifetime.
        pub fn retainExecutingPrototype(self: *Self, arena: *std.heap.ArenaAllocator, prototype: Prototype) !*bool {
            const ExecutionRoot = struct { prototype: Prototype, executing: bool };
            const root = try arena.allocator().create(ExecutionRoot);
            errdefer arena.allocator().destroy(root);
            root.* = .{ .prototype = prototype, .executing = true };
            try self.retainPrototype(arena, &root.prototype);
            self.code_arenas.items[self.code_arenas.items.len - 1].executing = &root.executing;
            return &root.executing;
        }

        /// Transfers an arena into the environment's retained-code list.
        ///
        /// The arena must use the tracked heap allocator. After a successful
        /// transfer the caller must treat its old arena as reinitialized by
        /// this method; the environment owns the transferred slabs.
        pub fn retainPrototype(self: *Self, arena: *std.heap.ArenaAllocator, root: ?*const Prototype) !void {
            const allocator = self.heap();
            if (arena.child_allocator.ptr != allocator.ptr or arena.child_allocator.vtable != allocator.vtable)
                return error.CodeAllocatorMismatch;
            const size = arena.queryCapacity();
            if (size > self.code_budget) return error.CodeMemoryLimit;
            try code_tripwire.check(.register_arena);
            try self.code_arenas.append(self.heap(), .{ .arena = arena.*, .root = root });
            self.code_budget -= size;
            arena.* = std.heap.ArenaAllocator.init(allocator);
        }

        /// Global values have session ownership, so reads preserve string identity.
        pub fn get(self: *Self, arena: std.mem.Allocator, name: []const u8, budget: *usize) !Value {
            _ = arena;
            _ = budget;
            const value = (try self.globalTable()).get(.{ .string = name });
            return self.ownValue(value);
        }

        /// Stores a global value, copying string storage into session ownership.
        pub fn set(self: *Self, name: []const u8, value: Value) !void {
            try (try self.globalTable()).set(.{ .string = name }, value);
        }

        /// Collect unreachable environment-owned tables, closures, and cells.
        /// The caller must pass every value/cell live outside the environment
        /// (VM registers, native arguments, and open captures).
        pub fn collect(self: *Self, extra_values: []const Value, extra_cells: []const *Cell) !void {
            _ = self.sweep(std.math.maxInt(usize));
            try self.markGarbage(extra_values, extra_cells, false, false);
            _ = self.sweep(std.math.maxInt(usize));
            self.gc_major_bytes = self.tracked.bytes;
        }

        /// Collects only the Lua heap using the supplied external roots.
        ///
        /// This variant is used when native/session objects must not be
        /// traversed as ordinary VM roots.
        pub fn collectLuaHeap(self: *Self, roots: []const Value, cells: []const *Cell) !void {
            _ = self.sweep(std.math.maxInt(usize));
            try self.markGarbage(roots, cells, false, true);
            _ = self.sweep(std.math.maxInt(usize));
            self.gc_major_bytes = self.tracked.bytes;
        }

        /// Performs one bounded GC step and reports whether sweeping finished.
        ///
        /// `roots` and `cells` remain borrowed for this call. The caller must
        /// keep them stable until the returned step completes.
        pub fn collectStep(self: *Self, roots: []const Value, cells: []const *Cell, bytes: usize) !bool {
            if (self.sweep_queue.items.len == 0) {
                const major_growth = self.gc_major_bytes *| self.gc_params.minormajor / 100;
                const minor = self.gc_mode == .generational and self.gc_major_bytes != 0 and
                    self.tracked.bytes < self.gc_major_bytes +| @max(64 * 1024, major_growth);
                try self.markGarbage(roots, cells, minor, false);
                if (!minor) self.gc_major_bytes = self.tracked.bytes;
            }
            const budget = if (self.gc_mode == .generational or self.gc_params.stepsize == 0)
                std.math.maxInt(usize)
            else
                @max(1, (if (bytes == 0) self.gc_params.stepsize else bytes) *| self.gc_params.stepmul / 100);
            return self.sweep(budget);
        }

        fn partition(self: *Self, comptime tag: std.meta.Tag(Dead), objects: anytype, marked: anytype, minor: bool) void {
            const cohort = self.generations.getPtr(tag);
            var kept: usize = 0;
            var aged: usize = 0;
            for (objects.items, 0..) |object, i| {
                if (marked.contains(object)) {
                    objects.items[kept] = object;
                    kept += 1;
                    if (i < cohort.survival) aged = kept;
                } else self.sweep_queue.appendAssumeCapacity(@unionInit(Dead, @tagName(tag), object));
            }
            objects.shrinkRetainingCapacity(kept);
            cohort.* = .{ .old = if (minor) aged else kept, .survival = kept };
        }

        fn sweep(self: *Self, budget: usize) bool {
            var spent: usize = 0;
            while (self.sweep_cursor < self.sweep_queue.items.len and spent < budget) {
                const object = self.sweep_queue.items[self.sweep_cursor];
                self.sweep_cursor += 1;
                const before = self.tracked.bytes;
                switch (object) {
                    .thread => |thread| {
                        thread.deinit(self);
                        self.heap().destroy(thread);
                        self.closure_budget += @sizeOf(ThreadType);
                    },
                    .table => |table| {
                        table.deinit();
                        self.heap().destroy(table);
                        self.table_budget += @sizeOf(TableType);
                    },
                    .function => |function| {
                        self.closure_budget += @sizeOf(Function) + function.upvalues.len * @sizeOf(*Cell);
                        self.heap().free(function.upvalues);
                        self.heap().destroy(function);
                    },
                    .cell => |cell| {
                        self.freeCapture(cell.closed);
                        self.heap().destroy(cell);
                        self.closure_budget += @sizeOf(Cell);
                    },
                    .userdata => |userdata| {
                        if (userdata.host_id != null and !userdata.closed) {
                            userdata.retired_next = self.retired_files;
                            self.retired_files = userdata;
                        } else {
                            _ = userdata.close();
                            self.heap().destroy(userdata);
                        }
                        self.closure_budget += @sizeOf(UserdataType);
                    },
                }
                spent +|= @max(1, before -| self.tracked.bytes);
            }
            if (self.sweep_cursor != self.sweep_queue.items.len) return false;
            self.sweep_cursor = 0;
            self.sweep_queue.clearRetainingCapacity();
            return true;
        }

        fn containsLivePrototype(root: *const Prototype, marked: std.AutoHashMap(*const Prototype, void)) bool {
            if (marked.contains(root)) return true;
            for (root.children) |*child| if (containsLivePrototype(child, marked)) return true;
            return false;
        }

        fn markGarbage(self: *Self, extra_values: []const Value, extra_cells: []const *Cell, minor: bool, trace_strings: bool) !void {
            _ = self.heap();
            const Collector = @import("collector.zig").Collector(Value, Function, Cell, TableType);
            const allocator = self.allocator;
            var marks = Collector.init(allocator);
            defer marks.deinit();
            marks.trace_strings = trace_strings and self.string_store != null and self.string_store.?.collectible.count() != 0;
            if (minor) {
                // Trace old objects as roots. This includes all old-to-young
                // edges, including writes made by native library functions.
                inline for (.{ .thread, .table, .function, .userdata }, .{ self.threads, self.tables, self.functions, self.userdatas }) |tag, objects| {
                    for (objects.items[0..self.generations.get(tag).old]) |object|
                        try marks.value(@unionInit(Value, @tagName(tag), object));
                }
                for (self.cells.items[0..self.generations.get(.cell).old]) |cell| try marks.cell(cell);
            }
            for (self.userdatas.items) |file| {
                if (file.open_pending) try marks.value(.{ .userdata = file });
            }
            for (extra_values) |value| try marks.value(value);
            var handles = self.host_handles.valueIterator();
            while (handles.next()) |value| try marks.value(value.*);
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

            for (self.pending_finalizers.items) |table| try marks.value(.{ .table = table });
            try marks.trace();
            // Preflight every removal before mutating anything. This also
            // handles reachable host-owned tables referencing owned objects.
            var removals: std.ArrayList(struct { table: *TableType, key: Value }) = .empty;
            defer removals.deinit(allocator);
            var candidates: std.ArrayList(*TableType) = .empty;
            defer candidates.deinit(allocator);
            for (self.finalizers.items) |table| {
                if (!marks.tables.contains(table)) try candidates.append(allocator, table);
            }
            if (candidates.items.len != 0) try collection_tripwire.check(.finalizer_queue);
            try self.pending_finalizers.ensureUnusedCapacity(self.heap(), candidates.items.len);
            // Weak values disappear before resurrection. Weak keys survive
            // while their objects await finalization.
            if (candidates.items.len != 0) {
                var weak_tables = marks.tables.keyIterator();
                while (weak_tables.next()) |pointer| {
                    const table = pointer.*;
                    if (!Collector.weakMode(table).values) continue;
                    const before = removals.items.len;
                    var entries = table.entries.iterator();
                    while (entries.next()) |entry| {
                        if (!marks.isMarked(entry.value_ptr.*))
                            try removals.append(allocator, .{ .table = table, .key = entry.key_ptr.* });
                    }
                    try table.prepareRemovals(@intCast(removals.items.len - before));
                }
                for (candidates.items) |table| try marks.value(.{ .table = table });
                try marks.trace();
            }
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
            const count = self.threads.items.len + self.tables.items.len + self.functions.items.len + self.cells.items.len + self.userdatas.items.len;
            try collection_tripwire.check(.sweep_queue);
            try self.sweep_queue.ensureUnusedCapacity(allocator, count);
            for (removals.items) |entry| try entry.table.set(entry.key, .nil);

            if (candidates.items.len != 0) {
                var kept: usize = 0;
                var queued: usize = 0;
                for (self.finalizers.items) |table| {
                    if (queued < candidates.items.len and table == candidates.items[queued]) {
                        self.pending_finalizers.appendAssumeCapacity(table);
                        queued += 1;
                    } else {
                        self.finalizers.items[kept] = table;
                        kept += 1;
                    }
                }
                self.finalizers.shrinkRetainingCapacity(kept);
            }

            if (marks.trace_strings) {
                var live_tables = marks.tables.keyIterator();
                while (live_tables.next()) |ptr| {
                    var it = ptr.*.entries.iterator();
                    while (it.next()) |entry| {
                        if (entry.key_ptr.* == .string) try marks.value(entry.key_ptr.*);
                        if (entry.value_ptr.* == .string) try marks.value(entry.value_ptr.*);
                    }
                }
            }
            var clean_tables = marks.tables.keyIterator();
            while (clean_tables.next()) |ptr| {
                const table = ptr.*;
                var it = table.removed.keyIterator();
                while (it.next()) |key| {
                    const dead_string = marks.trace_strings and key.* == .string and
                        self.string_store.?.collectible.contains(@intFromPtr(key.string.ptr)) and
                        !marks.live_strings.contains(@intFromPtr(key.string.ptr));
                    if (dead_string or !marks.isMarked(key.*)) table.forgetRemoved(key.*);
                }
                table.releaseEmptyStorage();
            }
            self.partition(.thread, &self.threads, marks.threads, minor);
            self.partition(.table, &self.tables, marks.tables, minor);
            self.partition(.function, &self.functions, marks.functions, minor);
            self.partition(.cell, &self.cells, marks.cells, minor);
            self.partition(.userdata, &self.userdatas, marks.userdatas, minor);
            if (marks.trace_strings) {
                _ = self.sweep(std.math.maxInt(usize));
                const store = self.string_store.?;
                store.sweepResults(marks.live_strings);
            }
            if (trace_strings) {
                var i = self.code_arenas.items.len;
                while (i != 0) {
                    i -= 1;
                    const retained = self.code_arenas.items[i];
                    if (retained.executing) |active| if (active.*) continue;
                    const root = retained.root orelse continue;
                    if (containsLivePrototype(root, marks.prototypes)) continue;
                    var code = self.code_arenas.swapRemove(i);
                    self.code_budget += code.arena.queryCapacity();
                    code.arena.deinit();
                }
            }
            self.tracked.allocation_debt = 0;
        }
    };
}

test "closure allocation rolls back heap ownership and budget at each tripwire" {
    const vm = @import("vm.zig");
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const proto: vm.Prototype = .{
        .code = &.{},
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 2,
        .child_count = 0,
    };
    const first = try env.newFunction(&proto);
    const budget = env.closure_budget;
    const bytes = env.tracked.bytes;
    inline for (std.meta.tags(closure_tripwire.FailPoint)) |point| {
        closure_tripwire.errorAlways(point, error.OutOfMemory);
        defer closure_tripwire.reset();
        try std.testing.expectError(error.OutOfMemory, env.newFunction(&proto));
        try closure_tripwire.end(.reset);
        try std.testing.expectEqual(bytes, env.tracked.bytes);
        try std.testing.expectEqual(budget, env.closure_budget);
        try std.testing.expectEqualSlices(*vm.Closure, &.{first}, env.functions.items);
    }
    const second = try env.newFunction(&proto);
    try std.testing.expectEqualSlices(*vm.Closure, &.{ first, second }, env.functions.items);
}

test "collection preflight preserves weak entries and pending finalizer order on failure" {
    const vm = @import("vm.zig");
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const weak = try env.newTable();
    const mode = try env.newTable();
    try mode.set(.{ .string = "__mode" }, .{ .string = "v" });
    try env.setTableMetatable(weak, mode);
    const victim = try env.newTable();
    const meta = try env.newTable();
    try meta.set(.{ .string = "__gc" }, .{ .native = struct {
        fn finalize(_: *vm.NativeContext, _: []const vm.Constant) anyerror![]const vm.Constant {
            return &.{};
        }
    }.finalize });
    try env.setTableMetatable(victim, meta);
    const key: vm.Constant = .{ .string = "victim" };
    try weak.set(key, .{ .table = victim });
    const roots = [_]vm.Constant{.{ .table = weak }};
    inline for (std.meta.tags(collection_tripwire.FailPoint)) |point| {
        collection_tripwire.errorAlways(point, error.OutOfMemory);
        defer collection_tripwire.reset();
        try std.testing.expectError(error.OutOfMemory, env.collect(&roots, &.{}));
        try collection_tripwire.end(.reset);
        try std.testing.expectEqual(victim, weak.get(key).table);
        try std.testing.expectEqualSlices(*vm.Table, &.{victim}, env.finalizers.items);
        try std.testing.expectEqual(0, env.pending_finalizers.items.len);
        try std.testing.expectEqual(0, env.sweep_queue.items.len);
    }
    for (0..2) |_| {
        try env.collect(&roots, &.{});
        try std.testing.expect(weak.get(key) == .nil);
        try std.testing.expectEqual(0, env.finalizers.items.len);
        try std.testing.expectEqualSlices(*vm.Table, &.{victim}, env.pending_finalizers.items);
    }
}

test "executing bytecode arenas survive collection and release after their last child" {
    const vm = @import("vm.zig");
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(env.heap());
    defer arena.deinit();
    var root: vm.Prototype = .{ .code = &.{}, .constants = &.{}, .max_stack = 1, .parameter_count = 0, .flags = 0, .upvalue_count = 0, .child_count = 0 };
    const children = try arena.allocator().alloc(vm.Prototype, 1);
    children[0] = root;
    root.children = children;
    root.child_count = 1;
    const budget = env.code_budget;
    defer code_tripwire.reset();
    code_tripwire.errorAlways(.register_arena, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, env.retainExecutingPrototype(&arena, root));
    try code_tripwire.end(.reset);
    try std.testing.expectEqual(0, env.code_arenas.items.len);
    try std.testing.expectEqual(budget, env.code_budget);
    const active = try env.retainExecutingPrototype(&arena, root);
    try env.collectLuaHeap(&.{}, &.{});
    try std.testing.expectEqual(1, env.code_arenas.items.len);
    const closure = try env.newFunction(&children[0]);
    active.* = false;
    try env.collectLuaHeap(&.{.{ .function = closure }}, &.{});
    try std.testing.expectEqual(1, env.code_arenas.items.len);
    try env.collectLuaHeap(&.{}, &.{});
    try std.testing.expectEqual(0, env.code_arenas.items.len);
    try std.testing.expectEqual(budget, env.code_budget);
}

test "a failed warning write propagates before flushing the injected error stream" {
    const vm = @import("vm.zig");
    const Provider = struct {
        const wire = @import("../testing/tripwire.zig").module(enum { write }, error{WriteFailed});
        flushes: usize = 0,

        fn call(raw: *anyopaque, op: vm.Environment.Service, args: []const vm.Constant) anyerror!vm.Constant {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (op) {
                .stderr_write => {
                    try wire.check(.write);
                    try std.testing.expectEqualStrings("warning", args[0].string);
                },
                .stderr_flush => self.flushes += 1,
                else => return error.UnexpectedService,
            }
            return .nil;
        }
    };
    var host: Provider = .{};
    var env: vm.Environment = .{ .allocator = std.testing.allocator, .host = .{ .context = &host }, .service_call = Provider.call, .service_mask = std.math.maxInt(u32) };
    defer env.deinit();
    defer Provider.wire.reset();
    Provider.wire.errorAlways(.write, error.WriteFailed);
    try std.testing.expectError(error.WriteFailed, env.writeErrorOutput("warning"));
    try Provider.wire.end(.reset);
    try std.testing.expectEqual(0, host.flushes);
    try env.writeErrorOutput("warning");
    try std.testing.expectEqual(1, host.flushes);
}
