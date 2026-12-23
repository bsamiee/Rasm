use core::range::RangeInclusive;

// --- [TYPES] ---------------------------------------------------------------------------

#[nutype::nutype(
    validate(predicate = |bounds| {
        let span = bounds.last - bounds.start;
        span.is_finite() && span > 0.0_f64
    }),
    derive(Debug, Clone, Copy, PartialEq, Deref)
)]
pub struct Bounds(RangeInclusive<f64>);

impl Bounds {
    pub(super) fn at(&self, unit: f64) -> f64 { unit.mul_add(self.last, (1.0 - unit) * self.start) }
}

#[nutype::nutype(const_fn, validate(finite, greater = 0.0, less = 1.0), derive(Debug, Clone, Copy, PartialEq, PartialOrd))]
pub struct OpenUnitInterval(f64);
