//! Heap-backed Lua tables for the native bytecode VM.
//!
//! Tables combine array-like integer keys with hash-like keys and may carry a
//! metatable. Their storage is owned by the environment heap. Table operations
//! borrow keys and values for the duration of the operation; values that are
//! inserted into a table must be retained according to the environment's
//! ownership rules.
//!
//! This module implements table representation and raw access. Metamethod
//! dispatch belongs to the VM and standard-library layers so the table
//! container remains independent of call-frame policy.
const std = @import("std");

const insert_tripwire = @import("../testing/tripwire.zig").module(enum { copy_value, publish_entry }, error{OutOfMemory});

/// Produces the table type for a VM value representation.
///
/// Entries are stored in a hash map with explicit accounting for reserved
/// slots, removed-key cursors, and copied string keys/values. The table does
/// not perform metamethod dispatch; callers in the VM decide whether a raw
/// lookup should be followed by `__index` or `__newindex`.
pub fn Table(comptime Value: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        budget: *usize,
        string_store: ?*@import("strings.zig").StringStore = null,
        metatable: ?*Self = null,
        finalizer_registered: bool = false,
        entries: std.HashMapUnmanaged(Value, Value, KeyContext, 80) = .empty,
        // A removed key remains a valid `next` cursor until a new-key insertion.
        // Addresses identify positions in the unchanged entries allocation;
        // retained pointer keys are opaque here, not GC roots.
        removed: std.HashMapUnmanaged(Value, usize, KeyContext, 80) = .empty,
        removed_bytes: usize = 0,
        deletions_since_rehash: u32 = 0,
        reserved_slots: usize = 0,
        const entry_cost = 2 * @sizeOf(Value);
        const removed_cost = @sizeOf(Value) + @sizeOf(usize);

        const KeyContext = struct {
            pub fn hash(_: @This(), key: Value) u64 {
                return switch (key) {
                    .nil => 0,
                    .boolean => |b| if (b) 1 else 2,
                    .integer => |i| std.hash.Wyhash.hash(3, std.mem.asBytes(&i)),
                    .number => |n| std.hash.Wyhash.hash(4, std.mem.asBytes(&n)),
                    .string => |s| std.hash.Wyhash.hash(5, s),
                    .table => |t| blk: {
                        const address = @intFromPtr(t);
                        break :blk std.hash.Wyhash.hash(6, std.mem.asBytes(&address));
                    },
                    .function => |f| blk: {
                        const address = @intFromPtr(f);
                        break :blk std.hash.Wyhash.hash(7, std.mem.asBytes(&address));
                    },
                    .native => |f| blk: {
                        const address = @intFromPtr(f);
                        break :blk std.hash.Wyhash.hash(8, std.mem.asBytes(&address));
                    },
                    .light_userdata => |address| std.hash.Wyhash.hash(9, std.mem.asBytes(&address)),
                    .userdata => |ptr| blk: {
                        const address = @intFromPtr(ptr);
                        break :blk std.hash.Wyhash.hash(10, std.mem.asBytes(&address));
                    },
                    .thread => |ptr| blk: {
                        const address = @intFromPtr(ptr);
                        break :blk std.hash.Wyhash.hash(11, std.mem.asBytes(&address));
                    },
                };
            }

            pub fn eql(_: @This(), a: Value, b: Value) bool {
                if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
                return switch (a) {
                    .nil => true,
                    .boolean => |v| v == b.boolean,
                    .integer => |v| v == b.integer,
                    .number => |v| v == b.number,
                    .string => |v| std.mem.eql(u8, v, b.string),
                    .table => |v| v == b.table,
                    .function => |v| v == b.function,
                    .native => |v| v == b.native,
                    .light_userdata => |v| v == b.light_userdata,
                    .userdata => |v| v == b.userdata,
                    .thread => |v| v == b.thread,
                };
            }
        };

        /// Applies Lua's integer normalization rule to numeric keys.
        pub fn normalize(key: Value) Value {
            if (key == .number and key.number >= -0x1p63 and key.number < 0x1p63 and
                @trunc(key.number) == key.number)
                return .{ .integer = @intFromFloat(key.number) };
            return key;
        }

        fn stringSize(value: Value) usize {
            return if (value == .string) value.string.len else 0;
        }

        fn chargedStringSize(self: *Self, value: Value) usize {
            return if (self.string_store == null) stringSize(value) else 0;
        }

        fn copy(self: *Self, value: Value) !Value {
            if (value != .string) return value;
            if (self.string_store) |store| return .{ .string = try store.own(value.string) };
            return .{ .string = try self.allocator.dupe(u8, value.string) };
        }

        fn free(self: *Self, value: Value) void {
            if (value == .string and self.string_store == null) self.allocator.free(value.string);
        }

        /// Releases entries, removed-key cursors, and reserved backing storage.
        pub fn deinit(self: *Self) void {
            var iterator = self.entries.iterator();
            while (iterator.next()) |entry| {
                self.budget.* += entry_cost + self.chargedStringSize(entry.key_ptr.*) + self.chargedStringSize(entry.value_ptr.*);
                self.free(entry.key_ptr.*);
                self.free(entry.value_ptr.*);
            }
            self.entries.deinit(self.allocator);
            self.clearRemoved();
            self.removed.deinit(self.allocator);
            self.budget.* += self.reserved_slots * entry_cost;
        }

        /// Reserve actual backing storage without adding logical entries.
        /// Prepaid entry credits are consumed by subsequent inserts.
        pub fn reserve(self: *Self, total: usize) !void {
            const current = @as(usize, self.entries.count()) + self.reserved_slots;
            if (total <= current) return;
            const extra = total - current;
            if (total > std.math.maxInt(u32) or
                extra > (self.budget.* + self.removed_bytes) / entry_cost)
                return error.TableMemoryLimit;
            try self.entries.ensureTotalCapacity(self.allocator, @intCast(total));
            self.clearRemoved();
            self.budget.* -= extra * entry_cost;
            self.reserved_slots += extra;
        }

        /// Returns empty backing storage and its budget credit to the table.
        pub fn releaseEmptyStorage(self: *Self) void {
            if (self.entries.count() == 0 and self.reserved_slots == 0) self.entries.clearAndFree(self.allocator);
            if (self.removed.count() == 0) self.removed.clearAndFree(self.allocator);
        }

        /// Drops a deleted-key cursor and refunds its accounting cost.
        pub fn forgetRemoved(self: *Self, key: Value) void {
            if (self.removed.fetchRemove(key)) |entry| {
                const cost = removed_cost + self.chargedStringSize(entry.key);
                self.removed_bytes -= cost;
                self.budget.* += cost;
                self.free(entry.key);
            }
        }

        fn clearRemoved(self: *Self) void {
            var iterator = self.removed.keyIterator();
            while (iterator.next()) |key| {
                self.budget.* += removed_cost + self.chargedStringSize(key.*);
                self.free(key.*);
            }
            self.removed.clearRetainingCapacity();
            self.removed_bytes = 0;
        }

        /// Collection preflights all deletion storage before removing any edge.
        pub fn prepareRemovals(self: *Self, count: u32) !void {
            try self.removed.ensureUnusedCapacity(self.allocator, count);
        }

        /// Returns a borrowed value. Execution must copy string results before
        /// mutating tables again; the caller's result budget bounds those copies.
        pub fn get(self: *Self, key: Value) Value {
            if (key == .nil or (key == .number and std.math.isNan(key.number))) return .nil;
            return self.entries.get(normalize(key)) orelse .nil;
        }

        /// Returns the next key/value pair after `key` for `next`/`pairs`.
        ///
        /// The key is a borrowed logical value. A missing key that is not nil
        /// is an invalid cursor, matching Lua's iteration error behavior.
        pub fn next(self: *Self, key: Value) !?struct { key: Value, value: Value } {
            const cursor: ?usize = if (key == .nil) null else blk: {
                const normalized = normalize(key);
                if (self.entries.getEntry(normalized)) |entry| break :blk @intFromPtr(entry.key_ptr);
                break :blk self.removed.get(normalized) orelse return error.InvalidNextKey;
            };
            var iterator = self.entries.iterator();
            while (iterator.next()) |entry| {
                if (cursor == null or @intFromPtr(entry.key_ptr) > cursor.?)
                    return .{ .key = entry.key_ptr.*, .value = entry.value_ptr.* };
            }
            return null;
        }

        /// Inserts, replaces, or removes an entry.
        ///
        /// Removal storage is preflighted before the old entry is detached.
        /// New key/value copies are made before publication so an allocation
        /// failure cannot expose a half-written entry.
        pub fn set(self: *Self, raw_key: Value, value: Value) !void {
            if (raw_key == .nil) return error.NilTableKey;
            if (raw_key == .number and std.math.isNan(raw_key.number)) return error.NaNTableKey;
            const key = normalize(raw_key);
            if (value == .nil) {
                const entry = self.entries.getEntry(key) orelse return;
                const cursor = @intFromPtr(entry.key_ptr);
                try self.prepareRemovals(1);
                const old = self.entries.fetchRemove(key).?;
                self.deletions_since_rehash +|= 1;
                self.removed.putAssumeCapacity(old.key, cursor);
                self.removed_bytes += removed_cost + self.chargedStringSize(old.key);
                self.budget.* += entry_cost - removed_cost + self.chargedStringSize(old.value);
                self.free(old.value);
                return;
            }
            if (self.entries.getPtr(key)) |slot| {
                const old_size = self.chargedStringSize(slot.*);
                const new_size = self.chargedStringSize(value);
                if (new_size > self.budget.* + old_size) return error.TableMemoryLimit;
                const owned = try self.copy(value);
                self.free(slot.*);
                slot.* = owned;
                self.budget.* = self.budget.* + old_size - new_size;
            } else {
                const prepaid = self.reserved_slots != 0;
                const cost = (if (prepaid) @as(usize, 0) else entry_cost) + self.chargedStringSize(key) + self.chargedStringSize(value);
                if (cost > self.budget.* + self.removed_bytes) return error.TableMemoryLimit;
                const owned_key = try self.copy(key);
                errdefer self.free(owned_key);
                try insert_tripwire.check(.copy_value);
                const owned_value = try self.copy(value);
                errdefer self.free(owned_value);
                try insert_tripwire.check(.publish_entry);
                try self.entries.put(self.allocator, owned_key, owned_value);
                // Lua does not promise traversal stability when new keys are
                // added. Discard cursors before a future entries relocation.
                self.clearRemoved();
                // Repeated insertion and deletion of fresh keys can fill the
                // probe sequence with tombstones. Rebuild only after a new key
                // has committed, when deleted-key cursor addresses expire.
                if (self.deletions_since_rehash >= self.entries.capacity() / 2) {
                    self.entries.rehash(KeyContext{});
                    self.deletions_since_rehash = 0;
                }
                self.budget.* -= cost;
                if (prepaid) self.reserved_slots -= 1;
            }
        }

        /// Publish an environment-owned module to both package.loaded and _G.
        /// Prepare the global slot first so its final assignment cannot fail.
        pub fn registerModule(globals: *Self, loaded: *Self, name: []const u8, module: *Self) !void {
            std.debug.assert(globals != loaded and globals.string_store == loaded.string_store);
            const store = globals.string_store.?;
            const checkpoint = store.checkpoint();
            errdefer store.rollback(checkpoint);
            const key: Value = .{ .string = name };
            const value: Value = .{ .table = module };
            if (globals.entries.getPtr(key)) |slot| {
                try loaded.set(key, value);
                slot.* = value;
                return;
            }
            const owned_key = try globals.copy(key);
            const previous_slots = globals.reserved_slots;
            try globals.reserve(@as(usize, globals.entries.count()) + 1);
            errdefer if (globals.reserved_slots > previous_slots) {
                globals.reserved_slots -= 1;
                globals.budget.* += entry_cost;
            };
            try loaded.set(owned_key, value);
            globals.entries.putAssumeCapacity(owned_key, value);
            globals.clearRemoved();
            globals.reserved_slots -= 1;
        }

        /// A valid Lua border, not a count of entries in a sparse table.
        /// Computes a valid Lua table border for the raw integer sequence.
        ///
        /// Sparse tables are searched with bounded exponential probing followed
        /// by binary search; this is not the number of entries in the table.
        pub fn length(self: *Self) i64 {
            if (self.get(.{ .integer = 1 }) == .nil) return 0;
            var low: i64 = 1;
            var high: i64 = 2;
            while (self.get(.{ .integer = high }) != .nil) {
                // Sparse exponential keys must not force an enormous border.
                // Among 1..count+1 there is necessarily an absent key; use the
                // first such border when probing escapes the cardinality bound.
                if (high > self.entries.count()) {
                    var border: i64 = 1;
                    while (self.get(.{ .integer = border + 1 }) != .nil) border += 1;
                    return border;
                }
                low = high;
                if (high == std.math.maxInt(i64)) return high;
                high = if (high > std.math.maxInt(i64) / 2) std.math.maxInt(i64) else high * 2;
            }
            while (high - low > 1) {
                const mid = low + @divTrunc(high - low, 2);
                if (self.get(.{ .integer = mid }) == .nil) high = mid else low = mid;
            }
            return low;
        }
    };
}

