//! Typed raw table storage for the bytecode VM, without metamethod dispatch.
const std = @import("std");

pub fn Table(comptime Value: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        budget: *usize,
        metatable: ?*Self = null,
        entries: std.HashMapUnmanaged(Value, Value, KeyContext, 80) = .empty,
        const entry_cost = 2 * @sizeOf(Value);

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
                };
            }
        };

        pub fn normalize(key: Value) Value {
            if (key == .number and key.number >= -0x1p63 and key.number < 0x1p63 and
                @trunc(key.number) == key.number)
                return .{ .integer = @intFromFloat(key.number) };
            return key;
        }

        fn stringSize(value: Value) usize {
            return if (value == .string) value.string.len else 0;
        }

        fn copy(self: *Self, value: Value) !Value {
            return if (value == .string)
                .{ .string = try self.allocator.dupe(u8, value.string) }
            else
                value;
        }

        fn free(self: *Self, value: Value) void {
            if (value == .string) self.allocator.free(value.string);
        }

        pub fn deinit(self: *Self) void {
            var iterator = self.entries.iterator();
            while (iterator.next()) |entry| {
                self.budget.* += entry_cost + stringSize(entry.key_ptr.*) + stringSize(entry.value_ptr.*);
                self.free(entry.key_ptr.*);
                self.free(entry.value_ptr.*);
            }
            self.entries.deinit(self.allocator);
        }

        /// Returns a borrowed value. Execution must copy string results before
        /// mutating tables again; the caller's result budget bounds those copies.
        pub fn get(self: *Self, key: Value) Value {
            if (key == .nil or (key == .number and std.math.isNan(key.number))) return .nil;
            return self.entries.get(normalize(key)) orelse .nil;
        }

        pub fn next(self: *Self, key: Value) !?struct { key: Value, value: Value } {
            var found = key == .nil;
            var iterator = self.entries.iterator();
            while (iterator.next()) |entry| {
                if (found) return .{ .key = entry.key_ptr.*, .value = entry.value_ptr.* };
                if (KeyContext.eql(.{}, normalize(key), entry.key_ptr.*)) found = true;
            }
            if (!found) return error.InvalidNextKey;
            return null;
        }

        pub fn set(self: *Self, raw_key: Value, value: Value) !void {
            if (raw_key == .nil) return error.NilTableKey;
            if (raw_key == .number and std.math.isNan(raw_key.number)) return error.NaNTableKey;
            const key = normalize(raw_key);
            if (value == .nil) {
                if (self.entries.fetchRemove(key)) |removed| {
                    self.budget.* += entry_cost + stringSize(removed.key) + stringSize(removed.value);
                    self.free(removed.key);
                    self.free(removed.value);
                }
                return;
            }
            if (self.entries.getPtr(key)) |slot| {
                const old_size = stringSize(slot.*);
                const new_size = stringSize(value);
                if (new_size > self.budget.* + old_size) return error.TableMemoryLimit;
                const owned = try self.copy(value);
                self.free(slot.*);
                slot.* = owned;
                self.budget.* = self.budget.* + old_size - new_size;
            } else {
                const cost = entry_cost + stringSize(key) + stringSize(value);
                if (cost > self.budget.*) return error.TableMemoryLimit;
                const owned_key = try self.copy(key);
                errdefer self.free(owned_key);
                const owned_value = try self.copy(value);
                errdefer self.free(owned_value);
                try self.entries.put(self.allocator, owned_key, owned_value);
                self.budget.* -= cost;
            }
        }

        /// A valid Lua border, not a count of entries in a sparse table.
        pub fn length(self: *Self) i64 {
            if (self.get(.{ .integer = 1 }) == .nil) return 0;
            var low: i64 = 1;
            var high: i64 = 2;
            while (self.get(.{ .integer = high }) != .nil) {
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
