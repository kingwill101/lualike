//! Execute the hash-guarded upstream suite fixtures on the native VM.
const std = @import("std");
const vm = @import("vm.zig");
const TestOutput = @import("test_output.zig").TestOutput;

test "suite api.lua bytecode" {
    // Deliberately pin one checked-in suite file, not the suite runner. The
    // fixture was compiled once with the existing Dart compiler. Normal reruns
    // below use only Zig. api.lua's T==nil branch skips the private C API tests;
    // reaching that branch is not evidence of C API conformance.
    try runPinnedSuite(
        "../lualike/luascripts/test/api.lua",
        "test/fixtures/checked_in_api.luac",
        "1601abc0d700cba2240c123afd513c2bb638e378b7cf11470edbbac8291efce0",
        .{ .exact = "\n >>> testC not active: skipping API tests <<<\n\n" },
        &.{},
    );
}

test "suite math.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/math.lua",
        "test/fixtures/checked_in_math.luac",
        "24b1e2a94ab2e5f70d1fca0820e0c2746deca27d7e1a6152499b033de1b463b1",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite attrib.lua bytecode" {
    try runPinnedSuiteResult(
        "../lualike/luascripts/test/attrib.lua",
        "test/fixtures/checked_in_attrib.luac",
        "dd2eb13be29628ac0268cddfafdc6a816edcba6552ae15e8637afc6a79742e52",
        .{ .suffix = "OK\n" },
        &.{},
        .{ .integer = 27 },
        .exact,
    );
}

test "suite goto.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/goto.lua",
        "test/fixtures/checked_in_goto.luac",
        "2e5168bba512878d4874398ba43d411741db0a68400a49818ec7b52ba62dc7cf",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite bwcoercion.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/bwcoercion.lua",
        "test/fixtures/checked_in_bwcoercion.luac",
        "e74cea2bb42125daca7f5536df31bb2684b74ffcbeb3b1198e31cc257aa659f6",
        .{ .exact = "" },
        &.{},
    );
}

test "suite big.lua bytecode" {
    try runPinnedSuiteResult(
        "../lualike/luascripts/test/big.lua",
        "test/fixtures/checked_in_big.luac",
        "6396916f2f7c857cf1e1bfa70e5de58bbdbcf44984357c2c4d1578d33eee12e6",
        .{ .exact = "" },
        &.{},
        .{ .string = "a" },
        .exact,
    );
}

test "suite literals.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/literals.lua",
        "test/fixtures/checked_in_literals.luac",
        "ab77f2eb07f794cbb1d704000752fee994a10b6d865c5281f0050fdc149b5af3",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite files.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/files.lua",
        "test/fixtures/checked_in_files.luac",
        "11a9cbe993bababe8613d4c79e3eec40d5a9441201f5fe5e2c3258e110d21d14",
        .{ .suffix = "Lua 5.5\n" },
        &.{},
    );
}

test "suite calls.lua bytecode" {
    try runPinnedSuiteResult(
        "../lualike/luascripts/test/calls.lua",
        "test/fixtures/checked_in_calls.luac",
        "3f31e9beb48b5b8759a7391dd996b7fd96662a9193638f91578fbd2447a84421",
        .{ .suffix = "OK\n" },
        &.{},
        null,
        .{ .global_function = "deep" },
    );
}

test "suite gc.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/gc.lua",
        "test/fixtures/checked_in_gc.luac",
        "e1768dd5a40921af0e5d24b1d61c9fd4727c45716e28bf167246a45e38735a99",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite gengc.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/gengc.lua",
        "test/fixtures/checked_in_gengc.luac",
        "5a7a6e525752c97221fbabc4ea4374692e59b3167f6f836d10ceffef16574e03",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite tracegc.lua bytecode" {
    try runPinnedSuiteAnyResult(
        "../lualike/luascripts/test/tracegc.lua",
        "test/fixtures/checked_in_tracegc.luac",
        "b064a642e2d5d22c2101ec4fe0a5d805ba633ca5b69470d20ec48b4ee5ca360b",
        .{ .exact = "" },
        &.{},
    );
}

test "suite verybig.lua bytecode" {
    try runPinnedSuiteResult(
        "../lualike/luascripts/test/verybig.lua",
        "test/fixtures/checked_in_verybig.luac",
        "2b6d30c69cbe6974068881108eae297bdedd275b429be8ec614bf5f8ee89707e",
        .{ .exact = "testing RK\n" },
        &.{},
        .{ .integer = 10 },
        .exact,
    );
}