test "failed insertion preserves table credits and removed-key cursors" {
    const V = @import("vm.zig").Constant;
    var budget: usize = 4096;
    var table: Table(V) = .{ .allocator = std.testing.allocator, .budget = &budget };
    defer table.deinit();
    try table.reserve(3);
    const old: V = .{ .string = "removed" };
    const keep: V = .{ .string = "live" };
    const key: V = .{ .string = "new" };
    const value: V = .{ .string = "value" };
    try table.set(old, value);
    try table.set(keep, value);
    try table.set(old, .nil);
    const credit = budget;
    const slots = table.reserved_slots;
    const cursor = try table.next(old);
    inline for (std.meta.tags(insert_tripwire.FailPoint)) |point| {
        insert_tripwire.errorAlways(point, error.OutOfMemory);
        defer insert_tripwire.reset();
        try std.testing.expectError(error.OutOfMemory, table.set(key, value));
        try insert_tripwire.end(.reset);
        try std.testing.expectEqualDeep(cursor, try table.next(old));
        try std.testing.expectEqualDeep(value, table.get(keep));
        try std.testing.expect(table.get(key) == .nil);
        try std.testing.expectEqual(credit, budget);
        try std.testing.expectEqual(slots, table.reserved_slots);
    }
    try table.set(key, value);
    try std.testing.expectEqualDeep(value, table.get(key));
    try std.testing.expectEqual(slots - 1, table.reserved_slots);
    try std.testing.expectError(error.InvalidNextKey, table.next(old));
}

