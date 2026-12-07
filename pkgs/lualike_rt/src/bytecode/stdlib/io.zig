//! IO library for the typed bytecode VM.
//!
//! File handles are `FILE*` streams owned by userdata, with process streams
//! borrowed from the host. The C runtime is already linked, so no host
//! `std.Io` implementation is required.
const std = @import("std");
const stream_tripwire = @import("../../testing/tripwire.zig").module(enum { publish_result, line_iterator, read_results, read_buffer, operation_results }, error{OutOfMemory});

const shared = @import("../../shared/base_operations.zig");

const platform = @import("platform_io.zig");
const c = struct {
    extern fn tmpfile() ?*anyopaque;
    extern fn fclose(stream: *anyopaque) c_int;
    extern fn popen(command: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
    extern fn pclose(stream: *anyopaque) c_int;
    extern fn fread(ptr: [*]u8, size: usize, count: usize, stream: *anyopaque) usize;
    extern fn fwrite(ptr: [*]const u8, size: usize, count: usize, stream: *anyopaque) usize;
    extern fn fgetc(stream: *anyopaque) c_int;
    extern fn ungetc(byte: c_int, stream: *anyopaque) c_int;
    extern fn fflush(stream: ?*anyopaque) c_int;
    extern fn clearerr(stream: *anyopaque) void;
    extern fn ferror(stream: *anyopaque) c_int;
    extern fn strerror(code: c_int) [*:0]const u8;
};

pub fn Library(comptime Core: type) type {
    return struct {
        const Value = Core.Constant;
        const Context = Core.NativeContext;
        const Userdata = @typeInfo(@FieldType(Value, "userdata")).pointer.child;

        fn fail(ctx: *Context, message: []const u8) anyerror {
            ctx.environment.setError(.{ .string = message }) catch |err| return err;
            return error.LuaError;
        }

        fn ioError(ctx: *Context, code: c_int) ![]const Value {
            ctx.output.clearRetainingCapacity();
            try ctx.output.appendSlice(ctx.environment.heap(), &.{ .nil, .{ .string = std.mem.span(c.strerror(code)) }, .{ .integer = code } });
            return ctx.output.items;
        }

        fn one(ctx: *Context, value: Value) ![]const Value {
            try ctx.output.append(ctx.environment.heap(), value);
            return ctx.output.items;
        }

        fn text(ctx: *Context, args: []const Value, index: usize, name: []const u8) ![]const u8 {
            if (index >= args.len or args[index] != .string)
                return fail(ctx, try std.fmt.allocPrint(
                    ctx.allocator,
                    "bad argument #{d} to '{s}' (string expected)",
                    .{ index + 1, name },
                ));
            return args[index].string;
        }

        fn fileArg(ctx: *Context, args: []const Value, index: usize, name: []const u8) !*Userdata {
            if (index >= args.len or args[index] != .userdata)
                return fail(ctx, try std.fmt.allocPrint(
                    ctx.allocator,
                    "bad argument #{d} to '{s}' (FILE* expected, got {s})",
                    .{ index + 1, name, if (index >= args.len) "no value" else Core.diagnosticType(ctx.environment, args[index]) },
                ));
            return args[index].userdata;
        }

        fn streamOf(ctx: *Context, userdata: *Userdata) !*anyopaque {
            if (userdata.closed) return fail(ctx, "attempt to use a closed file");
            if (userdata.stream) |stream| return stream;
            if (userdata.host_id != null) return fail(ctx, "operation requires a native stream");
            const handle = userdata.file.?;
            const fd: c_int = if (handle == platform.fileIdentity(std.Io.File.stdin())) 0 else if (handle == platform.fileIdentity(std.Io.File.stdout())) 1 else if (handle == platform.fileIdentity(std.Io.File.stderr())) 2 else return fail(ctx, "unknown process stream");
            const stream = platform.standardStream(fd) orelse return fail(ctx, "unknown process stream");
            userdata.stream = stream;
            return stream;
        }

        const OpenFileResult = union(enum) { file: *Userdata, errno: c_int };

        fn openNativePath(ctx: *Context, path: []const u8, mode: []const u8) !OpenFileResult {
            // Opening in write mode can truncate immediately. Allocate the Lua
            // handle first, and return its budget on any unsuccessful open.
            const env = ctx.environment;
            const file = try env.beginFileOpen();
            defer env.finishFileOpen(file);
            switch (try platform.openPath(ctx.allocator, path, mode)) {
                .errno => |code| return .{ .errno = code },
                .stream => |stream| {
                    file.stream = stream;
                    file.closer = &c.fclose;
                    return .{ .file = file };
                },
            }
        }

        fn reserveOpenResult(ctx: *Context) !void {
            try stream_tripwire.check(.publish_result);
            try ctx.output.ensureUnusedCapacity(ctx.environment.heap(), 3);
        }

        fn hostOpen(ctx: *Context, path: ?[]const u8, mode: []const u8) !Value {
            // Allocate the Lua wrapper before the provider acquires a device.
            const file = try ctx.environment.beginFileOpen();
            defer ctx.environment.finishFileOpen(file);
            const result = if (path) |name|
                try ctx.environment.service(.file_open, &.{ .{ .string = name }, .{ .string = mode } })
            else
                try ctx.environment.service(.file_tmp, &.{});
            if (result == .string) return result;
            if (result != .integer or result.integer <= 0) return error.InvalidHostResult;
            file.host_id = result.integer;
            return .{ .userdata = file };
        }

        fn discardOwnedFile(ctx: *Context, file: *Userdata) void {
            if (file.host_id) |id| {
                // An unpublished handle has no Lua root. Keep it alive while
                // the provider closes it, just as during the initial open.
                file.open_pending = true;
                defer file.open_pending = false;
                // If dispatch fails, leave the device eligible for GC retirement.
                _ = ctx.environment.service(.file_close, &.{.{ .integer = id }}) catch return;
                file.closed = true;
            } else _ = file.close();
        }

        fn returnHostFile(ctx: *Context, path: ?[]const u8, mode: []const u8) ![]const Value {
            const result = try hostOpen(ctx, path, mode);
            if (result == .string) return fileError(ctx, result);
            errdefer discardOwnedFile(ctx, result.userdata);
            return one(ctx, result);
        }

        fn openPath(ctx: *Context, path: []const u8, mode: [:0]const u8) !*Userdata {
            if (ctx.environment.provides(.file_open)) {
                const value = try hostOpen(ctx, path, mode);
                if (value == .string) return fail(ctx, value.string);
                return value.userdata;
            }
            return switch (try openNativePath(ctx, path, mode)) {
                .file => |file| file,
                .errno => |code| fail(ctx, try pathError(ctx, path, code)),
            };
        }

        fn pathError(ctx: *Context, path: []const u8, code: c_int) ![]const u8 {
            return std.fmt.allocPrint(ctx.allocator, "{s}: {s}", .{ path, std.mem.span(c.strerror(code)) });
        }

        fn fileError(ctx: *Context, message: Value) ![]const Value {
            ctx.output.clearRetainingCapacity();
            try ctx.output.appendSlice(ctx.environment.heap(), &.{ .nil, message, .{ .integer = 0 } });
            return ctx.output.items;
        }

        fn defaultInput(ctx: *Context) !*Userdata {
            if (ctx.environment.io_input) |current| return current;
            const userdata = try ctx.environment.newFileUserdata(platform.fileIdentity(std.Io.File.stdin()));
            ctx.environment.io_input = userdata;
            return userdata;
        }

        fn defaultOutput(ctx: *Context) !*Userdata {
            if (ctx.environment.io_output) |current| return current;
            const userdata = try ctx.environment.newFileUserdata(platform.fileIdentity(std.Io.File.stdout()));
            ctx.environment.io_output = userdata;
            return userdata;
        }

        pub fn debugConsole(ctx: *Context, _: []const Value) anyerror![]const Value {
            var scratch: std.ArrayList(Value) = .empty;
            defer scratch.deinit(ctx.environment.heap());
            var reader_ctx = ctx.*;
            reader_ctx.output = &scratch;
            while (true) {
                try writeAndFlush(ctx, "debug> ");
                scratch.clearRetainingCapacity();
                const result = try read(&reader_ctx, &.{});
                if (result[0] == .nil) {
                    if (result.len > 1) return fail(ctx, result[1].string);
                    break;
                }
                if (result[0] != .string) return fail(ctx, "debug input must be a line of text");
                if (std.mem.eql(u8, std.mem.trimEnd(u8, result[0].string, "\r"), "cont")) break;
            }
            return &.{};
        }

        pub fn writeAndFlush(ctx: *Context, bytes: []const u8) !void {
            var scratch: std.ArrayList(Value) = .empty;
            defer scratch.deinit(ctx.environment.heap());
            var writer_ctx = ctx.*;
            writer_ctx.output = &scratch;
            const written = try write(&writer_ctx, &.{.{ .string = bytes }});
            if (written[0] == .nil) return fail(ctx, written[1].string);
            scratch.clearRetainingCapacity();
            const flushed = try flush(&writer_ctx, &.{});
            if (flushed[0] == .nil) return fail(ctx, flushed[1].string);
        }

        fn readNumber(stream: *anyopaque) !?Value {
            var reader: platform.ByteInput = .{ .stream = stream };
            defer reader.release();
            const parsed = try @import("number_input.zig").read(&reader) orelse return null;
            return switch (parsed) {
                .integer => |n| .{ .integer = n },
                .number => |n| .{ .number = n },
            };
        }

        fn readBytes(ctx: *Context, stream: *anyopaque, limit: ?u64) !?[]const u8 {
            if (limit == 0) {
                var lookahead: platform.ByteInput = .{ .stream = stream };
                defer lookahead.release();
                _ = lookahead.peekByte() catch |err| switch (err) {
                    error.EndOfStream => return null,
                    else => return err,
                };
                return "";
            }
            var buffer: std.ArrayList(u8) = .empty;
            defer buffer.deinit(ctx.allocator);
            var remaining = limit orelse std.math.maxInt(u64);
            while (remaining > 0) {
                const count: usize = @intCast(@min(remaining, 4096));
                try stream_tripwire.check(.read_buffer);
                try buffer.ensureUnusedCapacity(ctx.allocator, count);
                const received = try platform.readStream(stream, buffer.unusedCapacitySlice()[0..count]);
                buffer.items.len += received;
                if (received < count) break;
                remaining -= received;
            }
            if (limit != null and buffer.items.len == 0) return null;
            return try buffer.toOwnedSlice(ctx.allocator);
        }

        fn read(ctx: *Context, args: []const Value) anyerror![]const Value {
            const file = try defaultInput(ctx);
            if (file.closed) return fail(ctx, "default input file is closed");
            return readFormats(ctx, file, args);
        }

        fn methodRead(ctx: *Context, args: []const Value) anyerror![]const Value {
            return readFormats(ctx, try fileArg(ctx, args, 0, "read"), args[1..]);
        }

        fn readFormat(ctx: *Context, value: Value) !Value {
            const count = switch (value) {
                .integer => |n| n,
                .number => |n| shared.integerFromFloat(n) catch return fail(ctx, "number has no integer representation"),
                .string => |spec| {
                    const kind = if (std.mem.startsWith(u8, spec, "*")) spec[1..] else spec;
                    if (kind.len == 0 or std.mem.indexOfScalar(u8, "lLan", kind[0]) == null) return fail(ctx, "invalid format");
                    return .{ .string = kind[0..1] };
                },
                else => return fail(ctx, "invalid format"),
            };
            if (count < 0) return fail(ctx, "invalid format");
            return .{ .integer = count };
        }

        fn readFormats(ctx: *Context, userdata: *Userdata, formats: []const Value) ![]const Value {
            if (userdata.closed) return fail(ctx, "attempt to use a closed file");
            const requested: []const Value = if (formats.len == 0) &.{.{ .string = "l" }} else formats;
            try stream_tripwire.check(.read_results);
            try ctx.output.ensureUnusedCapacity(ctx.environment.heap(), @max(requested.len, 3));
            const host_stdin = userdata.host_id == null and ctx.environment.provides(.stdin_read) and
                userdata.closer == null and userdata.file.? == platform.fileIdentity(std.Io.File.stdin());
            const stream = if (userdata.host_id == null and !host_stdin) try streamOf(ctx, userdata) else null;
            if (stream) |file| c.clearerr(file);
            for (requested) |raw| {
                const format = try readFormat(ctx, raw);
                const value = if (stream) |file| blk: {
                    const result: Value = switch (format) {
                        .integer => |count| if (readBytes(ctx, file, @intCast(count)) catch |err| switch (err) {
                            error.ReadFailed => return ioError(ctx, platform.lastError()),
                            else => return err,
                        }) |bytes| .{ .string = bytes } else .nil,
                        .string => |kind| switch (kind[0]) {
                            'l', 'L' => if (try platform.readLine(ctx.allocator, file, kind[0] == 'L')) |line| .{ .string = line } else .nil,
                            'a' => .{ .string = (readBytes(ctx, file, null) catch |err| switch (err) {
                                error.ReadFailed => return ioError(ctx, platform.lastError()),
                                else => return err,
                            }).? },
                            'n' => (readNumber(file) catch |err| switch (err) {
                                error.ReadFailed => return ioError(ctx, platform.lastError()),
                                else => return err,
                            }) orelse .nil,
                            else => unreachable,
                        },
                        else => unreachable,
                    };
                    if (c.ferror(file) != 0) return ioError(ctx, platform.lastError());
                    break :blk result;
                } else if (userdata.host_id) |id|
                    try ctx.environment.service(.file_read, &.{ .{ .integer = id }, format })
                else
                    try ctx.environment.service(.stdin_read, &.{format});
                ctx.output.appendAssumeCapacity(value);
                if (value == .nil) break;
            }
            return ctx.output.items;
        }

        fn reserveOperationResults(ctx: *Context) !void {
            // A device operation can return a handle or a three-value Lua I/O error.
            try stream_tripwire.check(.operation_results);
            try ctx.output.ensureUnusedCapacity(ctx.environment.heap(), 3);
        }

        fn writeFile(ctx: *Context, userdata: *Userdata, values: []const Value, name: []const u8) ![]const Value {
            if (userdata.closed) return fail(ctx, "attempt to use a closed file");
            try reserveOperationResults(ctx);
            for (values, 1..) |value, index| {
                var buffer: [64]u8 = undefined;
                const bytes = switch (value) {
                    .string => |bytes| bytes,
                    .integer => |n| try std.fmt.bufPrint(&buffer, "{d}", .{n}),
                    .number => |n| try shared.floatText(&buffer, n),
                    else => return fail(ctx, try std.fmt.allocPrint(ctx.allocator, "bad argument #{d} to '{s}' (string expected, got {s})", .{ index, name, Core.diagnosticType(ctx.environment, value) })),
                };
                if (userdata.host_id) |id| {
                    const result = try ctx.environment.service(.file_write, &.{ .{ .integer = id }, .{ .string = bytes } });
                    if (result == .string) return fileError(ctx, result);
                } else if (userdata.closer == null and userdata.file.? == platform.fileIdentity(std.Io.File.stdout()) and ctx.environment.provides(.stdout_write)) {
                    const result = try ctx.environment.service(.stdout_write, &.{.{ .string = bytes }});
                    if (result == .string) return fileError(ctx, result);
                } else if (ctx.environment.output != null and userdata.closer == null and userdata.file.? == platform.fileIdentity(std.Io.File.stdout())) {
                    try ctx.environment.writeOutput(bytes);
                } else if (ctx.environment.provides(.stderr_write) and userdata.closer == null and userdata.file.? == platform.fileIdentity(std.Io.File.stderr())) {
                    const result = try ctx.environment.service(.stderr_write, &.{.{ .string = bytes }});
                    if (result == .string) return fileError(ctx, result);
                } else if (ctx.environment.stderr != null and userdata.closer == null and userdata.file.? == platform.fileIdentity(std.Io.File.stderr())) {
                    const sink = ctx.environment.stderr.?;
                    try sink.write(sink.context, bytes);
                } else if (c.fwrite(bytes.ptr, 1, bytes.len, try streamOf(ctx, userdata)) != bytes.len) {
                    return ioError(ctx, platform.lastError());
                }
            }
            return one(ctx, .{ .userdata = userdata });
        }

        fn write(ctx: *Context, args: []const Value) anyerror![]const Value {
            const file = try defaultOutput(ctx);
            if (file.closed) return fail(ctx, "default output file is closed");
            return writeFile(ctx, file, args, "io.write");
        }

        fn methodWrite(ctx: *Context, args: []const Value) anyerror![]const Value {
            return writeFile(ctx, try fileArg(ctx, args, 0, "write"), args[1..], "write");
        }

        fn setvbuf(ctx: *Context, args: []const Value) anyerror![]const Value {
            const file = try fileArg(ctx, args, 0, "setvbuf");
            if (file.closed) return fail(ctx, "attempt to use a closed file");
            const name = try text(ctx, args, 1, "setvbuf");
            const mode: c_int = if (std.mem.eql(u8, name, "no")) 0 else if (std.mem.eql(u8, name, "full")) 1 else if (std.mem.eql(u8, name, "line")) 2 else return fail(ctx, "invalid buffer mode");
            const default_size = args.len < 3 or args[2] == .nil;
            const size: i64 = if (default_size) 0 else switch (args[2]) {
                .integer => |n| n,
                .number => |n| shared.integerFromFloat(n) catch return fail(ctx, "buffer size must be an integer"),
                .string => |s| shared.integerFromString(s) catch return fail(ctx, "buffer size must be an integer"),
                else => return fail(ctx, "buffer size must be an integer"),
            };
            try reserveOperationResults(ctx);
            if (file.host_id) |id| {
                const result = try ctx.environment.service(.file_buffer, &.{ .{ .integer = id }, .{ .string = name }, if (default_size) .nil else .{ .integer = size } });
                if (result == .string) return fileError(ctx, result);
                return one(ctx, .{ .boolean = true });
            }
            if (file.closer == null) {
                const handle = file.file.?;
                const op: @import("../host_services.zig").Service = if (handle == platform.fileIdentity(std.Io.File.stdin())) .stdin_buffer else if (handle == platform.fileIdentity(std.Io.File.stdout())) .stdout_buffer else if (handle == platform.fileIdentity(std.Io.File.stderr())) .stderr_buffer else return fail(ctx, "unknown process stream");
                if (ctx.environment.provides(op)) {
                    const result = try ctx.environment.service(op, &.{ .{ .string = name }, if (default_size) .nil else .{ .integer = size } });
                    if (result == .string) return fileError(ctx, result);
                    return one(ctx, .{ .boolean = true });
                }
            }
            const stream = try streamOf(ctx, file);
            if (platform.setBuffer(stream, mode, @truncate(@as(u64, @bitCast(size))), @intFromBool(default_size)) != 0)
                return ioError(ctx, platform.lastError());
            return one(ctx, .{ .boolean = true });
        }

        fn seek(ctx: *Context, args: []const Value) anyerror![]const Value {
            const file = try fileArg(ctx, args, 0, "seek");
            if (file.closed) return fail(ctx, "attempt to use a closed file");
            const mode = if (args.len < 2 or args[1] == .nil) "cur" else try text(ctx, args, 1, "seek");
            const origin: c_int = if (std.mem.eql(u8, mode, "set")) 0 else if (std.mem.eql(u8, mode, "cur")) 1 else if (std.mem.eql(u8, mode, "end")) 2 else return fail(ctx, "invalid seek option");
            const offset: i64 = if (args.len < 3) 0 else switch (args[2]) {
                .nil => 0,
                .integer => |n| n,
                .number => |n| shared.integerFromFloat(n) catch return fail(ctx, "offset must be an integer"),
                .string => |s| shared.integerFromString(s) catch return fail(ctx, "offset must be an integer"),
                else => return fail(ctx, "offset must be an integer"),
            };
            try reserveOperationResults(ctx);
            if (file.host_id) |id| {
                const result = try ctx.environment.service(.file_seek, &.{ .{ .integer = id }, .{ .integer = origin }, .{ .integer = offset } });
                if (result == .string) return fileError(ctx, result);
                return one(ctx, result);
            }
            const service: ?@import("../host_services.zig").Service = if (file.closer != null) null else if (file.file.? == platform.fileIdentity(std.Io.File.stdin())) .stdin_seek else if (file.file.? == platform.fileIdentity(std.Io.File.stdout())) .stdout_seek else if (file.file.? == platform.fileIdentity(std.Io.File.stderr())) .stderr_seek else null;
            if (service) |op| {
                if (ctx.environment.provides(op)) {
                    const result = try ctx.environment.service(op, &.{ .{ .integer = origin }, .{ .integer = offset } });
                    if (result == .integer) return one(ctx, result);
                    if (result != .string) return error.InvalidHostResult;
                    try ctx.output.appendSlice(ctx.environment.heap(), &.{ .nil, result, .{ .integer = 0 } });
                    return ctx.output.items;
                }
            }
            const stream = try streamOf(ctx, file);
            var position: i64 = undefined;
            const err = platform.seek(stream, origin, offset, &position);
            if (err == 0) return one(ctx, .{ .integer = position });
            return ioError(ctx, err);
        }

        fn validMode(mode: []const u8) bool {
            if (mode.len == 0 or std.mem.indexOfScalar(u8, "rwa", mode[0]) == null) return false;
            const start: usize = if (mode.len > 1 and mode[1] == '+') 2 else 1;
            return std.mem.allEqual(u8, mode[start..], 'b');
        }

        fn open(ctx: *Context, args: []const Value) anyerror![]const Value {
            const path = try text(ctx, args, 0, "open");
            const mode = if (args.len > 1) try text(ctx, args, 1, "open") else "r";
            if (!validMode(std.mem.sliceTo(mode, 0))) return fail(ctx, "bad argument #2 to 'io.open' (invalid mode)");
            try reserveOpenResult(ctx);
            if (ctx.environment.provides(.file_open)) return returnHostFile(ctx, path, mode);
            switch (try openNativePath(ctx, path, mode)) {
                .file => |file| return one(ctx, .{ .userdata = file }),
                .errno => |code| try ctx.output.appendSlice(ctx.environment.heap(), &.{
                    .nil, .{ .string = try pathError(ctx, path, code) }, .{ .integer = code },
                }),
            }
            return ctx.output.items;
        }

        fn close(ctx: *Context, args: []const Value) anyerror![]const Value {
            const userdata = if (args.len == 0 or args[0] == .nil) try defaultOutput(ctx) else try fileArg(ctx, args, 0, "close");
            return closeFile(ctx, userdata);
        }

        fn methodClose(ctx: *Context, args: []const Value) anyerror![]const Value {
            return closeFile(ctx, try fileArg(ctx, args, 0, "close"));
        }

        fn closeHostFile(ctx: *Context, file: *Userdata, id: i64) !Value {
            const env = ctx.environment;
            if (!env.provides(.file_close) or env.service_call == null or env.host.context == null) return error.MissingHost;
            file.closed = true;
            return env.service(.file_close, &.{.{ .integer = id }});
        }

        fn scopeClose(ctx: *Context, args: []const Value) anyerror![]const Value {
            const file = try fileArg(ctx, args, 0, "__close");
            if (!file.closed and file.host_id != null) {
                _ = try closeHostFile(ctx, file, file.host_id.?);
                ctx.output.clearRetainingCapacity();
            } else if (!file.closed) _ = file.close();
            return ctx.output.items;
        }

        fn fileString(ctx: *Context, args: []const Value) anyerror![]const Value {
            const file = try fileArg(ctx, args, 0, "__tostring");
            const result = if (file.closed) "file (closed)" else if (file.host_id) |id| try std.fmt.allocPrint(ctx.allocator, "file ({d})", .{id}) else try std.fmt.allocPrint(ctx.allocator, "file (0x{x})", .{@intFromPtr(try streamOf(ctx, file))});
            return one(ctx, .{ .string = result });
        }

        fn closeFile(ctx: *Context, userdata: *Userdata) anyerror![]const Value {
            if (userdata.closed) return fail(ctx, "attempt to use a closed file");
            try reserveOperationResults(ctx);
            if (userdata.host_id) |id| {
                const result = try closeHostFile(ctx, userdata, id);
                if (result == .string) return fileError(ctx, result);
                return one(ctx, .{ .boolean = true });
            }
            if (userdata.closer == null) {
                try ctx.output.appendSlice(ctx.environment.heap(), &.{ .nil, .{ .string = "cannot close standard file" } });
                return ctx.output.items;
            }
            const status = userdata.close();
            if (status == -1) return fail(ctx, "close failed");
            if (userdata.pipe) {
                const windows = @import("builtin").os.tag == .windows;
                const signal = if (windows) 0 else status & 127;
                const code: i64 = if (windows) @as(u32, @bitCast(status)) else if (signal == 0) status >> 8 else signal;
                try ctx.output.appendSlice(ctx.environment.heap(), &.{
                    if (status == 0) .{ .boolean = true } else .nil,
                    .{ .string = if (signal == 0) "exit" else "signal" },
                    .{ .integer = code },
                });
                return ctx.output.items;
            }
            return one(ctx, .{ .boolean = true });
        }

        fn flush(ctx: *Context, args: []const Value) anyerror![]const Value {
            const userdata = if (args.len > 0 and args[0] == .userdata)
                args[0].userdata
            else
                try defaultOutput(ctx);
            if (userdata.closed) return fail(ctx, "attempt to use a closed file");
            try reserveOperationResults(ctx);
            if (userdata.host_id) |id| {
                const result = try ctx.environment.service(.file_flush, &.{.{ .integer = id }});
                if (result == .string) return fileError(ctx, result);
                return one(ctx, .{ .boolean = true });
            }
            if (userdata.closer == null) {
                const op: ?@import("../host_services.zig").Service = if (userdata.file.? == platform.fileIdentity(std.Io.File.stdout())) .stdout_flush else if (userdata.file.? == platform.fileIdentity(std.Io.File.stderr())) .stderr_flush else null;
                if (op) |service| {
                    if (ctx.environment.provides(service)) {
                        const result = try ctx.environment.service(service, &.{});
                        if (result == .string) return fileError(ctx, result);
                        return one(ctx, .{ .boolean = true });
                    }
                }
            }
            const stream = try streamOf(ctx, userdata);
            if (c.fflush(stream) != 0) return ioError(ctx, platform.lastError());
            return one(ctx, .{ .boolean = true });
        }

        fn typeOf(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0 or args[0] != .userdata) return one(ctx, .nil);
            return one(ctx, .{ .string = if (args[0].userdata.closed) "closed file" else "file" });
        }

        fn defaultFile(ctx: *Context, args: []const Value, comptime direction: enum { input, output }) ![]const Value {
            const reading = direction == .input;
            try reserveOperationResults(ctx);
            const selected = if (args.len == 0 or args[0] == .nil)
                (if (reading) try defaultInput(ctx) else try defaultOutput(ctx))
            else if (args[0] == .string)
                try openPath(ctx, args[0].string, if (reading) "r" else "w")
            else blk: {
                const file = try fileArg(ctx, args, 0, @tagName(direction));
                if (file.closed) return fail(ctx, "attempt to use a closed file");
                break :blk file;
            };
            if (reading) ctx.environment.io_input = selected else ctx.environment.io_output = selected;
            return one(ctx, .{ .userdata = selected });
        }

        fn input(ctx: *Context, args: []const Value) anyerror![]const Value {
            return defaultFile(ctx, args, .input);
        }

        fn output(ctx: *Context, args: []const Value) anyerror![]const Value {
            return defaultFile(ctx, args, .output);
        }

        fn nextLine(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0 or args[0] != .table) return error.InvalidIteratorState;
            const file = args[0].table.get(.{ .integer = 1 });
            if (file != .userdata) return error.InvalidIteratorState;
            const userdata = file.userdata;
            if (userdata.closed) return fail(ctx, "file is already closed");
            const count = args[0].table.get(.{ .integer = 3 }).integer;
            var formats: [250]Value = undefined;
            for (formats[0..@intCast(count)], 0..) |*format, i|
                format.* = args[0].table.get(.{ .integer = @intCast(4 + i) });
            const values = try readFormats(ctx, userdata, formats[0..@intCast(count)]);
            if (values[0] != .nil) return values;
            if (values.len > 1 and values[1] == .string) return fail(ctx, values[1].string);
            if (Core.truthy(args[0].table.get(.{ .integer = 2 }))) _ = try closeFile(ctx, userdata);
            ctx.output.clearRetainingCapacity();
            return ctx.output.items;
        }

        fn makeLines(ctx: *Context, userdata: *Userdata, owns_file: bool, formats: []const Value) ![]const Value {
            if (formats.len > 250) return fail(ctx, "too many arguments");
            const state = try ctx.environment.newTable();
            try state.set(.{ .integer = 1 }, .{ .userdata = userdata });
            try state.set(.{ .integer = 2 }, .{ .boolean = owns_file });
            try state.set(.{ .integer = 3 }, .{ .integer = @intCast(formats.len) });
            for (formats, 0..) |format, i| try state.set(.{ .integer = @intCast(4 + i) }, format);
            try stream_tripwire.check(.line_iterator);
            const iter = try Core.statefulIterator(ctx, nextLine, .{ .table = state });
            if (!owns_file) return one(ctx, iter);
            try ctx.output.appendSlice(ctx.environment.heap(), &.{ iter, .nil, .nil, .{ .userdata = userdata } });
            return ctx.output.items;
        }

        fn lines(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len > 251) return fail(ctx, "too many arguments");
            if (args.len == 0 or args[0] == .nil)
                return makeLines(ctx, try defaultInput(ctx), false, args[@min(1, args.len)..]);
            const userdata = try openPath(ctx, try text(ctx, args, 0, "lines"), "r");
            errdefer discardOwnedFile(ctx, userdata);
            return makeLines(ctx, userdata, true, args[1..]);
        }

        fn methodLines(ctx: *Context, args: []const Value) anyerror![]const Value {
            const file = try fileArg(ctx, args, 0, "lines");
            if (file.closed) return fail(ctx, "attempt to use a closed file");
            return makeLines(ctx, file, false, args[1..]);
        }

        fn tmpfile(ctx: *Context, _: []const Value) anyerror![]const Value {
            try reserveOpenResult(ctx);
            if (ctx.environment.provides(.file_tmp)) return returnHostFile(ctx, null, "");
            const file = try ctx.environment.beginFileOpen();
            defer ctx.environment.finishFileOpen(file);
            file.stream = c.tmpfile() orelse return one(ctx, .nil);
            file.closer = &c.fclose;
            return one(ctx, .{ .userdata = file });
        }

        fn popen(ctx: *Context, args: []const Value) anyerror![]const Value {
            const command = try text(ctx, args, 0, "popen");
            if (std.mem.indexOfScalar(u8, command, 0) != null) return fail(ctx, "command contains a NUL byte");
            const mode = if (args.len > 1 and args[1] != .nil) try text(ctx, args, 1, "popen") else "r";
            const mode_z: [*:0]const u8 = if (std.mem.eql(u8, mode, "r")) "r" else if (std.mem.eql(u8, mode, "w")) "w" else return fail(ctx, "invalid popen mode");
            const command_z = try ctx.allocator.dupeZ(u8, command);
            defer ctx.allocator.free(command_z);
            try reserveOpenResult(ctx);
            const file = try ctx.environment.beginFileOpen();
            defer ctx.environment.finishFileOpen(file);
            file.stream = c.popen(command_z, mode_z) orelse {
                try ctx.output.appendSlice(ctx.environment.heap(), &.{ .nil, .{ .string = "popen failed" } });
                return ctx.output.items;
            };
            file.closer = &c.pclose;
            file.pipe = true;
            return one(ctx, .{ .userdata = file });
        }

        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            const methods = try env.newTable();
            try methods.set(.{ .string = "close" }, .{ .native = methodClose });
            try methods.set(.{ .string = "write" }, .{ .native = methodWrite });
            try methods.set(.{ .string = "lines" }, .{ .native = methodLines });
            try methods.set(.{ .string = "read" }, .{ .native = methodRead });
            inline for (.{ "flush", "seek", "setvbuf" }) |name|
                try methods.set(.{ .string = name }, .{ .native = @field(@This(), name) });
            const meta = try env.newTable();
            try meta.set(.{ .string = "__index" }, .{ .table = methods });
            try meta.set(.{ .string = "__name" }, .{ .string = "FILE*" });
            try meta.set(.{ .string = "__gc" }, .{ .native = scopeClose });
            try meta.set(.{ .string = "__close" }, .{ .native = scopeClose });
            try meta.set(.{ .string = "__tostring" }, .{ .native = fileString });
            env.file_metatable = meta;
            const stdin = try env.newFileUserdata(platform.fileIdentity(std.Io.File.stdin()));
            const stdout = try env.newFileUserdata(platform.fileIdentity(std.Io.File.stdout()));
            const stderr = try env.newFileUserdata(platform.fileIdentity(std.Io.File.stderr()));
            env.io_input = stdin;
            env.io_output = stdout;
            try table.set(.{ .string = "stdin" }, .{ .userdata = stdin });
            try table.set(.{ .string = "stdout" }, .{ .userdata = stdout });
            try table.set(.{ .string = "stderr" }, .{ .userdata = stderr });
            try table.set(.{ .string = "open" }, .{ .native = open });
            try table.set(.{ .string = "close" }, .{ .native = close });
            try table.set(.{ .string = "read" }, .{ .native = read });
            try table.set(.{ .string = "write" }, .{ .native = write });
            try table.set(.{ .string = "flush" }, .{ .native = flush });
            try table.set(.{ .string = "lines" }, .{ .native = lines });
            try table.set(.{ .string = "input" }, .{ .native = input });
            try table.set(.{ .string = "output" }, .{ .native = output });
            try table.set(.{ .string = "tmpfile" }, .{ .native = tmpfile });
            try table.set(.{ .string = "popen" }, .{ .native = popen });
            try table.set(.{ .string = "type" }, .{ .native = typeOf });
            try env.registerModule("io", table);
        }
    };
}