test "suite nextvar.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/nextvar.lua",
        "test/fixtures/checked_in_nextvar.luac",
        "a49a917beb9e5c000d60baed697cefcdcb4ca985bba27b71d587cff8776b5029",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite code.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/code.lua",
        "test/fixtures/checked_in_code.luac",
        "b63335ff980dd318f1cc4aa81bbd54952afc7ac3688c7d9042ea4c45e9993663",
        .{ .exact = "\n >>> testC not active: skipping opcode tests <<<\n\n" },
        &.{},
    );
}

test "suite coroutine.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/coroutine.lua",
        "test/fixtures/checked_in_coroutine.luac",
        "d38f7fa8570abb09154d9bf0d8cea34fee08953f0880f3e9c5a641a826c6dfc9",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite locals.lua bytecode" {
    try runPinnedSuiteResult(
        "../lualike/luascripts/test/locals.lua",
        "test/fixtures/checked_in_locals.luac",
        "18ae6afd83f3380f38481735f5dc079f31ef2cd86e76f69e55be9f7f4b19fd33",
        .{ .suffix = "OK\n" },
        tracegc_dependencies,
        .{ .integer = 5 },
        .exact,
    );
}

test "suite db.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/db.lua",
        "test/fixtures/checked_in_db.luac",
        "a4e59a005a260d14929778ef422014d11bbf8560744008afc6bc133f93446d88",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite errors.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/errors.lua",
        "test/fixtures/checked_in_errors.luac",
        "9f3f3900c26a3dca32b12e3b4b21b90c9defdb5b9568cc63c3f8f8dfc8f98369",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite cstack.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/cstack.lua",
        "test/fixtures/checked_in_cstack.luac",
        "52ad964a0cf6161c58161d9dd0fcbec81bec949fb7ebd4ea1201c5c978df899c",
        .{ .suffix = "OK\n" },
        tracegc_dependencies,
    );
}

test "suite heavy.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/heavy.lua",
        "test/fixtures/checked_in_heavy.luac",
        "fe806b885b962d67a1856d65c2d5cc0d0c2aa7c105b8321ced41498bdb1e2f8d",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite strings.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/strings.lua",
        "test/fixtures/checked_in_strings.luac",
        "29ae5d36a220f6afcb865e094806fa70c9a05effc35bb83ace0e0bf647097fa6",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite sort.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/sort.lua",
        "test/fixtures/checked_in_sort.luac",
        "5cdda9fd24d3741084489e6be4525d05a26cf37377c85918a7436e18a4d1949c",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite events.lua bytecode" {
    try runPinnedSuiteResult(
        "../lualike/luascripts/test/events.lua",
        "test/fixtures/checked_in_events.luac",
        "4b7f4996ded5196e27d181a3b9e43e04de1fe9d7ddafde82beb4c325c5237d49",
        .{ .suffix = "OK\n" },
        &.{},
        .{ .integer = 12 },
        .exact,
    );
}

test "suite closure.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/closure.lua",
        "test/fixtures/checked_in_closure.luac",
        "d03b641a7a7c4cb395762321200532f786e1554395e8499838e702b56d21880a",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite constructs.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/constructs.lua",
        "test/fixtures/checked_in_constructs.luac",
        "fd4eeece596bf53ee3a8ed015960dd34f34abcc9991a332e3c4b83a374cb5514",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite vararg.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/vararg.lua",
        "test/fixtures/checked_in_vararg.luac",
        "46405b18946c40a9c092cc63216df9a3944562ce222acfd5e63ae78f19f356be",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite pm.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/pm.lua",
        "test/fixtures/checked_in_pm.luac",
        "7e75e7f0a8a92136d96ca8584a30f4332fdd861c0edebdced6475bb727803fc3",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite utf8.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/utf8.lua",
        "test/fixtures/checked_in_utf8.luac",
        "dc9ae3bc343e8fed200e8396119951386f0c0364223dee83d6e39736368f319c",
        .{ .suffix = "ok\n" },
        &.{},
    );
}

test "suite tpack.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/tpack.lua",
        "test/fixtures/checked_in_tpack.luac",
        "43984831af8269b9f9c1be90d39880863b395e835bf094e5dc5be2025674a246",
        .{ .suffix = "OK\n" },
        &.{},
    );
}

test "suite bitwise.lua bytecode" {
    try runPinnedSuite(
        "../lualike/luascripts/test/bitwise.lua",
        "test/fixtures/checked_in_bitwise.luac",
        "ea36f2c261483e85a65dffe41b0674fb92869a6372ac744ed7fea8304e6a8a19",
        .{ .suffix = "OK\n" },
        &.{.{
            .name = "bwcoercion",
            .source_path = "../lualike/luascripts/test/bwcoercion.lua",
            .chunk_path = "test/fixtures/checked_in_bwcoercion.luac",
            .source_hash = "e74cea2bb42125daca7f5536df31bb2684b74ffcbeb3b1198e31cc257aa659f6",
        }},
    );
}

