//! Standard library integration tests on the native bytecode VM.
const std = @import("std");
const vm = @import("vm.zig");
const TestOutput = @import("test_output.zig").TestOutput;
const Constant = vm.Constant;
const Environment = vm.Environment;
const NativeContext = vm.NativeContext;

test "bytecode extension libraries operate on Lua values" {
    const source =
        \\local c = require("convert")
        \\assert(c.jsonDecode(c.jsonEncode({items={1,2,3}})).items[2] == 2)
        \\assert(c.base64UrlEncode(c.base64Decode("-_8=")) == "-_8=")
        \\local d = dart.string
        \\assert(d.indexOf("🌠z", "z") == 2 and d.substring("🌠z", 0, 2) == "🌠")
        \\assert(d.toUpperCase("straße") == "STRASSE" and d.bytes.toBytes("\255")[1] == 255)
        \\assert(crypto.sha256("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        \\local key, iv = crypto.randomBytes(24), crypto.randomBytes(16)
        \\assert(d.bytes.fromBytes(crypto.aesDecrypt(key, iv, crypto.aesEncrypt(key, iv, "abc"))) == "abc")
        \\logging.enable("warning", "vm")
        \\logging.info("below threshold", {category="vm"})
        \\logging.warning("wrong category", {category="other"})
        \\logging.warning("visible", {category="vm"})
        \\return logging.is_enabled()
    ;
    var output: TestOutput = .{};
    defer output.deinit();
    var env: Environment = .{ .allocator = std.testing.allocator, .output = .{ .context = &output, .write = TestOutput.write } };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.openLibraries(&env);
    try vm.ownLiterals(&env, proto.*);
    const value = (try vm.executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expect(value.boolean);
    try std.testing.expectEqualStrings("[WARNING] [vm] visible\n", output.bytes.items);
}

test "package searchers report the actual paths for dotted modules" {
    const source =
        \\package.cpath = ";?/native.so"
        \\local direct = package.searchers[3]("missing.sub")
        \\local root = package.searchers[4]("missing.sub")
        \\assert(direct == "no file ''\n\tno file 'missing/sub/native.so'")
        \\assert(root == "no file ''\n\tno file 'missing/native.so'")
        \\return select("#", package.searchers[4]("missing")) == 0
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.openLibraries(&env);
    const result = (try vm.executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "indexing non-tables reports the receiver type on reads and writes" {
    const source =
        \\local read = function(x) return x.key end
        \\local write = function(x) x.key = 1 end
        \\local ok, message = pcall(read, false)
        \\assert(not ok and string.find(message, "index a boolean value", 1, true))
        \\local wrote, problem = pcall(write, 11)
        \\return not wrote and string.find(problem, "index a number value", 1, true) ~= nil
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.openLibraries(&env);
    const result = (try vm.executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "Lua loaders reject fixed-buffer mode before reading files" {
    const source =
        \\local a, b = pcall(load, "", "", "tB")
        \\local c, d = pcall(loadfile, "/missing/lualike-file", "B")
        \\return not a and not c and string.find(b, "invalid mode") ~= nil and string.find(d, "invalid mode") ~= nil
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.openLibraries(&env);
    const result = (try vm.executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "file handles close at scope exit and tolerate earlier explicit close" {
    const source =
        \\local saved
        \\do
        \\  local f <close> = io.tmpfile()
        \\  saved = f
        \\  assert(string.find(tostring(f), "file (0x", 1, true))
        \\end
        \\do
        \\  local f <close> = io.tmpfile()
        \\  assert(f.close(f))
        \\end
        \\return io.type(saved) == "closed file" and tostring(saved) == "file (closed)"
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.openLibraries(&env);
    const result = (try vm.executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "load accepts reader fragments and returns reader failures to Lua" {
    const source =
        \\parts = {"ret", "urn ", 42, ""}
        \\local reader = function() collectgarbage(); return table.remove(parts, 1) end
        \\assert(assert(load(reader))() == 42)
        \\local chunk, message = load(function() error("reader stopped") end)
        \\assert(chunk == nil and string.find(message, "reader stopped"))
        \\local invalid, reason = load(function() return false end)
        \\return invalid == nil and string.find(reason, "reader function must return a string") ~= nil
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.openLibraries(&env);
    const result = (try vm.executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "OS date conversions validate modifiers and time fields" {
    const source =
        \\assert(os.date("!%Y\0%m%d", 0) == "1970\x000101")
        \\assert(not pcall(os.date, "%Ea") and not pcall(os.date, "%"))
        \\local ok, msg = pcall(os.time, {year=2020, month=1})
        \\assert(not ok and string.find(msg, "field 'day' missing", 1, true))
        \\local valid, err = pcall(os.time, {year=-2147483648, month=1, day=1})
        \\assert(not valid and string.find(err, "field 'year' is out-of-bound", 1, true))
        \\return os.time({year="2000", month=1, day=2}) == os.time({year=2000, month=1, day=2})
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.openLibraries(&env);
    const result = (try vm.executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "protected errors apply handlers to native failures and preserve nil until delivery" {
    const source =
        \\local ok, msg = pcall(error)
        \\assert(not ok and msg == "<no error object>")
        \\attempts = 0
        \\local handler = function(reason)
        \\  attempts = attempts + 1
        \\  if attempts == 1 then assert(reason == nil); error("second", 0) end
        \\  return reason
        \\end
        \\local outer, inner, result = pcall(xpcall, error, handler)
        \\assert(outer and not inner and result == "second" and attempts == 2)
        \\local failed, detail = xpcall(function() error("original") end, error)
        \\return not failed and detail == "error in error handling"
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.openLibraries(&env);
    const result = (try vm.executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

fn expectCompiledTrue(source: []const u8) !void {
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.openLibraries(&env);
    const result = (try vm.executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "tail frames expose extra arguments and enforce the Lua call chain limit" {
    try expectCompiledTrue(
        \\probe = function(...) return debug.getinfo(1, "t") end
        \\local caller = function() return probe(1,nil,3) end
        \\local info = caller()
        \\assert(info.istailcall and info.extraargs == 3)
        \\local a = probe
        \\for i=1,15 do a = setmetatable({}, {__call=a}) end
        \\assert(a().extraargs == 15)
        \\local ok, msg = pcall(setmetatable({}, {__call=a}))
        \\return not ok and string.find(msg, "'__call' chain too long", 1, true) ~= nil
    );
}

test "debug source information survives nested loads and reflects stripped line tables" {
    try expectCompiledTrue(
        \\local maker = assert(load("return function(x)\n return x\nend", "@some/path.lua"))
        \\local f = maker()
        \\local b = debug.getinfo(f, "SfuL")
        \\assert(b.func == f and b.what == "Lua" and b.nparams == 1)
        \\assert(b.source == "@some/path.lua" and b.short_src == "some/path.lua")
        \\assert(b.linedefined == 1 and b.lastlinedefined == 3 and b.activelines[2])
        \\local stripped = assert(load(string.dump(f, true)))
        \\local c = debug.getinfo(stripped, "SL")
        \\assert(c.short_src == "?" and next(c.activelines) == nil)
        \\return debug.getinfo(print).short_src == "[C]" and debug.getinfo(maker).what == "main"
    );
}

test "compiled calls expose their source lines in nested functions" {
    const source =
        \\local f = function()
        \\  local first = debug.getinfo(1).currentline
        \\  return first, debug
        \\    .getinfo
        \\    (1).currentline
        \\end
        \\local first, second = f()
        \\return first == 2 and second == 5
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.openLibraries(&env);
    const result = (try vm.executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "file iterators retain formats and return the owned handle for closing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "input", .data = "abc" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "input", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const source =
        \\local iter, state, control, file = io.lines(inputPath, 1, 1)
        \\assert(state == nil and control == nil and io.type(file) == "file")
        \\local a, b = iter()
        \\assert(a == "a" and b == "b")
        \\local c, d = iter()
        \\assert(c == "c" and d == nil and iter() == nil)
        \\assert(io.type(file) == "closed file" and not pcall(iter))
        \\local f <close> = io.open(inputPath, "r")
        \\local result, message, code = f.write(f, "x")
        \\return result == nil and type(message) == "string" and code > 0
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try env.set("inputPath", .{ .string = path });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.openLibraries(&env);
    const result = (try vm.executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "dofile resumes a yielded chunk with all results and protected errors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "yield.lua", .data = "local v = coroutine.yield(10); return v, nil, 3" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "yield.lua", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const source =
        \\local f = coroutine.wrap(dofile)
        \\assert(f(chunkPath) == 10)
        \\local r = table.pack(f(42))
        \\assert(r.n == 3 and r[1] == 42 and r[2] == nil and r[3] == 3)
        \\return not pcall(dofile, chunkPath .. ".missing")
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try env.set("chunkPath", .{ .string = path });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.openLibraries(&env);
    const result = (try vm.executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
}

test "bytecode callback results survive collection and binary reload" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "module.lua", .data = "return 1, nil, 3, nil" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "module.lua", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const source =
        \\local values = table.pack(dofile(chunkPath))
        \\assert(values.n == 4 and values[1] == 1 and values[3] == 3)
        \\package.searchers = {function(n)
        \\  return function(_, data) collectgarbage(); return data end, {name=n}
        \\end}
        \\local module, data = require("custom")
        \\assert(module == data and data.name == "custom" and require("custom") == data)
        \\local f = function() return function(x) return x, nil, x+1, nil end end
        \\local check = function(f, strip)
        \\  local copy = assert(load(string.dump(f, strip), nil, "b"))
        \\  local r = table.pack(copy()(41))
        \\  assert(r.n == 4 and r[1] == 41 and r[3] == 42)
        \\end
        \\check(f,false); check(f,true)
        \\local obj = {}
        \\assert(debug.traceback(obj) == obj)
        \\local trace = debug.traceback("message")
        \\return string.find(trace,"message\nstack traceback:",1,true) == 1
    ;
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try env.set("chunkPath", .{ .string = path });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.openLibraries(&env);
    try vm.ownLiterals(&env, proto.*);
    const value = (try vm.executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expect(value.boolean);
}

test "io.write follows output redirection and captures explicit stdout writes" {
    const source =
        \\local f <close> = io.tmpfile()
        \\io.write("A", 12)
        \\io.output(f)
        \\io.write("in file")
        \\io.stdout.write(io.stdout, "B\0")
        \\f.seek(f, "set")
        \\return f.read(f, "a") == "in file"
    ;
    var output: TestOutput = .{};
    defer output.deinit();
    var env: Environment = .{ .allocator = std.testing.allocator, .output = .{ .context = &output, .write = TestOutput.write } };
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("compiler.zig").compile(arena.allocator(), source);
    try vm.openLibraries(&env);
    const result = (try vm.executeWithEnvironment(arena.allocator(), proto.*, &env)).?;
    try std.testing.expectEqualDeep(Constant{ .boolean = true }, result);
    try std.testing.expectEqualStrings("A12B\x00", output.bytes.items);
}

test "native print preserves byte strings exact integers and zero results" {
    var output: TestOutput = .{};
    defer output.deinit();
    var env: Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    env.output = .{ .context = &output, .write = TestOutput.write };
    try vm.openLibraries(&env);
    const print = (try env.globalTable()).get(.{ .string = "print" }).native;
    var results: std.ArrayList(Constant) = .empty;
    defer results.deinit(std.testing.allocator);
    var context: NativeContext = .{
        .environment = &env,
        .allocator = std.testing.allocator,
        .output = &results,
    };
    const args = [_]Constant{
        .{ .string = "a\x00\xff" }, .{ .integer = std.math.maxInt(i64) },
        .{ .number = 1.5 },         .{ .boolean = true },
        .nil,
    };
    try std.testing.expectEqual(@as(usize, 0), (try print(&context, &args)).len);
    try std.testing.expectEqual(@as(usize, 0), (try print(&context, &.{})).len);
    try std.testing.expectEqualStrings("a\x00\xff\t9223372036854775807\t1.5\ttrue\tnil\n\n", output.bytes.items);
    const fail = struct {
        fn write(_: *anyopaque, _: []const u8) !void {
            return error.TestOutputFailure;
        }
    }.write;
    env.output.?.write = fail;
    try std.testing.expectError(error.TestOutputFailure, print(&context, &args));
}