test "io exposes process streams as stable userdata identity" {
    const Vm = @import("../vm.zig");
    var env: Vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try Library(Vm).install(&env);
    const io = (try env.globalTable()).get(.{ .string = "io" });
    try std.testing.expect(io == .table);
    const first = io.table.get(.{ .string = "stdin" });
    try std.testing.expect(first == .userdata);
    try std.testing.expect(first.userdata.file.? == platform.fileIdentity(std.Io.File.stdin()));
    try std.testing.expect(first.userdata == io.table.get(.{ .string = "stdin" }).userdata);
    var results: std.ArrayList(Vm.Constant) = .empty;
    defer results.deinit(env.heap());
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx: Vm.NativeContext = .{ .environment = &env, .allocator = arena.allocator(), .output = &results };
    try std.testing.expectEqualStrings("FILE*", first.userdata.metatable.?.get(.{ .string = "__name" }).string);
    const gc = first.userdata.metatable.?.get(.{ .string = "__gc" }).native;
    try std.testing.expect(gc == first.userdata.metatable.?.get(.{ .string = "__close" }).native);
    const file = (try io.table.get(.{ .string = "tmpfile" }).native(&ctx, &.{}))[0];
    results.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 0), (try gc(&ctx, &.{file})).len);
    try std.testing.expect(file.userdata.closed);
    _ = try gc(&ctx, &.{file});
    try std.testing.expectError(error.LuaError, Library(Vm).methodClose(&ctx, &.{}));
    try std.testing.expect(std.mem.endsWith(u8, env.last_error.?.string, "got no value)"));
    try std.testing.expectError(error.LuaError, Library(Vm).close(&ctx, &.{.{ .integer = 42 }}));
    try std.testing.expect(std.mem.endsWith(u8, env.last_error.?.string, "got number)"));
    _ = try Library(Vm).typeOf(&ctx, &.{first});
    try std.testing.expectEqualStrings("file", results.items[0].string);
}

