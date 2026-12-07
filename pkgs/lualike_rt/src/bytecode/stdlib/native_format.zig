//! Native-only printf formatting for the bytecode string library.
//!
//! The portable string implementation uses `std.fmt`; this module is imported
//! only by native targets that retain the existing libc formatting behavior.
extern "c" fn snprintf(buffer: [*]u8, size: usize, format: [*:0]const u8, ...) c_int;

pub fn float(buffer: []u8, format: [*:0]const u8, value: f64) ![]const u8 {
    const count = snprintf(buffer.ptr, buffer.len, format, value);
    if (count < 0 or count >= buffer.len) return error.ExecutionMemoryLimit;
    return buffer[0..@intCast(count)];
}

pub fn signed(buffer: []u8, format: [*:0]const u8, value: i64) ![]const u8 {
    const count = snprintf(buffer.ptr, buffer.len, format, @as(c_longlong, @intCast(value)));
    if (count < 0 or count >= buffer.len) return error.ExecutionMemoryLimit;
    return buffer[0..@intCast(count)];
}

pub fn unsigned(buffer: []u8, format: [*:0]const u8, value: u64) ![]const u8 {
    const count = snprintf(buffer.ptr, buffer.len, format, @as(c_ulonglong, @bitCast(value)));
    if (count < 0 or count >= buffer.len) return error.ExecutionMemoryLimit;
    return buffer[0..@intCast(count)];
}
