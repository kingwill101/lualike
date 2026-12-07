//! Buffered source-runtime output for files opened in text write mode.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const Output = @This();
const tripwire = @import("../../testing/tripwire.zig").module(enum { create_file, buffer_write, flush }, error{WriteFailed});

allocator: std.mem.Allocator,
writer: std.Io.File.Writer,
buffer: [4096]u8,

pub fn create(allocator: std.mem.Allocator, path: []const u8) !*Output {
    const output = try allocator.create(Output);
    errdefer allocator.destroy(output);
    const io = std.Io.Threaded.global_single_threaded.io();
    try tripwire.check(.create_file);
    const file = try std.Io.Dir.cwd().createFile(io, std.mem.sliceTo(path, 0), .{});
    output.* = .{ .allocator = allocator, .writer = undefined, .buffer = undefined };
    output.writer = file.writerStreaming(io, &output.buffer);
    return output;
}

/// Return the number of Lua bytes accepted, including when a later chunk fails.
pub fn write(output: *Output, bytes: []const u8) usize {
    var consumed: usize = 0;
    while (consumed < bytes.len) {
        const rest = bytes[consumed..];
        const chunk = rest[0..@min(rest.len, output.buffer.len)];
        const end = if (windows) std.mem.indexOfScalar(u8, chunk, '\n') orelse chunk.len else chunk.len;
        const translated = if (end == 0) "\r\n" else chunk[0..end];
        tripwire.check(.buffer_write) catch break;
        const dest = output.writer.interface.writableSlice(translated.len) catch break;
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
    try std.testing.expectError(error.WriteFailed, create(allocator, path));
    try tripwire.end(.reset);
    const original = try tmp.dir.readFileAlloc(std.testing.io, "file", allocator, .limited(16));
    defer allocator.free(original);
    try std.testing.expectEqualStrings("original", original);
    const output = try create(allocator, path);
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
