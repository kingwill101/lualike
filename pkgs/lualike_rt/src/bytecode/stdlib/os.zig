//! OS library for the typed bytecode VM.
//!
//! Uses the C runtime the project already links against, matching the source
//! runtime's approach without requiring a host `std.Io` implementation.
const std = @import("std");

const c = struct {
    extern fn time(timer: ?*std.c.time_t) std.c.time_t;
    extern fn localtime(timer: *const std.c.time_t) ?*Tm;
    extern fn gmtime(timer: *const std.c.time_t) ?*Tm;
    extern fn lualike_mktime(tm: *Tm) std.c.time_t;
    extern fn system(command: [*:0]const u8) c_int;
    extern fn remove(path: [*:0]const u8) c_int;
    extern fn rename(old: [*:0]const u8, new: [*:0]const u8) c_int;
    extern fn setlocale(category: c_int, locale: ?[*:0]const u8) ?[*:0]const u8;
};

/// The portable prefix of C's `struct tm`. Larger platform-specific tails are
/// never read, so passing this pointer to libc stays safe.
const Tm = extern struct {
    sec: c_int = 0,
    min: c_int = 0,
    hour: c_int = 0,
    mday: c_int = 0,
    mon: c_int = 0,
    year: c_int = 0,
    wday: c_int = 0,
    yday: c_int = 0,
    isdst: c_int = 0,
};

