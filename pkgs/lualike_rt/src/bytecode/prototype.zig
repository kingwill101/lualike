//!
//! Prototypes are immutable function descriptions used by the bytecode VM.
//!
//! A prototype describes instructions, constants, nested prototypes, debug
//! metadata, and register/upvalue requirements. The reader and compiler create
//! prototypes; closures reference them while the environment retains code that
//! is currently executable.
//!
//! Prototype slices are owned by the arena or allocator that created the
//! prototype. Callers must not free individual fields independently unless the
//! corresponding `deinit` contract says so. A prototype that may still be
//! executing must remain retained until its final frame is gone.
const std = @import("std");
const vm = @import("vm.zig");
const validateTree = @import("validation.zig").validateTree;
const StringStore = @import("strings.zig").StringStore;
const wire = @import("../testing/tripwire.zig").module(enum { own_literal }, error{OutOfMemory});

/// Describes where a closure obtains one captured binding.
pub const UpvalueDescriptor = struct { in_stack: bool, index: u8, kind: u8 };

/// Source-local debug range and optional emitted register.
pub const LocalVariable = struct {
    name: []const u8,
    start_pc: usize,
    end_pc: usize,
    // Imported Lua chunks use implicit active-local order. The native compiler
    // can describe sparse register layouts directly without inventing locals.
    register: ?usize = null,
};
/// Immutable function metadata and instruction storage.
///
/// Slices are borrowed from the chunk arena until the containing prototype is
/// destroyed. The environment may copy string constants into its string store
/// through `ownLiterals`; that operation is transactional and rolls back on
/// failure.
pub const Prototype = struct {
    source_name: ?[]const u8 = null,
    code: []u32,
    constants: []vm.Constant,
    max_stack: usize,
    parameter_count: usize,
    flags: u8,
    upvalue_count: usize,
    child_count: usize,
    upvalues: []UpvalueDescriptor = &.{},
    children: []Prototype = &.{},
    local_variables: []LocalVariable = &.{},
    upvalue_names: []?[]const u8 = &.{},
    /// Absolute source line per instruction, reconstructed from the chunk's
    /// delta/absolute debug info. Empty when the chunk carried no debug info.
    lines: []i32 = &.{},
    line_defined: i32 = 0,
    last_line_defined: i32 = 0,
};

/// Validation is separate from session ownership transfer. The prototype tree
/// and its backing code must not be mutated while this prepared view is used.
/// A prototype tree that passed structural validation but is not yet owned by
/// an execution environment.
pub const PreparedPrototype = struct { root: Prototype };

/// Validates a prototype tree without transferring ownership.
pub fn prepare(allocator: std.mem.Allocator, root: Prototype) !PreparedPrototype {
    try validateTree(allocator, root, 0);
    return .{ .root = root };
}

const LiteralKey = struct {
    address: usize,
    length: usize,

    fn from(bytes: []const u8) LiteralKey {
        return .{ .address = @intFromPtr(bytes.ptr), .length = bytes.len };
    }
};

const Literals = std.AutoHashMapUnmanaged(LiteralKey, []const u8);

/// Promote the entire tree together. A failed load can retry with the original
/// slices, including when several prototypes share the same long literal.
/// Promotes every string constant in a prototype tree into session ownership.
///
/// Shared literal slices are deduplicated by address and length. The original
/// prototype is only rewritten after all required copies succeed, allowing a
/// failed load to retry safely.
pub fn ownLiterals(env: *vm.Environment, root: Prototype) !void {
    const checkpoint: StringStore.Checkpoint = if (env.string_store) |store| store.checkpoint() else .{ .count = 0, .bytes_used = 0 };
    errdefer if (env.string_store) |store| store.rollback(checkpoint);
    var literals: Literals = .empty;
    defer literals.deinit(env.allocator);
    try collectLiterals(env, root, &literals);
    publishLiterals(root, &literals);
}

fn collectLiterals(env: *vm.Environment, proto: Prototype, literals: *Literals) !void {
    for (proto.constants) |value| {
        if (value != .string) continue;
        const entry = try literals.getOrPut(env.allocator, LiteralKey.from(value.string));
        if (entry.found_existing) continue;
        try wire.check(.own_literal);
        entry.value_ptr.* = try (try env.strings()).own(value.string);
    }
    for (proto.children) |child| try collectLiterals(env, child, literals);
}

fn publishLiterals(proto: Prototype, literals: *const Literals) void {
    for (proto.constants) |*value| {
        if (value.* != .string) continue;
        // Shared constant arrays can already have been rewritten by a sibling.
        if (literals.get(LiteralKey.from(value.string))) |owned| value.string = owned;
    }
    for (proto.children) |child| publishLiterals(child, literals);
}

test "nested literal promotion rolls back storage and aliases before retry" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    const store = try env.strings();
    const existing = try store.own("existing");
    const start = store.checkpoint();
    var shared = ("abcdefghij" ** 5).*;
    var root_values = [_]vm.Constant{.{ .string = &shared }};
    var nested_values = [_]vm.Constant{ .{ .string = &shared }, .{ .string = "child" }, .{ .integer = 7 } };
    var root: Prototype = .{ .code = &.{}, .constants = &root_values, .max_stack = 1, .parameter_count = 0, .flags = 0, .upvalue_count = 0, .child_count = 0 };
    var children = [_]Prototype{root};
    children[0].constants = &nested_values;
    root.children = &children;
    root.child_count = children.len;

    defer wire.reset();
    wire.errorAfter(.own_literal, error.OutOfMemory, 1);
    try std.testing.expectError(error.OutOfMemory, ownLiterals(&env, root));
    try wire.end(.reset);
    try std.testing.expectEqual(start, store.checkpoint());
    try std.testing.expect(store.owns(existing));
    try std.testing.expect(root_values[0].string.ptr == shared[0..].ptr);
    try std.testing.expect(nested_values[0].string.ptr == shared[0..].ptr);
    try ownLiterals(&env, root);
    shared[0] = 'X';
    try std.testing.expectEqualStrings("abcdefghij" ** 5, root_values[0].string);
    try std.testing.expect(root_values[0].string.ptr == nested_values[0].string.ptr);
    try std.testing.expect(store.owns(nested_values[1].string));
    try std.testing.expectEqual(7, nested_values[2].integer);
    const finished = store.checkpoint();
    try ownLiterals(&env, root);
    try std.testing.expectEqual(finished, store.checkpoint());
}
