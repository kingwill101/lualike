//! Native bytecode execution and validation regressions.
const std = @import("std");
const vm = @import("vm.zig");
const scalar = @import("scalar.zig");
const opcodes = @import("opcodes.zig");
const Frame = @import("frame.zig").Frame(vm.Constant, vm.Closure, vm.Upvalue);
const Constant = vm.Constant;
const Table = vm.Table;
const Environment = vm.Environment;
const NativeContext = vm.NativeContext;
const Closure = vm.Closure;
const Upvalue = vm.Upvalue;
const UpvalueDescriptor = vm.UpvalueDescriptor;
const Prototype = vm.Prototype;

fn testPrototype(code: []const u32, constants: []const Constant, stack: usize) Prototype {
    return .{
        .code = @constCast(code),
        .constants = @constCast(constants),
        .max_stack = stack,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
}

test "skipped register definitions cannot initialize later reads" {
    const code = [_]u32{
        opcodes.false_skip,
        opcodes.load_i | (@as(u32, 1) << 7) | (@as(u32, 0x10029) << 15),
        opcodes.return1 | (@as(u32, 1) << 7) | (@as(u32, 2) << 16),
    };
    try std.testing.expectError(error.UninitializedRegister, vm.execute(std.testing.allocator, testPrototype(&code, &.{}, 2)));
    const branch = [_]u32{
        opcodes.jmp | (@as(u32, 0x1000000) << 7), // skip R0 definition
        opcodes.load_i | (@as(u32, 0x10029) << 15),
        opcodes.return1 | (@as(u32, 2) << 16),
    };
    try std.testing.expectError(error.UninitializedRegister, vm.execute(std.testing.allocator, testPrototype(&branch, &.{}, 1)));
}

test "LOADKX pairs EXTRAARG and rejects jumps into data words" {
    const code = [_]u32{ opcodes.load_kx, opcodes.extra_arg, opcodes.return1 | (@as(u32, 2) << 16) };
    const constants = [_]Constant{.{ .string = "bytes\x00\xff" }};
    const result = try vm.execute(std.testing.allocator, testPrototype(&code, &constants, 1));
    defer std.testing.allocator.free(result.?.string);
    try std.testing.expectEqualDeep(@as(?Constant, constants[0]), result);
    const jump = [_]u32{
        opcodes.jmp | (@as(u32, 0x1000000) << 7), // target extra word at PC 2
        opcodes.load_kx,
        opcodes.extra_arg,
        opcodes.return1 | (@as(u32, 2) << 16),
    };
    try std.testing.expectError(error.InvalidJumpTarget, vm.execute(std.testing.allocator, testPrototype(&jump, &constants, 1)));
    try std.testing.expectError(error.InvalidExtraArg, vm.execute(std.testing.allocator, testPrototype(code[0..1], &constants, 1)));
    try std.testing.expectError(error.UnsupportedOpcode, vm.execute(std.testing.allocator, testPrototype(code[1..], &constants, 1)));
}

test "computed string results outlive private execution scratch" {
    const code = [_]u32{
        opcodes.load_k,
        opcodes.load_k | (1 << 7) | (1 << 15),
        opcodes.concat | (2 << 16),
        opcodes.return1 | (2 << 16),
    };
    const constants = [_]Constant{ .{ .string = "a\x00" }, .{ .string = "\xffb" } };
    const result = (try vm.execute(std.testing.allocator, testPrototype(&code, &constants, 2))).?;
    defer std.testing.allocator.free(result.string);
    try std.testing.expectEqualStrings("a\x00\xffb", result.string);
}

test "malformed for loop cannot use unprepared registers as a counter" {
    const code = [_]u32{
        opcodes.for_loop | (@as(u32, 1) << 15),
        opcodes.return0 | (@as(u32, 1) << 16),
    };
    try std.testing.expectError(error.InvalidForState, vm.execute(std.testing.allocator, testPrototype(&code, &.{}, 3)));
}

test "backward jumps remain bounded by the instruction budget" {
    const code = [_]u32{opcodes.jmp | (@as(u32, 0xfffffe) << 7)};
    try std.testing.expectError(error.InstructionLimitExceeded, vm.execute(std.testing.allocator, testPrototype(&code, &.{}, 1)));
}

test "global strings own storage and reads survive replacing a global" {
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var budget: usize = 100;
    try env.set("key", .{ .string = "old" });
    const old = try env.get(arena.allocator(), "key", &budget);
    try env.set("key", .{ .string = "new" });
    try std.testing.expectEqualStrings("old", old.string);
    try std.testing.expectEqualStrings("new", (try env.get(arena.allocator(), "key", &budget)).string);
    try env.set("key", .nil);
    try std.testing.expectEqualDeep(@as(Constant, .nil), try env.get(arena.allocator(), "key", &budget));
}

test "raw tables normalize numeric keys without stringifying their identity" {
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const table = try env.newTable();
    try table.set(.{ .integer = 1 }, .{ .integer = 10 });
    try table.set(.{ .string = "1" }, .{ .integer = 20 });
    try table.set(.{ .boolean = true }, .{ .integer = 30 });
    try std.testing.expectEqual(@as(i64, 10), table.get(.{ .number = 1.0 }).integer);
    try std.testing.expectEqual(@as(i64, 20), table.get(.{ .string = "1" }).integer);
    try std.testing.expectEqual(@as(i64, 30), table.get(.{ .boolean = true }).integer);
    try table.set(.{ .number = -0.0 }, .{ .integer = 42 });
    try std.testing.expectEqual(@as(i64, 42), table.get(.{ .integer = 0 }).integer);
    try table.set(.{ .integer = 9007199254740993 }, .{ .integer = 11 });
    try table.set(.{ .number = 9007199254740992.0 }, .{ .integer = 22 });
    try std.testing.expectEqual(@as(i64, 11), table.get(.{ .integer = 9007199254740993 }).integer);
    try std.testing.expectEqual(@as(i64, 22), table.get(.{ .integer = 9007199254740992 }).integer);
    try table.set(.{ .table = table }, .{ .table = table }); // Cycle freed at close.
    try std.testing.expect(table.get(.{ .table = table }).table == table);
    try std.testing.expectError(error.NaNTableKey, table.set(.{ .number = std.math.nan(f64) }, .nil));
    try std.testing.expectError(error.NilTableKey, table.set(.nil, .{ .integer = 1 }));
}

test "environment heap count grows for real table allocations" {
    var env: Environment = .{ .allocator = std.testing.allocator };
    _ = env.heap();
    const before = env.tracked.bytes;
    const table = try env.newTable();
    try table.set(.{ .string = "key" }, .{ .string = "value" });
    try std.testing.expect(env.tracked.bytes > before);
    env.deinit();
    try std.testing.expectEqual(@as(usize, 0), env.tracked.bytes);
}

test "table memory limits account for deletion and failed writes" {
    var budget: usize = 256;
    var table: Table = .{ .allocator = std.testing.allocator, .budget = &budget };
    {
        defer table.deinit();
        try table.set(.{ .string = "key" }, .{ .string = "value" });
        const before = budget;
        try std.testing.expectError(error.TableMemoryLimit, table.set(.{ .string = "key" }, .{ .string = "x" ** 512 }));
        try std.testing.expectEqual(before, budget);
        try std.testing.expectEqualStrings("value", table.get(.{ .string = "key" }).string);
        try table.set(.{ .string = "key" }, .nil);
        const cursor_cost = @sizeOf(Constant) + @sizeOf(usize) + "key".len;
        try std.testing.expectEqual(@as(usize, 256) - cursor_cost, budget);
        try std.testing.expect((try table.next(.{ .string = "key" })) == null);
        try table.set(.{ .string = "key" }, .{ .string = "value" });
        try std.testing.expectEqual(before, budget);
    }
    try std.testing.expectEqual(@as(usize, 256), budget);
}

test "NEWTABLE requires its data word even with zero hints" {
    const missing = [_]u32{ opcodes.new_table, opcodes.return0 | (@as(u32, 1) << 16) };
    try std.testing.expectError(error.InvalidExtraArg, vm.execute(std.testing.allocator, testPrototype(&missing, &.{}, 1)));
}

test "SELF preserves its receiver when the destination aliases it" {
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const code = [_]u32{
        opcodes.new_table,                                               opcodes.extra_arg,
        opcodes.load_i | (@as(u32, 1) << 7) | (@as(u32, 0x10029) << 15),
        opcodes.set_field | (@as(u32, 1) << 24), // R0.m = R1
        opcodes.self, // R1 = R0; R0 = R0.m
        opcodes.return1 | (@as(u32, 1) << 7) | (@as(u32, 2) << 16),
    };
    const constants = [_]Constant{.{ .string = "m" }};
    const result = (try vm.executeWithEnvironment(std.testing.allocator, testPrototype(&code, &constants, 2), &env)).?;
    try std.testing.expect(result.table == env.tables.items[0]);
    try std.testing.expectEqual(@as(i64, 42), result.table.get(constants[0]).integer);
}

test "SETLIST decodes Lua 5.5 vABC and extended offsets" {
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const code = [_]u32{
        opcodes.new_table,                                               opcodes.extra_arg,
        opcodes.load_i | (@as(u32, 1) << 7) | (@as(u32, 0x10029) << 15), opcodes.set_list | (@as(u32, 1) << 15) | (@as(u32, 1) << 16) | (@as(u32, 3) << 22),
        opcodes.extra_arg | (@as(u32, 1) << 7),                          opcodes.load_i | (@as(u32, 1) << 7) | (@as(u32, 0xffff + 1028) << 15),
        opcodes.get_table | (@as(u32, 2) << 7) | (@as(u32, 1) << 24),    opcodes.return1 | (@as(u32, 2) << 7) | (@as(u32, 2) << 16),
    };
    try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = 42 }), try vm.executeWithEnvironment(std.testing.allocator, testPrototype(&code, &.{}, 3), &env));
}

