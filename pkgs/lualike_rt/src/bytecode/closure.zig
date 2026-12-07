//! Closures, captured locals, and upvalue lifetime management.
//!
//! A closure owns a reference to a prototype and the cells representing its
//! captured lexical bindings. Open cells point into an active frame; closing a
//! cell copies the value into heap-owned storage before the frame is reused.
//! The environment is responsible for retaining values that remain reachable
//! through a closure.
//!
//! The `retain` helper is deliberately separate from execution so allocation
//! failures during capture can be tested without partially publishing a
//! closure.
const std = @import("std");
const vm = @import("vm.zig");
const Frame = @import("frame.zig").Frame(vm.Constant, Closure, Upvalue);
const wire = @import("../testing/tripwire.zig").module(enum { retain_string }, error{OutOfMemory});

fn retain(env: *vm.Environment, value: vm.Constant) !vm.Constant {
    if (value == .string) try wire.check(.retain_string);
    return env.ownCapture(value);
}

pub const Closure = struct {
    prototype: *const vm.Prototype,
    upvalues: []*Upvalue,
};

pub const Upvalue = struct {
    frame: ?*Frame = null,
    index: usize = 0,
    closed: vm.Constant = .nil,

    pub fn get(self: *Upvalue) !vm.Constant {
        return if (self.frame) |frame| try @import("registers.zig").read(frame.registers.items, self.index) else self.closed;
    }

    pub fn set(self: *Upvalue, env: *vm.Environment, value: vm.Constant) !void {
        if (self.frame) |frame| {
            frame.registers.items[self.index] = value;
        } else {
            const owned = try retain(env, value);
            env.freeCapture(self.closed);
            self.closed = owned;
        }
    }

    pub fn close(self: *Upvalue, env: *vm.Environment) !void {
        const frame = self.frame orelse return;
        // Always detach on allocation failure: error unwinding must not leave
        // a closure pointing at a frame that is about to be reused or freed.
        self.frame = null;
        self.closed = try retain(env, frame.registers.items[self.index] orelse .nil);
    }
};

test "upvalues share an open register and retain its string after frame reuse" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var frame: Frame = .{ .function = undefined };
    defer frame.deinit(std.testing.allocator);
    try frame.registers.append(std.testing.allocator, null);
    var cell: Upvalue = .{ .frame = &frame };
    try std.testing.expectError(error.UninitializedRegister, cell.get());
    var bytes = "first".*;
    try cell.set(&env, .{ .string = &bytes });
    try std.testing.expectEqualStrings("first", frame.registers.items[0].?.string);
    try cell.close(&env);
    bytes[0] = 'X';
    frame.registers.items[0] = .nil;
    try cell.close(&env);
    try std.testing.expectEqualStrings("first", (try cell.get()).string);
    defer wire.reset();
    wire.errorAlways(.retain_string, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, cell.set(&env, .{ .string = "second" }));
    try wire.end(.reset);
    try std.testing.expectEqualStrings("first", (try cell.get()).string);
    try cell.set(&env, .{ .integer = 7 });
    try std.testing.expectEqual(7, (try cell.get()).integer);
}

test "upvalue close detaches from a reusable frame even on allocation failure" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    var frame: Frame = .{ .function = undefined };
    defer frame.deinit(std.testing.allocator);
    try frame.registers.append(std.testing.allocator, .{ .string = "captured" });
    var cell: Upvalue = .{ .frame = &frame };
    defer wire.reset();
    wire.errorAlways(.retain_string, error.OutOfMemory);
    try std.testing.expectError(error.OutOfMemory, cell.close(&env));
    try wire.end(.reset);
    try std.testing.expect(cell.frame == null);
    try std.testing.expect((try cell.get()) == .nil);
}
