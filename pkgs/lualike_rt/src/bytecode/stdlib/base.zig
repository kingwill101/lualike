//! Base library for the typed bytecode VM.
const std = @import("std");
const builtin = @import("builtin");
const stdin_wire = @import("../../testing/tripwire.zig").module(enum { reserve }, error{OutOfMemory});
const shared = @import("../../shared/base_operations.zig");
const platform = if (builtin.os.tag == .freestanding)
    @import("portable_stdio.zig")
else
    @import("platform_io.zig");

fn chunkBody(bytes: []const u8) []const u8 {
    const body = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
    if (body.len == 0 or body[0] != '#') return body;
    const newline = std.mem.indexOfScalar(u8, body, '\n') orelse return "";
    if (std.mem.startsWith(u8, body[newline + 1 ..], "\x1b")) return body[newline + 1 ..];
    return body[newline..];
}

pub fn Library(comptime Core: type) type {
    return struct {
        const Adapter = struct {
            const Value = Core.Constant;
            pub const ValueType = Value;
            pub const Context = Core.NativeContext;
            pub fn nilValue() Value {
                return .nil;
            }
            pub fn truthy(value: Value) bool {
                return Core.truthy(value);
            }
            pub fn text(value: Value) ?[]const u8 {
                return if (value == .string) value.string else null;
            }
            pub fn integer(value: Value) !i64 {
                return switch (value) {
                    .integer => |n| n,
                    .number => |n| shared.integerFromFloat(n),
                    .string => |s| shared.integerFromString(s),
                    else => error.ExpectedNumber,
                };
            }
            pub fn integerResult(_: *Context, value: i64) Value {
                return .{ .integer = value };
            }
            pub fn string(_: *Context, bytes: []const u8) Value {
                return .{ .string = bytes };
            }
            pub fn one(ctx: *Context, value: Value) ![]const Value {
                try ctx.output.append(ctx.environment.heap(), value);
                return ctx.output.items;
            }
            pub fn tag(value: Value) std.meta.Tag(Value) {
                return std.meta.activeTag(value);
            }
            pub fn raise(ctx: *Context, value: Value, level: i64) anyerror {
                if (value != .string) return fail(ctx, value, "error");
                const location = ctx.errorLocation(level) catch |err| return err;
                if (location) |prefix| {
                    const message = std.mem.concat(ctx.allocator, u8, &.{ prefix, value.string }) catch |err| return err;
                    return fail(ctx, .{ .string = message }, "error");
                }
                return fail(ctx, value, "error");
            }
            pub fn fail(ctx: *Context, value: ?Value, fallback: []const u8) anyerror {
                ctx.environment.setError(value orelse .{ .string = fallback }) catch |err| return err;
                return error.LuaError;
            }
        };
        const Common = shared.Operations(Adapter);
        fn printValues(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            for (args, 0..) |value, index| {
                if (index != 0) try ctx.environment.writeOutput("\t");
                if (Core.metamethod(ctx.environment, value, "__tostring") != .nil) {
                    try ctx.environment.writeOutput((try ctx.toString(value)).string);
                    continue;
                }
                var buffer: [64]u8 = undefined;
                try ctx.environment.writeOutput(try Core.valueText(&buffer, value));
            }
            try ctx.environment.writeOutput("\n");
            return &.{};
        }
        fn collectGarbage(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (ctx.environment.finalizing) return Adapter.one(ctx, .nil);
            const mode = if (args.len == 0 or args[0] == .nil) "collect" else Adapter.text(args[0]) orelse return Adapter.fail(ctx, null, try std.fmt.allocPrint(ctx.allocator, "bad argument #1 to 'collectgarbage' (string expected, got {s})", .{Core.diagnosticType(ctx.environment, args[0])}));
            if (std.mem.eql(u8, mode, "isrunning")) return Adapter.one(ctx, .{ .boolean = ctx.environment.gc_running });
            if (std.mem.eql(u8, mode, "stop") or std.mem.eql(u8, mode, "restart")) {
                ctx.environment.gc_running = std.mem.eql(u8, mode, "restart");
                return Adapter.one(ctx, .{ .integer = 0 });
            }
            if (std.mem.eql(u8, mode, "collect")) {
                try ctx.collect();
                return Adapter.one(ctx, .{ .integer = 0 });
            }
            const env = ctx.environment;
            if (std.meta.stringToEnum(Core.Environment.GcMode, mode)) |next| {
                const previous = env.gc_mode;
                if (next != previous) {
                    try ctx.collect();
                    env.gc_mode = next;
                }
                return Adapter.one(ctx, .{ .string = @tagName(previous) });
            }
            if (std.mem.eql(u8, mode, "step")) {
                const amount = if (args.len > 1 and args[1] != .nil) try Adapter.integer(args[1]) else 0;
                return Adapter.one(ctx, .{ .boolean = try ctx.collectStep(@intCast(@max(0, amount))) });
            }
            if (std.mem.eql(u8, mode, "param")) {
                if (args.len < 2 or args[1] != .string) return ctx.argumentTypeError("collectgarbage", args, 1, "string");
                inline for (@typeInfo(Core.Environment.GcParams).@"struct".fields) |field| {
                    if (std.mem.eql(u8, args[1].string, field.name)) {
                        const slot = &@field(env.gc_params, field.name);
                        const old = slot.*;
                        if (args.len > 2 and args[2] != .nil) {
                            const requested = try Adapter.integer(args[2]);
                            if (requested >= 0) {
                                const scaled: usize = (@as(usize, @intCast(@min(requested, 396800))) * 128 + 99) / 100;
                                const shift: std.math.Log2Int(usize) = if (scaled < 32) 0 else @intCast(std.math.log2_int(usize, scaled) - 4);
                                slot.* = ((scaled >> shift) << shift) * 100 / 128;
                            }
                        }
                        return Adapter.one(ctx, .{ .integer = @intCast(old) });
                    }
                }
                return ctx.argumentError("collectgarbage", 1, "invalid option");
            }
            if (!std.mem.eql(u8, mode, "count")) {
                return Adapter.fail(ctx, null, try std.fmt.allocPrint(ctx.allocator, "bad argument #1 to 'collectgarbage' (invalid option '{s}')", .{mode}));
            }
            try ctx.output.append(ctx.environment.heap(), .nil);
            const bytes = ctx.environment.tracked.bytes;
            ctx.output.items[ctx.output.items.len - 1] = .{ .number = @as(f64, @floatFromInt(bytes)) / 1024.0 };
            return ctx.output.items;
        }
        fn toNumber(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len == 0) return Adapter.fail(ctx, null, "value expected");
            if (args.len > 1 and args[1] != .nil) {
                const base = Adapter.integer(args[1]) catch return Adapter.fail(ctx, null, "number expected");
                if (base < 2 or base > 36) return Adapter.fail(ctx, null, "base out of range");
                if (args[0] != .string) return Adapter.fail(ctx, null, "string expected");
                var text = std.mem.trim(u8, args[0].string, " \t\n\r\x0b\x0c");
                if (text.len == 0) return Adapter.one(ctx, .nil);
                const negative = text[0] == '-';
                if (negative or text[0] == '+') text = text[1..];
                if (text.len == 0) return Adapter.one(ctx, .nil);
                var value: u64 = 0;
                for (text) |byte| {
                    const digit = std.fmt.charToDigit(byte, @intCast(base)) catch return Adapter.one(ctx, .nil);
                    value = value *% @as(u64, @intCast(base)) +% digit;
                }
                return Adapter.one(ctx, .{ .integer = @bitCast(if (negative) 0 -% value else value) });
            }
            if (args[0] == .integer or args[0] == .number) return Adapter.one(ctx, args[0]);
            if (args[0] != .string) return Adapter.one(ctx, .nil);
            const parsed = shared.parseNumber(args[0].string) catch return Adapter.one(ctx, .nil);
            return Adapter.one(ctx, switch (parsed) {
                .integer => |n| .{ .integer = n },
                .number => |n| .{ .number = n },
            });
        }
        fn toString(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len == 0) return Adapter.fail(ctx, null, "value expected");
            return Adapter.one(ctx, try ctx.toString(args[0]));
        }
        fn rawLen(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len == 0) return Adapter.fail(ctx, null, "table or string expected");
            const length: i64 = switch (args[0]) {
                .string => |text| @intCast(text.len),
                .table => |table| table.length(),
                else => return Adapter.fail(ctx, null, "table or string expected"),
            };
            return Adapter.one(ctx, .{ .integer = length });
        }
        fn rawEqual(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len < 2) return Adapter.fail(ctx, null, "two values expected");
            return Adapter.one(ctx, .{ .boolean = Core.rawEqual(args[0], args[1]) });
        }
        fn nextValue(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len == 0 or args[0] != .table) return Adapter.fail(ctx, null, "table expected");
            const entry = try args[0].table.next(if (args.len > 1) args[1] else .nil) orelse return Adapter.one(ctx, .nil);
            for ([_]Core.Constant{ entry.key, entry.value }) |value| {
                const owned = try ctx.environment.ownValue(value);
                try ctx.output.append(ctx.environment.heap(), owned);
            }
            return ctx.output.items;
        }
        pub fn pairsValues(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len == 0 or args[0] != .table) return Adapter.fail(ctx, null, "bad argument #1 to 'pairs' (table expected)");
            try ctx.output.appendSlice(ctx.environment.heap(), &.{ .{ .native = nextValue }, args[0], .nil });
            return ctx.output.items;
        }
        fn ipairsNext(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len < 2 or args[0] != .table) return Adapter.fail(ctx, null, "table expected");
            const index = (try Adapter.integer(args[1])) +% 1;
            const value = try ctx.getIndex(args[0], .{ .integer = index });
            if (value == .nil) return Adapter.one(ctx, .nil);
            const owned = try ctx.environment.ownValue(value);
            try ctx.output.appendSlice(ctx.environment.heap(), &.{ .{ .integer = index }, owned });
            return ctx.output.items;
        }
        fn ipairsValues(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len == 0 or args[0] != .table) return Adapter.fail(ctx, null, "bad argument #1 to 'ipairs' (table expected)");
            try ctx.output.appendSlice(ctx.environment.heap(), &.{ .{ .native = ipairsNext }, args[0], .{ .integer = 0 } });
            return ctx.output.items;
        }
        fn rawSet(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len < 3 or args[0] != .table) return Adapter.fail(ctx, null, "table and value expected");
            try args[0].table.set(args[1], args[2]);
            return Adapter.one(ctx, args[0]);
        }
        fn rawGet(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len < 2 or args[0] != .table) return Adapter.fail(ctx, null, "table and key expected");
            const value = args[0].table.get(args[1]);
            return Adapter.one(ctx, try ctx.environment.ownValue(value));
        }
        fn getMetatable(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len == 0) return Adapter.fail(ctx, null, "value expected");
            const table = Core.rawMetatable(ctx.environment, args[0]) orelse return Adapter.one(ctx, .nil);
            const protected = table.get(.{ .string = "__metatable" });
            const value: Core.Constant = if (protected != .nil) protected else .{ .table = table };
            return Adapter.one(ctx, try ctx.environment.ownValue(value));
        }
        fn setMetatable(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len == 0 or args[0] != .table) return ctx.argumentTypeError("setmetatable", args, 0, "table");
            if (args.len < 2 or (args[1] != .table and args[1] != .nil)) return ctx.argumentTypeError("setmetatable", args, 1, "nil or table");
            const table = args[0].table;
            if (table.metatable) |old| {
                if (old.get(.{ .string = "__metatable" }) != .nil)
                    return Adapter.fail(ctx, null, "cannot change a protected metatable");
            }
            try ctx.environment.setTableMetatable(table, if (args[1] == .table) args[1].table else null);
            return Adapter.one(ctx, args[0]);
        }
        fn loadFailure(ctx: *Core.NativeContext, message: []const u8) ![]const Core.Constant {
            try ctx.output.appendSlice(ctx.environment.heap(), &.{
                .nil, .{ .string = try ctx.allocator.dupe(u8, message) },
            });
            return ctx.output.items;
        }
        fn loadError(ctx: *Core.NativeContext, err: anyerror) ![]const Core.Constant {
            if (err == error.LuaError) {
                var buffer: [64]u8 = undefined;
                if (ctx.environment.last_error) |reason| return loadFailure(ctx, try Core.valueText(&buffer, reason));
            }
            return loadFailure(ctx, @errorName(err));
        }

        pub const CompiledChunk = union(enum) {
            function: Core.Constant,
            failure: []const u8,
        };

        /// Compiles source or a binary chunk into a closure. Failure text is
        /// allocated in `ctx.allocator` so callers can report it Lua-style.
        pub fn compileChunk(ctx: *Core.NativeContext, source: []const u8, name: []const u8, env_value: ?Core.Constant) anyerror!CompiledChunk {
            const binary = source.len != 0 and source[0] == 0x1b;
            // The arena's backing slabs are tracked once; transferring the
            // arena to the environment changes ownership, not accounting.
            var arena = std.heap.ArenaAllocator.init(ctx.environment.heap());
            defer arena.deinit();
            const allocator = arena.allocator();
            var diagnostic: @import("../compiler.zig").Diagnostic = .{};
            const prototype = if (binary) blk: {
                const bytes = try allocator.dupe(u8, source);
                const p = try allocator.create(Core.Prototype);
                p.* = Core.parse(allocator, bytes) catch |err| {
                    if (err == error.TruncatedChunk) {
                        const label = if (name.len == 0) name else switch (name[0]) {
                            '@', '=' => name[1..],
                            0x1b => "binary string",
                            else => name,
                        };
                        return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "{s}: bad binary format (truncated chunk)", .{label}) };
                    }
                    return .{ .failure = try ctx.allocator.dupe(u8, @errorName(err)) };
                };
                break :blk p;
            } else @import("../compiler.zig").compileDiagnosed(allocator, source, &diagnostic) catch |err| {
                const message = diagnostic.message orelse @errorName(err);
                if (std.mem.startsWith(u8, message, ":")) {
                    const label = try @import("../../frontend/parser.zig").shortSource(ctx.allocator, name);
                    return .{ .failure = try std.mem.concat(ctx.allocator, u8, &.{ label, message }) };
                }
                return .{ .failure = try ctx.allocator.dupe(u8, message) };
            };
            if (!binary) {
                const Names = struct {
                    fn apply(proto: *Core.Prototype, owned: []const u8) void {
                        proto.source_name = owned;
                        for (proto.children) |*child| apply(child, owned);
                    }
                };
                Names.apply(prototype, try allocator.dupe(u8, name));
            }
            _ = Core.prepare(allocator, prototype.*) catch |err|
                return .{ .failure = try ctx.allocator.dupe(u8, @errorName(err)) };
            const strings = try ctx.environment.strings();
            const checkpoint = strings.checkpoint();
            Core.ownLiterals(ctx.environment, prototype.*) catch |err| {
                return .{ .failure = try ctx.allocator.dupe(u8, @errorName(err)) };
            };
            ctx.environment.retainPrototype(&arena, prototype) catch |err| {
                strings.rollback(checkpoint);
                return .{ .failure = try ctx.allocator.dupe(u8, @errorName(err)) };
            };
            const closure = try ctx.environment.newFunction(prototype);
            for (closure.upvalues, 0..) |*slot, index| {
                const cell = try ctx.environment.newCell();
                if (index == 0) {
                    const value = env_value orelse Core.Constant{ .table = try ctx.environment.globalTable() };
                    cell.closed = try ctx.environment.ownCapture(value);
                }
                slot.* = cell;
            }
            return .{ .function = .{ .function = closure } };
        }
        fn loadMode(ctx: *Core.NativeContext, args: []const Core.Constant, comptime index: usize, comptime name: []const u8) ![]const u8 {
            if (args.len <= index or args[index] == .nil) return "bt";
            const argument = Adapter.text(args[index]) orelse return Adapter.fail(ctx, null, name ++ " mode must be a string");
            const mode = std.mem.sliceTo(argument, 0);
            if (std.mem.indexOfScalar(u8, mode, 'B') != null)
                return Adapter.fail(ctx, null, std.fmt.comptimePrint("bad argument #{d} to '{s}' (invalid mode)", .{ index + 1, name }));
            return mode;
        }

        fn loadChunk(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len == 0) return Adapter.fail(ctx, null, "bad argument #1 to 'load' (function expected, got no value)");
            const mode = try loadMode(ctx, args, 2, "load");
            var chunks: std.ArrayList(u8) = .empty;
            defer chunks.deinit(ctx.allocator);
            var number_buffer: [64]u8 = undefined;
            const source = switch (args[0]) {
                .string, .integer, .number => try Core.valueText(&number_buffer, args[0]),
                .function, .native => blk: {
                    while (true) {
                        const part = ctx.callOne(args[0], &.{}) catch |err| return loadError(ctx, err);
                        const bytes = switch (part) {
                            .nil => break,
                            .string, .integer, .number => try Core.valueText(&number_buffer, part),
                            else => return loadFailure(ctx, "reader function must return a string"),
                        };
                        if (bytes.len == 0) break;
                        if (bytes.len > Core.max_chunk_bytes - chunks.items.len) return loadFailure(ctx, "ChunkLimitExceeded");
                        try chunks.appendSlice(ctx.allocator, bytes);
                    }
                    break :blk chunks.items;
                },
                else => return Adapter.fail(ctx, null, "bad argument #1 to 'load' (function expected)"),
            };
            if (source.len > Core.max_chunk_bytes) return loadFailure(ctx, "ChunkLimitExceeded");
            const binary = source.len != 0 and source[0] == 0x1b;
            if (std.mem.indexOfScalar(u8, mode, if (binary) 'b' else 't') == null)
                return loadFailure(ctx, try std.fmt.allocPrint(ctx.allocator, "attempt to load a {s} chunk (mode is '{s}')", .{ if (binary) "binary" else "text", mode }));
            const name = if (args.len > 1 and args[1] != .nil)
                Adapter.text(args[1]) orelse return Adapter.fail(ctx, null, "chunk name must be a string")
            else if (args[0] == .function or args[0] == .native) "=(load)" else source;
            const chunk = try compileChunk(ctx, source, name, if (args.len > 3) args[3] else null);
            return switch (chunk) {
                .function => |value| Adapter.one(ctx, value),
                .failure => |message| loadFailure(ctx, message),
            };
        }
        fn readStdin(ctx: *Core.NativeContext, limit: usize) ![]u8 {
            var input: std.ArrayList(u8) = .empty;
            defer input.deinit(ctx.allocator);
            while (true) {
                const count = @min(4096, (limit - input.items.len) +| 1);
                try stdin_wire.check(.reserve);
                try input.ensureUnusedCapacity(ctx.allocator, count);
                const dest = input.unusedCapacitySlice()[0..count];
                const n = if (ctx.environment.provides(.stdin_read)) blk: {
                    const value = try ctx.environment.service(.stdin_read, &.{.{ .integer = @intCast(count) }});
                    if (value == .nil) break :blk 0;
                    if (value != .string or value.string.len > count) return error.InvalidHostResult;
                    @memcpy(dest[0..value.string.len], value.string);
                    break :blk value.string.len;
                } else try platform.readStdin(dest);
                if (n == 0) break;
                if (n > limit - input.items.len) return error.FileTooLarge;
                input.items.len += n;
            }
            return input.toOwnedSlice(ctx.allocator);
        }

        fn loadFile(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            const path: ?[]const u8 = if (args.len == 0 or args[0] == .nil) null else Adapter.text(args[0]) orelse
                return Adapter.fail(ctx, null, "bad argument #1 to 'loadfile' (string expected)");
            const mode = try loadMode(ctx, args, 1, "loadfile");
            const bytes = if (path) |filename| blk: {
                const virtual = ctx.environment.readHostFile(ctx.allocator, filename, Core.max_chunk_bytes) catch |err|
                    return loadError(ctx, err);
                const resolved: ?[]u8 = virtual orelse if (ctx.environment.provides(.module_file)) null else if (comptime builtin.os.tag == .freestanding) null else @import("files.zig").readFile(ctx.allocator, filename, Core.max_chunk_bytes) catch |err| return loadError(ctx, err);
                break :blk resolved orelse return loadFailure(ctx, try std.fmt.allocPrint(ctx.allocator, "cannot open {s}", .{filename}));
            } else readStdin(ctx, Core.max_chunk_bytes) catch |err| return loadError(ctx, err);
            const source = chunkBody(bytes);
            const binary = source.len != 0 and source[0] == 0x1b;
            if (std.mem.indexOfScalar(u8, mode, if (binary) 'b' else 't') == null)
                return loadFailure(ctx, try std.fmt.allocPrint(ctx.allocator, "attempt to load a {s} chunk (mode is '{s}')", .{ if (binary) "binary" else "text", mode }));
            const name = if (path) |filename| try std.fmt.allocPrint(ctx.allocator, "@{s}", .{filename}) else "=stdin";
            const chunk = try compileChunk(ctx, source, name, if (args.len > 2) args[2] else null);
            return switch (chunk) {
                .function => |value| Adapter.one(ctx, value),
                .failure => |message| loadFailure(ctx, message),
            };
        }
        pub fn doFileLoader(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            const loaded = try loadFile(ctx, args[0..@min(args.len, 1)]);
            const first = loaded[0];
            if (first == .nil) {
                const message = if (loaded.len > 1 and loaded[1] == .string) loaded[1].string else "cannot load file";
                return Adapter.fail(ctx, null, message);
            }
            return loaded;
        }
        pub fn doFile(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            const loaded = try doFileLoader(ctx, args);
            const first = loaded[0];
            ctx.output.clearRetainingCapacity();
            try ctx.callAll(first, &.{}, ctx.output);
            return ctx.output.items;
        }
        fn warn(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            if (args.len == 0) return ctx.argumentTypeError("warn", args, 0, "string");
            for (args, 0..) |value, i| switch (value) {
                .string, .integer, .number => {},
                else => return ctx.argumentTypeError("warn", args, i, "string"),
            };
            if (args.len == 1 and args[0] == .string and std.mem.startsWith(u8, args[0].string, "@")) {
                const control = args[0].string;
                if (std.mem.eql(u8, control, "@on")) ctx.environment.warnings_enabled = true;
                if (std.mem.eql(u8, control, "@off")) ctx.environment.warnings_enabled = false;
                return &.{};
            }
            if (ctx.environment.warnings_enabled) {
                var message = std.Io.Writer.Allocating.init(ctx.allocator);
                defer message.deinit();
                try message.writer.writeAll("Lua warning: ");
                for (args) |value| {
                    var buf: [64]u8 = undefined;
                    try message.writer.writeAll(try Core.valueText(&buf, value));
                }
                try message.writer.writeByte('\n');
                try ctx.environment.writeErrorOutput(message.written());
            }
            return &.{};
        }
        pub fn install(env: *Core.Environment) !void {
            try env.set("rawget", .{ .native = rawGet });
            try env.set("rawlen", .{ .native = rawLen });
            try env.set("rawequal", .{ .native = rawEqual });
            try env.set("getmetatable", .{ .native = getMetatable });
            try env.set("setmetatable", .{ .native = setMetatable });
            try env.set("load", .{ .native = loadChunk });
            try env.set("loadfile", .{ .native = loadFile });
            try env.set("dofile", .{ .native = doFile });
            try env.set("tonumber", .{ .native = toNumber });
            try env.set("tostring", .{ .native = toString });
            try env.set("next", .{ .native = nextValue });
            try env.set("pairs", .{ .native = Core.pairsCall });
            try env.set("ipairs", .{ .native = ipairsValues });
            try env.set("rawset", .{ .native = rawSet });
            try env.set("print", .{ .native = printValues });
            try env.set("warn", .{ .native = warn });
            try env.set("collectgarbage", .{ .native = collectGarbage });
            try env.set("assert", .{ .native = Common.assertValues });
            try env.set("type", .{ .native = Common.typeValues });
            try env.set("select", .{ .native = Common.selectValues });
            try env.set("error", .{ .native = Common.errorValues });
            try env.set("pcall", .{ .native = Core.protectedCall });
            try env.set("xpcall", .{ .native = Core.protectedCallWithHandler });
            try env.set("_G", .{ .table = try env.globalTable() });
            try env.set("_VERSION", .{ .string = "Lua 5.5" });
        }
    };
}