test "calls share open captures and close them before recycling frames" {
    const child_code = [_]u32{
        opcodes.get_upvalue,
        opcodes.add_i | (@as(u32, 128) << 24),
        opcodes.mm_bin_i | (@as(u32, 128) << 16) | (@as(u32, 6) << 24),
        opcodes.set_upvalue,
        opcodes.return1 | (@as(u32, 2) << 16),
    };
    const descriptors = [_]UpvalueDescriptor{.{ .in_stack = true, .index = 0, .kind = 0 }};
    var child = testPrototype(&child_code, &.{}, 1);
    child.upvalues = @constCast(&descriptors);
    child.upvalue_count = 1;
    var children = [_]Prototype{child};
    const code = [_]u32{
        opcodes.load_i | (@as(u32, 0x10028) << 15), // 41
        opcodes.closure | (@as(u32, 1) << 7),
        opcodes.call | (@as(u32, 1) << 7) | (@as(u32, 1) << 16) | (@as(u32, 2) << 24),
        opcodes.return1 | (@as(u32, 2) << 16), // captured R0 was updated
    };
    var proto = testPrototype(&code, &.{}, 2);
    proto.children = &children;
    proto.child_count = 1;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = 42 }), try vm.executeWithEnvironment(std.testing.allocator, proto, &env));
    try std.testing.expect(env.cells.items[0].frame == null);
    try std.testing.expectEqual(@as(i64, 42), env.cells.items[0].closed.integer);
}