test "io.open validates Lua mode ordering" {
    const Io = Library(@import("../vm.zig"));
    for ([_][]const u8{ "r", "r+", "wb", "a+b", "r+bb" }) |mode| try std.testing.expect(Io.validMode(mode));
    for ([_][]const u8{ "", "+", "rw", "rb+", "r+bk", "b" }) |mode| try std.testing.expect(!Io.validMode(mode));
}

test "writes return the actual stream and seek uses its buffered position" {
    const Vm = @import("../vm.zig");
    const Io = Library(Vm);
    var env: Vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try Io.install(&env);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var results: std.ArrayList(Vm.Constant) = .empty;
    defer results.deinit(env.heap());
    var ctx: Vm.NativeContext = .{ .environment = &env, .allocator = arena.allocator(), .output = &results };
    const file = (try Io.tmpfile(&ctx, &.{}))[0];
    results.clearRetainingCapacity();
    try std.testing.expect((try Io.setvbuf(&ctx, &.{ file, .{ .string = "line" } }))[0].boolean);
    results.clearRetainingCapacity();
    _ = try Io.output(&ctx, &.{file});
    results.clearRetainingCapacity();
    try std.testing.expectEqual(file.userdata, (try Io.write(&ctx, &.{.{ .string = "abc" }}))[0].userdata);
    results.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i64, 3), (try Io.seek(&ctx, &.{file}))[0].integer);
    results.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i64, 1), (try Io.seek(&ctx, &.{ file, .{ .string = "end" }, .{ .integer = -2 } }))[0].integer);
    results.clearRetainingCapacity();
    try std.testing.expectEqual(file.userdata, (try Io.methodWrite(&ctx, &.{ file, .{ .string = "Z" } }))[0].userdata);
    results.clearRetainingCapacity();
    try std.testing.expectEqual(@as(i64, 0), (try Io.seek(&ctx, &.{ file, .{ .string = "set" } }))[0].integer);
    results.clearRetainingCapacity();
    try std.testing.expectEqualStrings("aZc", (try Io.methodRead(&ctx, &.{ file, .{ .string = "*all" } }))[0].string);
}

