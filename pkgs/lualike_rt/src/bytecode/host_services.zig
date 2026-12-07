//! Optional providers owned by the embedder for the lifetime of its VM.
const std = @import("std");

pub const Service = enum(u5) { module_file, stdout_write, stdout_flush, stdin_read, wall_clock, stdin_seek, stdout_seek, stderr_write, stderr_flush, stderr_seek, file_open, file_tmp, file_read, file_write, file_flush, file_seek, file_buffer, file_close, stdin_buffer, stdout_buffer, stderr_buffer, path_remove, path_rename };
pub const HostServices = struct {
    cancelled: bool = false,
    context: ?*anyopaque = null,
    /// Borrowed file contents remain valid until the next provider call.
    virtual_file: ?*const fn ([*]const u8, usize, *usize) callconv(.c) ?[*]const u8 = null,
    /// Returns the required number of UTF-16 units or a negative error.
    case_map: ?*const fn (c_int, ?[*]u16, c_int, [*]const u16, c_int) callconv(.c) c_int = null,
    pub fn readVirtual(self: HostServices, allocator: std.mem.Allocator, path: []const u8, limit: usize) !?[]u8 {
        const lookup = self.virtual_file orelse return null;
        if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
        var len: usize = 0;
        const bytes = lookup(path.ptr, path.len, &len) orelse return null;
        if (len > limit) return error.FileTooLarge;
        return try allocator.dupe(u8, bytes[0..len]);
    }
};