test "capture close failure detaches the frame during error unwinding" {
    const code = [_]u32{opcodes.return0 | (@as(u32, 1) << 16)};
    const proto = testPrototype(&code, &.{}, 1);
    const function = Closure{ .prototype = &proto, .upvalues = &.{} };
    var frame: Frame = .{ .function = &function };
    defer frame.deinit(std.testing.allocator);
    try frame.reset(std.testing.allocator, &function, &.{}, 0, null);
    frame.registers.items[0] = .{ .string = "capture" };
    var cell: Upvalue = .{ .frame = &frame, .index = 0 };
    var env: Environment = .{ .allocator = std.testing.allocator, .string_budget = 0 };
    defer env.deinit();
    try std.testing.expectError(error.StringMemoryLimit, cell.close(&env));
    try std.testing.expect(cell.frame == null);
    try std.testing.expectEqualDeep(@as(Constant, .nil), try cell.get());
}

test "child capture descriptors cannot reference outside the enclosing frame" {
    const code = [_]u32{opcodes.return0 | (@as(u32, 1) << 16)};
    const descriptors = [_]UpvalueDescriptor{.{ .in_stack = true, .index = 1, .kind = 0 }};
    var child = testPrototype(&code, &.{}, 1);
    child.upvalue_count = 1;
    child.upvalues = @constCast(&descriptors);
    var children = [_]Prototype{child};
    var proto = testPrototype(&code, &.{}, 1);
    proto.children = &children;
    proto.child_count = 1;
    try std.testing.expectError(error.InvalidUpvalue, vm.execute(std.testing.allocator, proto));
}

test "open returns require a preceding open-result producer" {
    const code = [_]u32{opcodes.@"return"};
    try std.testing.expectError(error.MissingOpenResults, vm.execute(std.testing.allocator, testPrototype(&code, &.{}, 1)));
}

test "protected unwinding releases frames and preserves copied error bytes" {
    const fail = struct {
        fn invoke(ctx: *NativeContext, _: []const Constant) anyerror![]const Constant {
            try ctx.environment.setError(.{ .string = "failure\x00\xff" });
            return error.LuaError;
        }
    }.invoke;
    const child_code = [_]u32{
        opcodes.load_k,
        opcodes.call | (@as(u32, 1) << 16) | (@as(u32, 1) << 24),
        opcodes.return0 | (@as(u32, 1) << 16),
    };
    const child_constants = [_]Constant{.{ .native = fail }};
    var children = [_]Prototype{testPrototype(&child_code, &child_constants, 1)};
    const code = [_]u32{
        opcodes.load_k,
        opcodes.closure | (@as(u32, 1) << 7),
        opcodes.call | (@as(u32, 2) << 16) | (@as(u32, 3) << 24),
        opcodes.return1 | (@as(u32, 1) << 7) | (@as(u32, 2) << 16),
    };
    const constants = [_]Constant{.{ .native = vm.protectedCall }};
    var proto = testPrototype(&code, &constants, 2);
    proto.children = &children;
    proto.child_count = 1;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = (try vm.executeWithEnvironment(arena.allocator(), proto, &env)).?;
    try std.testing.expectEqualStrings("failure\x00\xff", result.string);
    try std.testing.expect(env.last_error == null);
}

test "compiled condition preserves locals and global side effects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try env.set("IX", .{ .boolean = false });
    const prototype = try @import("compiler.zig").compile(arena.allocator(), "local k10<const> = 10; if k10 then IX = true end; return k10");
    const value = try vm.executeWithEnvironment(arena.allocator(), prototype.*, &env);
    try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = 10 }), value);
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, (try env.globalTable()).get(.{ .string = "IX" }));
}