test "bytecode counted reads allocate by available input and retry before consumption" {
    const Vm = @import("../vm.zig");
    const Io = Library(Vm);
    var env: Vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try Io.install(&env);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var results: std.ArrayList(Vm.Constant) = .empty;
    defer results.deinit(env.heap());
    var ctx: Vm.NativeContext = .{ .environment = &env, .allocator = arena.allocator(), .output = &results };
    const file = (try Io.tmpfile(&ctx, &.{}))[0];
    results.clearRetainingCapacity();
    const bytes = "a" ** 4096 ++ "\x00end";
    _ = try Io.methodWrite(&ctx, &.{ file, .{ .string = bytes } });
    results.clearRetainingCapacity();
    _ = try Io.seek(&ctx, &.{ file, .{ .string = "set" } });
    results.clearRetainingCapacity();
    const args = [_]Vm.Constant{ file, .{ .integer = std.math.maxInt(i64) } };
    defer stream_tripwire.reset();
    for ([_]stream_tripwire.FailPoint{ .read_results, .read_buffer }) |point| {
        stream_tripwire.errorAlways(point, error.OutOfMemory);
        try std.testing.expectError(error.OutOfMemory, Io.methodRead(&ctx, &args));
        try stream_tripwire.end(.reset);
        try std.testing.expectEqual(0, results.items.len);
    }
    try std.testing.expectEqualStrings(bytes, (try Io.methodRead(&ctx, &args))[0].string);
    results.clearRetainingCapacity();
    try std.testing.expect((try Io.methodRead(&ctx, &args))[0] == .nil);
    results.clearRetainingCapacity();
    try std.testing.expectEqualStrings("", (try Io.methodRead(&ctx, &.{ file, .{ .string = "a" } }))[0].string);
}

