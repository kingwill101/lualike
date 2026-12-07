//! OS library for the typed bytecode VM.
//!
//! Uses Zig process and filesystem APIs alongside native calendar and locale services.
const std = @import("std");
const os_tripwire = @import("../../testing/tripwire.zig").module(enum { results }, error{OutOfMemory});
const files = @import("files.zig");

const c = struct {
    // clearenv() may leave the process environment pointer null on Linux.
    extern "c" var environ: ?[*:null]?[*:0]u8;
    extern fn system(command: ?[*:0]const u8) c_int;
};

const locale_api = @cImport({
    @cInclude("locale.h");
});
const dates = @import("calendar.zig");
const calendar = dates.platform;
const Tm = calendar.struct_tm;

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
            // Windows supplies process CPU time but Zig cannot query its resolution.
            if (@import("builtin").os.tag != .windows) {
                const resolution = std.Io.Clock.cpu_process.resolution(io) catch return error.UnsupportedProcessCpuClock;
                if (resolution.nanoseconds == 0) return error.UnsupportedProcessCpuClock;
            }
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

        fn date(ctx: *Context, args: []const Value) anyerror![]const Value {
            var format_string: []const u8 = "%c";
            if (args.len > 0 and args[0] != .nil)
                format_string = try text(ctx, args, 0, "date");
            const stamp = if (args.len > 1) try integer(ctx, args, 1, "date") else try wallClock(ctx);
            const utc = format_string.len > 0 and format_string[0] == '!';
            const spec = if (utc) format_string[1..] else format_string;
            const as_table = std.mem.eql(u8, spec, "*t");
            const tm = (if (utc) dates.utcFields(stamp) else dates.localFields(stamp)) orelse
                return fail(ctx, "date result cannot be represented");
            if (as_table) {
                const table = try ctx.environment.newTable();
                try setDateFields(table, &tm);
                return one(ctx, .{ .table = table });
            }
            const result = dates.format(ctx.allocator, spec, &tm, utc) catch |err| switch (err) {
                error.InvalidDateFormat => return fail(ctx, "invalid conversion specifier in date format"),
                else => return err,
            };
            return one(ctx, .{ .string = result });
        }

        fn getenv(ctx: *Context, args: []const Value) anyerror![]const Value {
            const name = try text(ctx, args, 0, "getenv");
            const value = try @import("../../shared/process_environment.zig").get(ctx.allocator, name) orelse return one(ctx, .nil);
            return one(ctx, .{ .string = value });
        }

        fn tmpname(ctx: *Context, _: []const Value) anyerror![]const Value {
            const path = try @import("../../shared/temp_path.zig").generate(ctx.allocator);
            return one(ctx, .{ .string = path });
        }

        fn execute(ctx: *Context, args: []const Value) anyerror![]const Value {
            const probe = args.len == 0 or args[0] == .nil;
            const command = if (probe) "exit 0" else std.mem.sliceTo(try text(ctx, args, 0, "execute"), 0);
            try reserveOperationResults(ctx);
            var code: i64 = 0;
            var reason: []const u8 = "exit";
            if (@import("builtin").os.tag == .linux) {
                var threaded: std.Io.Threaded = .init_single_threaded;
                threaded.allocator = ctx.allocator;
                if (c.environ) |entries| {
                    threaded.environ.process_environ = .{ .block = .{ .slice = std.mem.span(entries) } };
                    threaded.environ_initialized = false;
                }
                const io = threaded.io();
                var child = std.process.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", command } }) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    if (probe) return one(ctx, .{ .boolean = false });
                    ctx.output.appendSliceAssumeCapacity(&.{ .nil, .{ .string = @errorName(err) }, .{ .integer = files.errorCode(err) } });
                    return ctx.output.items;
                };
                defer child.kill(io);
                switch (try child.wait(io)) {
                    .exited => |status| code = status,
                    .signal, .stopped => |sig| {
                        reason = "signal";
                        code = @intFromEnum(sig);
                    },
                    .unknown => return fail(ctx, "unknown shell termination status"),
                }
            } else {
                if (probe) return one(ctx, .{ .boolean = c.system(null) != 0 });
                const terminated = try ctx.allocator.dupeZ(u8, command);
                defer ctx.allocator.free(terminated);
                const status = c.system(terminated);
                if (status == -1) return fail(ctx, "cannot execute shell");
                if (@import("builtin").os.tag == .windows) {
                    code = @as(u32, @bitCast(status));
                } else if (status & 127 == 0) {
                    code = status >> 8;
                } else {
                    reason = "signal";
                    code = status & 127;
                }
            }
            if (probe) return one(ctx, .{ .boolean = code == 0 });
            ctx.output.appendSliceAssumeCapacity(&.{ if (code == 0) .{ .boolean = true } else .nil, .{ .string = reason }, .{ .integer = code } });
            return ctx.output.items;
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

        fn reserveOperationResults(ctx: *Context) !void {
            try os_tripwire.check(.results);
            try ctx.output.ensureUnusedCapacity(ctx.environment.heap(), 3);
        }

        fn hostPathResult(ctx: *Context, op: @import("../host_services.zig").Service, args: []const Value) !?[]const Value {
            if (!ctx.environment.provides(op)) return null;
            const reply = try ctx.environment.service(op, args);
            switch (reply) {
                .nil => return null, // No backend was configured for this runtime.
                .boolean => |ok| if (ok) return try one(ctx, reply),
                .string => {
                    try ctx.output.appendSlice(ctx.environment.heap(), &.{ .nil, reply, .{ .integer = 0 } });
                    return ctx.output.items;
                },
                else => {},
            }
            return error.InvalidHostResult;
        }

        fn remove(ctx: *Context, args: []const Value) anyerror![]const Value {
            const path = try text(ctx, args, 0, "remove");
            try reserveOperationResults(ctx);
            if (try hostPathResult(ctx, .path_remove, &.{.{ .string = path }})) |result| return result;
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
            try reserveOperationResults(ctx);
            if (try hostPathResult(ctx, .path_rename, &.{ .{ .string = from }, .{ .string = to } })) |result| return result;
            files.rename(.cwd(), std.Io.Threaded.global_single_threaded.io(), from, to) catch |err| {
                try ctx.output.appendSlice(ctx.environment.heap(), &.{
                    .nil, .{ .string = try std.fmt.allocPrint(ctx.allocator, "cannot rename '{s}' to '{s}': {s}", .{ from, to, @errorName(err) }) }, .{ .integer = files.errorCode(err) },
                });
                return ctx.output.items;
            };
            return one(ctx, .{ .boolean = true });
        }

        fn setlocale(ctx: *Context, args: []const Value) anyerror![]const Value {
            const categories = std.StaticStringMap(c_int).initComptime(.{
                .{ "all", locale_api.LC_ALL },         .{ "collate", locale_api.LC_COLLATE },
                .{ "ctype", locale_api.LC_CTYPE },     .{ "monetary", locale_api.LC_MONETARY },
                .{ "numeric", locale_api.LC_NUMERIC }, .{ "time", locale_api.LC_TIME },
            });
            const name = if (args.len > 1 and args[1] != .nil) try text(ctx, args, 1, "setlocale") else "all";
            const category = categories.get(name) orelse return fail(ctx, "invalid locale category");
            const locale = if (args.len > 0 and args[0] != .nil)
                try ctx.allocator.dupeZ(u8, try text(ctx, args, 0, "setlocale"))
            else
                null;
            const result = locale_api.setlocale(category, if (locale) |z| z.ptr else null) orelse return one(ctx, .nil);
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

        test "path mutations reserve result space before dispatch and can retry" {
            const Provider = struct {
                calls: usize = 0,
                expected: @import("../host_services.zig").Service = .path_rename,

                fn call(raw: *anyopaque, op: @import("../host_services.zig").Service, args: []const Value) anyerror!Value {
                    const self: *@This() = @ptrCast(@alignCast(raw));
                    try std.testing.expectEqual(self.expected, op);
                    try std.testing.expectEqualStrings("source", args[0].string);
                    if (op == .path_rename) try std.testing.expectEqualStrings("target", args[1].string);
                    self.calls += 1;
                    return .{ .boolean = true };
                }
            };
            var host: Provider = .{};
            var env: Core.Environment = .{ .allocator = std.testing.allocator, .host = .{ .context = &host }, .service_call = Provider.call, .service_mask = std.math.maxInt(u32) };
            defer env.deinit();
            var output: std.ArrayList(Value) = .empty;
            defer output.deinit(env.heap());
            var ctx: Context = .{ .environment = &env, .allocator = std.testing.allocator, .output = &output };
            defer os_tripwire.reset();
            inline for (.{ rename, remove }, .{ .path_rename, .path_remove }) |operation, op| {
                host.expected = op;
                const before = host.calls;
                const args: []const Value = if (op == .path_rename) &.{ .{ .string = "source" }, .{ .string = "target" } } else &.{.{ .string = "source" }};
                os_tripwire.errorAlways(.results, error.OutOfMemory);
                try std.testing.expectError(error.OutOfMemory, operation(&ctx, args));
                try os_tripwire.end(.reset);
                try std.testing.expectEqual(before, host.calls);
                try std.testing.expectEqual(0, output.items.len);
                const result = try operation(&ctx, args);
                try std.testing.expectEqual(1, result.len);
                try std.testing.expect(result[0].boolean);
                try std.testing.expectEqual(before + 1, host.calls);
                output.clearRetainingCapacity();
            }
        }

        test "os.execute reserves results before running a shell and reports its termination" {
            const Vm = @import("../vm.zig");
            var env: Vm.Environment = .{ .allocator = std.testing.allocator };
            defer env.deinit();
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var output: std.ArrayList(Vm.Constant) = .empty;
            defer output.deinit(env.heap());
            var ctx: Vm.NativeContext = .{ .environment = &env, .allocator = arena.allocator(), .output = &output };
            os_tripwire.errorAlways(.results, error.OutOfMemory);
            defer os_tripwire.reset();
            try std.testing.expectError(error.OutOfMemory, execute(&ctx, &.{}));
            try os_tripwire.end(.reset);
            try std.testing.expect((try execute(&ctx, &.{}))[0].boolean);
            output.clearRetainingCapacity();
            const result = try execute(&ctx, &.{.{ .string = "exit 7" }});
            try std.testing.expectEqual(3, result.len);
            try std.testing.expect(result[0] == .nil);
            try std.testing.expectEqualStrings("exit", result[1].string);
            try std.testing.expectEqual(7, result[2].integer);
            if (@import("builtin").os.tag == .linux) {
                output.clearRetainingCapacity();
                const signal = try execute(&ctx, &.{.{ .string = "kill -TERM $$" }});
                try std.testing.expect(signal[0] == .nil);
                try std.testing.expectEqualStrings("signal", signal[1].string);
                try std.testing.expectEqual(@intFromEnum(std.posix.SIG.TERM), signal[2].integer);
            }
        }

        test "os.clock returns finite nonnegative process CPU timestamps" {
            if (@import("builtin").target.os.tag != .linux and @import("builtin").target.os.tag != .windows) return error.SkipZigTest;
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
