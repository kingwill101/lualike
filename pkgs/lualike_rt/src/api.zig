//! Stable scalar session ABI for source and bytecode execution.
//! No runtime imports: the bindings generator sees only this public surface.

extern fn rt_session_create() ?*anyopaque;
extern fn rt_session_try_destroy(session: ?*anyopaque) i32;
extern fn rt_session_destroy(session: ?*anyopaque) void;
extern fn rt_session_execute(session: *anyopaque, source: [*]const u8, length: usize) i32;
extern fn rt_session_execute_bytecode(session: *anyopaque, bytes: [*]const u8, length: usize) i32;
extern fn rt_session_result_type(session: *anyopaque) u32;
extern fn rt_session_number(session: *anyopaque) f64;
extern fn rt_session_integer(session: *anyopaque) i64;
extern fn rt_session_boolean(session: *anyopaque) bool;
extern fn rt_session_string(session: *anyopaque) ?[*]const u8;
extern fn rt_session_string_length(session: *anyopaque) usize;
extern fn rt_session_error(session: *anyopaque) [*:0]const u8;

/// Creates a session. Returns null on allocation failure.
export fn lualike_session_create() ?*anyopaque {
    return rt_session_create();
}

/// Destroys a session. All pointers borrowed from it become invalid.
export fn lualike_session_destroy(session: ?*anyopaque) void {
    rt_session_destroy(session);
}

/// On failure the session stays live and destruction can be retried.
export fn lualike_session_try_destroy(session: ?*anyopaque) i32 {
    return rt_session_try_destroy(session);
}

/// Executes source, retaining its first scalar return value.
/// Status: 0=success, 1=execution/load failure, 2=unsupported result type.
export fn lualike_session_execute(session: *anyopaque, source: [*]const u8, length: usize) i32 {
    return rt_session_execute(session, source, length);
}

/// Executes a Lua 5.5 binary chunk without source/tree-walker fallback.
export fn lualike_session_execute_bytecode(session: *anyopaque, bytes: [*]const u8, length: usize) i32 {
    return rt_session_execute_bytecode(session, bytes, length);
}

/// Result tag: nil=0, boolean=1, number=2, byte string=3, bytecode integer=4.
export fn lualike_session_result_type(session: *anyopaque) u32 {
    return rt_session_result_type(session);
}

export fn lualike_session_number(session: *anyopaque) f64 {
    return rt_session_number(session);
}

/// Exact signed 64-bit bytecode result; source execution still returns numbers.
export fn lualike_session_integer(session: *anyopaque) i64 {
    return rt_session_integer(session);
}

export fn lualike_session_boolean(session: *anyopaque) bool {
    return rt_session_boolean(session);
}

/// Borrowed bytes, valid until the next execution or session destruction.
export fn lualike_session_string(session: *anyopaque) [*]const u8 {
    return rt_session_string(session) orelse "";
}

export fn lualike_session_string_length(session: *anyopaque) usize {
    return rt_session_string_length(session);
}

/// Borrowed, nul-terminated error text.
export fn lualike_session_error(session: *anyopaque) [*:0]const u8 {
    return rt_session_error(session);
}

extern fn rt_session_set_virtual_file(session: *anyopaque, callback: ?*const anyopaque) void;

/// Install a synchronous file lookup. A null callback restores disk-only lookup.
export fn lualike_session_set_virtual_file(session: *anyopaque, callback: ?*const anyopaque) void {
    rt_session_set_virtual_file(session, callback);
}

extern fn rt_session_execute_retained(session: *anyopaque, bytes: [*]const u8, length: usize) i32;
export fn lualike_session_execute_retained(session: *anyopaque, bytes: [*]const u8, length: usize) i32 {
    return rt_session_execute_retained(session, bytes, length);
}

extern fn rt_session_release_handle(session: *anyopaque, id: i64) void;
export fn lualike_session_release_handle(session: *anyopaque, id: i64) void {
    return rt_session_release_handle(session, id);
}