pub fn Library(comptime Core: type) type {
    return struct {
        const Value = Core.Constant;
        const Context = Core.NativeContext;

        fn fail(ctx: *Context, message: []const u8) anyerror {
            ctx.environment.setError(.{ .string = message }) catch |err| return err;
            return error.LuaError;
        }

        fn one(ctx: *Context, value: Value) ![]const Value {
            try ctx.output.append(ctx.environment.heap(), value);
            return ctx.output.items;
        }

        fn text(ctx: *Context, args: []const Value, index: usize, name: []const u8) ![]const u8 {
            if (index >= args.len or args[index] != .string)
                return fail(ctx, try std.fmt.allocPrint(ctx.allocator, "bad argument #{d} to '{s}' (string expected)", .{ index + 1, name }));
            return args[index].string;
        }

        fn integer(ctx: *Context, args: []const Value, index: usize, name: []const u8) !i64 {
            if (index >= args.len) return fail(ctx, try std.fmt.allocPrint(
                ctx.allocator,
                "bad argument #{d} to '{s}' (number expected)",
                .{ index + 1, name },
            ));
            return switch (args[index]) {
                .integer => |n| n,
                .number => |n| @import("../../shared/base_operations.zig").integerFromFloat(n) catch
                    return fail(ctx, "number has no integer representation"),
                else => fail(ctx, try std.fmt.allocPrint(ctx.allocator, "bad argument #{d} to '{s}' (number expected)", .{ index + 1, name })),
            };
        }

        fn clock(ctx: *Context, _: []const Value) anyerror![]const Value {
            // Zig 0.16 exposes clock_gettime and PROCESS_CPUTIME_ID through
            // std.c on Linux. Other targets must choose a real CPU-time source
            // explicitly rather than silently substituting a wall clock.
            if (comptime @import("builtin").target.os.tag == .linux) {
                var timestamp: std.c.timespec = undefined;
                if (std.c.clock_gettime(.PROCESS_CPUTIME_ID, &timestamp) != 0)
                    return fail(ctx, "os.clock failed");
                const seconds = @as(f64, @floatFromInt(timestamp.sec)) +
                    @as(f64, @floatFromInt(timestamp.nsec)) / 1_000_000_000.0;
                return one(ctx, .{ .number = seconds });
            } else return error.UnsupportedProcessCpuClock;
        }

        fn time(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0 or args[0] == .nil)
                return one(ctx, .{ .integer = @intCast(c.time(null)) });
            if (args[0] != .table) return fail(ctx, "bad argument #1 to 'time' (table expected)");
            const table = args[0].table;
            const field = struct {
                fn get(t: *Core.Table, name: []const u8, default: ?c_int, offset: i64) !c_int {
                    const value = t.get(.{ .string = name });
                    const n: i64 = switch (value) {
                        .integer => |i| i,
                        .number => |f| try @import("../../shared/base_operations.zig").integerFromFloat(f),
                        .nil => return default orelse error.MissingDateField,
                        else => return error.InvalidDateField,
                    };
                    return std.math.cast(c_int, std.math.sub(i64, n, offset) catch return error.InvalidDateField) orelse error.InvalidDateField;
                }
            };
            const dst = table.get(.{ .string = "isdst" });
            var tm: Tm = .{
                .year = try field.get(table, "year", null, 1900),
                .mon = try field.get(table, "month", 0, 1),
                .mday = try field.get(table, "day", 1, 0),
                .hour = try field.get(table, "hour", 12, 0),
                .min = try field.get(table, "min", 0, 0),
                .sec = try field.get(table, "sec", 0, 0),
                .isdst = if (dst == .boolean) @intFromBool(dst.boolean) else try field.get(table, "isdst", -1, 0),
            };
            const stamp = c.lualike_mktime(&tm);
            if (stamp == -1) return fail(ctx, "time result cannot be represented");
            // Like Lua, write the normalized fields back into the table.
            try table.set(.{ .string = "year" }, .{ .integer = @as(i64, tm.year) + 1900 });
            try table.set(.{ .string = "month" }, .{ .integer = @as(i64, tm.mon) + 1 });
            try table.set(.{ .string = "day" }, .{ .integer = tm.mday });
            try table.set(.{ .string = "hour" }, .{ .integer = tm.hour });
            try table.set(.{ .string = "min" }, .{ .integer = tm.min });
            try table.set(.{ .string = "sec" }, .{ .integer = tm.sec });
            try table.set(.{ .string = "wday" }, .{ .integer = @as(i64, tm.wday) + 1 });
            try table.set(.{ .string = "yday" }, .{ .integer = @as(i64, tm.yday) + 1 });
            try table.set(.{ .string = "isdst" }, .{ .boolean = tm.isdst > 0 });
            return one(ctx, .{ .integer = @intCast(stamp) });
        }

        fn difftime(ctx: *Context, args: []const Value) anyerror![]const Value {
            const first = try integer(ctx, args, 0, "difftime");
            const second = try integer(ctx, args, 1, "difftime");
            return one(ctx, .{ .number = @floatFromInt(@as(i128, first) - second) });
        }

        const weekdays = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
        const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };

        fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
            // Howard Hinnant's civil-from-days inverse.
            const y = year - @as(i64, if (month <= 2) 1 else 0);
            const era = @divFloor(y, 400);
            const yoe = y - era * 400;
            const adjusted_month = month + @as(i64, if (month > 2) -3 else 9);
            const doy = @divFloor(153 * adjusted_month + 2, 5) + day - 1;
            const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
            return era * 146097 + doe - 719468;
        }

        fn secondsOf(tm: Tm) i64 {
            return daysFromCivil(@as(i64, tm.year) + 1900, @as(i64, tm.mon) + 1, tm.mday) * 86400 +
                @as(i64, tm.hour) * 3600 + @as(i64, tm.min) * 60 + tm.sec;
        }

        fn utcOffset(tm: Tm, stamp: i64) i64 {
            var utc: std.c.time_t = @intCast(stamp);
            const utc_tm = c.gmtime(&utc) orelse return 0;
            return secondsOf(tm) - secondsOf(utc_tm.*);
        }

        fn appendNumber(buffer: *std.ArrayList(u8), allocator: std.mem.Allocator, value: i64, width: usize, space: bool) !void {
            var digits: [32]u8 = undefined;
            const digits_text = try std.fmt.bufPrint(&digits, "{d}", .{value});
            if (digits_text.len < width) {
                const pad: u8 = if (space) ' ' else '0';
                try buffer.appendNTimes(allocator, pad, width - digits_text.len);
            }
            try buffer.appendSlice(allocator, digits_text);
        }

        fn format(ctx: *Context, format_string: []const u8, tm: Tm, stamp: i64, utc: bool) ![]const u8 {
            var buffer: std.ArrayList(u8) = .empty;
            errdefer buffer.deinit(ctx.allocator);
            const allocator = ctx.allocator;
            const year: i64 = @as(i64, tm.year) + 1900;
            const month: i64 = @as(i64, tm.mon) + 1;
            const hour12 = if (@mod(tm.hour, 12) == 0) 12 else @mod(tm.hour, 12);
            var index: usize = 0;
            while (index < format_string.len) : (index += 1) {
                if (format_string[index] != '%' or index + 1 >= format_string.len) {
                    try buffer.append(allocator, format_string[index]);
                    continue;
                }
                index += 1;
                const spec = format_string[index];
                switch (spec) {
                    '%' => try buffer.append(allocator, '%'),
                    'a' => try buffer.appendSlice(allocator, weekdays[@intCast(tm.wday)][0..3]),
                    'A' => try buffer.appendSlice(allocator, weekdays[@intCast(tm.wday)]),
                    'b', 'h' => try buffer.appendSlice(allocator, months[@intCast(tm.mon)][0..3]),
                    'B' => try buffer.appendSlice(allocator, months[@intCast(tm.mon)]),
                    'c' => {
                        try buffer.appendSlice(allocator, weekdays[@intCast(tm.wday)][0..3]);
                        try buffer.append(allocator, ' ');
                        try buffer.appendSlice(allocator, months[@intCast(tm.mon)][0..3]);
                        try buffer.append(allocator, ' ');
                        try appendNumber(&buffer, allocator, tm.mday, 2, true);
                        try buffer.append(allocator, ' ');
                        try appendNumber(&buffer, allocator, tm.hour, 2, false);
                        try buffer.append(allocator, ':');
                        try appendNumber(&buffer, allocator, tm.min, 2, false);
                        try buffer.append(allocator, ':');
                        try appendNumber(&buffer, allocator, tm.sec, 2, false);
                        try buffer.append(allocator, ' ');
                        try appendNumber(&buffer, allocator, year, 4, false);
                    },
                    'C' => try appendNumber(&buffer, allocator, @divTrunc(year, 100), 2, false),
                    'd' => try appendNumber(&buffer, allocator, tm.mday, 2, false),
                    'D' => try buffer.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{d:0>2}/{d:0>2}/{d:0>2}", .{ month, tm.mday, @mod(year, 100) })),
                    'e' => try appendNumber(&buffer, allocator, tm.mday, 2, true),
                    'F' => try buffer.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}", .{ year, month, tm.mday })),
                    'H' => try appendNumber(&buffer, allocator, tm.hour, 2, false),
                    'I' => try appendNumber(&buffer, allocator, hour12, 2, false),
                    'j' => try appendNumber(&buffer, allocator, @as(i64, tm.yday) + 1, 3, false),
                    'm' => try appendNumber(&buffer, allocator, month, 2, false),
                    'M' => try appendNumber(&buffer, allocator, tm.min, 2, false),
                    'n' => try buffer.append(allocator, '\n'),
                    'p' => try buffer.appendSlice(allocator, if (tm.hour < 12) "AM" else "PM"),
                    'r' => try buffer.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{d:0>2}:{d:0>2}:{d:0>2} {s}", .{ hour12, tm.min, tm.sec, if (tm.hour < 12) "AM" else "PM" })),
                    'R' => try buffer.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{d:0>2}:{d:0>2}", .{ tm.hour, tm.min })),
                    'S' => try appendNumber(&buffer, allocator, tm.sec, 2, false),
                    't' => try buffer.append(allocator, '\t'),
                    'T', 'X' => try buffer.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{d:0>2}:{d:0>2}:{d:0>2}", .{ tm.hour, tm.min, tm.sec })),
                    'u' => try appendNumber(&buffer, allocator, if (tm.wday == 0) 7 else tm.wday, 1, false),
                    'w' => try appendNumber(&buffer, allocator, tm.wday, 1, false),
                    'x' => try buffer.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{d:0>2}/{d:0>2}/{d:0>2}", .{ month, tm.mday, @mod(year, 100) })),
                    'y' => try appendNumber(&buffer, allocator, @mod(year, 100), 2, false),
                    'Y' => try appendNumber(&buffer, allocator, year, 4, false),
                    'z' => {
                        const offset = if (utc) 0 else utcOffset(tm, stamp);
                        const sign: u8 = if (offset < 0) '-' else '+';
                        const magnitude: i64 = @intCast(@abs(offset));
                        try buffer.append(allocator, sign);
                        try appendNumber(&buffer, allocator, @divTrunc(magnitude, 3600), 2, false);
                        try appendNumber(&buffer, allocator, @divTrunc(@mod(magnitude, 3600), 60), 2, false);
                    },
                    'Z' => if (utc) try buffer.appendSlice(allocator, "UTC"),
                    else => {
                        // Keep unknown specifiers visible instead of silently
                        // dropping them.
                        try buffer.append(allocator, '%');
                        try buffer.append(allocator, spec);
                    },
                }
            }
            return try buffer.toOwnedSlice(allocator);
        }

        fn date(ctx: *Context, args: []const Value) anyerror![]const Value {
            var format_string: []const u8 = "%c";
            if (args.len > 0 and args[0] != .nil)
                format_string = try text(ctx, args, 0, "date");
            const stamp: std.c.time_t = if (args.len > 1)
                @intCast(try integer(ctx, args, 1, "date"))
            else
                c.time(null);
            const utc = format_string.len > 0 and format_string[0] == '!';
            const spec = if (utc) format_string[1..] else format_string;
            var stamp_value = stamp;
            const tm_pointer = if (utc) c.gmtime(&stamp_value) else c.localtime(&stamp_value);
            const tm = tm_pointer orelse return fail(ctx, "date result cannot be represented");
            if (std.mem.eql(u8, spec, "*t")) {
                const table = try ctx.environment.newTable();
                try table.set(.{ .string = "year" }, .{ .integer = @as(i64, tm.year) + 1900 });
                try table.set(.{ .string = "month" }, .{ .integer = @as(i64, tm.mon) + 1 });
                try table.set(.{ .string = "day" }, .{ .integer = tm.mday });
                try table.set(.{ .string = "hour" }, .{ .integer = tm.hour });
                try table.set(.{ .string = "min" }, .{ .integer = tm.min });
                try table.set(.{ .string = "sec" }, .{ .integer = tm.sec });
                try table.set(.{ .string = "wday" }, .{ .integer = @as(i64, tm.wday) + 1 });
                try table.set(.{ .string = "yday" }, .{ .integer = @as(i64, tm.yday) + 1 });
                try table.set(.{ .string = "isdst" }, .{ .boolean = tm.isdst > 0 });
                return one(ctx, .{ .table = table });
            }
            return one(ctx, .{ .string = try format(ctx, spec, tm.*, stamp, utc) });
        }

        fn getenv(ctx: *Context, args: []const Value) anyerror![]const Value {
            const name = try text(ctx, args, 0, "getenv");
            const name_z = try ctx.allocator.dupeZ(u8, name);
            const value = std.c.getenv(name_z) orelse return one(ctx, .nil);
            return one(ctx, .{ .string = try ctx.allocator.dupe(u8, std.mem.span(value)) });
        }

        fn tmpname(ctx: *Context, _: []const Value) anyerror![]const Value {
            const directory: []const u8 = blk: {
                if (std.c.getenv("TMPDIR")) |value| break :blk std.mem.span(value);
                if (std.c.getenv("TEMP")) |value| break :blk std.mem.span(value);
                break :blk "/tmp";
            };
            // No Io instance is available for secure randomness, so combine the
            // wall clock with a process-wide counter for a unique name.
            const sequence = unique.fetchAdd(1, .monotonic);
            const separator = if (directory.len != 0 and directory[directory.len - 1] == '/') "" else "/";
            return one(ctx, .{ .string = try std.fmt.allocPrint(
                ctx.allocator,
                "{s}{s}lualike_{d}_{d}",
                .{ directory, separator, c.time(null), sequence },
            ) });
        }

        var unique = std.atomic.Value(u64).init(0);

        fn execute(ctx: *Context, args: []const Value) anyerror![]const Value {
            const command = try text(ctx, args, 0, "execute");
            const command_z = try ctx.allocator.dupeZ(u8, command);
            const status = c.system(command_z);
            return one(ctx, .{ .integer = status });
        }

        fn exit(ctx: *Context, args: []const Value) anyerror![]const Value {
            const code: u8 = if (args.len > 0 and args[0] == .boolean)
                (if (args[0].boolean) 0 else 1)
            else if (args.len > 0 and (args[0] == .integer or args[0] == .number))
                @intCast(@mod(try integer(ctx, args, 0, "exit"), 256))
            else
                0;
            std.c.exit(code);
        }

        fn remove(ctx: *Context, args: []const Value) anyerror![]const Value {
            const path = try text(ctx, args, 0, "remove");
            const path_z = try ctx.allocator.dupeZ(u8, path);
            const status = c.remove(path_z);
            if (status == 0) return one(ctx, .{ .boolean = true });
            try ctx.output.appendSlice(ctx.environment.heap(), &.{
                .nil, .{ .string = try std.fmt.allocPrint(ctx.allocator, "cannot remove '{s}'", .{path}) }, .{ .integer = status },
            });
            return ctx.output.items;
        }

        fn rename(ctx: *Context, args: []const Value) anyerror![]const Value {
            const from = try text(ctx, args, 0, "rename");
            const to = try text(ctx, args, 1, "rename");
            const from_z = try ctx.allocator.dupeZ(u8, from);
            const to_z = try ctx.allocator.dupeZ(u8, to);
            const status = c.rename(from_z, to_z);
            if (status == 0) return one(ctx, .{ .boolean = true });
            try ctx.output.appendSlice(ctx.environment.heap(), &.{
                .nil, .{ .string = try std.fmt.allocPrint(ctx.allocator, "cannot rename '{s}' to '{s}'", .{ from, to }) }, .{ .integer = status },
            });
            return ctx.output.items;
        }

        fn setlocale(ctx: *Context, args: []const Value) anyerror![]const Value {
            // Only the portable "C" locale is exposed; the category argument is
            // validated for message parity but all categories map to C.
            if (args.len > 1 and args[1] != .nil) {
                const category = try text(ctx, args, 1, "setlocale");
                _ = category;
            }
            const locale: ?[*:0]const u8 = if (args.len > 0 and args[0] == .string)
                try ctx.allocator.dupeZ(u8, args[0].string)
            else
                null;
            const result = c.setlocale(6, locale) orelse return one(ctx, .nil);
            return one(ctx, .{ .string = try ctx.allocator.dupe(u8, std.mem.span(result)) });
        }

        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            try table.set(.{ .string = "clock" }, .{ .native = clock });
            try table.set(.{ .string = "time" }, .{ .native = time });
            try table.set(.{ .string = "date" }, .{ .native = date });
            try table.set(.{ .string = "difftime" }, .{ .native = difftime });
            try table.set(.{ .string = "getenv" }, .{ .native = getenv });
            try table.set(.{ .string = "tmpname" }, .{ .native = tmpname });
            try table.set(.{ .string = "execute" }, .{ .native = execute });
            try table.set(.{ .string = "exit" }, .{ .native = exit });
            try table.set(.{ .string = "remove" }, .{ .native = remove });
            try table.set(.{ .string = "rename" }, .{ .native = rename });
            try table.set(.{ .string = "setlocale" }, .{ .native = setlocale });
            try env.registerModule("os", table);
        }

        test "os.clock returns finite nonnegative process CPU timestamps" {
            if (@import("builtin").target.os.tag != .linux) return error.SkipZigTest;
            const Vm = @import("../vm.zig");
            var env: Vm.Environment = .{ .allocator = std.testing.allocator };
            defer env.deinit();
            try Library(Core).install(&env);
            const os = (try env.globalTable()).get(.{ .string = "os" });
            try std.testing.expect(os == .table);

            var output: std.ArrayList(Vm.Constant) = .empty;
            defer output.deinit(env.heap());
            var ctx: Vm.NativeContext = .{
                .environment = &env,
                .allocator = env.heap(),
                .output = &output,
            };
            _ = try Library(Core).clock(&ctx, &.{});
            const first = output.items[0].number;
            try std.testing.expect(first >= 0);
            try std.testing.expect(std.math.isFinite(first));

            output.clearRetainingCapacity();
            // Real CPU work, not a delay: a counter is volatile so the optimizer
            // cannot remove the loop.
            var work: u64 = 0;
            const work_ptr: *volatile u64 = &work;
            for (0..10_000_000) |i| {
                work_ptr.* +%= i;
            }
            std.mem.doNotOptimizeAway(work);
            _ = try Library(Core).clock(&ctx, &.{});
            const second = output.items[0].number;
            try std.testing.expect(second >= first);
            try std.testing.expect(std.math.isFinite(second));
            try std.testing.expect(second > first);
        }

        test "os.time round-trips through os.date table form" {
            const Vm = @import("../vm.zig");
            var env: Vm.Environment = .{ .allocator = std.testing.allocator };
            defer env.deinit();
            try Library(Core).install(&env);
            var output: std.ArrayList(Vm.Constant) = .empty;
            defer output.deinit(env.heap());
            var ctx: Vm.NativeContext = .{
                .environment = &env,
                .allocator = env.heap(),
                .output = &output,
            };
            const stamp: i64 = 1_700_000_000;
            _ = try Library(Core).date(&ctx, &.{ .{ .string = "!*t" }, .{ .integer = stamp } });
            try std.testing.expect(output.items[0] == .table);
            const utc = output.items[0].table;
            try std.testing.expectEqual(@as(i64, 2023), utc.get(.{ .string = "year" }).integer);
            try std.testing.expectEqual(@as(i64, 11), utc.get(.{ .string = "month" }).integer);
            try std.testing.expectEqual(@as(i64, 14), utc.get(.{ .string = "day" }).integer);
            try std.testing.expectEqual(@as(i64, 22), utc.get(.{ .string = "hour" }).integer);
            try std.testing.expectEqual(@as(i64, 13), utc.get(.{ .string = "min" }).integer);
            try std.testing.expectEqual(@as(i64, 20), utc.get(.{ .string = "sec" }).integer);

            output.clearRetainingCapacity();
            _ = try Library(Core).date(&ctx, &.{ .{ .string = "*t" }, .{ .integer = stamp } });
            const local = output.items[0].table;
            output.clearRetainingCapacity();
            _ = try Library(Core).time(&ctx, &.{.{ .table = local }});
            try std.testing.expectEqual(stamp, output.items[0].integer);
        }
    };
}
