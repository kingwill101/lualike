//! Exercise the package import from a separate Zig module.
const std = @import("std");
const lua = @import("lualike_bytecode");

test "a Zig embedder provides a clock and retains native globals across chunks" {
    const Clock = struct {
        now: i64 = 42,
        fn call(raw: *anyopaque, op: lua.Service, args: []const lua.vm.Constant) anyerror!lua.vm.Constant {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqual(lua.Service.wall_clock, op);
            try std.testing.expectEqual(0, args.len);
            return .{ .integer = self.now };
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var clock: Clock = .{};
    var env: lua.vm.Environment = .{
        .allocator = std.testing.allocator,
        .host = .{ .context = &clock },
        .service_call = Clock.call,
        .service_mask = @as(u32, 1) << @intFromEnum(lua.Service.wall_clock),
    };
    defer env.deinit();
    try lua.vm.openLibraries(&env);
    const allocator = arena.allocator();
    const first = try lua.compiler.compile(allocator, "saved = os.time()");
    _ = try lua.vm.executeWithEnvironment(allocator, first.*, &env);
    clock.now = 43;
    const second = try lua.compiler.compile(allocator, "return os.time() - saved");
    const result = try lua.vm.executeWithEnvironment(allocator, second.*, &env);
    try std.testing.expectEqualDeep(lua.vm.Constant{ .integer = 1 }, result.?);
    clock.now = -1;
    const before_epoch = try lua.compiler.compile(allocator, "return os.date('!*t').year");
    const year = try lua.vm.executeWithEnvironment(allocator, before_epoch.*, &env);
    try std.testing.expectEqualDeep(lua.vm.Constant{ .integer = 1969 }, year.?);
}

test "direct compilation shares long literals across functions but not concatenations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: lua.vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try lua.vm.openLibraries(&env);
    const allocator = arena.allocator();
    const chunk = try lua.compiler.compile(allocator,
        \\local a = "01234567890123456789012345678901234567890123456789"
        \\local b = "01234567890123456789012345678901234567890123456789"
        \\local function child() return "01234567890123456789012345678901234567890123456789" end
        \\local function addr(s) return string.format("%p", s) end
        \\local joined = "0123456789" .. "0123456789012345678901234567890123456789"
        \\assert(addr(a) == addr(b) and addr(a) == addr(child()))
        \\return a == joined and addr(a) ~= addr(joined)
    );
    try lua.vm.ownLiterals(&env, chunk.*);
    const result = try lua.vm.executeWithEnvironment(allocator, chunk.*, &env);
    try std.testing.expectEqualDeep(lua.vm.Constant{ .boolean = true }, result.?);
}

test "standalone streams seek and UTC dates use the target runtime types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: lua.vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try lua.vm.openLibraries(&env);
    const allocator = arena.allocator();
    const chunk = try lua.compiler.compile(allocator,
        \\local f = assert(io.tmpfile())
        \\assert(f:write("hello"))
        \\assert(f:seek("set", 1) == 1)
        \\local text = f:read(4)
        \\assert(f:close())
        \\local date = os.date("!*t", 0)
        \\assert(os.date("!%F %T %z %Z", -1) == "1969-12-31 23:59:59 +0000 GMT")
        \\assert(os.date("!%Y %y %m %d %e %H %I %M %S %j %u %w %R %%", 0) ==
        \\       "1970 70 01 01  1 00 12 00 00 001 4 4 00:00 %")
        \\assert(os.date("!%a %b", 0) == "Thu Jan")
        \\assert(os.date("!%D %G-W%V-%u %g %U %W", 1609459200) == "01/01/21 2020-W53-5 20 00 00")
        \\assert(os.date("!%G-W%V-%u", 1546214400) == "2019-W01-1")
        \\local before = os.date("!*t", -1)
        \\assert(before.year == 1969 and before.month == 12 and before.day == 31)
        \\assert(before.hour == 23 and before.min == 59 and before.sec == 59)
        \\assert(before.wday == 4 and before.yday == 365 and not before.isdst)
        \\local leap = os.date("!*t", 951782400)
        \\assert(leap.year == 2000 and leap.month == 2 and leap.day == 29 and leap.yday == 60)
        \\local century = os.date("!*t", -2203891200)
        \\assert(century.year == 1900 and century.month == 3 and century.day == 1 and century.yday == 60)
        \\assert(not pcall(os.date, "!*t", math.maxinteger))
        \\return text == "ello" and date.year == 1970 and date.month == 1 and date.day == 1
    );
    const result = try lua.vm.executeWithEnvironment(allocator, chunk.*, &env);
    try std.testing.expectEqualDeep(lua.vm.Constant{ .boolean = true }, result.?);
}

