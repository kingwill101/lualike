//! Stable scalar session ABI for source and bytecode execution.
//! No runtime imports: the bindings generator sees only this public surface.

extern fn rt_session_create() ?*anyopaque;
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
