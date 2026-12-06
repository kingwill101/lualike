//! Representation-independent numeric operations used by both engines.
pub fn logarithm(value: f64, base: ?f64) f64 {
    const b = base orelse return @log(value);
    if (b == 2) return @log2(value);
    if (b == 10) return @log10(value);
    return @log(value) / @log(b);
}
