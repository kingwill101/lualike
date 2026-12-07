//! Minimal freestanding-Wasm entry point for the portable bytecode VM.
//!
//! This root deliberately exposes only bytecode source/chunk execution and
//! scalar result inspection. Native filesystem, process, locale, and libc
//! providers are installed by the native entrypoint instead; browser providers
//! will be added through the host-service callbacks.
const std = @import("std");
const compiler = @import("bytecode/compiler.zig");
const reader = @import("bytecode/reader.zig");
const vm = @import("bytecode/vm.zig");

const allocator = std.heap.wasm_allocator;

const OpenFile = struct {
    path: []const u8,
    position: usize = 0,
    writable: bool = false,
    readable: bool = false,
    append: bool = false,
};

const Session = struct {
    environment: vm.Environment,
    result: vm.Constant = .nil,
    error_message: []const u8 = &.{},
    output: std.ArrayList(u8) = .empty,
    files: std.StringHashMapUnmanaged(std.ArrayList(u8)) = .empty,
    open_files: std.AutoHashMapUnmanaged(i64, OpenFile) = .empty,
    next_file_id: i64 = 1,

    fn init() !*Session {
        const session = try allocator.create(Session);
        errdefer allocator.destroy(session);
        session.* = .{ .environment = .{
            .allocator = allocator,
            .host = .{ .context = session },
            .service_call = serviceCall,
            .service_mask = (@as(u32, 1) << @intFromEnum(vm.Environment.Service.stdout_write)) |
                (@as(u32, 1) << @intFromEnum(vm.Environment.Service.stderr_write)) |
                (@as(u32, 1) << @intFromEnum(vm.Environment.Service.stdout_flush)) |
                (@as(u32, 1) << @intFromEnum(vm.Environment.Service.stderr_flush)) |
                (@as(u32, 1) << @intFromEnum(vm.Environment.Service.file_open)) |
                (@as(u32, 1) << @intFromEnum(vm.Environment.Service.module_file)) |
                (@as(u32, 1) << @intFromEnum(vm.Environment.Service.file_read)) |
                (@as(u32, 1) << @intFromEnum(vm.Environment.Service.file_write)) |
                (@as(u32, 1) << @intFromEnum(vm.Environment.Service.file_close)),
        } };
        errdefer session.environment.deinit();
        try vm.openLibraries(&session.environment);
        return session;
    }

    fn serviceCall(
        raw: *anyopaque,
        op: vm.Environment.Service,
        args: []const vm.Constant,
    ) anyerror!vm.Constant {
        const session: *Session = @ptrCast(@alignCast(raw));
        return switch (op) {
            .stdout_write, .stderr_write => blk: {
                if (args.len != 1 or args[0] != .string) return error.InvalidHostResult;
                try session.output.appendSlice(allocator, args[0].string);
                break :blk .{ .boolean = true };
            },
            .stdout_flush, .stderr_flush => .{ .boolean = true },
            .file_open => try session.openFile(args),
            .file_read => try session.readFile(args),
            .file_write => try session.writeFile(args),
            .file_close => try session.closeFile(args),
            .module_file => blk: {
                if (args.len != 1 or args[0] != .string) return error.InvalidHostResult;
                const data = session.files.get(filePath(args[0].string)) orelse break :blk .nil;
                break :blk .{ .string = data.items };
            },
            else => error.MissingHost,
        };
    }

    fn filePath(path: []const u8) []const u8 {
        var normalized = path;
        while (std.mem.startsWith(u8, normalized, "./")) normalized = normalized[2..];
        return normalized;
    }

    fn openFile(self: *Session, args: []const vm.Constant) !vm.Constant {
        if (args.len < 2 or args[0] != .string or args[1] != .string)
            return .{ .string = "invalid file arguments" };
        const path = filePath(args[0].string);
        const mode = args[1].string;
        if (mode.len == 0 or std.mem.indexOfScalar(u8, "rwa", mode[0]) == null)
            return .{ .string = "invalid file mode" };
        if (mode[0] == 'r' and !self.files.contains(path)) return .{ .string = "file not found" };
        try self.open_files.ensureUnusedCapacity(allocator, 1);
        const entry = try self.files.getOrPut(allocator, path);
        if (!entry.found_existing) {
            errdefer _ = self.files.remove(path);
            entry.key_ptr.* = try allocator.dupe(u8, path);
            entry.value_ptr.* = .empty;
        }
        if (mode[0] == 'w') entry.value_ptr.clearRetainingCapacity();
        const update = std.mem.indexOfScalar(u8, mode, '+') != null;
        const id = self.next_file_id;
        self.next_file_id += 1;
        self.open_files.putAssumeCapacity(id, .{
            .path = entry.key_ptr.*,
            .readable = mode[0] == 'r' or update,
            .writable = mode[0] != 'r' or update,
            .append = mode[0] == 'a',
        });
        return .{ .integer = id };
    }

    fn readFile(self: *Session, args: []const vm.Constant) !vm.Constant {
        if (args.len < 2 or args[0] != .integer) return .nil;
        const file = self.open_files.getPtr(args[0].integer) orelse return .nil;
        if (!file.readable) return .nil;
        const data = self.files.get(file.path).?.items;
        const start = @min(file.position, data.len);
        const rest = data[start..];
        var count: usize = undefined;
        var consumed: usize = undefined;
        switch (args[1]) {
            .integer => |n| {
                if (n < 0 or rest.len == 0) return .nil;
                count = @intCast(@min(n, rest.len));
                consumed = count;
            },
            .string => |s| {
                const format = if (std.mem.startsWith(u8, s, "*")) s[1..] else s;
                if (std.mem.eql(u8, format, "a")) {
                    count = rest.len;
                    consumed = count;
                } else if (std.mem.eql(u8, format, "n")) {
                    var input = std.Io.Reader.fixed(rest);
                    const number = try @import("bytecode/stdlib/number_input.zig").read(&input);
                    file.position += input.seek;
                    return switch (number orelse return .nil) {
                        .integer => |n| .{ .integer = n },
                        .number => |n| .{ .number = n },
                    };
                } else {
                    if (rest.len == 0 or !(std.mem.eql(u8, format, "l") or std.mem.eql(u8, format, "L"))) return .nil;
                    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
                    consumed = end + @intFromBool(end < rest.len);
                    count = if (format[0] == 'L') consumed else end;
                }
            },
            else => return .nil,
        }
        file.position += consumed;
        return .{ .string = rest[0..count] };
    }

    fn writeFile(self: *Session, args: []const vm.Constant) !vm.Constant {
        if (args.len < 2 or args[0] != .integer or args[1] != .string) return .nil;
        const file = self.open_files.getPtr(args[0].integer) orelse return .nil;
        if (!file.writable) return .{ .string = "file is not writable" };
        if (args[1].string.len == 0) return .{ .boolean = true };
        const data = self.files.getPtr(file.path).?;
        const start = if (file.append) data.items.len else file.position;
        const end = try std.math.add(usize, start, args[1].string.len);
        if (end > data.items.len) {
            const old_len = data.items.len;
            try data.resize(allocator, end);
            if (start > old_len) @memset(data.items[old_len..start], 0);
        }
        @memcpy(data.items[start..end], args[1].string);
        file.position = end;
        return .{ .boolean = true };
    }

    fn closeFile(self: *Session, args: []const vm.Constant) !vm.Constant {
        if (args.len == 0 or args[0] != .integer) return .nil;
        if (!self.open_files.remove(args[0].integer)) return .nil;
        return .{ .boolean = true };
    }

    fn clearResult(self: *Session) void {
        if (self.result == .string) {
            allocator.free(self.result.string);
        }
        self.result = .nil;
    }

    fn clearError(self: *Session) void {
        if (self.error_message.len != 0) {
            allocator.free(self.error_message);
            self.error_message = &.{};
        }
    }

    fn beginExecution(self: *Session) void {
        self.clearError();
        self.clearResult();
        self.output.clearRetainingCapacity();
    }

    fn recordError(self: *Session, err: anyerror) void {
        const value = self.environment.last_error;
        const message = if (err == error.LuaError and value != null and value.? == .string)
            value.?.string
        else
            @errorName(err);
        self.error_message = allocator.dupe(u8, message) catch &.{};
    }

    fn executePrototype(self: *Session, prototype: *vm.Prototype, arena: *std.heap.ArenaAllocator) !void {
        const prepared = try vm.prepare(allocator, prototype.*);
        const strings = try self.environment.strings();
        const checkpoint = strings.checkpoint();
        try vm.ownLiterals(&self.environment, prototype.*);
        const active = if (prototype.children.len != 0)
            self.environment.retainExecutingPrototype(arena, prototype.*) catch |err| {
                strings.rollback(checkpoint);
                return err;
            }
        else
            null;
        defer if (active) |executing| {
            executing.* = false;
        };
        defer while (true) {
            const id = self.environment.takeRetiredFile();
            if (id == 0) break;
            _ = self.open_files.remove(id);
        };
        self.result = (try vm.executePrepared(allocator, prepared, &self.environment)) orelse .nil;
    }

    fn executeSource(self: *Session, bytes: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.environment.heap());
        defer arena.deinit();
        const prototype = try compiler.compile(arena.allocator(), bytes);
        try self.executePrototype(prototype, &arena);
    }

    fn executeChunk(self: *Session, bytes: []const u8) !void {
        if (bytes.len > vm.max_chunk_bytes) return error.ChunkLimitExceeded;
        var arena = std.heap.ArenaAllocator.init(self.environment.heap());
        defer arena.deinit();
        const prototype = try arena.allocator().create(vm.Prototype);
        prototype.* = try reader.parse(arena.allocator(), try arena.allocator().dupe(u8, bytes));
        try self.executePrototype(prototype, &arena);
    }

    fn deinit(self: *Session) void {
        self.clearResult();
        self.clearError();
        self.output.deinit(allocator);
        self.open_files.deinit(allocator);
        var stored_iterator = self.files.iterator();
        while (stored_iterator.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(allocator);
        }
        self.files.deinit(allocator);
        self.environment.deinit();
        allocator.destroy(self);
    }
};

