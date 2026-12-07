//! An execution stack for suspending a host operation.
//!
//! The driver always runs embedder callbacks on its original stack. A
//! suspended VM owns its frames, native callback locals, and cleanup scopes
//! until the next resume. Unix targets use a Zig fiber when available;
//! Windows uses the companion fiber implementation.
//!
//! A continuation is not a general-purpose thread. It is a bounded execution
//! context for one VM job and must be resumed or destroyed by the same session
//! that created it. The allocated stack is owned by the continuation and is
//! released by `deinit`.
//!
//! The driver
//! always runs embedder callbacks on its original stack. A suspended VM owns
//! its frames, native callback locals and cleanup scopes until the next resume.
const std = @import("std");
const builtin = @import("builtin");
const fiber = std.Io.fiber;
const windows = builtin.os.tag == .windows;
pub const Driver = if (windows) @import("windows_continuation.zig").Driver else struct {
    pub fn enter() error{}!@This() {
        return .{};
    }
    pub fn leave(_: @This()) void {}
};
pub const supported = windows or (fiber.supported and builtin.os.tag != .windows);
pub const Continuation = if (windows) @import("windows_continuation.zig") else if (supported) struct {
    const Self = @This();
    const State = enum { fresh, running, waiting, finished };
    // Match the native interpreter's bounded recursion and nested C calls.
    const stack_size = 8 * 1024 * 1024;
    stack: []u8,
    caller: fiber.Context = undefined,
    vm: fiber.Context = undefined,
    state: State = .fresh,
    job: *const fn (*anyopaque) void,
    arg: *anyopaque,
    threadlocal var starting: ?*Self = null;

    /// Allocates the alternate stack and prepares a continuation for `job`.
    ///
    /// `arg` is borrowed by the continuation and must remain valid until
    /// `resumeRun` reports completion or `deinit` is called.
    pub fn init(arg: *anyopaque, job: *const fn (*anyopaque) void) !Self {
        const guard_size = std.heap.pageSize();
        const stack = try std.heap.page_allocator.alloc(u8, stack_size + guard_size);
        errdefer std.heap.page_allocator.free(stack);
        if (builtin.link_libc and std.c.mprotect(@ptrCast(@alignCast(stack.ptr)), guard_size, .{}) != 0) return error.StackProtectionFailed;
        const top = std.mem.alignBackward(usize, @intFromPtr(stack.ptr) + stack.len, 16);
        const pc = @intFromPtr(&entry);
        return .{ .stack = stack, .job = job, .arg = arg, .vm = switch (builtin.cpu.arch) {
            .x86_64 => .{ .rsp = top - 8, .rbp = 0, .rip = pc },
            .aarch64, .riscv64 => .{ .sp = top, .fp = 0, .pc = pc },
            else => unreachable,
        } };
    }

    fn entry() callconv(.c) noreturn {
        const self = starting.?;
        self.job(self.arg);
        self.state = .finished;
        _ = fiber.contextSwitch(&.{ .old = &self.vm, .new = &self.caller });
        unreachable;
    }

    /// Resumes the job and returns true after it has completed.
    pub fn resumeRun(self: *Self) bool {
        std.debug.assert(self.state == .fresh or self.state == .waiting);
        const previous = starting;
        starting = self;
        defer starting = previous;
        self.state = .running;
        _ = fiber.contextSwitch(&.{ .old = &self.caller, .new = &self.vm });
        return self.state == .finished;
    }

    /// Returns control to the embedder while preserving the VM stack.
    pub fn suspendRun(self: *Self) void {
        std.debug.assert(self.state == .running);
        self.state = .waiting;
        _ = fiber.contextSwitch(&.{ .old = &self.vm, .new = &self.caller });
    }

    /// Releases the alternate stack and clears continuation state.
    pub fn deinit(self: *Self) void {
        std.debug.assert(self.state == .finished or self.state == .fresh);
        // The guard page cannot be overwritten by Allocator.free in safety builds.
        std.heap.page_allocator.rawFree(self.stack, .of(u8), @returnAddress());
    }
} else struct {
    pub fn init(_: *anyopaque, _: *const fn (*anyopaque) void) error{UnsupportedHostContinuation}!@This() {
        return error.UnsupportedHostContinuation;
    }
    pub fn resumeRun(_: *@This()) bool {
        unreachable;
    }
    pub fn suspendRun(_: *@This()) void {
        unreachable;
    }
    pub fn deinit(_: *@This()) void {}
};

test "host replies resume nested scopes once and unwind their defers" {
    if (!supported) return error.SkipZigTest;
    const Job = struct {
        continuation: Continuation = undefined,
        value: usize = 1,
        fn nested(self: *@This()) void {
            const before = self.value;
            defer self.value += before;
            self.continuation.suspendRun();
            self.value *= 2;
            self.continuation.suspendRun();
        }
        fn run(arg: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(arg));
            self.nested();
        }
    };
    var job: Job = .{};
    job.continuation = try .init(&job, Job.run);
    defer job.continuation.deinit();
    try std.testing.expect(!job.continuation.resumeRun());
    job.value = 7;
    try std.testing.expect(!job.continuation.resumeRun());
    try std.testing.expectEqual(14, job.value);
    try std.testing.expect(job.continuation.resumeRun());
    try std.testing.expectEqual(15, job.value);
}