test "local calendar fields round-trip and locale categories use target constants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: lua.vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try lua.vm.openLibraries(&env);
    const allocator = arena.allocator();
    const chunk = try lua.compiler.compile(allocator,
        \\for _, name in ipairs({"all","collate","ctype","monetary","numeric","time"}) do
        \\  assert(type(os.setlocale(nil, name)) == "string")
        \\end
        \\assert(not pcall(os.setlocale, nil, "unsupported"))
        \\local stamp = 1700000000
        \\local first = os.date("*t", stamp)
        \\local second = os.date("*t", stamp + 86400)
        \\return os.time(first) == stamp and os.time(second) == stamp + 86400
    );
    const result = try lua.vm.executeWithEnvironment(allocator, chunk.*, &env);
    try std.testing.expectEqualDeep(lua.vm.Constant{ .boolean = true }, result.?);
}

test "temporary names and debug local indices work across word sizes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: lua.vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try lua.vm.openLibraries(&env);
    const allocator = arena.allocator();
    const chunk = try lua.compiler.compile(allocator,
        \\assert(os.tmpname() ~= os.tmpname())
        \\local function check(...)
        \\  assert(debug.getlocal(1, math.mininteger) == nil)
        \\  assert(debug.setlocal(1, math.maxinteger, 1) == nil)
        \\  local name, value = debug.getlocal(1, -1)
        \\  return name == "(vararg)" and value == 42
        \\end
        \\return check(42)
    );
    const result = try lua.vm.executeWithEnvironment(allocator, chunk.*, &env);
    try std.testing.expectEqualDeep(lua.vm.Constant{ .boolean = true }, result.?);
}

test "standalone file and Zig filesystem operations agree on Unicode paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: lua.vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try lua.vm.openLibraries(&env);
    const allocator = arena.allocator();
    const chunk = try lua.compiler.compile(allocator,
        \\local path = os.tmpname() .. "-東京🌙"
        \\local f = assert(io.open(path, "wb"))
        \\assert(f:write("one\ntwo\n"))
        \\assert(f:close())
        \\assert(os.rename(path, path .. ".txt"))
        \\local result = ""
        \\for line in io.lines(path .. ".txt") do result = result .. line end
        \\assert(os.remove(path .. ".txt"))
        \\local missing = path .. ".txt"
        \\local f, message, code = io.open(missing)
        \\local _, _, removeCode = os.remove(missing)
        \\assert(f == nil and code > 0 and code == removeCode)
        \\assert(message:find(missing, 1, true))
        \\local ok, err = pcall(io.lines, missing)
        \\assert(not ok and err:find(message, 1, true))
        \\return result
    );
    const result = try lua.vm.executeWithEnvironment(allocator, chunk.*, &env);
    try std.testing.expectEqualStrings("onetwo", result.?.string);
}

test "numeric file reads preserve delimiters across Lua read formats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: lua.vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try lua.vm.openLibraries(&env);
    const allocator = arena.allocator();
    const chunk = try lua.compiler.compile(allocator,
        \\local f = assert(io.tmpfile())
        \\assert(f:write("  -0x1.fp2!1e+x"))
        \\assert(f:seek("set") == 0)
        \\local value, delimiter = f:read("n", 1)
        \\assert(value == -7.75 and delimiter == "!")
        \\assert(f:read("n") == nil and f:read("a") == "x")
        \\return f:close()
    );
    const result = try lua.vm.executeWithEnvironment(allocator, chunk.*, &env);
    try std.testing.expectEqualDeep(lua.vm.Constant{ .boolean = true }, result.?);
    if (@import("builtin").os.tag == .linux) {
        const directory = try lua.compiler.compile(allocator,
            \\local dir = assert(io.open(".", "r"))
            \\local value, message, code = dir:read("n")
            \\assert(dir:close())
            \\return value == nil and type(message) == "string" and code > 0
        );
        const failure = try lua.vm.executeWithEnvironment(allocator, directory.*, &env);
        try std.testing.expectEqualDeep(lua.vm.Constant{ .boolean = true }, failure.?);
    }
}
