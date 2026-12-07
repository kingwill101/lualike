//! Allocation accounting used by the native bytecode environment.
//!
//! `Heap` wraps a backing allocator and records requested bytes, allocation
//! pressure, optional call-site traces, and the test-only allocation limit.
//! It is not a garbage collector: freeing an allocation updates accounting,
//! while unreachable Lua objects are reclaimed by `Environment.collect`.
//!
//! The allocator returned by `allocator()` borrows the `Heap`; the heap must
//! outlive every allocation made through that allocator. Allocation failures
//! intentionally pass through unchanged so Tripwire and collection tests can
//! verify cleanup paths.
const std = @import("std");

/// Tracks live requested bytes, including arena backing slabs but not their
/// internal suballocations or the backing allocator's private bookkeeping.
pub const Heap = struct {
    backing: std.mem.Allocator,
    bytes: usize = 0,
    tracing: bool = false,
    /// Cumulative allocated bytes grouped by the allocator caller's address.
    trace: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    /// Allocation pressure since the last successful VM collection. Freeing
    /// objects does not erase pressure; collection resets it at a safe point.
    allocation_debt: usize = 0,
    /// Test-only analogue of Lua 5.5 ltests' allocation count limit.
    allocation_count_limit: ?usize = null,
    const Self = @This();
    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    pub fn allocator(self: *Self) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
    fn permitSizeChange(self: *Self) bool {
        if (comptime !@import("builtin").is_test) return true;
        if (self.allocation_count_limit) |*limit| {
            if (limit.* == 0) return false;
            limit.* -= 1;
        }
        return true;
    }
    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (!self.permitSizeChange()) return null;
        const result = self.backing.rawAlloc(len, alignment, ra) orelse return null;
        self.bytes += len;
        if (self.tracing) {
            if (self.trace.getOrPut(self.backing, ra)) |site| {
                if (!site.found_existing) site.value_ptr.* = 0;
                site.value_ptr.* +|= len;
            } else |_| {}
        }
        self.allocation_debt +|= len;
        return result;
    }
    fn resize(ptr: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (n != mem.len and !self.permitSizeChange()) return false;
        if (!self.backing.rawResize(mem, alignment, n, ra)) return false;
        if (n >= mem.len) {
            self.bytes += n - mem.len;
            self.allocation_debt +|= n - mem.len;
        } else self.bytes -= mem.len - n;
        return true;
    }
    fn remap(ptr: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (n != mem.len and !self.permitSizeChange()) return null;
        const result = self.backing.rawRemap(mem, alignment, n, ra) orelse return null;
        if (n >= mem.len) {
            self.bytes += n - mem.len;
            self.allocation_debt +|= n - mem.len;
        } else self.bytes -= mem.len - n;
        return result;
    }
    fn free(ptr: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.backing.rawFree(mem, alignment, ra);
        self.bytes -= mem.len;
    }
};

test "tracked heap counts only successful allocation, resize, remap, and free" {
    var buffer: [128]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    var tracked: Heap = .{ .backing = fixed.allocator() };
    const allocator = tracked.allocator();
    const bytes = try allocator.alloc(u8, 24);
    try std.testing.expectEqual(@as(usize, 24), tracked.bytes);
    try std.testing.expect(allocator.resize(bytes, 40));
    try std.testing.expectEqual(@as(usize, 40), tracked.bytes);
    const resized: []u8 = bytes.ptr[0..40];
    const remapped = allocator.remap(resized, 48) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 48), tracked.bytes);
    try std.testing.expect(allocator.resize(remapped, 12));
    try std.testing.expectEqual(@as(usize, 12), tracked.bytes);
    const shrunk: []u8 = remapped.ptr[0..12];
    allocator.free(shrunk);
    try std.testing.expectEqual(@as(usize, 0), tracked.bytes);
}

test "failed tracked allocations do not change the count" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var tracked: Heap = .{ .backing = failing.allocator() };
    try std.testing.expectError(error.OutOfMemory, tracked.allocator().alloc(u8, 16));
    try std.testing.expectEqual(@as(usize, 0), tracked.bytes);
}

test "failed tracked resize and remap preserve the count" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    var tracked: Heap = .{ .backing = failing.allocator() };
    const allocator = tracked.allocator();
    const bytes = try allocator.alloc(u8, 24);
    try std.testing.expect(!allocator.resize(bytes, 40));
    try std.testing.expect(allocator.remap(bytes, 48) == null);
    try std.testing.expectEqual(@as(usize, 24), tracked.bytes);
    allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), tracked.bytes);
}
