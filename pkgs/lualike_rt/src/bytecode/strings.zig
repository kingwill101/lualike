//! Session-owned immutable byte strings with Lua-style short-string interning.
const std = @import("std");

pub const short_string_limit = 40;

/// Owns all returned bytes until deinit. Short strings are canonicalized by
/// content; long strings are distinct for each create() unless own() is given
/// the exact slice already owned by this store.
pub const StringStore = struct {
    allocator: std.mem.Allocator,
    byte_limit: usize,
    bytes_used: usize = 0,
    allocations: std.ArrayList([]u8) = .empty,
    short_strings: std.StringHashMapUnmanaged([]const u8) = .empty,
    collectible: std.AutoHashMapUnmanaged(usize, void) = .empty,
    owned_slices: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    pub const Checkpoint = struct { count: usize, bytes_used: usize };

    /// Only for construction that has not published values or called Lua.
    pub fn checkpoint(self: *const StringStore) Checkpoint {
        return .{ .count = self.allocations.items.len, .bytes_used = self.bytes_used };
    }
    pub fn rollback(self: *StringStore, point: Checkpoint) void {
        while (self.allocations.items.len > point.count) {
            const allocation = self.allocations.pop().?;
            const bytes = allocation[0 .. allocation.len - 1];
            if (bytes.len <= short_string_limit) _ = self.short_strings.remove(bytes);
            _ = self.collectible.remove(@intFromPtr(bytes.ptr));
            _ = self.owned_slices.remove(@intFromPtr(bytes.ptr));
            self.allocator.free(allocation);
        }
        self.bytes_used = point.bytes_used;
    }

    pub fn init(allocator: std.mem.Allocator, byte_limit: usize) StringStore {
        return .{ .allocator = allocator, .byte_limit = byte_limit };
    }

    pub fn deinit(self: *StringStore) void {
        for (self.allocations.items) |allocation| self.allocator.free(allocation);
        self.allocations.deinit(self.allocator);
        self.short_strings.deinit(self.allocator);
        self.collectible.deinit(self.allocator);
        self.owned_slices.deinit(self.allocator);
        self.* = undefined;
    }

    /// Reports whether this exact pointer and slice length are owned here.
    pub fn owns(self: *const StringStore, bytes: []const u8) bool {
        return if (self.owned_slices.get(@intFromPtr(bytes.ptr))) |length|
            length == bytes.len
        else
            false;
    }

    /// Ensure a slice is owned by this store. Exact owned slices pass through;
    /// equal short strings are interned, while external long strings are copied.
    pub fn own(self: *StringStore, bytes: []const u8) ![]const u8 {
        if (self.owns(bytes)) return bytes;
        if (bytes.len <= short_string_limit) {
            if (self.short_strings.get(bytes)) |interned| return interned;
        }
        return self.allocate(bytes, bytes.len <= short_string_limit);
    }

    /// Record a newly constructed value. Short results follow the interning
    /// rule; every long result receives fresh immutable storage.
    pub fn create(self: *StringStore, bytes: []const u8) ![]const u8 {
        if (bytes.len <= short_string_limit) {
            if (self.short_strings.get(bytes)) |interned| return interned;
            return self.allocate(bytes, true);
        }
        return self.allocate(bytes, false);
    }

    /// Fresh long native results have Lua reachability rather than host lifetime.
    pub fn ownResult(self: *StringStore, bytes: []const u8) ![]const u8 {
        if (bytes.len <= short_string_limit or self.owns(bytes)) return self.own(bytes);
        try self.collectible.ensureUnusedCapacity(self.allocator, 1);
        const result = try self.allocate(bytes, false);
        self.collectible.putAssumeCapacity(@intFromPtr(result.ptr), {});
        return result;
    }

    pub fn sweepResults(self: *StringStore, live: std.AutoHashMap(usize, void)) void {
        var kept: usize = 0;
        for (self.allocations.items) |allocation| {
            const address = @intFromPtr(allocation.ptr);
            if (!live.contains(address) and self.collectible.remove(address)) {
                _ = self.owned_slices.remove(address);
                self.bytes_used -= allocationCost(allocation.len - 1) catch unreachable;
                self.allocator.free(allocation);
            } else {
                self.allocations.items[kept] = allocation;
                kept += 1;
            }
        }
        self.allocations.shrinkRetainingCapacity(kept);
    }

    fn allocationCost(length: usize) !usize {
        // Charge backing bytes plus the logical allocation/index records.
        // Allocator capacity/overhead is tracked separately by the caller's
        // heap. Empty strings still consume storage and metadata budget.
        return std.math.add(usize, length, 1 + 8 * @sizeOf(usize)) catch error.StringMemoryLimit;
    }

    fn allocate(self: *StringStore, source: []const u8, intern: bool) ![]const u8 {
        const cost = try allocationCost(source.len);
        if (cost > self.byte_limit -| self.bytes_used) return error.StringMemoryLimit;

        // Reserve every index before publishing the allocation. A later OOM
        // therefore cannot leave a partially registered or charged string.
        try self.allocations.ensureUnusedCapacity(self.allocator, 1);
        try self.owned_slices.ensureUnusedCapacity(self.allocator, 1);
        if (intern) try self.short_strings.ensureUnusedCapacity(self.allocator, 1);
        const allocation = try self.allocator.alloc(u8, source.len + 1);
        @memcpy(allocation[0..source.len], source);
        allocation[source.len] = 0;
        const result = allocation[0..source.len];

        self.allocations.appendAssumeCapacity(allocation);
        self.owned_slices.putAssumeCapacity(@intFromPtr(result.ptr), result.len);
        if (intern) self.short_strings.putAssumeCapacity(result, result);
        self.bytes_used += cost;
        return result;
    }
};

