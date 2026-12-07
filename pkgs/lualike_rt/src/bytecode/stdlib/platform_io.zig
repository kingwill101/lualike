//! Native stream operations using the target libc's types and constants.
const std = @import("std");
const builtin = @import("builtin");
const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("errno.h");
});

// Some target headers declare a variable, others define a macro that
// translate-c exposes as an inline accessor.
fn streamPointer(stream: anytype) ?*anyopaque {
    return @ptrCast(if (@typeInfo(@TypeOf(stream)) == .@"fn") stream() else stream);
}

/// Numeric identity stored in portable userdata for a borrowed native file.
pub fn fileIdentity(file: std.Io.File) u64 {
    return if (builtin.os.tag == .windows) @intFromPtr(file.handle) else @intCast(file.handle);
}

pub fn standardStream(fd: c_int) ?*anyopaque {
    if (builtin.os.tag == .windows) {
        if (fd < 0 or fd > 2) return null;
        return @ptrCast(c.__acrt_iob_func(@intCast(fd)));
    }
    return switch (fd) {
        0 => streamPointer(c.stdin),
        1 => streamPointer(c.stdout),
        2 => streamPointer(c.stderr),
        else => null,
    };
}

/// Flush the same buffered process stream used by Lua file writes.
pub fn writeStandardStream(fd: c_int, bytes: []const u8) !void {
    const stream: *c.FILE = @ptrCast(@alignCast(standardStream(fd) orelse return error.OutputFailed));
    if (c.fwrite(bytes.ptr, 1, bytes.len, stream) != bytes.len or c.fflush(stream) != 0)
        return error.OutputFailed;
}

/// Read from the same buffered stdin used by io.read and numeric lookahead.
pub fn readStdin(dest: []u8) !usize {
    return readStream(standardStream(0) orelse return error.ReadFailed, dest);
}

pub fn readStream(raw: *anyopaque, dest: []u8) error{ReadFailed}!usize {
    const stream: *c.FILE = @ptrCast(@alignCast(raw));
    const count = c.fread(dest.ptr, 1, dest.len, stream);
    if (c.ferror(stream) != 0) return error.ReadFailed;
    return count;
}

pub const OpenResult = union(enum) {
    stream: *anyopaque,
    errno: c_int,

    fn fromFile(file: ?*c.FILE) OpenResult {
        return if (file) |stream| .{ .stream = @ptrCast(stream) } else .{ .errno = lastError() };
    }
};

/// Lua paths are byte strings on POSIX and WTF-8 on Windows.
pub fn openPath(allocator: std.mem.Allocator, path: []const u8, mode: []const u8) !OpenResult {
    const name = std.mem.sliceTo(path, 0);
    const flags = std.mem.sliceTo(mode, 0);
    if (builtin.os.tag == .windows) {
        const wide_name = std.unicode.wtf8ToWtf16LeAllocZ(allocator, name) catch |err| switch (err) {
            error.InvalidWtf8 => return .{ .errno = c.EINVAL },
            else => return err,
        };
        defer allocator.free(wide_name);
        const wide_flags = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, flags);
        defer allocator.free(wide_flags);
        return OpenResult.fromFile(c._wfopen(wide_name.ptr, wide_flags.ptr));
    }
    const name_z = try allocator.dupeZ(u8, name);
    defer allocator.free(name_z);
    const flags_z = try allocator.dupeZ(u8, flags);
    defer allocator.free(flags_z);
    return OpenResult.fromFile(c.fopen(name_z.ptr, flags_z.ptr));
}

/// Single-byte lookahead over a borrowed CRT stream. Restore any delimiter
/// when the caller returns the stream to another read format.
pub const ByteInput = struct {
    stream: *anyopaque,
    pending: ?u8 = null,

    pub fn peekByte(self: *ByteInput) std.Io.Reader.Error!u8 {
        if (self.pending) |byte| return byte;
        const stream: *c.FILE = @ptrCast(@alignCast(self.stream));
        const byte = c.fgetc(stream);
        if (byte < 0) return if (c.ferror(stream) != 0) error.ReadFailed else error.EndOfStream;
        self.pending = @intCast(byte);
        return self.pending.?;
    }

    pub fn toss(self: *ByteInput, count: usize) void {
        std.debug.assert(count == 1 and self.pending != null);
        self.pending = null;
    }

    pub fn release(self: *ByteInput) void {
        if (self.pending) |byte| {
            _ = c.ungetc(byte, @ptrCast(@alignCast(self.stream)));
            self.pending = null;
        }
    }
};

pub fn readLine(allocator: std.mem.Allocator, stream: *anyopaque, keep_newline: bool) !?[]u8 {
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);
    while (true) {
        const byte = c.fgetc(@ptrCast(@alignCast(stream)));
        if (byte < 0) {
            if (buffer.items.len == 0) return null;
            break;
        }
        if (byte == '\n') {
            if (keep_newline) try buffer.append(allocator, '\n');
            break;
        }
        try buffer.append(allocator, @intCast(byte));
    }
    return try buffer.toOwnedSlice(allocator);
}

pub fn lastError() c_int {
    return std.c._errno().*;
}

pub fn setBuffer(stream: *anyopaque, mode: c_int, size: usize, default_size: c_int) c_int {
    const modes = [_]c_int{ c._IONBF, c._IOFBF, c._IOLBF };
    return c.setvbuf(@ptrCast(@alignCast(stream)), null, modes[@intCast(mode)], if (default_size != 0) c.BUFSIZ else size);
}

pub fn seek(stream: *anyopaque, origin: c_int, offset: i64, position: *i64) c_int {
    const file: *c.FILE = @ptrCast(@alignCast(stream));
    const origins = [_]c_int{ c.SEEK_SET, c.SEEK_CUR, c.SEEK_END };
    const whence = origins[@intCast(origin)];
    if (builtin.os.tag == .windows) {
        if (c._fseeki64(file, offset, whence) != 0) return lastError();
        position.* = c._ftelli64(file);
    } else {
        const off = std.math.cast(c.off_t, offset) orelse return c.EOVERFLOW;
        if (c.fseeko(file, off, whence) != 0) return lastError();
        position.* = c.ftello(file);
    }
    return if (position.* < 0) lastError() else 0;
}

test "buffered stream reads share lookahead, preserve bytes and report EOF" {
    const file = c.tmpfile() orelse return error.OpenFailed;
    defer _ = c.fclose(file);
    const bytes = [_]u8{ 0xff, 0, 42 };
    try std.testing.expectEqual(bytes.len, c.fwrite(&bytes, 1, bytes.len, file));
    c.rewind(file);
    var input: ByteInput = .{ .stream = file };
    try std.testing.expectEqual(0xff, try input.peekByte());
    input.release();
    var dest: [4]u8 = undefined;
    try std.testing.expectEqual(0, try readStream(file, dest[0..0]));
    try std.testing.expectEqual(3, try readStream(file, &dest));
    try std.testing.expectEqualSlices(u8, &bytes, dest[0..3]);
    try std.testing.expectEqual(0, try readStream(file, &dest));
}
