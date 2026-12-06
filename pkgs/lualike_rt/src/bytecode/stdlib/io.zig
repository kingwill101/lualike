//! Limited bytecode io library: exposes borrowed process streams and io.type.
pub fn Library(comptime Core: type) type {
    return struct {
        const Value = Core.Constant;
        fn typeOf(ctx: *Core.NativeContext, args: []const Value) ![]const Value {
            const kind: Value = if (args.len != 0 and args[0] == .userdata)
                .{ .string = "file" }
            else
                .nil;
            try ctx.output.append(ctx.environment.heap(), kind);
            return ctx.output.items;
        }
        pub fn install(env: *Core.Environment) !void {
            const table = try env.newTable();
            const stdin = try env.newFileUserdata(@import("std").Io.File.stdin());
            try table.set(.{ .string = "stdin" }, .{ .userdata = stdin });
            try table.set(.{ .string = "type" }, .{ .native = typeOf });
            try env.registerModule("io", table);
        }
    };
}

test "io exposes the process stdin as stable userdata identity" {
    const Core = @import("../vm.zig");
    var env: Core.Environment = .{ .allocator = @import("std").testing.allocator };
    defer env.deinit();
    try Library(Core).install(&env);
    const io = (try env.globalTable()).get(.{ .string = "io" });
    try @import("std").testing.expect(io == .table);
    const first = io.table.get(.{ .string = "stdin" });
    try @import("std").testing.expect(first == .userdata);
    try @import("std").testing.expect(first.userdata.file.handle == @import("std").Io.File.stdin().handle);
    try @import("std").testing.expect(first.userdata == io.table.get(.{ .string = "stdin" }).userdata);
    var output: @import("std").ArrayList(Core.Constant) = .empty;
    defer output.deinit(env.heap());
    var ctx: Core.NativeContext = .{ .environment = &env, .allocator = env.heap(), .output = &output };
    _ = try Library(Core).typeOf(&ctx, &.{first});
    try @import("std").testing.expectEqualStrings("file", output.items[0].string);
}

test "userdata metatables remain traced and unreachable userdata is swept" {
    const Core = @import("../vm.zig");
    const std = @import("std");
    var env: Core.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const file = try env.newFileUserdata(std.Io.File.stdin());
    const metatable = try env.newTable();
    file.metatable = metatable;
    try env.collect(&.{.{ .userdata = file }}, &.{});
    try std.testing.expectEqual(@as(usize, 1), env.userdatas.items.len);
    try std.testing.expectEqual(@as(usize, 1), env.tables.items.len);
    try env.collect(&.{}, &.{});
    try std.testing.expectEqual(@as(usize, 0), env.userdatas.items.len);
    try std.testing.expectEqual(@as(usize, 0), env.tables.items.len);
}