/// Allocates a byte buffer for the browser JavaScript adapter.
export fn lualike_wasm_alloc(length: usize) ?[*]u8 {
    const bytes = allocator.alloc(u8, length) catch return null;
    return bytes.ptr;
}

/// Releases a buffer previously returned by `lualike_wasm_alloc`.
export fn lualike_wasm_free(pointer: [*]u8, length: usize) void {
    allocator.free(pointer[0..length]);
}

/// Creates a persistent portable-Wasm VM session.
export fn lualike_wasm_session_create() ?*Session {
    return Session.init() catch null;
}

/// Destroys a session and all environment-owned values.
export fn lualike_wasm_session_destroy(session: ?*Session) void {
    if (session) |value| value.deinit();
}

/// Executes source by compiling it to the portable register bytecode.
export fn lualike_wasm_session_execute(
    session: *Session,
    source: [*]const u8,
    length: usize,
) i32 {
    session.beginExecution();
    session.executeSource(source[0..length]) catch |err| {
        session.recordError(err);
        return 1;
    };
    return 0;
}

/// Executes an official Lua binary chunk without source fallback.
export fn lualike_wasm_session_execute_bytecode(
    session: *Session,
    bytes: [*]const u8,
    length: usize,
) i32 {
    session.beginExecution();
    session.executeChunk(bytes[0..length]) catch |err| {
        session.recordError(err);
        return 1;
    };
    return 0;
}