test "short strings intern by bytes and long constructions remain distinct" {
    var store = StringStore.init(std.testing.allocator, 4096);
    defer store.deinit();

    const short_a = try store.create("same");
    const short_b = try store.create("same");
    try std.testing.expectEqual(@intFromPtr(short_a.ptr), @intFromPtr(short_b.ptr));

    const long_a = try store.create("01234567890123456789012345678901234567890");
    const long_b = try store.create("01234567890123456789012345678901234567890");
    try std.testing.expectEqualSlices(u8, long_a, long_b);
    try std.testing.expect(@intFromPtr(long_a.ptr) != @intFromPtr(long_b.ptr));
}

test "own recognizes exact owned slices and copies external long strings" {
    var store = StringStore.init(std.testing.allocator, 4096);
    defer store.deinit();
    const original = try store.create("01234567890123456789012345678901234567890");
    try std.testing.expect(store.owns(original));
    const recognized = try store.own(original);
    try std.testing.expectEqual(@intFromPtr(original.ptr), @intFromPtr(recognized.ptr));

    const external = "01234567890123456789012345678901234567890";
    try std.testing.expect(!store.owns(external));
    const copied = try store.own(external);
    try std.testing.expectEqualSlices(u8, external, copied);
    try std.testing.expect(@intFromPtr(external.ptr) != @intFromPtr(copied.ptr));
    try std.testing.expect(@intFromPtr(copied.ptr) != @intFromPtr(original.ptr));
}

test "empty strings are interned and consume bounded metadata" {
    var store = StringStore.init(std.testing.allocator, 4096);
    defer store.deinit();
    const empty_a = try store.create("");
    const empty_b = try store.create("");
    try std.testing.expectEqual(@intFromPtr(empty_a.ptr), @intFromPtr(empty_b.ptr));
    try std.testing.expect(store.bytes_used != 0);
}

test "budget failure does not publish or charge a string" {
    var store = StringStore.init(std.testing.allocator, 0);
    defer store.deinit();
    try std.testing.expectError(error.StringMemoryLimit, store.create(""));
    try std.testing.expectEqual(@as(usize, 0), store.allocations.items.len);
    try std.testing.expectEqual(@as(usize, 0), store.bytes_used);
}

test "allocator failure leaves all string indexes and accounting unchanged" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var store = StringStore.init(failing.allocator(), 4096);
    defer store.deinit();

    try std.testing.expectError(error.OutOfMemory, store.create("short"));
    try std.testing.expectEqual(@as(usize, 0), store.allocations.items.len);
    try std.testing.expectEqual(@as(usize, 0), store.owned_slices.count());
    try std.testing.expectEqual(@as(usize, 0), store.short_strings.count());
    try std.testing.expectEqual(@as(usize, 0), store.bytes_used);

    failing.fail_index = std.math.maxInt(usize);
    const recovered = try store.create("short");
    try std.testing.expectEqualStrings("short", recovered);
    try std.testing.expectEqual(@as(usize, 1), store.allocations.items.len);
}

test "every allocation failure preserves published string identity" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var store = StringStore.init(allocator, 4096);
            defer store.deinit();
            const original = try store.create("existing");
            const before = store.bytes_used;
            _ = store.create("a long string whose construction must not disturb the existing value") catch |err| {
                try std.testing.expectEqual(before, store.bytes_used);
                try std.testing.expectEqual(@as(usize, 1), store.allocations.items.len);
                try std.testing.expect(store.owns(original));
                try std.testing.expectEqualStrings("existing", original);
                return err;
            };
            try std.testing.expectEqual(@intFromPtr(original.ptr), @intFromPtr((try store.own("existing")).ptr));
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "unpublished literal construction can roll back without changing existing strings" {
    var store = StringStore.init(std.testing.allocator, 4096);
    defer store.deinit();
    const existing = try store.own("existing");
    const point = store.checkpoint();
    _ = try store.create("new short");
    _ = try store.create("a new long string created during an uncommitted code load");
    store.rollback(point);
    try std.testing.expectEqual(point.bytes_used, store.bytes_used);
    try std.testing.expectEqual(point.count, store.allocations.items.len);
    try std.testing.expect(!store.short_strings.contains("new short"));
    try std.testing.expect(store.owns(existing));
    try std.testing.expectEqual(@intFromPtr(existing.ptr), @intFromPtr((try store.own("existing")).ptr));
}
