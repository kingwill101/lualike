//! Buffered source-runtime output for files opened in text write mode.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const Output = @This();
const tripwire = @import("../../testing/tripwire.zig").module(enum { create_file, buffer_write, flush }, error{WriteFailed});

allocator: std.mem.Allocator,
writer: std.Io.File.Writer,
buffer: [4096]u8,

pub const Mode = enum { truncate, append };

fn openAppend(allocator: std.mem.Allocator, path: []const u8) !std.Io.File {
    // Zig's createFile(truncate = false) leaves the write position at zero.
    // Request kernel append semantics so independently opened writers coexist.
    const handle = if (windows) blk: {
        const win = std.os.windows;
        const api = struct {
            extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?win.HANDLE) callconv(.winapi) win.HANDLE;
            const file_append_data = 4;
            const share_read_write_delete = 7;
            const open_always = 4;
            const file_attribute_normal = 0x80;
        };
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, path);
        defer allocator.free(wide);
        const file = api.CreateFileW(wide.ptr, api.file_append_data, api.share_read_write_delete, null, api.open_always, api.file_attribute_normal, null);
        if (file == win.INVALID_HANDLE_VALUE) return error.OpenFailed;
        break :blk file;
    } else try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .APPEND = true, .CREAT = true, .CLOEXEC = true }, 0o666);
    return .{ .handle = handle, .flags = .{ .nonblocking = false } };
}

pub fn create(allocator: std.mem.Allocator, path: []const u8, mode: Mode) !*Output {
    const output = try allocator.create(Output);
    errdefer allocator.destroy(output);
    const io = std.Io.Threaded.global_single_threaded.io();
    try tripwire.check(.create_file);
    const name = std.mem.sliceTo(path, 0);
    const file = switch (mode) {
        .truncate => try std.Io.Dir.cwd().createFile(io, name, .{}),
        .append => try openAppend(allocator, name),
    };
    output.* = .{ .allocator = allocator, .writer = undefined, .buffer = undefined };
    output.writer = file.writerStreaming(io, &output.buffer);
    return output;
}

/// Return the number of Lua bytes accepted, including when a later chunk fails.
pub fn write(output: *Output, bytes: []const u8) usize {
    return writeText(&output.writer.interface, bytes);
}

/// Write to a borrowed process handle and drain our local buffer before returning.
pub fn writeProcess(file: std.Io.File, bytes: []const u8) !usize {
    var buffer: [4096]u8 = undefined;
    var writer = file.writerStreaming(std.Io.Threaded.global_single_threaded.io(), &buffer);
    const count = writeText(&writer.interface, bytes);
    try tripwire.check(.flush);
    try writer.interface.flush();
    return count;
}

fn writeText(writer: *std.Io.Writer, bytes: []const u8) usize {
    var consumed: usize = 0;
    while (consumed < bytes.len) {
        const rest = bytes[consumed..];
        const chunk = rest[0..@min(rest.len, writer.buffer.len)];
        const end = if (windows) std.mem.indexOfScalar(u8, chunk, '\n') orelse chunk.len else chunk.len;
        const translated = if (end == 0) "\r\n" else chunk[0..end];
        tripwire.check(.buffer_write) catch break;
        const dest = writer.writableSlice(translated.len) catch break;
        @memcpy(dest, translated);
        consumed += if (end == 0) 1 else end;
    }
    return consumed;
}

pub fn flush(output: *Output) !void {
    try tripwire.check(.flush);
    try output.writer.interface.flush();
}

pub fn close(output: *Output) !void {
    defer output.allocator.destroy(output);
    defer output.writer.file.close(output.writer.io);
    try output.flush();
}

test "source output counts accepted bytes and flushes through failure and retry" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "file", .data = "original" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "file", allocator);
    defer allocator.free(path);
    defer tripwire.reset();
    tripwire.errorAlways(.create_file, error.WriteFailed);
    try std.testing.expectError(error.WriteFailed, create(allocator, path, .truncate));
    try tripwire.end(.reset);
    const original = try tmp.dir.readFileAlloc(std.testing.io, "file", allocator, .limited(16));
    defer allocator.free(original);
    try std.testing.expectEqualStrings("original", original);
    const output = try create(allocator, path, .truncate);
    const bytes = "a" ** 4096 ++ "\n\x00!";
    tripwire.errorAfter(.buffer_write, error.WriteFailed, 1);
    const accepted = output.write(bytes);
    try std.testing.expectEqual(4096, accepted);
    try tripwire.end(.reset);
    try std.testing.expectEqual(bytes.len - accepted, output.write(bytes[accepted..]));
    tripwire.errorAlways(.flush, error.WriteFailed);
    try std.testing.expectError(error.WriteFailed, output.flush());
    try tripwire.end(.reset);
    try output.flush();
    tripwire.errorAlways(.flush, error.WriteFailed);
    try std.testing.expectError(error.WriteFailed, output.close());
    try tripwire.end(.reset);
    const actual = try tmp.dir.readFileAlloc(std.testing.io, "file", allocator, .limited(8192));
    defer allocator.free(actual);
    try std.testing.expectEqualStrings(if (windows) "a" ** 4096 ++ "\r\n\x00!" else bytes, actual);
}

test "source append creates a missing file and honors EOF for each writer" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(dir);
    const path = try std.fs.path.join(allocator, &.{ dir, "append-東京" });
    defer allocator.free(path);
    const first = try create(allocator, path, .append);
    defer first.close() catch unreachable;
    const second = try create(allocator, path, .append);
    defer second.close() catch unreachable;
    try std.testing.expectEqual(1, first.write("A"));
    try first.flush();
    try std.testing.expectEqual(1, second.write("B"));
    try second.flush();
    try std.testing.expectEqual(1, first.write("C"));
    defer tripwire.reset();
    tripwire.errorAlways(.flush, error.WriteFailed);
    try std.testing.expectError(error.WriteFailed, first.flush());
    try tripwire.end(.reset);
    try first.flush();
    const contents = try tmp.dir.readFileAlloc(std.testing.io, "append-東京", allocator, .limited(16));
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("ABC", contents);
}

test "source process output releases its buffer and leaves the borrowed file usable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "out", .{});
    defer file.close(std.testing.io);
    defer tripwire.reset();
    tripwire.errorAlways(.flush, error.WriteFailed);
    try std.testing.expectError(error.WriteFailed, writeProcess(file, "discarded"));
    try tripwire.end(.reset);
    try std.testing.expectEqual(4, try writeProcess(file, "a\x00b\n"));
    const actual = try tmp.dir.readFileAlloc(std.testing.io, "out", std.testing.allocator, .limited(16));
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(if (windows) "a\x00b\r\n" else "a\x00b\n", actual);
}
