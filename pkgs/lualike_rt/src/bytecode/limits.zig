//! Total slots per frame or standalone argument/result buffer. This is a
//! storage bound, not a promised result arity independent of its register base.
pub const max_values: usize = 16 * 1024;