/// Returns the scalar result tag: nil=0, boolean=1, number=2, string=3,
/// integer=4.
export fn lualike_wasm_session_result_type(session: *Session) u32 {
    return switch (session.result) {
        .nil => 0,
        .boolean => 1,
        .number => 2,
        .string => 3,
        .integer => 4,
        else => 5,
    };
}

export fn lualike_wasm_session_boolean(session: *Session) bool {
    return session.result == .boolean and session.result.boolean;
}

export fn lualike_wasm_session_number(session: *Session) f64 {
    return switch (session.result) {
        .number => |value| value,
        .integer => |value| @floatFromInt(value),
        else => 0,
    };
}

export fn lualike_wasm_session_integer(session: *Session) i64 {
    return if (session.result == .integer) session.result.integer else 0;
}

/// Returns an integer result through the browser's Number-compatible ABI.
export fn lualike_wasm_session_integer_number(session: *Session) f64 {
    return if (session.result == .integer)
        @floatFromInt(session.result.integer)
    else
        0;
}

export fn lualike_wasm_session_string(session: *Session) [*]const u8 {
    return if (session.result == .string) session.result.string.ptr else "";
}

export fn lualike_wasm_session_string_length(session: *Session) usize {
    return if (session.result == .string) session.result.string.len else 0;
}

export fn lualike_wasm_session_output(session: *Session) [*]const u8 {
    return if (session.output.items.len == 0) "" else session.output.items.ptr;
}

export fn lualike_wasm_session_output_length(session: *Session) usize {
    return session.output.items.len;
}

/// Returns the latest execution error while the session remains alive.
export fn lualike_wasm_session_error(session: *Session) [*]const u8 {
    return session.error_message.ptr;
}

export fn lualike_wasm_session_error_length(session: *Session) usize {
    return session.error_message.len;
}