test "table churn preserves live entries and deleted-key iteration" {
    const V = @import("vm.zig").Constant;
    var budget: usize = 4096;
    var table: Table(V) = .{ .allocator = std.testing.allocator, .budget = &budget };
    defer table.deinit();
    const keep: V = .{ .string = "live" };
    try table.set(keep, .{ .integer = 42 });
    for (0..256) |i| {
        const key: V = .{ .integer = @intCast(i) };
        try table.set(key, keep);
        try table.set(key, .nil);
        _ = try table.next(key);
        try std.testing.expectEqualDeep(V{ .integer = 42 }, table.get(keep));
    }
    try std.testing.expectEqualDeep(keep, (try table.next(.nil)).?.key);
    try std.testing.expect((try table.next(keep)) == null);
}

test "module registration publishes both bindings together and returns unused slot credits" {
    const vm = @import("vm.zig");
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const loaded = try env.loadedModules();
    const globals = try env.globalTable();
    const module = try env.newTable();
    const key: vm.Constant = .{ .string = "example" ** 8 };
    const strings = (try env.strings()).checkpoint();
    const budget = env.table_budget;
    const credits = globals.reserved_slots;
    defer insert_tripwire.reset();
    insert_tripwire.errorAlways(.publish_entry, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, env.registerModule(key.string, module));
    try insert_tripwire.end(.reset);
    try std.testing.expect(loaded.get(key) == .nil and globals.get(key) == .nil);
    try std.testing.expectEqual(budget, env.table_budget);
    try std.testing.expectEqual(credits, globals.reserved_slots);
    try std.testing.expectEqual(strings, (try env.strings()).checkpoint());
    try globals.set(key, .{ .integer = 7 });
    insert_tripwire.errorAlways(.publish_entry, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, env.registerModule(key.string, module));
    try insert_tripwire.end(.reset);
    try std.testing.expectEqual(7, globals.get(key).integer);
    try std.testing.expect(loaded.get(key) == .nil);
    try env.registerModule(key.string, module);
    try std.testing.expectEqual(module, globals.get(key).table);
    try std.testing.expectEqual(module, loaded.get(key).table);
}