test "host input dispatch starts only after read results can be stored" {
    const Vm = @import("../vm.zig");
    const Io = Library(Vm);
    const Provider = struct {
        fn call(raw: *anyopaque, op: Vm.Environment.Service, args: []const Vm.Constant) anyerror!Vm.Constant {
            if (op != .stdin_read) return error.UnexpectedService;
            const calls: *usize = @ptrCast(@alignCast(raw));
            calls.* += 1;
            try std.testing.expectEqualStrings("l", args[0].string);
            return .{ .string = "first line" };
        }
    };
    var calls: usize = 0;
    var env: Vm.Environment = .{ .allocator = std.testing.allocator, .host = .{ .context = &calls }, .service_call = Provider.call, .service_mask = std.math.maxInt(u32) };
    defer env.deinit();
    try Io.install(&env);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var results: std.ArrayList(Vm.Constant) = .empty;
    defer results.deinit(env.heap());
    var ctx: Vm.NativeContext = .{ .environment = &env, .allocator = arena.allocator(), .output = &results };
    defer stream_tripwire.reset();
    stream_tripwire.errorAlways(.read_results, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, Io.read(&ctx, &.{}));
    try stream_tripwire.end(.reset);
    try std.testing.expectEqual(0, calls);
    try std.testing.expectEqualStrings("first line", (try Io.read(&ctx, &.{}))[0].string);
    try std.testing.expectEqual(1, calls);
}

