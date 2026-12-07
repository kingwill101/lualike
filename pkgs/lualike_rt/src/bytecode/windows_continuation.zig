//! A Windows fiber owns the VM stack between host requests. The driving
//! thread switches back to the embedder before awaiting a reply.
const std = @import("std");
const win = std.os.windows;
const Self = @This();

extern "kernel32" fn IsThreadAFiber() callconv(.winapi) win.BOOL;
extern "kernel32" fn ConvertThreadToFiberEx(?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn ConvertFiberToThread() callconv(.winapi) win.BOOL;
extern "kernel32" fn CreateFiberEx(usize, usize, u32, *const fn (?*anyopaque) callconv(.winapi) void, ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn SwitchToFiber(*anyopaque) callconv(.winapi) void;
extern "kernel32" fn DeleteFiber(*anyopaque) callconv(.winapi) void;

const float_switch = 1;

pub const Driver = struct {
    converted: bool,

    pub fn enter() !Driver {
        if (IsThreadAFiber() != .FALSE) return .{ .converted = false };
        _ = ConvertThreadToFiberEx(null, float_switch) orelse return error.SystemResources;
        return .{ .converted = true };
    }

    pub fn leave(self: Driver) void {
        if (self.converted and ConvertFiberToThread() == .FALSE) unreachable;
    }
};

const State = enum { fresh, running, waiting, finished };
const Job = struct {
    caller: *anyopaque = undefined,
    state: State = .fresh,
    function: *const fn (*anyopaque) void,
    arg: *anyopaque,

    fn run(raw: ?*anyopaque) callconv(.winapi) void {
        const self: *Job = @ptrCast(@alignCast(raw.?));
        self.function(self.arg);
        self.state = .finished;
        SwitchToFiber(self.caller);
        unreachable;
    }
};

job: *Job,
fiber: *anyopaque,

pub fn init(arg: *anyopaque, function: *const fn (*anyopaque) void) !Self {
    const job = try std.heap.page_allocator.create(Job);
    errdefer std.heap.page_allocator.destroy(job);
    job.* = .{ .function = function, .arg = arg };
    const fiber = CreateFiberEx(0, 8 * 1024 * 1024, float_switch, Job.run, job) orelse return error.SystemResources;
    return .{ .job = job, .fiber = fiber };
}

pub fn resumeRun(self: *Self) bool {
    std.debug.assert(self.job.state == .fresh or self.job.state == .waiting);
    // GetCurrentFiber is a Windows SDK macro that reads this TEB field.
    self.job.caller = win.teb().NtTib.DUMMYUNIONNAME.FiberData;
    self.job.state = .running;
    SwitchToFiber(self.fiber);
    return self.job.state == .finished;
}

pub fn suspendRun(self: *Self) void {
    std.debug.assert(self.job.state == .running);
    self.job.state = .waiting;
    SwitchToFiber(self.job.caller);
}

pub fn deinit(self: *Self) void {
    std.debug.assert(self.job.state == .fresh or self.job.state == .finished);
    DeleteFiber(self.fiber);
    std.heap.page_allocator.destroy(self.job);
}

test "Windows drivers preserve an embedder fiber and restore a converted thread" {
    const already_fiber = IsThreadAFiber();
    const outer = try Driver.enter();
    const caller = win.teb().NtTib.DUMMYUNIONNAME.FiberData;
    const nested = try Driver.enter();
    nested.leave();
    try std.testing.expectEqual(caller, win.teb().NtTib.DUMMYUNIONNAME.FiberData);
    outer.leave();
    try std.testing.expectEqual(already_fiber, IsThreadAFiber());
}

test "an unstarted Windows fiber can be disposed without executing" {
    var ran = false;
    var continuation = try init(&ran, struct {
        fn run(raw: *anyopaque) void {
            const flag: *bool = @ptrCast(raw);
            flag.* = true;
        }
    }.run);
    continuation.deinit();
    try std.testing.expect(!ran);
}

test "a suspended Windows VM resumes on the next caller's thread" {
    const Test = struct {
        continuation: Self = undefined,
        before: u32 = 0,
        after: u32 = 0,
        driver: u32 = 0,

        extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
        extern "kernel32" fn CreateThread(?*anyopaque, usize, *const fn (?*anyopaque) callconv(.winapi) u32, ?*anyopaque, u32, ?*u32) callconv(.winapi) ?win.HANDLE;
        extern "kernel32" fn WaitForSingleObject(win.HANDLE, u32) callconv(.winapi) u32;
        extern "kernel32" fn CloseHandle(win.HANDLE) callconv(.winapi) win.BOOL;

        fn run(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.before = GetCurrentThreadId();
            self.continuation.suspendRun();
            self.after = GetCurrentThreadId();
        }

        fn drive(raw: ?*anyopaque) callconv(.winapi) u32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const driver = Driver.enter() catch return 1;
            defer driver.leave();
            self.driver = GetCurrentThreadId();
            if (!self.continuation.resumeRun()) return 1;
            return 0;
        }
    };
    var job: Test = .{};
    job.continuation = try init(&job, Test.run);
    defer job.continuation.deinit();
    {
        const driver = try Driver.enter();
        defer driver.leave();
        try std.testing.expect(!job.continuation.resumeRun());
        try std.testing.expectEqual(Test.GetCurrentThreadId(), job.before);
    }
    const thread = Test.CreateThread(null, 0, Test.drive, &job, 0, null) orelse return error.SystemResources;
    defer _ = Test.CloseHandle(thread);
    try std.testing.expectEqual(@as(u32, 0), Test.WaitForSingleObject(thread, 0xffffffff));
    try std.testing.expect(job.before != job.after);
    try std.testing.expectEqual(job.driver, job.after);
}
