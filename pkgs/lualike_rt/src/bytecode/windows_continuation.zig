//! Park the Windows VM stack on a worker thread across host requests.
//! Only one side runs at a time. The driver executes each embedder callback
//! on the thread that entered the public ABI, including after isolate migration.
const std = @import("std");
const win = std.os.windows;
const Self = @This();

extern "kernel32" fn CreateEventW(?*anyopaque, win.BOOL, win.BOOL, ?[*:0]const u16) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn SetEvent(win.HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn WaitForSingleObject(win.HANDLE, u32) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(win.HANDLE) callconv(.winapi) win.BOOL;

extern "kernel32" fn CreateThread(?*anyopaque, usize, *const fn (?*anyopaque) callconv(.winapi) u32, ?*anyopaque, u32, ?*u32) callconv(.winapi) ?win.HANDLE;

const State = enum(u8) { fresh, running, waiting, finished, discarded };
const Job = struct {
    resume_event: win.HANDLE,
    yield_event: win.HANDLE,
    state: std.atomic.Value(State) = .init(.fresh),
    function: *const fn (*anyopaque) void,
    arg: *anyopaque,

    fn run(raw: ?*anyopaque) callconv(.winapi) u32 {
        const self: *Job = @ptrCast(@alignCast(raw.?));
        wait(self.resume_event);
        if (self.state.load(.acquire) == .discarded) return 0;
        self.function(self.arg);
        self.state.store(.finished, .release);
        signal(self.yield_event);
        return 0;
    }
};

job: *Job,
thread: win.HANDLE,

fn signal(event: win.HANDLE) void {
    if (SetEvent(event) == .FALSE) unreachable;
}

fn wait(event: win.HANDLE) void {
    if (WaitForSingleObject(event, 0xffffffff) != 0) unreachable;
}

pub fn init(arg: *anyopaque, function: *const fn (*anyopaque) void) !Self {
    const job = try std.heap.page_allocator.create(Job);
    errdefer std.heap.page_allocator.destroy(job);
    const resume_event = CreateEventW(null, .FALSE, .FALSE, null) orelse return error.SystemResources;
    errdefer _ = CloseHandle(resume_event);
    const yield_event = CreateEventW(null, .FALSE, .FALSE, null) orelse return error.SystemResources;
    errdefer _ = CloseHandle(yield_event);
    job.* = .{ .resume_event = resume_event, .yield_event = yield_event, .function = function, .arg = arg };
    const stack_size_param_is_a_reservation = 0x00010000;
    const thread = CreateThread(null, 8 * 1024 * 1024, Job.run, job, stack_size_param_is_a_reservation, null) orelse return error.SystemResources;
    return .{ .job = job, .thread = thread };
}

pub fn resumeRun(self: *Self) bool {
    const previous = self.job.state.swap(.running, .acq_rel);
    std.debug.assert(previous == .fresh or previous == .waiting);
    signal(self.job.resume_event);
    wait(self.job.yield_event);
    return self.job.state.load(.acquire) == .finished;
}

pub fn suspendRun(self: *Self) void {
    self.job.state.store(.waiting, .release);
    signal(self.job.yield_event);
    wait(self.job.resume_event);
    std.debug.assert(self.job.state.load(.acquire) == .running);
}

pub fn deinit(self: *Self) void {
    switch (self.job.state.load(.acquire)) {
        .fresh => {
            self.job.state.store(.discarded, .release);
            signal(self.job.resume_event);
        },
        .finished => {},
        else => unreachable,
    }
    wait(self.thread);
    _ = CloseHandle(self.thread);
    _ = CloseHandle(self.job.resume_event);
    _ = CloseHandle(self.job.yield_event);
    std.heap.page_allocator.destroy(self.job);
}

test "unstarted Windows continuation joins without running the job" {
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
