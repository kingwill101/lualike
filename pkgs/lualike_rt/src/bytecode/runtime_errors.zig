//! Lua-facing descriptions for errors raised by bytecode execution.
const std = @import("std");

pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.CallChainLimit => "'__call' chain too long",
        error.CallTypeError => "attempt to call a non-function value",
        error.ArithmeticTypeError => "attempt to perform arithmetic on a non-number value",
        error.IntegerDivisionByZero => "attempt to divide by zero",
        error.IntegerModuloByZero => "attempt to perform 'n%0'",
        error.NotInteger => "number has no integer representation",
        error.TableTypeError => "attempt to index a non-table value",
        error.IndexChainLimit => "'__index' chain too long; possible loop",
        error.NewIndexChainLimit => "'__newindex' chain too long; possible loop",
        error.LengthTypeError => "attempt to get length of an unsupported value",
        error.NilTableKey => "table index is nil",
        error.NaNTableKey => "table index is NaN",
        error.ForStepZero => "'for' step is zero",
        error.CallDepthExceeded => "stack overflow",
        error.NativeCallDepthExceeded => "C stack overflow",
        error.InvalidToStringResult => "'__tostring' must return a string",
        error.InvalidNextKey => "invalid key to 'next'",
        else => @errorName(err),
    };
}

test "Lua diagnostics distinguish call limits and preserve unknown errors" {
    try std.testing.expectEqualStrings("stack overflow", message(error.CallDepthExceeded));
    try std.testing.expectEqualStrings("C stack overflow", message(error.NativeCallDepthExceeded));
    try std.testing.expectEqualStrings("'__call' chain too long", message(error.CallChainLimit));
    try std.testing.expectEqualStrings("attempt to divide by zero", message(error.IntegerDivisionByZero));
    try std.testing.expectEqualStrings("attempt to perform 'n%0'", message(error.IntegerModuloByZero));
    try std.testing.expectEqualStrings("UninitializedRegister", message(error.UninitializedRegister));
}