const PinnedModule = struct {
    name: []const u8,
    source_path: []const u8,
    chunk_path: []const u8,
    source_hash: []const u8,
};

const tracegc_dependencies: []const PinnedModule = &.{.{
    .name = "tracegc",
    .source_path = "../lualike/luascripts/test/tracegc.lua",
    .chunk_path = "test/fixtures/checked_in_tracegc.luac",
    .source_hash = "b064a642e2d5d22c2101ec4fe0a5d805ba633ca5b69470d20ec48b4ee5ca360b",
}};

const PinnedOutput = union(enum) { exact: []const u8, suffix: []const u8 };

fn runPinnedSuite(
    source_path: []const u8,
    chunk_path: []const u8,
    source_hash: []const u8,
    expected: PinnedOutput,
    dependencies: []const PinnedModule,
) !void {
    try runPinnedSuiteResult(source_path, chunk_path, source_hash, expected, dependencies, null, .exact);
}

fn runPinnedSuiteAnyResult(
    source_path: []const u8,
    chunk_path: []const u8,
    source_hash: []const u8,
    expected: PinnedOutput,
    dependencies: []const PinnedModule,
) !void {
    try runPinnedSuiteResult(source_path, chunk_path, source_hash, expected, dependencies, null, .any);
}

fn runPinnedSuiteResult(
    source_path: []const u8,
    chunk_path: []const u8,
    source_hash: []const u8,
    expected: PinnedOutput,
    dependencies: []const PinnedModule,
    expected_result: ?vm.Constant,
    result_check: union(enum) { exact, any, global_function: []const u8 },
) !void {
    const bytes = try readPinnedChunk(source_path, chunk_path, source_hash);
    defer std.testing.allocator.free(bytes);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var environment: vm.Environment = .{ .allocator = std.testing.allocator };
    defer environment.deinit();
    var output: TestOutput = .{};
    defer output.deinit();
    var stderr: TestOutput = .{};
    defer stderr.deinit();
    environment.stderr = .{ .context = &stderr, .write = TestOutput.write };
    environment.output = .{ .context = &output, .write = TestOutput.write };
    try vm.openLibraries(&environment);
    try environment.set("_soft", .{ .boolean = true });
    try environment.set("_port", .{ .boolean = true });
    for (dependencies) |dependency| {
        const module_bytes = try readPinnedChunk(dependency.source_path, dependency.chunk_path, dependency.source_hash);
        defer std.testing.allocator.free(module_bytes);
        var results: std.ArrayList(vm.Constant) = .empty;
        defer results.deinit(std.testing.allocator);
        var ctx: vm.NativeContext = .{
            .environment = &environment,
            .allocator = arena.allocator(),
            .output = &results,
        };
        const load = (try environment.globalTable()).get(.{ .string = "load" }).native;
        const loaded = try load(&ctx, &.{
            .{ .string = module_bytes }, .{ .string = dependency.source_path }, .{ .string = "b" },
        });
        try std.testing.expect(loaded.len == 1 and loaded[0] == .function);
        try (try environment.preloadModules()).set(.{ .string = dependency.name }, loaded[0]);
    }
    const prototype = try vm.parse(arena.allocator(), bytes);
    try vm.ownLiterals(&environment, prototype);
    errdefer if (stderr.bytes.items.len > 0) std.debug.print("Suite stderr:\n{s}\n", .{stderr.bytes.items});
    const result = vm.executeWithEnvironment(arena.allocator(), prototype, &environment) catch |err| {
        std.debug.print("Suite output before failure:\n{s}\n", .{output.bytes.items});
        if (environment.last_error) |value| {
            var buffer: [64]u8 = undefined;
            std.debug.print("Lua error: {s}\n", .{try vm.valueText(&buffer, value)});
        }
        return err;
    };
    switch (result_check) {
        .exact => try std.testing.expectEqualDeep(expected_result, result),
        .any => {},
        .global_function => |name| {
            const global = (try environment.globalTable()).get(.{ .string = name });
            try std.testing.expect(global == .function and result != null and result.? == .function);
            try std.testing.expect(global.function == result.?.function);
        },
    }
    switch (expected) {
        .exact => |text| try std.testing.expectEqualStrings(text, output.bytes.items),
        .suffix => |text| try std.testing.expect(std.mem.endsWith(u8, output.bytes.items, text)),
    }
}

fn readPinnedChunk(source_path: []const u8, chunk_path: []const u8, source_hash: []const u8) ![]u8 {
    const source = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        source_path,
        std.testing.allocator,
        .limited(vm.max_chunk_bytes),
    );
    defer std.testing.allocator.free(source);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
    const actual = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings(source_hash, &actual);
    return std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        chunk_path,
        std.testing.allocator,
        .limited(vm.max_chunk_bytes),
    );
}