test "Lua length operator handles dense, sparse, and extreme integer keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try vm.openLibraries(&env);

    const source =
        \\local empty = {}
        \\assert(#empty == 0)
        \\local dense = {}
        \\for i = 1, 128 do
        \\  dense[i] = true
        \\  assert(#dense == i)
        \\end
        \\dense[64] = nil
        \\local hole = #dense
        \\assert(hole == 63 or hole == 128)
        \\local sparse = {}
        \\for bit = 0, 62 do sparse[1 << bit] = true end
        \\local border = #sparse
        \\assert(border > 0 and border <= 63)
        \\assert(sparse[border] and not sparse[border + 1])
        \\sparse[math.maxinteger] = true
        \\border = #sparse
        \\assert(border > 0 and border <= 64)
        \\assert(sparse[border] and not sparse[border + 1])
        \\return true
    ;
    const prototype = try @import("compiler.zig").compile(arena.allocator(), source);
    const result = try vm.executeWithEnvironment(arena.allocator(), prototype.*, &env);
    try std.testing.expectEqualDeep(@as(?Constant, .{ .boolean = true }), result);
}

test "NOT preserves aliased nonboolean operands before writing its result" {
    for ([_]Constant{ .nil, .{ .boolean = false }, .{ .boolean = true }, .{ .integer = 10 }, .{ .integer = 0 }, .{ .number = 0.0 }, .{ .string = "" } }) |value| {
        var constants = [_]Constant{value};
        var code = [_]u32{ opcodes.load_k, opcodes.not, opcodes.not, opcodes.return1 | (2 << 16) };
        const result = try vm.execute(std.testing.allocator, testPrototype(&code, &constants, 1));
        try std.testing.expectEqualDeep(@as(?Constant, .{ .boolean = scalar.truthy(value) }), result);
    }
}

test "userdata equality dispatch keeps operands live during collection" {
    const Callback = struct {
        fn equal(ctx: *NativeContext, args: []const Constant) anyerror![]const Constant {
            try ctx.collect();
            try std.testing.expect(args[0] == .userdata and args[1] == .userdata);
            try std.testing.expect(args[0].userdata != args[1].userdata);
            try std.testing.expectEqual(
                @import("stdlib/platform_io.zig").fileIdentity(std.Io.File.stdin()),
                args[0].userdata.file.?,
            );
            try ctx.output.append(ctx.environment.heap(), .{ .boolean = true });
            return ctx.output.items;
        }
    };
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const first = try env.newFileUserdata(@import("stdlib/platform_io.zig").fileIdentity(std.Io.File.stdin()));
    const second = try env.newFileUserdata(@import("stdlib/platform_io.zig").fileIdentity(std.Io.File.stdin()));
    const meta = try env.newTable();
    try meta.set(.{ .string = "__eq" }, .{ .native = Callback.equal });
    first.metatable = meta;
    var constants = [_]Constant{ .{ .userdata = first }, .{ .userdata = second } };
    var code = [_]u32{
        opcodes.load_k,
        testAbc(opcodes.load_k, 1, 0, 0) | (1 << 15),
        testAbc(opcodes.eq, 0, 1, 0) | (1 << 15),
        opcodes.jmp | (0x1000000 << 7),
        opcodes.false_skip,
        opcodes.load_true,
        testAbc(opcodes.return1, 0, 2, 0),
    };
    try std.testing.expectEqualDeep(@as(?Constant, .{ .boolean = true }), try vm.executeWithEnvironment(std.testing.allocator, testPrototype(&code, &constants, 2), &env));
    try std.testing.expect(!vm.rawEqual(constants[0], constants[1]));
    try std.testing.expectEqual(@as(usize, 2), env.userdatas.items.len);
    try env.collect(&.{}, &.{});
    try std.testing.expectEqual(@as(usize, 0), env.userdatas.items.len);
    try std.testing.expectEqual(@as(usize, 16 * 1024 * 1024), env.closure_budget);
}

test "native root scopes preserve values held only by native operations" {
    const Callback = struct {
        fn run(ctx: *NativeContext, _: []const Constant) anyerror![]const Constant {
            const table = try ctx.environment.newTable();
            try table.set(.{ .string = "answer" }, .{ .integer = 42 });
            {
                const roots = try ctx.root(&.{.{ .table = table }});
                defer roots.deinit();
                try ctx.collect();
                try std.testing.expectEqual(@as(i64, 42), table.get(.{ .string = "answer" }).integer);
                try std.testing.expectEqual(@as(usize, 1), ctx.environment.tables.items.len);
            }
            try ctx.collect();
            try std.testing.expectEqual(@as(usize, 0), ctx.environment.tables.items.len);
            return &.{};
        }
    };
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var constants = [_]Constant{.{ .native = Callback.run }};
    var code = [_]u32{ opcodes.load_k, testAbc(opcodes.call, 0, 1, 1), testAbc(opcodes.return0, 0, 1, 0) };
    try std.testing.expect((try vm.executeWithEnvironment(std.testing.allocator, testPrototype(&code, &constants, 1), &env)) == null);
}

test "caught native string admission failures release temporary buffers" {
    const Helpers = struct {
        fn produce(ctx: *NativeContext, _: []const Constant) anyerror![]const Constant {
            const bytes = try ctx.allocator.alloc(u8, 262144);
            @memset(bytes, 'x');
            try ctx.output.append(ctx.environment.heap(), .{ .string = bytes });
            return ctx.output.items;
        }
        fn probe(ctx: *NativeContext, _: []const Constant) anyerror![]const Constant {
            const backing: *@import("heap.zig").Heap = @ptrCast(@alignCast(ctx.environment.allocator.ptr));
            try ctx.output.append(ctx.environment.heap(), .{ .integer = @intCast(backing.bytes) });
            return ctx.output.items;
        }
    };
    var backing: @import("heap.zig").Heap = .{ .backing = std.testing.allocator };
    var env: Environment = .{ .allocator = backing.allocator() };
    defer env.deinit();
    try vm.openLibraries(&env);
    try env.set("produce", .{ .native = Helpers.produce });
    try env.set("probe", .{ .native = Helpers.probe });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), "pcall(produce); local before=probe(); for i=1,8 do pcall(produce) end; return probe()-before");
    try vm.ownLiterals(&env, proto.*);
    const store = try env.strings();
    store.byte_limit = store.bytes_used;
    const result = (try vm.executeWithEnvironment(std.testing.allocator, proto.*, &env)).?;
    try std.testing.expect(result.integer <= 65536);
}

test "failed code admission rolls back unpublished literal strings" {
    const Probe = struct {
        fn count(ctx: *NativeContext, _: []const Constant) anyerror![]const Constant {
            try ctx.output.append(ctx.environment.heap(), .{ .integer = @intCast((try ctx.environment.strings()).bytes_used) });
            return ctx.output.items;
        }
    };
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try vm.openLibraries(&env);
    try env.set("probe", .{ .native = Probe.count });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source = try std.fmt.allocPrint(arena.allocator(), "local source=[=[return \"{s}\"]=]; load(source); local before=probe(); for i=1,8 do load(source) end; return probe()-before", .{"x" ** 300});
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.ownLiterals(&env, proto.*);
    env.code_budget = 0;
    const result = (try vm.executeWithEnvironment(std.testing.allocator, proto.*, &env)).?;
    try std.testing.expectEqual(@as(i64, 0), result.integer);
}

