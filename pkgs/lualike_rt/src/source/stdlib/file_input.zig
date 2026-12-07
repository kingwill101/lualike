//! Buffered input for source-runtime files opened in text mode.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const Input = @This();

reader: std.Io.File.Reader,
buffer: [4096]u8,
text_eof: bool = false,

pub fn open(allocator: std.mem.Allocator, path: []const u8) !*Input {
    const input = try allocator.create(Input);
    errdefer allocator.destroy(input);
    const io = std.Io.Threaded.global_single_threaded.io();
    const file = try std.Io.Dir.cwd().openFile(io, std.mem.sliceTo(path, 0), .{});
    input.* = .{ .reader = undefined, .buffer = undefined };
    input.reader = file.readerStreaming(io, &input.buffer);
    return input;
}

pub fn close(input: *Input, allocator: std.mem.Allocator) void {
    input.reader.file.close(input.reader.io);
    allocator.destroy(input);
}

pub fn readLine(input: *Input, allocator: std.mem.Allocator) !?[]u8 {
    if (input.text_eof) return null;
    const reader = &input.reader.interface;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    while (true) {
        const byte = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (windows and byte == 0x1a) {
            input.text_eof = true;
            break;
        }
        if (byte == '\n') {
            if (windows and std.mem.endsWith(u8, line.items, "\r")) _ = line.pop();
            return try line.toOwnedSlice(allocator);
        }
        try line.append(allocator, byte);
    }
    return if (line.items.len == 0) null else try line.toOwnedSlice(allocator);
}

test "file input handles CRLF and text EOF according to the target" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "text", .data = "one\r\ntwo\x1aignored\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "text", allocator);
    defer allocator.free(path);
    const input = try open(allocator, path);
    defer input.close(allocator);
    for ([_][]const u8{ if (windows) "one" else "one\r", if (windows) "two" else "two\x1aignored" }) |expected| {
        const line = (try input.readLine(allocator)).?;
        defer allocator.free(line);
        try std.testing.expectEqualSlices(u8, expected, line);
    }
    try std.testing.expect(try input.readLine(allocator) == null);
    try std.testing.expect(try input.readLine(allocator) == null);
}