test "device operations reserve Lua results before changing a host file" {
    const Vm = @import("../vm.zig");
    const Io = Library(Vm);
    const Provider = struct {
        fn call(raw: *anyopaque, op: Vm.Environment.Service, _: []const Vm.Constant) anyerror!Vm.Constant {
            const calls: *usize = @ptrCast(@alignCast(raw));
            calls.* += 1;
            return switch (op) {
                .file_tmp, .file_seek => .{ .integer = 1 },
                .file_buffer, .file_flush, .file_write, .file_close => .{ .boolean = true },
                else => error.UnexpectedService,
            };
        }
    };
    var calls: usize = 0;
    var env: Vm.Environment = .{ .allocator = std.testing.allocator, .host = .{ .context = &calls }, .service_call = Provider.call, .service_mask = std.math.maxInt(u32) };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var results: std.ArrayList(Vm.Constant) = .empty;
    defer results.deinit(env.heap());
    var ctx: Vm.NativeContext = .{ .environment = &env, .allocator = arena.allocator(), .output = &results };
    const file = (try Io.tmpfile(&ctx, &.{}))[0];
    results.clearRetainingCapacity();
    defer stream_tripwire.reset();
    inline for (.{ Io.methodWrite, Io.setvbuf, Io.seek, Io.flush, Io.methodClose }, [_][]const Vm.Constant{
        &.{ file, .{ .string = "abc" } }, &.{ file, .{ .string = "line" } }, &.{file}, &.{file}, &.{file},
    }) |operation, args| {
        const before = calls;
        stream_tripwire.errorAlways(.operation_results, error.OutOfMemory);
        try std.testing.expectError(error.OutOfMemory, operation(&ctx, args));
        try stream_tripwire.end(.reset);
        try std.testing.expectEqual(before, calls);
        try std.testing.expect(!file.userdata.closed);
        try std.testing.expectEqual(0, results.items.len);
        _ = try operation(&ctx, args);
        try std.testing.expectEqual(before + 1, calls);
        results.clearRetainingCapacity();
    }
    try std.testing.expect(file.userdata.closed);
    const scoped = (try Io.tmpfile(&ctx, &.{}))[0];
    results.clearRetainingCapacity();
    stream_tripwire.errorAlways(.operation_results, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, Io.methodClose(&ctx, &.{scoped}));
    const before = calls;
    _ = try Io.scopeClose(&ctx, &.{scoped});
    _ = try Io.scopeClose(&ctx, &.{scoped});
    try stream_tripwire.end(.reset);
    try std.testing.expectEqual(before + 1, calls);
    try std.testing.expect(scoped.userdata.closed);
}

test "numeric reads preserve delimiters, bound tokens and probe EOF" {
    const Io = Library(@import("../vm.zig"));
    const stream = c.tmpfile() orelse return error.TemporaryFileUnavailable;
    defer _ = c.fclose(stream);
    const input = "0xABCp-3e.+" ++ "1" ** 201;
    try std.testing.expectEqual(input.len, c.fwrite(input.ptr, 1, input.len, stream));
    var position: i64 = undefined;
    try std.testing.expectEqual(@as(c_int, 0), platform.seek(stream, 0, 0, &position));
    try std.testing.expectEqual(@as(f64, 0xABCp-3), (try Io.readNumber(stream)).?.number);
    try std.testing.expectEqual(@as(c_int, 'e'), c.fgetc(stream));
    try std.testing.expect((try Io.readNumber(stream)) == null);
    try std.testing.expectEqual(@as(c_int, '+'), c.fgetc(stream));
    try std.testing.expect((try Io.readNumber(stream)) == null);
    try std.testing.expectEqual(@as(c_int, '1'), c.fgetc(stream));
    try std.testing.expect((try Io.readNumber(stream)) == null);
}