test "immediate shifts preserve operand order and companion semantics" {
    const Case = struct { op: u32, operand: i64, immediate: i32, companion: i32, event: u32, flip: bool = false, result: i64 };
    for ([_]Case{
        .{ .op = opcodes.shl_i, .operand = 3, .immediate = 2, .companion = 2, .event = 16, .flip = true, .result = 16 },
        .{ .op = opcodes.shl_i, .operand = -1, .immediate = 8, .companion = 8, .event = 16, .flip = true, .result = 4 },
        .{ .op = opcodes.shr_i, .operand = -1, .immediate = 1, .companion = 1, .event = 17, .result = std.math.maxInt(i64) },
        .{ .op = opcodes.shr_i, .operand = 3, .immediate = -2, .companion = 2, .event = 16, .result = 12 },
        .{ .op = opcodes.shr_i, .operand = 3, .immediate = -2, .companion = -2, .event = 17, .result = 12 },
        .{ .op = opcodes.shr_i, .operand = -1, .immediate = 64, .companion = 64, .event = 17, .result = 0 },
    }) |case| {
        var constants = [_]Constant{.{ .integer = case.operand }};
        var code = [_]u32{
            opcodes.load_k,
            case.op | (@as(u32, @intCast(case.immediate + 127)) << 24),
            opcodes.mm_bin_i | (@as(u32, @intCast(case.companion + 127)) << 16) |
                (case.event << 24) | (@as(u32, @intFromBool(case.flip)) << 15),
            opcodes.return1 | (2 << 16),
        };
        try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = case.result }), try vm.execute(std.testing.allocator, testPrototype(&code, &constants, 1)));
        code[2] ^= 1 << 24; // Wrong metamethod event must not be silently skipped.
        try std.testing.expectError(error.InvalidArithmeticCompanion, vm.execute(std.testing.allocator, testPrototype(&code, &constants, 1)));
    }
}

test "immediate metamethod calls use original operands and direction" {
    const Check = struct {
        fn invoke(ctx: *NativeContext, args: []const Constant) anyerror![]const Constant {
            const globals = try ctx.environment.globalTable();
            try std.testing.expectEqual(@as(usize, 2), args.len);
            try std.testing.expectEqualDeep(globals.get(.{ .string = "left" }), args[0]);
            try std.testing.expectEqualDeep(globals.get(.{ .string = "right" }), args[1]);
            try ctx.output.append(ctx.environment.heap(), .{ .boolean = true });
            return ctx.output.items;
        }
    };
    const Case = struct { op: u32, immediate: i32, companion: i32, event: u32, flipped: bool };
    for ([_]Case{
        .{ .op = opcodes.shl_i, .immediate = 2, .companion = 2, .event = 16, .flipped = true },
        .{ .op = opcodes.shr_i, .immediate = -2, .companion = 2, .event = 16, .flipped = false },
        .{ .op = opcodes.shr_i, .immediate = -2, .companion = -2, .event = 17, .flipped = false },
    }) |case| {
        var env: Environment = .{ .allocator = std.testing.allocator };
        defer env.deinit();
        const table = try env.newTable();
        const meta = try env.newTable();
        table.metatable = meta;
        try meta.set(.{ .string = if (case.event == 16) "__shl" else "__shr" }, .{ .native = Check.invoke });
        const object: Constant = .{ .table = table };
        const immediate: Constant = .{ .integer = case.companion };
        try env.set("left", if (case.flipped) immediate else object);
        try env.set("right", if (case.flipped) object else immediate);
        var constants = [_]Constant{object};
        const code = [_]u32{
            opcodes.load_k,
            case.op | (@as(u32, @intCast(case.immediate + 127)) << 24),
            opcodes.mm_bin_i | (@as(u32, @intCast(case.companion + 127)) << 16) |
                (case.event << 24) | (@as(u32, @intFromBool(case.flipped)) << 15),
            opcodes.return1 | (2 << 16),
        };
        try std.testing.expectEqualDeep(@as(?Constant, .{ .boolean = true }), try vm.executeWithEnvironment(std.testing.allocator, testPrototype(&code, &constants, 1), &env));
    }
}

test "loaded math module preserves exact numeric kinds" {
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try vm.openLibraries(&env);
    var results: std.ArrayList(Constant) = .empty;
    defer results.deinit(std.testing.allocator);
    var ctx: NativeContext = .{ .environment = &env, .allocator = std.testing.allocator, .output = &results };
    const module = (try env.loadedModules()).get(.{ .string = "math" });
    const require = (try env.globalTable()).get(.{ .string = "require" }).native;
    try std.testing.expectEqualDeep(module, (try require(&ctx, &.{.{ .string = "math" }}))[0]);
    const Call = struct {
        fn invoke(context: *NativeContext, table: *Table, name: []const u8, args: []const Constant) !Constant {
            context.output.clearRetainingCapacity();
            return (try table.get(.{ .string = name }).native(context, args))[0];
        }
    };
    const max: Constant = .{ .integer = std.math.maxInt(i64) };
    const min: Constant = .{ .integer = std.math.minInt(i64) };
    try std.testing.expectEqualDeep(max, try Call.invoke(&ctx, module.table, "floor", &.{max}));
    try std.testing.expectEqualDeep(min, try Call.invoke(&ctx, module.table, "abs", &.{min}));
    try std.testing.expectEqualDeep(@as(Constant, .{ .integer = -4 }), try Call.invoke(&ctx, module.table, "floor", &.{.{ .number = -3.4 }}));
    try std.testing.expectEqualDeep(@as(Constant, .{ .integer = -3 }), try Call.invoke(&ctx, module.table, "ceil", &.{.{ .number = -3.4 }}));
    try std.testing.expectEqualDeep(@as(Constant, .{ .number = 3 }), try Call.invoke(&ctx, module.table, "log", &.{ .{ .integer = 8 }, .{ .integer = 2 } }));
    try std.testing.expectEqualDeep(max, try Call.invoke(&ctx, module.table, "tointeger", &.{.{ .string = "9223372036854775807" }}));
    try std.testing.expectEqualDeep(@as(Constant, .nil), try Call.invoke(&ctx, module.table, "tointeger", &.{.{ .number = std.math.inf(f64) }}));
    try std.testing.expectEqualStrings("integer", (try Call.invoke(&ctx, module.table, "type", &.{max})).string);
    try std.testing.expectEqualStrings("float", (try Call.invoke(&ctx, module.table, "type", &.{.{ .number = 1.0 }})).string);
    try std.testing.expectError(error.LuaError, require(&ctx, &.{.{ .string = "missing" }}));
}

