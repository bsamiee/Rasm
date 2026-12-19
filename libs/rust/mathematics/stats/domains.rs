use core::range::RangeInclusive;

// --- [MODELS] --------------------------------------------------------------------------

#[nutype::nutype(
    validate(predicate = |bounds| {
        let span = bounds.last - bounds.start;
        span.is_finite() && span > 0.0_f64
    }),
    derive(Debug, Clone, Copy, PartialEq, Deref)
)]
pub struct Bounds(RangeInclusive<f64>);

#[nutype::nutype(const_fn, validate(finite, greater = 0.0, less = 1.0), derive(Debug, Clone, Copy, PartialEq, PartialOrd))]
pub struct OpenUnitInterval(f64);
