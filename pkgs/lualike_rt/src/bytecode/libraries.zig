//! Target-selected standard-library registration.
//!
//! Freestanding targets use only the host-independent registration surface;
//! native targets retain the complete libc/platform library set.
const builtin = @import("builtin");

pub const open = if (builtin.os.tag == .freestanding)
    @import("portable_libraries.zig").open
else
    @import("native_libraries.zig").open;