test "write-mode opens preserve the path and default on setup failure" {
    const Vm = @import("../vm.zig");
    const Io = Library(Vm);
    var env: Vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try Io.install(&env);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var results: std.ArrayList(Vm.Constant) = .empty;
    defer results.deinit(env.heap());
    var ctx: Vm.NativeContext = .{ .environment = &env, .allocator = arena.allocator(), .output = &results };
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "original", .data = "preserved" });
    const path = try dir.dir.realPathFileAlloc(std.testing.io, "original", arena.allocator());
    const args = [_]Vm.Constant{ .{ .string = path }, .{ .string = "w" } };
    const budget = env.closure_budget;
    const previous = env.io_output;
    const handles = env.userdatas.items.len;
    defer stream_tripwire.reset();
    stream_tripwire.errorAlways(.publish_result, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, Io.open(&ctx, &args));
    try stream_tripwire.end(.reset);
    env.closure_budget = 0;
    try std.testing.expectError(error.ClosureMemoryLimit, Io.open(&ctx, &args));
    try std.testing.expectError(error.ClosureMemoryLimit, Io.output(&ctx, args[0..1]));
    env.closure_budget = budget;
    try std.testing.expectEqual(previous, env.io_output);
    try std.testing.expectEqualStrings("preserved", try dir.dir.readFileAlloc(std.testing.io, "original", arena.allocator(), .limited(32)));
    const missing = try std.mem.concat(arena.allocator(), u8, &.{ path, ".missing" });
    const failed = try Io.open(&ctx, &.{.{ .string = missing }});
    try std.testing.expect(failed[0] == .nil);
    try std.testing.expectEqual(budget, env.closure_budget);
    try std.testing.expectEqual(handles, env.userdatas.items.len);
    results.clearRetainingCapacity();
    const file = (try Io.open(&ctx, &args))[0];
    results.clearRetainingCapacity();
    _ = try Io.methodClose(&ctx, &.{file});
    try std.testing.expectEqualStrings("", try dir.dir.readFileAlloc(std.testing.io, "original", arena.allocator(), .limited(32)));
}

test "stream setup failures close owned files and preserve borrowed files" {
    const Vm = @import("../vm.zig");
    const Io = Library(Vm);
    var env: Vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try Io.install(&env);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var results: std.ArrayList(Vm.Constant) = .empty;
    defer results.deinit(env.heap());
    var ctx: Vm.NativeContext = .{ .environment = &env, .allocator = arena.allocator(), .output = &results };
    const previous_count = env.userdatas.items.len;
    stream_tripwire.errorAlways(.publish_result, error.OutOfMemory);
    defer stream_tripwire.reset();
    try std.testing.expectError(error.OutOfMemory, Io.tmpfile(&ctx, &.{}));
    try std.testing.expectError(error.OutOfMemory, Io.popen(&ctx, &.{.{ .string = "echo test" }}));
    try stream_tripwire.end(.reset);
    try std.testing.expectEqual(previous_count, env.userdatas.items.len);
    const pipe = (try Io.popen(&ctx, &.{.{ .string = "echo lualike" }}))[0];
    results.clearRetainingCapacity();
    const line = (try Io.methodRead(&ctx, &.{pipe}))[0];
    try std.testing.expectEqualStrings("lualike", std.mem.trimEnd(u8, line.string, "\r"));
    results.clearRetainingCapacity();
    const status = try Io.methodClose(&ctx, &.{pipe});
    try std.testing.expect(status[0].boolean);
    try std.testing.expectEqualStrings("exit", status[1].string);
    try std.testing.expectEqual(@as(i64, 0), status[2].integer);
    results.clearRetainingCapacity();
    const failing_pipe = (try Io.popen(&ctx, &.{.{ .string = "exit 7" }}))[0];
    results.clearRetainingCapacity();
    stream_tripwire.errorAlways(.operation_results, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, Io.methodClose(&ctx, &.{failing_pipe}));
    try stream_tripwire.end(.reset);
    try std.testing.expect(!failing_pipe.userdata.closed);
    const exit_status = try Io.methodClose(&ctx, &.{failing_pipe});
    try std.testing.expectEqual(@as(usize, 3), exit_status.len);
    try std.testing.expect(exit_status[0] == .nil);
    try std.testing.expectEqualStrings("exit", exit_status[1].string);
    try std.testing.expectEqual(@as(i64, 7), exit_status[2].integer);
    results.clearRetainingCapacity();
    const borrowed = (try Io.tmpfile(&ctx, &.{}))[0];
    results.clearRetainingCapacity();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(std.testing.io, .{ .sub_path = "lines", .data = "hello\n" });
    const path = try dir.dir.realPathFileAlloc(std.testing.io, "lines", arena.allocator());
    const filename: Vm.Constant = .{ .string = path };
    stream_tripwire.errorAlways(.line_iterator, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, Io.lines(&ctx, &.{filename}));
    try std.testing.expect(env.userdatas.items[env.userdatas.items.len - 1].closed);
    try std.testing.expectError(error.OutOfMemory, Io.methodLines(&ctx, &.{borrowed}));
    try stream_tripwire.end(.reset);
    try std.testing.expect(!borrowed.userdata.closed);
    try std.testing.expectEqual(0, results.items.len);
    try std.testing.expectEqual(1, (try Io.methodLines(&ctx, &.{borrowed})).len);
    results.clearRetainingCapacity();
    try std.testing.expectEqual(4, (try Io.lines(&ctx, &.{filename})).len);
}

test "host open survives provider collection and returns failed wrapper budgets" {
    const Vm = @import("../vm.zig");
    const Io = Library(Vm);
    const Provider = struct {
        env: *Vm.Environment,
        reply: Vm.Constant = .{ .string = "missing" },
        nested: ?*Vm.Userdata = null,
        const wire = @import("../../testing/tripwire.zig").module(enum { after_collection }, error{OutOfMemory});

        fn call(raw: *anyopaque, _: Vm.Environment.Service, _: []const Vm.Constant) anyerror!Vm.Constant {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.nested == null) self.nested = try self.env.newFileUserdata(platform.fileIdentity(std.Io.File.stdin()));
            try self.env.collect(&.{.{ .userdata = self.nested.? }}, &.{});
            try wire.check(.after_collection);
            return self.reply;
        }
    };
    var env: Vm.Environment = .{ .allocator = std.testing.allocator, .service_call = Provider.call, .service_mask = std.math.maxInt(u32) };
    defer env.deinit();
    var host: Provider = .{ .env = &env };
    env.host.context = &host;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var results: std.ArrayList(Vm.Constant) = .empty;
    defer results.deinit(env.heap());
    var ctx: Vm.NativeContext = .{ .environment = &env, .allocator = arena.allocator(), .output = &results };
    const budget = env.closure_budget;
    defer Provider.wire.reset();
    Provider.wire.errorAlways(.after_collection, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, Io.hostOpen(&ctx, "missing", "r"));
    try Provider.wire.end(.reset);
    try std.testing.expectEqualStrings("missing", (try Io.hostOpen(&ctx, "missing", "r")).string);
    host.reply = .{ .integer = 0 };
    try std.testing.expectError(error.InvalidHostResult, Io.hostOpen(&ctx, null, ""));
    try std.testing.expectEqual(1, env.userdatas.items.len);
    try std.testing.expectEqual(host.nested.?, env.userdatas.items[0]);
    try std.testing.expectEqual(budget - @sizeOf(Vm.Userdata), env.closure_budget);
    try std.testing.expectEqual(1, env.generations.get(.userdata).old);
    host.reply = .{ .integer = 7 };
    const file = (try Io.hostOpen(&ctx, "valid", "r")).userdata;
    try std.testing.expectEqual(@as(i64, 7), file.host_id.?);
    try std.testing.expect(!file.open_pending);
    try env.collect(&.{.{ .userdata = host.nested.? }}, &.{});
    try std.testing.expectEqual(@as(i64, 7), env.takeRetiredFile());
}