extern fn rt_session_get_global(session: *anyopaque, key: [*]const u8, length: usize) i32;
export fn lualike_session_get_global(session: *anyopaque, key: [*]const u8, length: usize) i32 {
    return rt_session_get_global(session, key, length);
}

extern fn rt_session_set_global(session: *anyopaque, key: [*]const u8, length: usize, tag: u32, integer: i64, number: f64, bytes: [*]const u8, size: usize) i32;
export fn lualike_session_set_global(session: *anyopaque, key: [*]const u8, length: usize, tag: u32, integer: i64, number: f64, bytes: [*]const u8, size: usize) i32 {
    return rt_session_set_global(session, key, length, tag, integer, number, bytes, size);
}

extern fn rt_session_bind_function(session: *anyopaque, key: [*]const u8, length: usize, id: i64, callback: *const anyopaque) i32;
export fn lualike_session_bind_function(session: *anyopaque, key: [*]const u8, length: usize, id: i64, callback: *const anyopaque) i32 {
    return rt_session_bind_function(session, key, length, id, callback);
}

extern fn rt_session_callback_arg(session: *anyopaque, index: usize) i32;
export fn lualike_session_callback_arg(session: *anyopaque, index: usize) i32 {
    return rt_session_callback_arg(session, index);
}

extern fn rt_session_callback_result(session: *anyopaque, tag: u32, integer: i64, number: f64, bytes: [*]const u8, size: usize) i32;
export fn lualike_session_callback_result(session: *anyopaque, tag: u32, integer: i64, number: f64, bytes: [*]const u8, size: usize) i32 {
    return rt_session_callback_result(session, tag, integer, number, bytes, size);
}

extern fn rt_session_begin_call(session: *anyopaque) void;
export fn lualike_session_begin_call(session: *anyopaque) void {
    return rt_session_begin_call(session);
}

extern fn rt_session_add_argument(session: *anyopaque, tag: u32, integer: i64, number: f64, bytes: [*]const u8, size: usize) i32;
export fn lualike_session_add_argument(session: *anyopaque, tag: u32, integer: i64, number: f64, bytes: [*]const u8, size: usize) i32 {
    return rt_session_add_argument(session, tag, integer, number, bytes, size);
}

extern fn rt_session_call(session: *anyopaque, key: [*]const u8, length: usize) i32;
export fn lualike_session_call(session: *anyopaque, key: [*]const u8, length: usize) i32 {
    return rt_session_call(session, key, length);
}

extern fn rt_session_set_case_map(session: *anyopaque, callback: ?*const anyopaque) void;
export fn lualike_session_set_case_map(session: *anyopaque, callback: ?*const anyopaque) void {
    rt_session_set_case_map(session, callback);
}

extern fn rt_session_start(session: *anyopaque, bytes: [*]const u8, size: usize, is_call: bool) i32;
export fn lualike_session_start(session: *anyopaque, bytes: [*]const u8, size: usize, is_call: bool) i32 {
    return rt_session_start(session, bytes, size, is_call);
}

extern fn rt_session_request_id(session: *anyopaque) i64;
export fn lualike_session_request_id(session: *anyopaque) i64 {
    return rt_session_request_id(session);
}

extern fn rt_session_resume(session: *anyopaque, id: i64, failed: bool) i32;
export fn lualike_session_resume(session: *anyopaque, id: i64, failed: bool) i32 {
    return rt_session_resume(session, id, failed);
}

extern fn rt_session_reply(session: *anyopaque, id: i64, kind: u32, bytes: [*]const u8, length: usize) i32;
export fn lualike_session_reply(session: *anyopaque, id: i64, kind: u32, bytes: [*]const u8, length: usize) i32 {
    return rt_session_reply(session, id, kind, bytes, length);
}

extern fn rt_session_services(session: *anyopaque, mask: u32, callback: *const anyopaque) void;
export fn lualike_session_services(session: *anyopaque, mask: u32, callback: *const anyopaque) void {
    rt_session_services(session, mask, callback);
}

extern fn rt_session_take_retired_file(session: *anyopaque) i64;
export fn lualike_session_take_retired_file(session: *anyopaque) i64 {
    return rt_session_take_retired_file(session);
}
