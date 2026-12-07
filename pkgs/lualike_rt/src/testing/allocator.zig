//! Test-only controls over the allocator actually used by a native environment.
//! The caller must explicitly construct this harness; production sessions do
//! not install or expose these controls.
//!
//! The harness targets the same tracked heap used by the environment. Testing a
//! different allocator would miss ownership bugs in collection, frame
//! creation, table growth, and host-callback cleanup.
const std = @import("std");
const Heap = @import("../bytecode/heap.zig").Heap;

/// Install the test-only controls over an already initialized native heap.
/// This is an explicit harness value, not VM/global registration.
pub fn install(heap: *Heap) Harness {
    if (comptime !@import("builtin").is_test)
        @compileError("native allocation controls are only available in Zig tests");
    return .{ .heap = heap };
}

/// Bind the harness to the same tracked heap returned by Environment.heap().
pub fn installEnvironment(environment: anytype) Harness {
    _ = environment.heap();
    return install(&environment.tracked);
}

/// Explicit partial Lua-facing T module for dedicated test environments only.
/// Do not enable this in full-suite pins that require upstream table layout.
pub fn installLua(comptime Core: type, environment: *Core.Environment) !void {
    if (comptime !@import("builtin").is_test)
        @compileError("T is not a production module");
    const Functions = struct {
        fn alloccount(ctx: *Core.NativeContext, args: []const Core.Constant) anyerror![]const Core.Constant {
            const count: ?usize = if (args.len == 0 or args[0] == .nil) null else blk: {
                if (args[0] != .integer or args[0].integer < 0 or
                    @as(u64, @intCast(args[0].integer)) > std.math.maxInt(usize))
                {
                    try ctx.environment.setError(.{ .string = "nonnegative allocation count expected" });
                    return error.LuaError;
                }
                break :blk @intCast(args[0].integer);
            };
            installEnvironment(ctx.environment).alloccount(count);
            return &.{};
        }
        fn querytab(ctx: *Core.NativeContext, _: []const Core.Constant) anyerror![]const Core.Constant {
            try ctx.environment.setError(.{ .string = "T.querytab requires upstream array/hash layout; native representation is incompatible" });
            return error.LuaError;
        }
    };
    const module = try environment.newTable();
    try module.set(.{ .string = "alloccount" }, .{ .native = Functions.alloccount });
    try module.set(.{ .string = "querytab" }, .{ .native = Functions.querytab });
    try environment.set("T", .{ .table = module });
}

pub const Harness = struct {
    heap: *Heap,

    /// Match ltests' alloccount: permit `count` size-changing allocation,
    /// resize, or remap operations, then fail subsequent changes. Passing null
    /// disables the limit. Freeing and same-size resize/remap do not count.
    pub fn alloccount(self: Harness, count: ?usize) void {
        self.heap.allocation_count_limit = count;
    }

    /// T.querytab depends on Lua's private array/hash table representation,
    /// which this HashMap-backed runtime does not have.
    pub fn querytab(_: Harness, _: anytype) error{IncompatibleTableRepresentation}!void {
        return error.IncompatibleTableRepresentation;
    }
};

test "scoped T harness limits the environment's actual heap allocator" {
    var heap: Heap = .{ .backing = std.testing.allocator };
    const t = install(&heap);
    t.alloccount(1);
    const first = try heap.allocator().alloc(u8, 12);
    try std.testing.expectError(error.OutOfMemory, heap.allocator().alloc(u8, 12));
    heap.allocator().free(first);

    t.alloccount(null);
    const second = try heap.allocator().alloc(u8, 12);
    heap.allocator().free(second);
}

test "layout-dependent table query fails explicitly" {
    var heap: Heap = .{ .backing = std.testing.allocator };
    const t = install(&heap);
    try std.testing.expectError(error.IncompatibleTableRepresentation, t.querytab(.{}));
}

test "Lua T harness controls real environment allocation and can reset the limit" {
    const Core = @import("../bytecode/vm.zig");
    var env: Core.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    try Core.openLibraries(&env);
    try installLua(Core, &env);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const proto = try @import("../bytecode/compiler.zig").compile(arena.allocator(), "pcall(error,1); T.alloccount(0); local ok=pcall(table.create,1); T.alloccount(); return not ok");
    try Core.ownLiterals(&env, proto.*);
    const value = (try Core.executeWithEnvironment(std.testing.allocator, proto.*, &env)).?;
    try std.testing.expect(value.boolean);
    try std.testing.expect(env.tracked.allocation_count_limit == null);
    _ = try env.newTable();
}
