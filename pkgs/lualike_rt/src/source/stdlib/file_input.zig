//! Buffered input for source-runtime files opened in text mode.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const Input = @This();
const tripwire = @import("../../testing/tripwire.zig").module(enum { borrow_stream, open_file, append_byte, finish_line }, error{ AccessDenied, OutOfMemory });

allocator: std.mem.Allocator,
reader: std.Io.File.Reader,
buffer: [4096]u8,
owned: bool,
text_eof: bool = false,
pending: std.ArrayList(u8) = .empty,

pub fn open(allocator: std.mem.Allocator, path: []const u8) !*Input {
    const input = try allocator.create(Input);
    errdefer allocator.destroy(input);
    const io = std.Io.Threaded.global_single_threaded.io();
    try tripwire.checkConstrained(.open_file, error{AccessDenied});
    const file = try std.Io.Dir.cwd().openFile(io, std.mem.sliceTo(path, 0), .{});
    input.* = .{ .allocator = allocator, .reader = undefined, .buffer = undefined, .owned = true };
    input.reader = file.readerStreaming(io, &input.buffer);
    return input;
}

pub fn borrow(allocator: std.mem.Allocator, file: std.Io.File) !*Input {
    try tripwire.checkConstrained(.borrow_stream, error{OutOfMemory});
    const input = try allocator.create(Input);
    input.* = .{ .allocator = allocator, .reader = undefined, .buffer = undefined, .owned = false };
    // Other Lua states can read from the same process handle between lines.
    input.reader = file.readerStreaming(std.Io.Threaded.global_single_threaded.io(), input.buffer[0..1]);
    return input;
}

pub fn close(input: *Input) void {
    const allocator = input.allocator;
    if (input.owned) input.reader.file.close(input.reader.io);
    input.pending.deinit(allocator);
    allocator.destroy(input);
}

pub fn readLine(input: *Input) !?[]u8 {
    if (input.text_eof) return null;
    const reader = &input.reader.interface;
    while (true) {
        const byte = reader.peekByte() catch |err| switch (err) {
            error.EndOfStream => return if (input.pending.items.len == 0) null else try input.finishLine(false),
            else => return err,
        };
        if (windows and byte == 0x1a) {
            const result = if (input.pending.items.len == 0) null else try input.finishLine(false);
            reader.toss(1);
            input.text_eof = true;
            return result;
        }
        if (byte == '\n') {
            const result = try input.finishLine(windows);
            reader.toss(1);
            return result;
        }
        try tripwire.checkConstrained(.append_byte, error{OutOfMemory});
        try input.pending.append(input.allocator, byte);
        reader.toss(1);
    }
}

fn finishLine(input: *Input, trim_cr: bool) ![]u8 {
    const trim = trim_cr and std.mem.endsWith(u8, input.pending.items, "\r");
    if (trim) _ = input.pending.pop();
    errdefer if (trim) input.pending.appendAssumeCapacity('\r');
    try tripwire.checkConstrained(.finish_line, error{OutOfMemory});
    return input.pending.toOwnedSlice(input.allocator);
}

test "file input handles CRLF and text EOF according to the target" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "text", .data = "one\r\ntwo\x1aignored\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "text", allocator);
    defer allocator.free(path);
    const input = try open(allocator, path);
    defer input.close();
    for ([_][]const u8{ if (windows) "one" else "one\r", if (windows) "two" else "two\x1aignored" }) |expected| {
        const line = (try input.readLine()).?;
        defer allocator.free(line);
        try std.testing.expectEqualSlices(u8, expected, line);
    }
    try std.testing.expect(try input.readLine() == null);
    try std.testing.expect(try input.readLine() == null);
}

test "file input tripwires preserve complete lines across allocation failures" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "data", .data = "abcdef\nnext" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "data", allocator);
    defer allocator.free(path);
    defer tripwire.reset();
    tripwire.errorAlways(.open_file, error.AccessDenied);
    try std.testing.expectError(error.AccessDenied, open(allocator, path));
    try tripwire.end(.reset);
    const input = try open(allocator, path);
    defer input.close();
    tripwire.errorAfter(.append_byte, error.OutOfMemory, 2);
    try std.testing.expectError(error.OutOfMemory, input.readLine());
    try tripwire.end(.reset);
    tripwire.errorAlways(.finish_line, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, input.readLine());
    try tripwire.end(.reset);
    for ([_][]const u8{ "abcdef", "next" }) |expected| {
        const line = (try input.readLine()).?;
        defer allocator.free(line);
        try std.testing.expectEqualStrings(expected, line);
    }
    try std.testing.expect(try input.readLine() == null);
}

test "borrowed input leaves subsequent lines available to another reader" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input", .data = "first\nsecond\nlast" });
    const file = try tmp.dir.openFile(std.testing.io, "input", .{});
    defer file.close(std.testing.io);
    defer tripwire.reset();
    tripwire.errorAlways(.borrow_stream, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, borrow(allocator, file));
    try tripwire.end(.reset);
    const first = try borrow(allocator, file);
    defer first.close();
    const line = (try first.readLine()).?;
    defer allocator.free(line);
    try std.testing.expectEqualStrings("first", line);
    {
        const second = try borrow(allocator, file);
        defer second.close();
        const next = (try second.readLine()).?;
        defer allocator.free(next);
        try std.testing.expectEqualStrings("second", next);
    }
    const last = (try first.readLine()).?;
    defer allocator.free(last);
    try std.testing.expectEqualStrings("last", last);
}
