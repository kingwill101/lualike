//! Host file access shared by the bytecode stdlib.
//!
//! The bytecode runtime has no host `std.Io` implementation, so this uses the
//! C runtime the project already links against. That keeps file loading
//! available on every target the source runtime supports.
const std = @import("std");

const c = struct {
    extern fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
    extern fn fread(ptr: [*]u8, size: usize, count: usize, stream: *anyopaque) usize;
    extern fn fclose(stream: *anyopaque) c_int;
    extern fn ferror(stream: *anyopaque) c_int;
};

/// Matches the bytecode chunk limit so a module can always become a chunk.
pub const max_file_bytes: usize = 16 * 1024 * 1024;

/// Reads a whole file into `allocator`. Returns null when it cannot be opened.
pub fn readFile(allocator: std.mem.Allocator, path: []const u8, limit: usize) !?[]u8 {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const handle = c.fopen(path_z.ptr, "rb") orelse return null;
    defer _ = c.fclose(handle);
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const count = c.fread(&chunk, 1, chunk.len, handle);
        if (count == 0) {
            if (c.ferror(handle) != 0) return error.ReadFailed;
            break;
        }
        if (buffer.items.len + count > limit) return error.FileTooLarge;
        try buffer.appendSlice(allocator, chunk[0..count]);
    }
    return try buffer.toOwnedSlice(allocator);
}

/// Remove file-only prefixes while retaining the first line for text debug info.
pub fn chunkBody(bytes: []const u8) []const u8 {
    const body = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
    if (body.len == 0 or body[0] != '#') return body;
    const newline = std.mem.indexOfScalar(u8, body, '\n') orelse return "";
    if (std.mem.startsWith(u8, body[newline + 1 ..], "\x1b")) return body[newline + 1 ..];
    return body[newline..];
}

test "file prefixes preserve text line numbers and binary signatures" {
    try std.testing.expectEqualStrings("\nreturn 1", chunkBody("\xef\xbb\xbf#!/bin/lua\nreturn 1"));
    try std.testing.expectEqualStrings("return 1", chunkBody("\xef\xbb\xbfreturn 1"));
    try std.testing.expectEqualStrings("\x1bLua", chunkBody("#comment\x00\n\x1bLua"));
    try std.testing.expectEqualStrings("", chunkBody("#!/bin/lua"));
}

/// Reports whether `path` can be opened for reading.
pub fn exists(allocator: std.mem.Allocator, path: []const u8) bool {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    const path_z = allocator.dupeZ(u8, path) catch return false;
    defer allocator.free(path_z);
    const handle = c.fopen(path_z.ptr, "rb") orelse return false;
    _ = c.fclose(handle);
    return true;
}

test "reads an existing file and rejects a missing one" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sample.txt", .data = "hello" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "sample.txt", allocator);
    defer allocator.free(path);
    const bytes = (try readFile(allocator, path, max_file_bytes)).?;
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("hello", bytes);
    try std.testing.expect(exists(allocator, path));
    try tmp.dir.deleteFile(std.testing.io, "sample.txt");
    try std.testing.expect(!exists(allocator, path));
    try std.testing.expect((try readFile(allocator, path, max_file_bytes)) == null);
}