test "loadfile stdin reads bounded provider chunks and retries before consuming input" {
    const vm = @import("../vm.zig");
    const Provider = struct {
        offset: usize = 0,
        fn call(raw: *anyopaque, op: vm.Environment.Service, args: []const vm.Constant) anyerror!vm.Constant {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqual(vm.Environment.Service.stdin_read, op);
            const source = "return 42";
            if (self.offset == source.len) return .nil;
            const n = @min(source.len - self.offset, @as(usize, @intCast(args[0].integer)), 3);
            const start = self.offset;
            self.offset += n;
            return .{ .string = source[start..self.offset] };
        }
    };
    var host: Provider = .{};
    var env: vm.Environment = .{ .allocator = std.testing.allocator, .host = .{ .context = &host }, .service_call = Provider.call, .service_mask = @as(u32, 1) << @intFromEnum(vm.Environment.Service.stdin_read) };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var output: std.ArrayList(vm.Constant) = .empty;
    defer output.deinit(env.heap());
    var ctx: vm.NativeContext = .{ .allocator = arena.allocator(), .environment = &env, .output = &output };
    defer stdin_wire.reset();
    stdin_wire.errorAlways(.reserve, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, Library(vm).readStdin(&ctx, 9));
    try stdin_wire.end(.reset);
    try std.testing.expectEqual(0, host.offset);
    try std.testing.expectEqualStrings("return 42", try Library(vm).readStdin(&ctx, 9));
    host.offset = 0;
    try std.testing.expectError(error.FileTooLarge, Library(vm).readStdin(&ctx, 8));
    host.offset = 0;
    try vm.openLibraries(&env);
    const chunk = try @import("../compiler.zig").compile(ctx.allocator, "return assert(loadfile(nil, 't'))()");
    try std.testing.expectEqual(42, (try vm.executeWithEnvironment(ctx.allocator, chunk.*, &env)).?.integer);
}
