//! Total slots per frame or standalone argument/result buffer. This is a
//! storage bound, not a promised result arity independent of its register base.
//!
//! These limits are correctness and reliability boundaries, not optimization
//! hints. They prevent malformed chunks, runaway loops, excessive call depth,
//! and unbounded temporary allocations from exhausting the host process.
//! Callers should report the specific limit error rather than falling back to
//! another execution engine.
pub const max_values: usize = 16 * 1024;

/// Maximum number of entries in a chunk section.
pub const max_items: usize = 1_000_000;

pub const max_instructions: usize = 10_000_000;

/// Charge bytecode and native work against the same top-level execution.
pub fn chargeInstructions(used: *usize, count: usize) error{InstructionLimitExceeded}!void {
    if (count > max_instructions -| used.*) return error.InstructionLimitExceeded;
    used.* += count;
}

test "instruction charges accept the exact boundary and preserve the count on failure" {
    const std = @import("std");
    var used: usize = max_instructions - 1;
    try std.testing.expectError(error.InstructionLimitExceeded, chargeInstructions(&used, std.math.maxInt(usize)));
    try std.testing.expectEqual(max_instructions - 1, used);
    try chargeInstructions(&used, 1);
    try chargeInstructions(&used, 0);
    try std.testing.expectError(error.InstructionLimitExceeded, chargeInstructions(&used, 1));
    try std.testing.expectEqual(max_instructions, used);
}
