//! String library for the typed bytecode VM. The pattern engine is shared.
const std = @import("std");
const builtin = @import("builtin");
const pattern = @import("../../shared/pattern.zig");
const shared = @import("../../shared/base_operations.zig");
pub const max_string_bytes = 16 * 1024 * 1024;

pub fn Library(comptime Core: type) type {
    return struct {
        const Value = Core.Constant;
        const Context = Core.NativeContext;
        fn fail(ctx: *Context, message: []const u8) anyerror {
            ctx.environment.setError(.{ .string = message }) catch |err| return err;
            return error.LuaError;
        }
        fn text(ctx: *Context, args: []const Value, index: usize) ![]const u8 {
            if (index >= args.len or args[index] != .string) return fail(ctx, "string expected");
            return args[index].string;
        }
        fn integer(ctx: *Context, value: Value) !i64 {
            return switch (value) {
                .integer => |n| n,
                .number => |n| shared.integerFromFloat(n),
                .string => |s| shared.integerFromString(s),
                else => fail(ctx, "number expected"),
            };
        }
        fn result(ctx: *Context, value: Value) ![]const Value {
            try ctx.output.append(ctx.environment.heap(), value);
            return ctx.output.items;
        }
        fn captureValue(ctx: *Context, match: pattern.MatchResult, index: usize) !Value {
            if (match.positions[index]) |position| return .{ .integer = @intCast(position) };
            return .{ .string = try ctx.allocator.dupe(u8, match.captures[index] orelse "") };
        }
        fn searchPattern(ctx: *Context, source: []const u8, pat: []const u8, start: usize, find_mode: bool) !?pattern.MatchResult {
            var diagnostic: pattern.Diagnostic = .{};
            const found = if (find_mode) pattern.strFindChecked(source, pat, start, &diagnostic) else pattern.strMatchChecked(source, pat, start, &diagnostic);
            return found catch {
                var buffer: [96]u8 = undefined;
                return fail(ctx, diagnostic.message(&buffer));
            };
        }
        fn add(ctx: *Context, list: *std.ArrayList(u8), bytes: []const u8) !void {
            if (bytes.len > max_string_bytes -| list.items.len) return error.ExecutionMemoryLimit;
            try list.appendSlice(ctx.allocator, bytes);
        }
        fn relative(index: i64, length: usize) i64 {
            return if (index < 0) @as(i64, @intCast(length)) + index + 1 else index;
        }
        fn subIndex(ctx: *Context, args: []const Value, index: usize) !i64 {
            if (index >= args.len) return ctx.argumentTypeError("string.sub", args, index, "number");
            return switch (args[index]) {
                .integer => |n| n,
                .number => |n| shared.integerFromFloat(n) catch return ctx.argumentError("string.sub", index, "number has no integer representation"),
                .string => |s| shared.integerFromString(s) catch |err| switch (err) {
                    error.NotInteger => return ctx.argumentError("string.sub", index, "number has no integer representation"),
                    error.ExpectedNumber => return ctx.argumentTypeError("string.sub", args, index, "number"),
                },
                else => ctx.argumentTypeError("string.sub", args, index, "number"),
            };
        }

        pub fn sub(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0) return ctx.argumentTypeError("string.sub", args, 0, "string");
            var buffer: [64]u8 = undefined;
            const s = switch (args[0]) {
                .string => |s| s,
                .number, .integer => try Core.valueText(&buffer, args[0]),
                else => return ctx.argumentTypeError("string.sub", args, 0, "string"),
            };
            const first = @max(1, relative(try subIndex(ctx, args, 1), s.len));
            const last = @min(@as(i64, @intCast(s.len)), relative(if (args.len > 2 and args[2] != .nil) try subIndex(ctx, args, 2) else -1, s.len));
            const slice = if (first > last) "" else s[@intCast(first - 1)..@intCast(last)];
            return result(ctx, .{ .string = try ctx.allocator.dupe(u8, slice) });
        }
        pub fn rep(ctx: *Context, args: []const Value) anyerror![]const Value {
            const s = try text(ctx, args, 0);
            if (args.len < 2) return fail(ctx, "number expected");
            const count = try integer(ctx, args[1]);
            const separator = if (args.len > 2) try text(ctx, args, 2) else "";
            if (count <= 0 or (s.len == 0 and separator.len == 0))
                return result(ctx, .{ .string = "" });
            if (@as(u64, @intCast(count)) > std.math.maxInt(usize))
                return fail(ctx, "resulting string too large");
            const n: usize = @intCast(@max(0, count));
            const size = std.math.mul(usize, s.len, n) catch return fail(ctx, "resulting string too large");
            const separators = std.math.mul(usize, separator.len, n -| 1) catch return fail(ctx, "resulting string too large");
            const total = std.math.add(usize, size, separators) catch return fail(ctx, "resulting string too large");
            if (total > max_string_bytes) return fail(ctx, "resulting string too large");
            const output = try ctx.allocator.alloc(u8, total);
            var offset: usize = 0;
            if (total != 0) for (0..n) |i| {
                if (i != 0) {
                    @memcpy(output[offset..][0..separator.len], separator);
                    offset += separator.len;
                }
                @memcpy(output[offset..][0..s.len], s);
                offset += s.len;
            };
            return result(ctx, .{ .string = output });
        }
        pub fn byte(ctx: *Context, args: []const Value) anyerror![]const Value {
            const s = try text(ctx, args, 0);
            const first = if (args.len > 1) try integer(ctx, args[1]) else 1;
            const last = if (args.len > 2) try integer(ctx, args[2]) else first;
            const start = @max(1, relative(first, s.len));
            const end = @min(@as(i64, @intCast(s.len)), relative(last, s.len));
            if (start <= end) for (s[@intCast(start - 1)..@intCast(end)]) |c| {
                try ctx.output.append(ctx.environment.heap(), .{ .integer = c });
            };
            return ctx.output.items;
        }
        pub fn char(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len > max_string_bytes) return error.ExecutionMemoryLimit;
            const output = try ctx.allocator.alloc(u8, args.len);
            for (args, 0..) |arg, i| {
                const c = try integer(ctx, arg);
                if (c < 0 or c > 255) return fail(ctx, "value out of range");
                output[i] = @intCast(c);
            }
            return result(ctx, .{ .string = output });
        }
        pub fn find(ctx: *Context, args: []const Value) anyerror![]const Value {
            const s = try text(ctx, args, 0);
            const p = try text(ctx, args, 1);
            const start = @max(1, relative(if (args.len > 2) try integer(ctx, args[2]) else 1, s.len));
            if (start > s.len + 1) return result(ctx, .nil);
            if (args.len > 3 and Core.truthy(args[3])) {
                const index = std.mem.indexOfPos(u8, s, @intCast(start - 1), p) orelse return result(ctx, .nil);
                try ctx.output.append(ctx.environment.heap(), .{ .integer = @intCast(index + 1) });
                try ctx.output.append(ctx.environment.heap(), .{ .integer = @intCast(index + p.len) });
            } else {
                const match = try searchPattern(ctx, s, p, @intCast(start - 1), true) orelse return result(ctx, .nil);
                try ctx.output.append(ctx.environment.heap(), .{ .integer = @intCast(match.start + 1) });
                try ctx.output.append(ctx.environment.heap(), .{ .integer = @intCast(match.end) });
                for (0..match.capture_count) |i|
                    try ctx.output.append(ctx.environment.heap(), try captureValue(ctx, match, i));
            }
            return ctx.output.items;
        }
        fn matchValues(ctx: *Context, args: []const Value) anyerror![]const Value {
            const s = try text(ctx, args, 0);
            const p = try text(ctx, args, 1);
            const start = @max(1, relative(if (args.len > 2) try integer(ctx, args[2]) else 1, s.len));
            if (start > s.len + 1) return result(ctx, .nil);
            const found = try searchPattern(ctx, s, p, @intCast(start - 1), false) orelse return result(ctx, .nil);
            for (0..found.capture_count) |i|
                try ctx.output.append(ctx.environment.heap(), try captureValue(ctx, found, i));
            return ctx.output.items;
        }
        fn len(ctx: *Context, args: []const Value) anyerror![]const Value {
            return result(ctx, .{ .integer = @intCast((try text(ctx, args, 0)).len) });
        }
        fn upper(ctx: *Context, args: []const Value) anyerror![]const Value {
            const output = try ctx.allocator.dupe(u8, try text(ctx, args, 0));
            for (output) |*b| b.* = std.ascii.toUpper(b.*);
            return result(ctx, .{ .string = output });
        }
        fn lower(ctx: *Context, args: []const Value) anyerror![]const Value {
            const output = try ctx.allocator.dupe(u8, try text(ctx, args, 0));
            for (output) |*b| b.* = std.ascii.toLower(b.*);
            return result(ctx, .{ .string = output });
        }

        pub fn format(ctx: *Context, args: []const Value) anyerror![]const Value {
            const fmt = try text(ctx, args, 0);
            var output: std.ArrayList(u8) = .empty;
            defer output.deinit(ctx.allocator);
            var i: usize = 0;
            var argument: usize = 1;
            while (i < fmt.len) {
                if (fmt[i] != '%') {
                    try add(ctx, &output, fmt[i..][0..1]);
                    i += 1;
                    continue;
                }
                i += 1;
                if (i < fmt.len and fmt[i] == '%') {
                    try add(ctx, &output, "%");
                    i += 1;
                    continue;
                }
                var left = false;
                var zero = false;
                var plus = false;
                var space = false;
                var alternate = false;
                const modifiers_start = i;
                while (i < fmt.len and std.mem.indexOfScalar(u8, "-+ #0", fmt[i]) != null) : (i += 1) {
                    if (i - modifiers_start >= 20) return fail(ctx, "invalid format (too long)");
                    switch (fmt[i]) {
                        '-' => left = true,
                        '+' => plus = true,
                        ' ' => space = true,
                        '#' => alternate = true,
                        '0' => zero = true,
                        else => unreachable,
                    }
                }
                var width: usize = 0;
                var width_digits: usize = 0;
                while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {
                    if (i - modifiers_start >= 20) return fail(ctx, "invalid format (too long)");
                    width = @min(1000, width * 10 + fmt[i] - '0');
                    width_digits += 1;
                }
                var precision: ?usize = null;
                var precision_digits: usize = 0;
                if (i < fmt.len and fmt[i] == '.') {
                    i += 1;
                    precision = 0;
                    while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {
                        if (i - modifiers_start >= 20) return fail(ctx, "invalid format (too long)");
                        precision = @min(1000, precision.? * 10 + fmt[i] - '0');
                        precision_digits += 1;
                    }
                }
                if (i - modifiers_start > 20) return fail(ctx, "invalid format (too long)");
                if (i == fmt.len) return fail(ctx, "invalid conversion");
                if (argument >= args.len) return fail(ctx, "no value");
                const spec = fmt[i];
                i += 1;
                const float_spec = std.mem.indexOfScalar(u8, "feEgGaA", spec) != null;
                if (std.mem.indexOfScalar(u8, "diuoxXfeEgGaAcsqp", spec) == null or
                    (alternate and !(std.mem.indexOfScalar(u8, "oxX", spec) != null or float_spec)) or
                    ((plus or space) and !(spec == 'd' or spec == 'i' or float_spec)) or
                    (precision != null and (spec == 'c' or spec == 'p' or spec == 'q')) or
                    (zero and (spec == 'c' or spec == 's' or spec == 'p' or spec == 'q')) or
                    (left and zero and (spec == 'c' or spec == 's' or spec == 'p' or spec == 'q')))
                    return fail(ctx, "invalid conversion to format");
                if (width_digits > 2 or precision_digits > 2) return fail(ctx, "invalid conversion to format");
                const value = args[argument];
                argument += 1;
                var buffer: [2048]u8 = undefined;
                var rendered: []const u8 = switch (spec) {
                    'q' => blk: {
                        if (left or zero or plus or space or alternate or width != 0 or precision != null)
                            return fail(ctx, "specifier '%q' cannot have modifiers");
                        var quoted: std.ArrayList(u8) = .empty;
                        defer quoted.deinit(ctx.allocator);
                        if (value != .string) {
                            const literal = switch (value) {
                                .nil => "nil",
                                .boolean => |b| if (b) "true" else "false",
                                .integer => |n| if (n == std.math.minInt(i64))
                                    try std.fmt.bufPrint(&buffer, "0x{x}", .{@as(u64, 1) << 63})
                                else
                                    try std.fmt.bufPrint(&buffer, "{d}", .{n}),
                                .number => |n| if (std.math.isNan(n))
                                    "(0/0)"
                                else if (std.math.isInf(n))
                                    if (n < 0) "-1e9999" else "1e9999"
                                else blk_float: {
                                    if (comptime builtin.os.tag == .freestanding)
                                        break :blk_float try std.fmt.bufPrint(&buffer, "{x}", .{n});
                                    break :blk_float try @import("native_format.zig").float(&buffer, "%a", n);
                                },
                                else => return fail(ctx, "no literal"),
                            };
                            try add(ctx, &quoted, literal);
                            break :blk try quoted.toOwnedSlice(ctx.allocator);
                        }
                        try add(ctx, &quoted, "\"");
                        for (value.string, 0..) |character, offset| {
                            if (character == '"' or character == '\\' or character == '\n') {
                                try add(ctx, &quoted, &.{ '\\', character });
                            } else if (character < 32 or character == 127) {
                                var escape: [8]u8 = undefined;
                                const followed_by_digit = offset + 1 < value.string.len and
                                    std.ascii.isDigit(value.string[offset + 1]);
                                const escaped = if (followed_by_digit)
                                    try std.fmt.bufPrint(&escape, "\\{d:0>3}", .{character})
                                else
                                    try std.fmt.bufPrint(&escape, "\\{d}", .{character});
                                try add(ctx, &quoted, escaped);
                            } else try add(ctx, &quoted, &.{character});
                        }
                        try add(ctx, &quoted, "\"");
                        break :blk try quoted.toOwnedSlice(ctx.allocator);
                    },
                    's' => (try ctx.toString(value)).string,
                    'c' => blk: {
                        if (precision != null)
                            return fail(ctx, "invalid conversion");
                        const c = try integer(ctx, value);
                        buffer[0] = @truncate(@as(u64, @bitCast(c)));
                        break :blk buffer[0..1];
                    },
                    'p' => blk: {
                        const address: ?usize = switch (value) {
                            .string => |s| @intFromPtr(s.ptr),
                            .table => |p| @intFromPtr(p),
                            .function => |p| @intFromPtr(p),
                            .native => |p| @intFromPtr(p),
                            .light_userdata => |p| if (p == 0) null else p,
                            .userdata => |p| @intFromPtr(p),
                            .thread => |p| @intFromPtr(p),
                            else => null,
                        };
                        break :blk if (address) |p| try std.fmt.bufPrint(&buffer, "0x{x}", .{p}) else "(null)";
                    },
                    'd', 'i', 'u', 'o', 'x', 'X', 'f', 'e', 'E', 'g', 'G', 'a', 'A' => blk: {
                        const number: f64 = switch (value) {
                            .integer => |n| @floatFromInt(n),
                            .number => |n| n,
                            .string => |s| switch (try shared.parseNumber(s)) {
                                .integer => |n| @floatFromInt(n),
                                .number => |n| n,
                            },
                            else => return fail(ctx, "number expected"),
                        };
                        var spec_buffer: [64]u8 = undefined;
                        const is_integer = std.mem.indexOfScalar(u8, "diuoxX", spec) != null;
                        if (comptime builtin.os.tag == .freestanding) {
                            break :blk try @import("portable_format.zig").render(ctx.allocator, &buffer, spec, number, if (is_integer) try integer(ctx, value) else null, .{ .precision = precision, .width = width, .left = left, .plus = plus, .space = space, .alternate = alternate, .zero = zero });
                        }
                        var spec_len: usize = 0;
                        spec_buffer[spec_len] = '%';
                        spec_len += 1;
                        if (left) {
                            spec_buffer[spec_len] = '-';
                            spec_len += 1;
                        }
                        if (plus) {
                            spec_buffer[spec_len] = '+';
                            spec_len += 1;
                        }
                        if (space) {
                            spec_buffer[spec_len] = ' ';
                            spec_len += 1;
                        }
                        if (alternate) {
                            spec_buffer[spec_len] = '#';
                            spec_len += 1;
                        }
                        if (zero) {
                            spec_buffer[spec_len] = '0';
                            spec_len += 1;
                        }
                        if (width != 0) {
                            const w = try std.fmt.bufPrint(spec_buffer[spec_len..], "{d}", .{width});
                            spec_len += w.len;
                        }
                        if (precision) |p| {
                            spec_buffer[spec_len] = '.';
                            spec_len += 1;
                            const pr = try std.fmt.bufPrint(spec_buffer[spec_len..], "{d}", .{p});
                            spec_len += pr.len;
                        }
                        if (is_integer) {
                            spec_buffer[spec_len] = 'l';
                            spec_buffer[spec_len + 1] = 'l';
                            spec_len += 2;
                        }
                        spec_buffer[spec_len] = spec;
                        spec_buffer[spec_len + 1] = 0;
                        const nfmt: [*:0]const u8 = @ptrCast(&spec_buffer);
                        break :blk if (is_integer) switch (spec) {
                            'd', 'i' => try @import("native_format.zig").signed(&buffer, nfmt, try integer(ctx, value)),
                            'u', 'o', 'x', 'X' => try @import("native_format.zig").unsigned(&buffer, nfmt, @bitCast(try integer(ctx, value))),
                            else => unreachable,
                        } else try @import("native_format.zig").float(&buffer, nfmt, number);
                    },
                    else => return fail(ctx, "unsupported string format option"),
                };
                if (spec == 's') {
                    if ((left or width != 0 or precision != null) and std.mem.indexOfScalar(u8, rendered, 0) != null)
                        return fail(ctx, "string contains zeros");
                    if (precision) |p| rendered = rendered[0..@min(p, rendered.len)];
                }
                var field: std.ArrayList(u8) = .empty;
                defer field.deinit(ctx.allocator);
                try add(ctx, &field, rendered);
                const padding = width -| field.items.len;
                if (!left) for (0..padding) |_| try add(ctx, &output, if (zero and precision == null) "0" else " ");
                try add(ctx, &output, field.items);
                if (left) for (0..padding) |_| try add(ctx, &output, " ");
            }
            return result(ctx, .{ .string = try output.toOwnedSlice(ctx.allocator) });
        }
        fn gsub(ctx: *Context, args: []const Value) anyerror![]const Value {
            const source = try text(ctx, args, 0);
            const pat = try text(ctx, args, 1);
            if (args.len < 3) return fail(ctx, "replacement expected");
            const replacement = args[2];
            if (replacement != .string and replacement != .integer and replacement != .number and
                replacement != .table and replacement != .function and replacement != .native)
                return fail(ctx, "string, function, or table expected");
            const limit = if (args.len > 3) @max(0, try integer(ctx, args[3])) else source.len + 1;
            const anchored = pat.len != 0 and pat[0] == '^';
            var output: std.ArrayList(u8) = .empty;
            defer output.deinit(ctx.allocator);
            var search: usize = 0;
            var copied: usize = 0;
            var count: usize = 0;
            var last_end: ?usize = null;
            var substituted = false;
            while (search <= source.len and count < limit) {
                const match = try searchPattern(ctx, source, pat, search, false) orelse break;
                if (last_end != null and last_end.? == match.end) {
                    search += 1;
                    if (anchored) break;
                    continue;
                }
                const matched = source[match.start..match.end];
                if (replacement == .string or replacement == .number or replacement == .integer) {
                    substituted = true;
                    try add(ctx, &output, source[copied..match.start]);
                    copied = match.end;
                    var buffer: [64]u8 = undefined;
                    const template = try Core.valueText(&buffer, replacement);
                    var i: usize = 0;
                    while (i < template.len) : (i += 1) {
                        if (template[i] != '%') {
                            try add(ctx, &output, template[i..][0..1]);
                            continue;
                        }
                        i += 1;
                        if (i >= template.len) return fail(ctx, "invalid use of '%' in replacement string");
                        const c = template[i];
                        if (c == '%') {
                            try add(ctx, &output, "%");
                        } else if (c == '0' or (c == '1' and match.capture_count == 0)) {
                            try add(ctx, &output, matched);
                        } else if (c >= '1' and c <= '9' and c - '1' < match.capture_count) {
                            var capture_buffer: [64]u8 = undefined;
                            try add(ctx, &output, try Core.valueText(&capture_buffer, try captureValue(ctx, match, c - '1')));
                        } else if (std.ascii.isDigit(c)) {
                            var message: [48]u8 = undefined;
                            return fail(ctx, try std.fmt.bufPrint(&message, "invalid capture index %{c}", .{c}));
                        } else return fail(ctx, "invalid use of '%' in replacement string");
                    }
                } else {
                    var arguments: [pattern.LUA_MAXCAPTURES]Value = undefined;
                    const argc = @max(1, match.capture_count);
                    if (match.capture_count == 0) arguments[0] = .{ .string = matched } else {
                        for (0..match.capture_count) |i|
                            arguments[i] = try captureValue(ctx, match, i);
                    }
                    const value = if (replacement == .table) try ctx.getIndex(replacement, arguments[0]) else try ctx.callOne(replacement, arguments[0..argc]);
                    if (value != .nil and !(value == .boolean and !value.boolean)) {
                        if (value != .string and value != .integer and value != .number) {
                            var message: [96]u8 = undefined;
                            return fail(ctx, try std.fmt.bufPrint(&message, "invalid replacement value (a {s})", .{shared.typeName(std.meta.activeTag(value))}));
                        }
                        substituted = true;
                        try add(ctx, &output, source[copied..match.start]);
                        copied = match.end;
                        var buffer: [64]u8 = undefined;
                        try add(ctx, &output, try Core.valueText(&buffer, value));
                    }
                }
                count += 1;
                last_end = match.end;
                search = match.end;
                if (anchored) break;
            }
            const replaced = if (substituted) blk: {
                try add(ctx, &output, source[copied..]);
                break :blk try output.toOwnedSlice(ctx.allocator);
            } else source;
            try ctx.output.appendSlice(ctx.environment.heap(), &.{
                .{ .string = replaced }, .{ .integer = @intCast(count) },
            });
            return ctx.output.items;
        }

        const binary = @import("../../shared/binary_format.zig");
        const BinaryFormat = binary.Format;
        fn nextField(ctx: *Context, fmt: *BinaryFormat) !?binary.Field {
            return fmt.next() catch |err| {
                var buffer: [128]u8 = undefined;
                return fail(ctx, try fmt.message(&buffer, err));
            };
        }
        fn packRoom(ctx: *Context, current: usize, count: usize) !void {
            if (count > max_string_bytes -| current) return fail(ctx, "resulting string too long");
        }
        fn zeroes(ctx: *Context, output: *std.ArrayList(u8), count: usize) !void {
            try packRoom(ctx, output.items.len, count);
            @memset(try output.addManyAsSlice(ctx.allocator, count), 0);
        }
        fn unpackInteger(ctx: *Context, bytes: []const u8, signed: bool, endian: std.builtin.Endian) !i64 {
            return binary.decodeInteger(bytes, signed, endian) catch {
                var buffer: [96]u8 = undefined;
                return fail(ctx, try std.fmt.bufPrint(&buffer, "{d}-byte integer does not fit into Lua Integer", .{bytes.len}));
            };
        }
        fn packsize(ctx: *Context, args: []const Value) anyerror![]const Value {
            var fmt: BinaryFormat = .{ .bytes = try text(ctx, args, 0) };
            var size: usize = 0;
            while (try nextField(ctx, &fmt)) |field| {
                if (field.kind == .sized_string or field.kind == .zero_string)
                    return fail(ctx, "variable-length format");
                size = binary.advance(size, field.padding(size)) catch
                    return fail(ctx, "format result too large");
                size = binary.advance(size, field.size) catch
                    return fail(ctx, "format result too large");
            }
            return result(ctx, .{ .integer = @intCast(size) });
        }
        fn pack(ctx: *Context, args: []const Value) anyerror![]const Value {
            var fmt: BinaryFormat = .{ .bytes = try text(ctx, args, 0) };
            var output: std.ArrayList(u8) = .empty;
            defer output.deinit(ctx.allocator);
            var argument: usize = 1;
            while (try nextField(ctx, &fmt)) |field| {
                try zeroes(ctx, &output, field.padding(output.items.len));
                // Enforce the allocation cap before reading a missing argument
                // or attempting to materialize a gigantic fixed string.
                try packRoom(ctx, output.items.len, field.size);
                if (field.kind == .alignment) continue;
                if (field.kind == .padding) {
                    try zeroes(ctx, &output, field.size);
                    continue;
                }
                if (argument >= args.len) return fail(ctx, "value expected");
                const value = args[argument];
                argument += 1;
                var buffer: [16]u8 = undefined;
                switch (field.kind) {
                    .fixed_string, .sized_string, .zero_string => {
                        const s = try text(ctx, args, argument - 1);
                        if (field.kind == .fixed_string) {
                            if (s.len > field.size) return fail(ctx, "string longer than given size");
                            try add(ctx, &output, s);
                            try zeroes(ctx, &output, field.size - s.len);
                        } else if (field.kind == .zero_string) {
                            if (std.mem.indexOfScalar(u8, s, 0) != null)
                                return fail(ctx, "string contains zeros");
                            try packRoom(ctx, output.items.len, s.len + 1);
                            try add(ctx, &output, s);
                            try zeroes(ctx, &output, 1);
                        } else {
                            try packRoom(ctx, output.items.len + field.size, s.len);
                            binary.encodeInteger(buffer[0..field.size], @intCast(s.len), false, fmt.endian) catch
                                return fail(ctx, "string length does not fit in given size");
                            try add(ctx, &output, buffer[0..field.size]);
                            try add(ctx, &output, s);
                        }
                    },
                    .float => {
                        const n: f64 = switch (value) {
                            .integer => |v| @floatFromInt(v),
                            .number => |v| v,
                            .string => |s| switch (shared.parseNumber(s) catch return fail(ctx, "number expected")) {
                                .integer => |v| @floatFromInt(v),
                                .number => |v| v,
                            },
                            else => return fail(ctx, "number expected"),
                        };
                        const bits: u64 = if (field.size == 4) @as(u32, @bitCast(@as(f32, @floatCast(n)))) else @bitCast(n);
                        try binary.encodeInteger(buffer[0..field.size], @bitCast(bits), false, fmt.endian);
                        try add(ctx, &output, buffer[0..field.size]);
                    },
                    .signed, .unsigned => {
                        binary.encodeInteger(buffer[0..field.size], try integer(ctx, value), field.kind == .signed, fmt.endian) catch
                            return fail(ctx, "integer overflow");
                        try add(ctx, &output, buffer[0..field.size]);
                    },
                    else => unreachable,
                }
            }
            return result(ctx, .{ .string = try output.toOwnedSlice(ctx.allocator) });
        }
        fn unpack(ctx: *Context, args: []const Value) anyerror![]const Value {
            var fmt: BinaryFormat = .{ .bytes = try text(ctx, args, 0) };
            const bytes = try text(ctx, args, 1);
            const start = relative(if (args.len > 2) try integer(ctx, args[2]) else 1, bytes.len);
            if (start < 1 or start > bytes.len + 1) return fail(ctx, "initial position out of string");
            var offset: usize = @intCast(start - 1);
            while (try nextField(ctx, &fmt)) |field| {
                const pad = field.padding(offset);
                if (pad > bytes.len - offset) return fail(ctx, "data string too short");
                offset += pad;
                if (field.size > bytes.len - offset) return fail(ctx, "data string too short");
                const data = bytes[offset..][0..field.size];
                offset += field.size;
                if (field.kind == .padding or field.kind == .alignment) continue;
                const value: Value = switch (field.kind) {
                    .fixed_string => .{ .string = try ctx.allocator.dupe(u8, data) },
                    .zero_string => blk: {
                        const length = std.mem.indexOfScalar(u8, bytes[offset..], 0) orelse
                            return fail(ctx, "unfinished string for format 'z'");
                        const s = try ctx.allocator.dupe(u8, bytes[offset..][0..length]);
                        offset += length + 1;
                        break :blk .{ .string = s };
                    },
                    .sized_string => blk: {
                        const length: u64 = @bitCast(try unpackInteger(ctx, data, false, fmt.endian));
                        if (length > bytes.len - offset) return fail(ctx, "data string too short");
                        const s = try ctx.allocator.dupe(u8, bytes[offset..][0..@intCast(length)]);
                        offset += @intCast(length);
                        break :blk .{ .string = s };
                    },
                    .float => blk: {
                        const bits: u64 = @bitCast(try unpackInteger(ctx, data, false, fmt.endian));
                        break :blk .{ .number = if (field.size == 4)
                            @as(f32, @bitCast(@as(u32, @truncate(bits))))
                        else
                            @as(f64, @bitCast(bits)) };
                    },
                    .signed, .unsigned => .{ .integer = try unpackInteger(ctx, data, field.kind == .signed, fmt.endian) },
                    else => unreachable,
                };
                if (ctx.output.items.len >= Core.max_values - 1) return error.ResultLimitExceeded;
                try ctx.output.append(ctx.environment.heap(), value);
            }
            return result(ctx, .{ .integer = @intCast(offset + 1) });
        }

        fn gmatchNext(ctx: *Context, args: []const Value) anyerror![]const Value {
            const state = args[0].table;
            const last = state.get(.{ .string = "last" });
            var iterator: pattern.GMatchState = .{
                .src = state.get(.{ .string = "source" }).string,
                .pattern = state.get(.{ .string = "pattern" }).string,
                .pos = @intCast(state.get(.{ .string = "position" }).integer),
                .last_end = if (last == .integer) @intCast(last.integer) else null,
            };
            var diagnostic: pattern.Diagnostic = .{};
            const match = pattern.gmatchNextChecked(&iterator, &diagnostic) catch {
                var buffer: [96]u8 = undefined;
                return fail(ctx, diagnostic.message(&buffer));
            };
            try state.set(.{ .string = "position" }, .{ .integer = @intCast(iterator.pos) });
            if (iterator.last_end) |end| try state.set(.{ .string = "last" }, .{ .integer = @intCast(end) });
            if (match) |m| for (0..m.capture_count) |i| {
                try ctx.output.append(ctx.environment.heap(), try captureValue(ctx, m, i));
            };
            return ctx.output.items;
        }
        fn gmatch(ctx: *Context, args: []const Value) anyerror![]const Value {
            const s = try text(ctx, args, 0);
            const p = try text(ctx, args, 1);
            const start = @max(1, relative(if (args.len > 2) try integer(ctx, args[2]) else 1, s.len));
            const state = try ctx.environment.newTable();
            try state.set(.{ .string = "source" }, .{ .string = s });
            try state.set(.{ .string = "pattern" }, .{ .string = p });
            try state.set(.{ .string = "position" }, .{ .integer = @min(start - 1, @as(i64, @intCast(s.len + 1))) });
            return result(ctx, try Core.statefulIterator(ctx, gmatchNext, .{ .table = state }));
        }
        fn reverse(ctx: *Context, args: []const Value) anyerror![]const Value {
            const s = try text(ctx, args, 0);
            if (s.len > max_string_bytes) return error.ExecutionMemoryLimit;
            const output = try ctx.allocator.alloc(u8, s.len);
            for (s, 0..) |b, i| output[s.len - 1 - i] = b;
            return result(ctx, .{ .string = output });
        }
        fn dump(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0 or args[0] != .function) return fail(ctx, "unable to dump given function");
            const bytes = try @import("../dump.zig").encode(ctx.allocator, args[0].function.prototype.*, args.len > 1 and Core.truthy(args[1]));
            return result(ctx, .{ .string = bytes });
        }

        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            try table.set(.{ .string = "match" }, .{ .native = matchValues });
            inline for (.{ "sub", "rep", "byte", "char", "find", "len", "upper", "lower", "format", "gsub", "gmatch", "pack", "unpack", "packsize", "reverse" }) |name|
                try table.set(.{ .string = name }, .{ .native = @field(@This(), name) });
            // gfind is the historical alias for gmatch.
            try table.set(.{ .string = "gfind" }, table.get(.{ .string = "gmatch" }));
            try table.set(.{ .string = "dump" }, .{ .native = dump });
            try env.registerModule("string", table);
            const metatable = try env.newTable();
            try metatable.set(.{ .string = "__index" }, .{ .table = table });
            env.string_metatable = metatable;
        }
    };
}
