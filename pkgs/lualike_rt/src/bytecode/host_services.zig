//! Optional providers owned by the embedder for the lifetime of its VM.
//!
//! The bytecode engine uses this table instead of reaching directly into Dart,
//! libc, or an operating-system filesystem. Each callback receives the
//! embedder's opaque `context`, and callback-owned buffers are borrowed only
//! for the duration promised by the individual field's contract.
//!
//! A missing provider is a capability error, not permission to use a hidden
//! platform fallback. This keeps pure-Zig, Dart-hosted, and restricted/WASM
//! sessions behaviorally explicit.
const std = @import("std");

const file_tripwire = @import("../testing/tripwire.zig").module(enum { copy_contents }, error{OutOfMemory});

/// Operations that an embedder may provide to the bytecode VM.
pub const Service = enum(u5) { module_file, stdout_write, stdout_flush, stdin_read, wall_clock, stdin_seek, stdout_seek, stderr_write, stderr_flush, stderr_seek, file_open, file_tmp, file_read, file_write, file_flush, file_seek, file_buffer, file_close, stdin_buffer, stdout_buffer, stderr_buffer, path_remove, path_rename };
/// Host callbacks and their session-scoped opaque context.
pub const HostServices = struct {
    cancelled: bool = false,
    context: ?*anyopaque = null,
    /// Borrowed file contents remain valid until the next provider call.
    virtual_file: ?*const fn ([*]const u8, usize, *usize) callconv(.c) ?[*]const u8 = null,
    /// Returns the required number of UTF-16 units or a negative error.
    case_map: ?*const fn (c_int, ?[*]u16, c_int, [*]const u16, c_int) callconv(.c) c_int = null,
    /// Copies a virtual file into `allocator` ownership.
    ///
    /// The callback's returned pointer is borrowed only until the callback
    /// returns. Embedded NULs in paths are rejected before the callback runs,
    /// and files larger than `limit` are rejected before copying.
    pub fn readVirtual(self: HostServices, allocator: std.mem.Allocator, path: []const u8, limit: usize) !?[]u8 {
        if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        const lookup = self.virtual_file orelse return null;
        var len: usize = 0;
        const bytes = lookup(path.ptr, path.len, &len) orelse return null;
        return try copyContents(allocator, bytes, len, limit);
    }
};

/// Validate the provider's byte count before forming a slice of borrowed storage.
/// Copies an embedder-owned byte range after applying the runtime size limit.
pub fn copyContents(allocator: std.mem.Allocator, bytes: [*]const u8, len: usize, limit: usize) ![]u8 {
    if (len > limit) return error.FileTooLarge;
    try file_tripwire.check(.copy_contents);
    return allocator.dupe(u8, bytes[0..len]);
}

test "module file providers validate paths before dispatch and return owned bytes" {
    const vm = @import("vm.zig");
    const Provider = struct {
        bytes: [3]u8 = .{ 0xff, 0, 42 },
        calls: usize = 0,
        fn call(raw: *anyopaque, op: Service, args: []const vm.Constant) anyerror!vm.Constant {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            try std.testing.expectEqual(Service.module_file, op);
            try std.testing.expectEqualStrings("mod", args[0].string);
            return .{ .string = &self.bytes };
        }
    };
    var provider: Provider = .{};
    var env: vm.Environment = .{ .allocator = std.testing.allocator, .service_call = Provider.call, .host = .{ .context = &provider }, .service_mask = @as(u32, 1) << @intFromEnum(Service.module_file) };
    defer env.deinit();
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidPath, env.readHostFile(allocator, "mod\x00suffix", 3));
    try std.testing.expectEqual(0, provider.calls);
    try std.testing.expectError(error.FileTooLarge, env.readHostFile(allocator, "mod", 2));
    defer file_tripwire.reset();
    file_tripwire.errorAlways(.copy_contents, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, env.readHostFile(allocator, "mod", 3));
    try file_tripwire.end(.reset);
    const owned = (try env.readHostFile(allocator, "mod", 3)).?;
    defer allocator.free(owned);
    provider.bytes[0] = 1;
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0, 42 }, owned);
}
