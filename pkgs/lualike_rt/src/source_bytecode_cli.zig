//! Native diagnostic CLI for the Zig source-to-bytecode round trip.
//!
//! The command intentionally exercises the complete Zig-owned path:
//!
//! ```text
//! Lua source -> Zig compiler -> Zig chunk serializer -> Zig reader -> VM
//! ```
//!
//! It is separate from `NativeLuaSession.execute`, which uses the native
//! source/tree-walk engine, and from the Dart `--native-bytecode` path, which
//! produces the chunk in Dart.
const std = @import("std");
const compiler = @import("bytecode/compiler.zig");
const dump = @import("bytecode/dump.zig");
const reader = @import("bytecode/reader.zig");
const vm = @import("bytecode/vm.zig");

const Host = struct {
    allocator: std.mem.Allocator,
    module_bytes: ?[]u8 = null,

    fn deinit(self: *@This()) void {
        if (self.module_bytes) |bytes| self.allocator.free(bytes);
    }

    fn call(
        raw: *anyopaque,
        op: vm.Environment.Service,
        args: []const vm.Constant,
    ) anyerror!vm.Constant {
        const host: *@This() = @ptrCast(@alignCast(raw));
        switch (op) {
            .stdout_write, .stderr_write => {
                if (args.len != 1 or args[0] != .string)
                    return error.InvalidHostResult;
                try @import("bytecode/stdlib/platform_io.zig").writeStandardStream(
                    if (op == .stdout_write) 1 else 2,
                    args[0].string,
                );
                return .{ .boolean = true };
            },
            .stdout_flush, .stderr_flush => return .{ .boolean = true },
            .module_file => {
                if (args.len != 1 or args[0] != .string)
                    return error.InvalidHostResult;
                if (host.module_bytes) |bytes| host.allocator.free(bytes);
                host.module_bytes = null;
                host.module_bytes = std.Io.Dir.cwd().readFileAlloc(
                    std.Io.Threaded.global_single_threaded.io(),
                    args[0].string,
                    host.allocator,
                    .limited(vm.max_chunk_bytes),
                ) catch return .nil;
                return .{ .string = host.module_bytes.? };
            },
            else => return error.MissingHost,
        }
    }
};

fn usage() void {
    std.debug.print(
        \\Usage: lualike_rt_source_bytecode [--direct] FILE.lua
        \\
        \\  default   compile, serialize, reparse, and execute through Zig
        \\  --direct  compile and execute the prototype without serialization
        \\
    , .{});
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.c_allocator;
    var iterator = try init.minimal.args.iterateAllocator(allocator);
    defer iterator.deinit();
    _ = iterator.next();
    const first = iterator.next() orelse {
        usage();
        return error.MissingPath;
    };
    const direct = std.mem.eql(u8, first, "--direct");
    const path = if (direct) iterator.next() orelse "" else first;
    if (path.len == 0) {
        usage();
        return error.MissingPath;
    }

    const io = std.Io.Threaded.global_single_threaded.io();
    const source = try std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        allocator,
        .limited(vm.max_chunk_bytes),
    );
    defer allocator.free(source);

    var environment: vm.Environment = .{ .allocator = allocator };
    defer environment.deinit();
    var host: Host = .{ .allocator = allocator };
    defer host.deinit();
    environment.host.context = &host;
    environment.service_call = Host.call;
    environment.service_mask =
        (@as(u32, 1) << @intFromEnum(vm.Environment.Service.module_file)) |
        (@as(u32, 1) << @intFromEnum(vm.Environment.Service.stdout_write)) |
        (@as(u32, 1) << @intFromEnum(vm.Environment.Service.stdout_flush)) |
        (@as(u32, 1) << @intFromEnum(vm.Environment.Service.stderr_write)) |
        (@as(u32, 1) << @intFromEnum(vm.Environment.Service.stderr_flush));
    try vm.openLibraries(&environment);
    try environment.set("_soft", .{ .boolean = true });
    try environment.set("_port", .{ .boolean = true });

    var arena = std.heap.ArenaAllocator.init(environment.heap());
    defer arena.deinit();
    const compiled = try compiler.compile(arena.allocator(), source);
    const prototype = if (direct) compiled.* else blk: {
        const bytes = try dump.encode(arena.allocator(), compiled.*, false);
        const reparsed = try reader.parse(arena.allocator(), bytes);
        break :blk reparsed;
    };
    try vm.ownLiterals(&environment, prototype);
    _ = vm.executeWithEnvironment(arena.allocator(), prototype, &environment) catch |err| {
        if (environment.last_error) |message| {
            if (message == .string) std.debug.print("{s}\n", .{message.string});
        } else {
            std.debug.print("{s}\n", .{@errorName(err)});
        }
        return err;
    };
}
