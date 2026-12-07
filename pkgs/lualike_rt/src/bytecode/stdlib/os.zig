//! OS library for the typed bytecode VM.
//!
//! Uses the C runtime the project already links against, matching the source
//! runtime's approach without requiring a host `std.Io` implementation.
const std = @import("std");
const files = @import("files.zig");

const c = struct {
    extern fn strftime(out: [*]u8, size: usize, spec: [*:0]const u8, tm: *const Tm) usize;
    extern fn system(command: [*:0]const u8) c_int;
    extern fn setlocale(category: c_int, locale: ?[*:0]const u8) ?[*:0]const u8;
};

const calendar = @cImport({
    @cInclude("time.h");
});
const Tm = calendar.struct_tm;

// Gregorian dates repeat every 400 years. Project into a cycle starting at
// 1970 so Zig's unsigned epoch helpers can also decode pre-epoch dates.
fn utcFields(stamp: i64) ?Tm {
    const days = @divFloor(stamp, std.time.s_per_day);
    const cycle_days = 146097;
    const day: std.time.epoch.EpochDay = .{ .day = @intCast(@mod(days, cycle_days)) };
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const clock: std.time.epoch.DaySeconds = .{ .secs = @intCast(@mod(stamp, std.time.s_per_day)) };
    return .{
        .tm_year = std.math.cast(c_int, @divFloor(days, cycle_days) * 400 + year_day.year - 1900) orelse return null,
        .tm_mon = @intFromEnum(month_day.month) - 1,
        .tm_mday = @as(c_int, month_day.day_index) + 1,
        .tm_hour = clock.getHoursIntoDay(),
        .tm_min = clock.getMinutesIntoHour(),
        .tm_sec = clock.getSecondsIntoMinute(),
        .tm_wday = @intCast(@mod(days + 4, 7)),
        .tm_yday = year_day.day,
        .tm_isdst = 0,
    };
}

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
            const io = std.Io.Threaded.global_single_threaded.io();
            const resolution = std.Io.Clock.cpu_process.resolution(io) catch return error.UnsupportedProcessCpuClock;
            if (resolution.nanoseconds == 0)
                return error.UnsupportedProcessCpuClock;
            const ns = std.Io.Clock.cpu_process.now(io).nanoseconds;
            return one(ctx, .{ .number = @as(f64, @floatFromInt(ns)) / std.time.ns_per_s });
        }

        fn wallClock(ctx: *Context) !i64 {
            if (!ctx.environment.provides(.wall_clock)) {
                const now = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io());
                return std.math.cast(i64, @divFloor(now.nanoseconds, std.time.ns_per_s)) orelse error.InvalidHostClock;
            }
            const stamp = try ctx.environment.service(.wall_clock, &.{});
            if (stamp != .integer) return error.InvalidHostClock;
            return stamp.integer;
        }

        fn time(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len == 0 or args[0] == .nil)
                return one(ctx, .{ .integer = try wallClock(ctx) });
            if (args[0] != .table) return fail(ctx, "bad argument #1 to 'time' (table expected)");
            const table = args[0].table;
            const field = struct {
                fn get(context: *Context, t: *Core.Table, name: []const u8, default: ?c_int, offset: i64) !c_int {
                    const value = t.get(.{ .string = name });
                    if (value == .nil) return default orelse fail(context, try std.fmt.allocPrint(context.allocator, "field '{s}' missing in date table", .{name}));
                    const nums = @import("../../shared/base_operations.zig");
                    const n: ?i64 = switch (value) {
                        .integer => |v| v,
                        .number => |v| nums.integerFromFloat(v) catch null,
                        .string => |v| nums.integerFromString(v) catch null,
                        else => null,
                    };
                    const number = n orelse return fail(context, try std.fmt.allocPrint(context.allocator, "field '{s}' is not an integer", .{name}));
                    return std.math.cast(c_int, @as(i128, number) - offset) orelse fail(context, try std.fmt.allocPrint(context.allocator, "field '{s}' is out-of-bound", .{name}));
                }
            };
            const dst = table.get(.{ .string = "isdst" });
            var tm: Tm = .{
                .tm_year = try field.get(ctx, table, "year", null, 1900),
                .tm_mon = try field.get(ctx, table, "month", null, 1),
                .tm_mday = try field.get(ctx, table, "day", null, 0),
                .tm_hour = try field.get(ctx, table, "hour", 12, 0),
                .tm_min = try field.get(ctx, table, "min", 0, 0),
                .tm_sec = try field.get(ctx, table, "sec", 0, 0),
                .tm_isdst = if (dst == .nil) -1 else @intFromBool(Core.truthy(dst)),
            };
            const stamp = calendar.mktime(&tm);
            if (stamp == -1) return fail(ctx, "time result cannot be represented");
            // Like Lua, write the normalized fields back into the table.
            try setDateFields(table, &tm);
            return one(ctx, .{ .integer = @intCast(stamp) });
        }

        fn setDateFields(table: *Core.Table, tm: *const Tm) !void {
            try table.set(.{ .string = "year" }, .{ .integer = @as(i64, tm.tm_year) + 1900 });
            try table.set(.{ .string = "month" }, .{ .integer = @as(i64, tm.tm_mon) + 1 });
            try table.set(.{ .string = "day" }, .{ .integer = tm.tm_mday });
            try table.set(.{ .string = "hour" }, .{ .integer = tm.tm_hour });
            try table.set(.{ .string = "min" }, .{ .integer = tm.tm_min });
            try table.set(.{ .string = "sec" }, .{ .integer = tm.tm_sec });
            try table.set(.{ .string = "wday" }, .{ .integer = @as(i64, tm.tm_wday) + 1 });
            try table.set(.{ .string = "yday" }, .{ .integer = @as(i64, tm.tm_yday) + 1 });
            try table.set(.{ .string = "isdst" }, .{ .boolean = tm.tm_isdst > 0 });
        }

        fn difftime(ctx: *Context, args: []const Value) anyerror![]const Value {
            const first = try integer(ctx, args, 0, "difftime");
            const second = try integer(ctx, args, 1, "difftime");
            return one(ctx, .{ .number = @floatFromInt(@as(i128, first) - second) });
        }

        fn format(ctx: *Context, format_string: []const u8, tm: *const Tm) ![]const u8 {
            var buffer: std.ArrayList(u8) = .empty;
            errdefer buffer.deinit(ctx.allocator);
            var i: usize = 0;
            while (i < format_string.len) {
                const start = i;
                while (i < format_string.len and format_string[i] != '%') i += 1;
                try buffer.appendSlice(ctx.allocator, format_string[start..i]);
                if (i == format_string.len) break;
                const percent = i;
                i += 1;
                const allowed: []const u8 = if (i < format_string.len and format_string[i] == 'E') blk: {
                    i += 1;
                    break :blk "CXYcxy";
                } else if (i < format_string.len and format_string[i] == 'O') blk: {
                    i += 1;
                    break :blk "HIMSUVWdemuwy";
                } else "%ABCDFGHIMRSTUVWXYZabcdeghjmnprtuwxyz";
                if (i == format_string.len or std.mem.indexOfScalar(u8, allowed, format_string[i]) == null)
                    return fail(ctx, "invalid conversion specifier in date format");
                i += 1;
                var spec: [4]u8 = @splat(0);
                @memcpy(spec[0 .. i - percent], format_string[percent..i]);
                var out: [250]u8 = undefined;
                const len = c.strftime(&out, out.len, @ptrCast(&spec), tm);
                try buffer.appendSlice(ctx.allocator, out[0..len]);
            }
            return buffer.toOwnedSlice(ctx.allocator);
        }

        fn date(ctx: *Context, args: []const Value) anyerror![]const Value {
            var format_string: []const u8 = "%c";
            if (args.len > 0 and args[0] != .nil)
                format_string = try text(ctx, args, 0, "date");
            const stamp = if (args.len > 1) try integer(ctx, args, 1, "date") else try wallClock(ctx);
            const utc = format_string.len > 0 and format_string[0] == '!';
            const spec = if (utc) format_string[1..] else format_string;
            const as_table = std.mem.eql(u8, spec, "*t");
            const tm: Tm = if (utc and as_table)
                utcFields(stamp) orelse return fail(ctx, "date result cannot be represented")
            else blk: {
                const native_stamp = std.math.cast(calendar.time_t, stamp) orelse return fail(ctx, "date result cannot be represented");
                const fields = if (utc) calendar.gmtime(&native_stamp) else calendar.localtime(&native_stamp);
                break :blk (fields orelse return fail(ctx, "date result cannot be represented")).*;
            };
            if (as_table) {
                const table = try ctx.environment.newTable();
                try setDateFields(table, &tm);
                return one(ctx, .{ .table = table });
            }
            return one(ctx, .{ .string = try format(ctx, spec, &tm) });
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
                .{ directory, separator, try wallClock(ctx), sequence },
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
            files.remove(.cwd(), std.Io.Threaded.global_single_threaded.io(), path) catch |err| {
                try ctx.output.appendSlice(ctx.environment.heap(), &.{
                    .nil, .{ .string = try std.fmt.allocPrint(ctx.allocator, "cannot remove '{s}': {s}", .{ path, @errorName(err) }) }, .{ .integer = files.errorCode(err) },
                });
                return ctx.output.items;
            };
            return one(ctx, .{ .boolean = true });
        }

        fn rename(ctx: *Context, args: []const Value) anyerror![]const Value {
            const from = try text(ctx, args, 0, "rename");
            const to = try text(ctx, args, 1, "rename");
            files.rename(.cwd(), std.Io.Threaded.global_single_threaded.io(), from, to) catch |err| {
                try ctx.output.appendSlice(ctx.environment.heap(), &.{
                    .nil, .{ .string = try std.fmt.allocPrint(ctx.allocator, "cannot rename '{s}' to '{s}': {s}", .{ from, to, @errorName(err) }) }, .{ .integer = files.errorCode(err) },
                });
                return ctx.output.items;
            };
            return one(ctx, .{ .boolean = true });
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
