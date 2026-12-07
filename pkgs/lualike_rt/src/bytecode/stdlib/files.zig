//! Native file access for the bytecode standard library.
const std = @import("std");
const wire = @import("../../testing/tripwire.zig").module(enum { read_contents }, error{OutOfMemory});

/// Matches the bytecode chunk limit so a module can always become a chunk.
pub const max_file_bytes: usize = 16 * 1024 * 1024;

/// Reads a whole file into `allocator`. Returns null when the path does not resolve to a file.
pub fn readFile(allocator: std.mem.Allocator, path: []const u8, limit: usize) !?[]u8 {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    const io = std.Io.Threaded.global_single_threaded.io();
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    try wire.check(.read_contents);
    // allocRemaining rejects a stream that reaches its bound exactly.
    const bytes = reader.interface.allocRemaining(allocator, .limited(limit +| 1)) catch |err| return switch (err) {
        error.StreamTooLong => error.FileTooLarge,
        error.ReadFailed => reader.err orelse error.ReadFailed,
        else => err,
    };
    return bytes;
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
    _ = allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    file.close(io);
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

test "module file reads enforce the byte limit and can retry after allocation failure" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = "x" ** 4096 ++ "\x00";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "module", .data = data });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "module", allocator);
    defer allocator.free(path);
    defer wire.reset();
    wire.errorAlways(.read_contents, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, readFile(allocator, path, data.len));
    try wire.end(.reset);
    try std.testing.expectError(error.FileTooLarge, readFile(allocator, path, data.len - 1));
    const bytes = (try readFile(allocator, path, data.len)).?;
    defer allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, data, bytes);
}

/// The numeric OS error returned as the third Lua result.
pub fn errorCode(err: anyerror) i64 {
    const code: std.posix.E = switch (err) {
        error.FileNotFound => .NOENT,
        error.InvalidPath, error.BadPathName => .INVAL,
        error.AccessDenied => .ACCES,
        error.PermissionDenied => .PERM,
        error.DirNotEmpty => .NOTEMPTY,
        error.IsDir => .ISDIR,
        error.NotDir => .NOTDIR,
        error.FileBusy => .BUSY,
        error.RenameAcrossMountPoints => .XDEV,
        error.PathAlreadyExists => .EXIST,
        error.ReadOnlyFileSystem => .ROFS,
        error.NameTooLong => .NAMETOOLONG,
        error.SymLinkLoop => .LOOP,
        error.NoSpaceLeft => .NOSPC,
        else => .IO,
    };
    return @intFromEnum(code);
}

/// Remove a regular file, a symlink, or an empty directory as Lua os.remove does.
pub fn remove(dir: std.Io.Dir, io: std.Io, path: []const u8) !void {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    dir.deleteFile(io, path) catch |err| switch (err) {
        error.IsDir => return dir.deleteDir(io, path),
        else => return err,
    };
}

pub fn rename(dir: std.Io.Dir, io: std.Io, from: []const u8, to: []const u8) !void {
    if (std.mem.indexOfScalar(u8, from, 0) != null or std.mem.indexOfScalar(u8, to, 0) != null) return error.InvalidPath;
    try dir.rename(from, dir, to, io);
}

test "rename and remove files and empty directories relative to a Zig directory" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const io = std.testing.io;
    try temp.dir.createDir(io, "folder", .default_dir);
    try temp.dir.writeFile(io, .{ .sub_path = "file", .data = "contents" });
    try rename(temp.dir, io, "file", "folder/file");
    try std.testing.expectError(error.FileNotFound, remove(temp.dir, io, "file"));
    try std.testing.expectError(error.DirNotEmpty, remove(temp.dir, io, "folder"));
    try std.testing.expectError(error.InvalidPath, remove(temp.dir, io, "folder/file\x00ignored"));
    try std.testing.expectError(error.InvalidPath, rename(temp.dir, io, "folder/file", "target\x00ignored"));
    try remove(temp.dir, io, "folder/file");
    try remove(temp.dir, io, "folder");
}
