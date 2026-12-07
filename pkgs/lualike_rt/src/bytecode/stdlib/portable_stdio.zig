//! Capability-only standard stream provider for freestanding targets.

pub fn readStdin(_: []u8) !usize {
    return error.MissingHost;
}