test "bitwise register and constant opcodes preserve aliases and exact integers" {
    for ([_]u32{ opcodes.band, opcodes.bor, opcodes.bxor, opcodes.shl, opcodes.shr, opcodes.band_k, opcodes.bor_k, opcodes.bxor_k }) |op| {
        var constants = [_]Constant{ .{ .integer = -1 }, .{ .number = 1.0 } };
        const code = [_]u32{
            opcodes.load_k,
            opcodes.load_k | (1 << 7) | (1 << 15),
            op | (1 << 24), // A aliases B; C is register/constant 1.
            (if (op <= opcodes.bxor_k) @as(u32, opcodes.mm_bin_k) else opcodes.mm_bin) |
                (1 << 16) | (opcodes.metamethodEvent(op) << 24),
            opcodes.return1 | (2 << 16),
        };
        const expected: i64 = switch (op) {
            opcodes.band, opcodes.band_k => 1,
            opcodes.bor, opcodes.bor_k => -1,
            opcodes.bxor, opcodes.bxor_k, opcodes.shl => -2,
            opcodes.shr => std.math.maxInt(i64),
            else => unreachable,
        };
        try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = expected }), try vm.execute(std.testing.allocator, testPrototype(&code, &constants, 2)));
    }
    var constants = [_]Constant{.{ .integer = std.math.minInt(i64) }};
    const code = [_]u32{ opcodes.load_k, opcodes.bnot, opcodes.return1 | (2 << 16) };
    try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = std.math.maxInt(i64) }), try vm.execute(std.testing.allocator, testPrototype(&code, &constants, 1)));
}

test "register VM executes LOADI and RETURN1" {
    const code = [_]u32{
        opcodes.load_i | (@as(u32, 0x10029) << 15), // LOADI 0 42
        opcodes.return1 | (@as(u32, 2) << 16), // RETURN1 0
    };
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = 42 }), try vm.execute(std.testing.allocator, proto));
}

test "register VM accepts Lua 5.5 RETURN0 field widths" {
    const code = [_]u32{opcodes.return0 | (@as(u32, 1) << 16)};
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectEqual(@as(?Constant, null), try vm.execute(std.testing.allocator, proto));
}

test "empty RETURN does not read its one-past-end base register" {
    const code = [_]u32{
        opcodes.load_i | (@as(u32, 0x10028) << 15), // LOADI 0 41
        opcodes.load_i | (@as(u32, 0x10029) << 15) | (@as(u32, 1) << 7), // LOADI 1 42
        opcodes.@"return" | (@as(u32, 2) << 7) | (@as(u32, 1) << 16), // RETURN 2 1 0
    };
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &.{},
        .max_stack = 2,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectEqual(@as(?Constant, null), try vm.execute(std.testing.allocator, proto));
}

test "register arithmetic retains integer precision and aliases its source" {
    const code = [_]u32{
        opcodes.load_k,
        opcodes.add_i | (@as(u32, 128) << 24), // ADDI R0 R0 +1
        opcodes.mm_bin_i | (@as(u32, 128) << 16) | (@as(u32, 6) << 24),
        opcodes.return1 | (@as(u32, 2) << 16),
    };
    var constants = [_]Constant{.{ .integer = std.math.maxInt(i64) }};
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &constants,
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectEqualDeep(
        @as(?Constant, .{ .integer = std.math.minInt(i64) }),
        try vm.execute(std.testing.allocator, proto),
    );
}

test "whole-prototype validation rejects code after an early return" {
    const code = [_]u32{
        opcodes.return0 | (@as(u32, 1) << 16),
        127, // Unknown opcode, even after the returning instruction.
    };
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(error.UnsupportedOpcode, vm.execute(std.testing.allocator, proto));
}

test "register VM rejects inconsistent nested prototype metadata" {
    const code = [_]u32{opcodes.return0 | (@as(u32, 1) << 16)};
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 1,
    };
    try std.testing.expectError(
        error.InvalidPrototype,
        vm.execute(std.testing.allocator, proto),
    );
}