test "host files close exactly once if result or iterator setup fails" {
    const Vm = @import("../vm.zig");
    const Io = Library(Vm);
    const Provider = struct {
        env: *Vm.Environment,
        opens: i64 = 0,
        closes: i64 = 0,
        const wire = @import("../../testing/tripwire.zig").module(enum { close_dispatch }, error{OutOfMemory});
        fn call(raw: *anyopaque, op: Vm.Environment.Service, args: []const Vm.Constant) anyerror!Vm.Constant {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (op) {
                .file_open, .file_tmp => {
                    self.opens += 1;
                    return .{ .integer = self.opens };
                },
                .file_close => {
                    try self.env.collect(&.{}, &.{});
                    try std.testing.expectEqual(0, self.env.takeRetiredFile());
                    try wire.check(.close_dispatch);
                    self.closes += 1;
                    try std.testing.expectEqual(self.closes, args[0].integer);
                    return .{ .boolean = true };
                },
                else => return error.UnexpectedService,
            }
        }
    };
    var env: Vm.Environment = .{ .allocator = std.testing.allocator, .service_call = Provider.call, .service_mask = std.math.maxInt(u32) };
    defer env.deinit();
    var host: Provider = .{ .env = &env };
    env.host.context = &host;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var results: std.ArrayList(Vm.Constant) = .empty;
    defer results.deinit(env.heap());
    var ctx: Vm.NativeContext = .{ .environment = &env, .allocator = arena.allocator(), .output = &results };
    const path: Vm.Constant = .{ .string = "virtual" };
    defer stream_tripwire.reset();
    stream_tripwire.errorAlways(.publish_result, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, Io.open(&ctx, &.{path}));
    try std.testing.expectError(error.OutOfMemory, Io.tmpfile(&ctx, &.{}));
    try stream_tripwire.end(.reset);
    stream_tripwire.errorAlways(.line_iterator, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, Io.lines(&ctx, &.{path}));
    try stream_tripwire.end(.reset);
    try std.testing.expectEqual(1, host.opens);
    try std.testing.expectEqual(host.opens, host.closes);
    try std.testing.expectEqual(0, results.items.len);
    for (env.userdatas.items) |file| try std.testing.expect(file.closed);

    // If the provider could not close the device, GC must retire it once.
    defer Provider.wire.reset();
    Provider.wire.errorAlways(.close_dispatch, error.OutOfMemory);
    stream_tripwire.errorAlways(.line_iterator, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, Io.lines(&ctx, &.{path}));
    try Provider.wire.end(.reset);
    try stream_tripwire.end(.reset);
    try env.collect(&.{}, &.{});
    try std.testing.expectEqual(2, env.takeRetiredFile());
    try std.testing.expectEqual(0, env.takeRetiredFile());
    try std.testing.expectEqual(1, host.closes);
}

test "default file selection preserves the previous device when a replacement fails" {
    const Vm = @import("../vm.zig");
    const Io = Library(Vm);
    const Provider = struct {
        opens: usize = 0,
        mode: []const u8 = "",
        fn call(raw: *anyopaque, op: Vm.Environment.Service, args: []const Vm.Constant) anyerror!Vm.Constant {
            if (op != .file_open) return error.UnexpectedService;
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.opens += 1;
            self.mode = args[1].string;
            if (std.mem.eql(u8, args[0].string, "missing")) return .{ .string = "missing" };
            return .{ .integer = @intCast(self.opens) };
        }
    };
    var host: Provider = .{};
    var env: Vm.Environment = .{ .allocator = std.testing.allocator, .host = .{ .context = &host }, .service_call = Provider.call, .service_mask = std.math.maxInt(u32) };
    defer env.deinit();
    var results: std.ArrayList(Vm.Constant) = .empty;
    defer results.deinit(env.heap());
    var ctx: Vm.NativeContext = .{ .environment = &env, .allocator = std.testing.allocator, .output = &results };
    defer stream_tripwire.reset();
    inline for (.{ Io.input, Io.output }, .{ "r", "w" }) |select, mode| {
        const previous = (try select(&ctx, &.{}))[0].userdata;
        results.clearRetainingCapacity();
        const opens = host.opens;
        stream_tripwire.errorAlways(.operation_results, error.OutOfMemory);
        try std.testing.expectError(error.OutOfMemory, select(&ctx, &.{.{ .string = "valid" }}));
        try stream_tripwire.end(.reset);
        try std.testing.expectEqual(opens, host.opens);
        try std.testing.expectError(error.LuaError, select(&ctx, &.{.{ .string = "missing" }}));
        const closed = try env.newFileUserdata(null);
        closed.closed = true;
        try std.testing.expectError(error.LuaError, select(&ctx, &.{.{ .userdata = closed }}));
        try std.testing.expectEqual(previous, (try select(&ctx, &.{.nil}))[0].userdata);
        results.clearRetainingCapacity();
        const selected = (try select(&ctx, &.{.{ .string = "valid" }}))[0].userdata;
        try std.testing.expectEqualStrings(mode, host.mode);
        try std.testing.expect(selected != previous);
        results.clearRetainingCapacity();
        try std.testing.expectEqual(selected, (try select(&ctx, &.{}))[0].userdata);
        results.clearRetainingCapacity();
    }
}

test "host file operations respect individual service capabilities" {
    const Vm = @import("../vm.zig");
    const Io = Library(Vm);
    const Provider = struct {
        calls: usize = 0,
        fn call(raw: *anyopaque, op: Vm.Environment.Service, _: []const Vm.Constant) anyerror!Vm.Constant {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return switch (op) {
                .file_open => .{ .integer = 1 },
                .file_close => .{ .boolean = true },
                else => error.UnexpectedService,
            };
        }
    };
    var provider: Provider = .{};
    var env: Vm.Environment = .{
        .allocator = std.testing.allocator,
        .host = .{ .context = &provider },
        .service_call = Provider.call,
        .service_mask = @as(u32, 1) << @intFromEnum(Vm.Environment.Service.file_open),
    };
    defer env.deinit();
    var results: std.ArrayList(Vm.Constant) = .empty;
    defer results.deinit(env.heap());
    var ctx: Vm.NativeContext = .{ .environment = &env, .allocator = std.testing.allocator, .output = &results };
    const file = (try Io.open(&ctx, &.{.{ .string = "virtual" }}))[0];
    results.clearRetainingCapacity();
    try std.testing.expectError(error.MissingHost, Io.methodRead(&ctx, &.{file}));
    try std.testing.expectError(error.MissingHost, Io.methodClose(&ctx, &.{file}));
    try std.testing.expect(!file.userdata.closed);
    try std.testing.expectEqual(1, provider.calls);
    env.service_mask |= @as(u32, 1) << @intFromEnum(Vm.Environment.Service.file_close);
    defer stream_tripwire.reset();
    stream_tripwire.errorAlways(.operation_results, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, Io.methodClose(&ctx, &.{file}));
    try stream_tripwire.end(.reset);
    try std.testing.expect(!file.userdata.closed);
    try std.testing.expectEqual(1, provider.calls);
    try std.testing.expect((try Io.methodClose(&ctx, &.{file}))[0].boolean);
    try std.testing.expect(file.userdata.closed);
    try std.testing.expectEqual(2, provider.calls);
}