test "arithmetic companions validate immediate and noncommutative flip fields" {
    const bad_immediate = [_]u32{
        opcodes.load_i | (@as(u32, 0x10009) << 15), // LOADI 0 10
        opcodes.add_i | (@as(u32, 1) << 7) | (@as(u32, 129) << 24), // ADDI 1 0 2
        opcodes.mm_bin_i | (@as(u32, 132) << 16) | (@as(u32, 6) << 24), // +5
        opcodes.return1 | (@as(u32, 1) << 7) | (@as(u32, 2) << 16),
    };
    const immediate_proto = Prototype{
        .code = @constCast(&bad_immediate),
        .constants = &.{},
        .max_stack = 2,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(
        error.InvalidArithmeticCompanion,
        vm.execute(std.testing.allocator, immediate_proto),
    );

    const flipped_subtraction = [_]u32{
        opcodes.load_i | (@as(u32, 0x10009) << 15), // LOADI 0 10
        opcodes.sub_k | (@as(u32, 1) << 7) | (@as(u32, 1) << 15), // SUBK 1 0 K[0]
        opcodes.mm_bin_k | (@as(u32, 1) << 15) | (@as(u32, 7) << 24), // flipped __sub
        opcodes.return1 | (@as(u32, 1) << 7) | (@as(u32, 2) << 16),
    };
    var subtraction_constants = [_]Constant{.{ .integer = 3 }};
    const subtraction_proto = Prototype{
        .code = @constCast(&flipped_subtraction),
        .constants = &subtraction_constants,
        .max_stack = 2,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(
        error.InvalidArithmeticCompanion,
        vm.execute(std.testing.allocator, subtraction_proto),
    );
}

test "RETURN frame base and vararg flags are validated" {
    const return_far = [_]u32{
        opcodes.@"return" | (@as(u32, 255) << 7) | (@as(u32, 1) << 16),
    };
    const far_proto = Prototype{
        .code = @constCast(&return_far),
        .constants = &.{},
        .max_stack = 2,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(error.InvalidRegister, vm.execute(std.testing.allocator, far_proto));

    const return_vararg = [_]u32{
        opcodes.@"return" | (@as(u32, 1) << 16) | (@as(u32, 1) << 24),
    };
    const non_vararg_proto = Prototype{
        .code = @constCast(&return_vararg),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(
        error.InvalidReturnFlags,
        vm.execute(std.testing.allocator, non_vararg_proto),
    );
}

test "hidden-vararg RETURN C and VARARGPREP A follow Lua 5.5" {
    const code = [_]u32{
        opcodes.vararg_prep,
        opcodes.load_i | (@as(u32, 0x10029) << 15),
        opcodes.@"return" | (@as(u32, 2) << 16) | (@as(u32, 2) << 24),
    };
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 1,
        .flags = 0x01,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = 42 }), try vm.execute(std.testing.allocator, proto));
}

test "vararg-table-only prototypes also allow VARARGPREP" {
    const code = [_]u32{
        opcodes.vararg_prep,
        opcodes.load_i | (@as(u32, 0x10029) << 15),
        opcodes.return1 | (@as(u32, 2) << 16),
    };
    const proto = Prototype{
        .code = @constCast(&code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0x02,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectEqualDeep(@as(?Constant, .{ .integer = 42 }), try vm.execute(std.testing.allocator, proto));
}

test "hidden-vararg prototypes require a prologue and full RETURN" {
    const missing_prep_code = [_]u32{
        opcodes.load_i | (@as(u32, 0x10029) << 15),
        opcodes.return1 | (@as(u32, 2) << 16),
    };
    const missing_prep = Prototype{
        .code = @constCast(&missing_prep_code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0x01,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(error.MissingVarargPrep, vm.execute(std.testing.allocator, missing_prep));

    const short_return_code = [_]u32{
        opcodes.vararg_prep,
        opcodes.load_i | (@as(u32, 0x10029) << 15),
        opcodes.return1 | (@as(u32, 2) << 16),
    };
    const short_return = Prototype{
        .code = @constCast(&short_return_code),
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0x01,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(
        error.UnsupportedReturnClose,
        vm.execute(std.testing.allocator, short_return),
    );
}

fn testAbc(op: u32, a: u8, b: u8, c: u8) u32 {
    return op | (@as(u32, a) << 7) | (@as(u32, b) << 16) | (@as(u32, c) << 24);
}

test "retained code uses the tracked heap without double accounting" {
    var env: Environment = .{ .allocator = std.testing.allocator };
    var arena = std.heap.ArenaAllocator.init(env.heap());
    defer arena.deinit();
    _ = try arena.allocator().alloc(u8, 1000);
    const before = env.tracked.bytes;
    try env.retainCode(&arena);
    try std.testing.expect(env.tracked.bytes >= before);
    try std.testing.expectEqual(@as(usize, 0), arena.queryCapacity());
    try std.testing.expectEqual(@as(usize, 1), env.code_arenas.items.len);
    env.deinit();
    try std.testing.expectEqual(@as(usize, 0), env.tracked.bytes);

    var untracked = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer untracked.deinit();
    var other: Environment = .{ .allocator = std.testing.allocator };
    defer other.deinit();
    try std.testing.expectError(error.CodeAllocatorMismatch, other.retainCode(&untracked));
    try std.testing.expectEqual(@as(usize, 0), other.code_arenas.items.len);
}

test "GETVARG reads typed keys and trailing nils without a table" {
    const child_code = [_]u32{
        opcodes.vararg_prep,                 opcodes.load_k, opcodes.get_vararg,
        testAbc(opcodes.@"return", 0, 2, 1),
    };
    const root_code = [_]u32{
        opcodes.closure,
        testAbc(opcodes.load_k, 1, 0, 0),
        testAbc(opcodes.load_k, 2, 0, 0) | (1 << 15),
        testAbc(opcodes.load_k, 3, 0, 0) | (2 << 15),
        testAbc(opcodes.call, 0, 4, 2),
        testAbc(opcodes.return1, 0, 2, 0),
    };
    var arguments = [_]Constant{ .{ .integer = 7 }, .{ .integer = 9 }, .nil };
    const cases = [_]struct { key: Constant, want: Constant }{
        .{ .key = .{ .integer = 1 }, .want = .{ .integer = 7 } },
        .{ .key = .{ .number = 2.0 }, .want = .{ .integer = 9 } },
        .{ .key = .{ .integer = 3 }, .want = .nil },
        .{ .key = .{ .integer = 0 }, .want = .nil },
        .{ .key = .{ .integer = std.math.minInt(i64) }, .want = .nil },
        .{ .key = .{ .number = 1.1 }, .want = .nil },
        .{ .key = .{ .number = std.math.nan(f64) }, .want = .nil },
        .{ .key = .{ .number = std.math.inf(f64) }, .want = .nil },
        .{ .key = .{ .string = "n" }, .want = .{ .integer = 3 } },
        .{ .key = .{ .string = "n\x00" }, .want = .nil },
        .{ .key = .{ .string = "1" }, .want = .nil },
        .{ .key = .{ .boolean = true }, .want = .nil },
    };
    for (cases) |case| {
        var env: Environment = .{ .allocator = std.testing.allocator };
        defer env.deinit();
        var keys = [_]Constant{case.key};
        var children = [_]Prototype{.{
            .code = @constCast(&child_code),
            .constants = &keys,
            .max_stack = 1,
            .parameter_count = 0,
            .flags = 1,
            .upvalue_count = 0,
            .child_count = 0,
        }};
        const root: Prototype = .{
            .code = @constCast(&root_code),
            .constants = &arguments,
            .max_stack = 4,
            .parameter_count = 0,
            .flags = 0,
            .upvalue_count = 0,
            .child_count = 1,
            .children = &children,
        };
        try std.testing.expectEqualDeep(@as(?Constant, case.want), try vm.executeWithEnvironment(std.testing.allocator, root, &env));
        try std.testing.expectEqual(@as(usize, 0), env.tables.items.len);
    }
}

test "named vararg invalid counts raise a Lua error without protection" {
    const code = [_]u32{
        opcodes.vararg_prep,
        testAbc(opcodes.load_k, 1, 0, 0) | (1 << 15),
        testAbc(opcodes.set_field, 0, 0, 1),
        testAbc(opcodes.vararg, 1, 0, 0) | (1 << 15),
        testAbc(opcodes.@"return", 1, 0, 0),
    };
    for ([_]Constant{ .{ .integer = -1 }, .{ .integer = std.math.maxInt(i64) }, .{ .number = 1.0 }, .nil }) |invalid| {
        var env: Environment = .{ .allocator = std.testing.allocator };
        defer env.deinit();
        var constants = [_]Constant{ .{ .string = "n" }, invalid };
        const proto: Prototype = .{
            .code = @constCast(&code),
            .constants = &constants,
            .max_stack = 2,
            .parameter_count = 0,
            .flags = 2,
            .upvalue_count = 0,
            .child_count = 0,
        };
        try std.testing.expectError(error.LuaError, vm.executeWithEnvironment(std.testing.allocator, proto, &env));
        try std.testing.expectEqualStrings("vararg table has no proper 'n'", env.last_error.?.string);
    }
}

test "ERRNNIL distinguishes nil from false and validates its diagnostic index" {
    var code = [_]u32{
        opcodes.load_k | (1 << 15),
        opcodes.err_nnil | (1 << 15),
        testAbc(opcodes.return1, 0, 2, 0),
    };
    var constants = [_]Constant{ .{ .string = "answer" }, .nil };
    const proto: Prototype = .{
        .code = &code,
        .constants = &constants,
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 0,
        .upvalue_count = 0,
        .child_count = 0,
    };
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try std.testing.expectEqualDeep(@as(?Constant, .nil), try vm.executeWithEnvironment(std.testing.allocator, proto, &env));
    constants[1] = .{ .boolean = false };
    try std.testing.expectError(error.LuaError, vm.executeWithEnvironment(std.testing.allocator, proto, &env));
    try std.testing.expectEqualStrings("global 'answer' already defined", env.last_error.?.string);
    code[1] = opcodes.err_nnil | (3 << 15);
    try std.testing.expectError(error.InvalidConstant, vm.prepare(std.testing.allocator, proto));
}

test "vararg validation rejects conflicting flags and prologue reentry" {
    var code = [_]u32{
        opcodes.vararg_prep,
        opcodes.jmp | ((0xffffff - 2) << 7),
        testAbc(opcodes.return0, 0, 1, 0),
    };
    var proto: Prototype = .{
        .code = &code,
        .constants = &.{},
        .max_stack = 1,
        .parameter_count = 0,
        .flags = 2,
        .upvalue_count = 0,
        .child_count = 0,
    };
    try std.testing.expectError(error.InvalidJumpTarget, vm.prepare(std.testing.allocator, proto));
    proto.flags = 3;
    try std.testing.expectError(error.InvalidPrototype, vm.prepare(std.testing.allocator, proto));
    proto.flags = 2;
    proto.parameter_count = 1;
    try std.testing.expectError(error.InvalidPrototype, vm.prepare(std.testing.allocator, proto));
    proto.parameter_count = 0;
    code[1] = opcodes.get_vararg;
    try std.testing.expectError(error.InvalidVarargPrep, vm.prepare(std.testing.allocator, proto));
    proto.flags = 1;
    code[1] = testAbc(opcodes.get_vararg, 0, 0, 1);
    try std.testing.expectError(error.InvalidRegister, vm.prepare(std.testing.allocator, proto));
}

test "coroutine close callbacks charge the invoking execution's instruction budget" {
    const Work = struct {
        fn charge(ctx: *NativeContext, _: []const Constant) anyerror![]const Constant {
            try ctx.charge(6_000_000);
            return &.{};
        }
    };
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try vm.openLibraries(&env);
    try env.set("work", .{ .native = Work.charge });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const chunk = try @import("compiler.zig").compile(arena.allocator(),
        \\local t = coroutine.create(function()
        \\  local f <close> = setmetatable({}, {__close = work})
        \\  coroutine.yield()
        \\end)
        \\assert(coroutine.resume(t))
        \\work()
        \\local ok, message = coroutine.close(t)
        \\return not ok and message == "InstructionLimitExceeded"
    );
    const result = try vm.executeWithEnvironment(arena.allocator(), chunk.*, &env);
    try std.testing.expectEqualDeep(@as(?Constant, .{ .boolean = true }), result);
}
