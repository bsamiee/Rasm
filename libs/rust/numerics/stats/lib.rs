#![feature(gen_blocks, integer_casts, iterator_try_collect, mut_restriction)]

use core::num::NonZero;
use core::range::RangeInclusive;

use datasketches::error::Error;
use nonempty_collections::NEVec;
use nuts_rs::LogpError;
use statrs::distribution::StudentsTError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Moment {
    Mean,
    Variance,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Sample {
    #[display("resample estimates are not finite")]
    Resamples,
    #[display("resample estimates fall on one side of the full-sample estimate")]
    Bias,
    #[display("resample estimates yield a singular BCa adjustment")]
    Adjustment,
    #[display("groups all hold a non-finite output")]
    Groups,
    #[display("draws per chain are insufficient for split diagnostics")]
    Draws,
}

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

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error, derive_more::IsVariant)]
pub enum StatsError {
    #[error("log density or its gradient is not finite")]
    NotFinite,
    #[error("cannot sample chain {chain}")]
    Sampler { chain: u64, source: anyhow::Error },
    #[error("start of chain {chain} lies outside the open bounds of dimension {dimension}")]
    Start { chain: u64, dimension: usize },
    #[error("cannot apply sampler settings")]
    Settings(#[source] anyhow::Error),
    #[error("{found} entries along an axis of {expected}")]
    Shape { expected: usize, found: usize },
    #[error("draw {draw} of trace {trace} is not finite in dimension {dimension}")]
    Draw { trace: usize, dimension: usize, draw: usize },
    #[error("{levels} levels over {dimensions} dimensions overflow a factorial design")]
    Factorial { levels: NonZero<u16>, dimensions: NonZero<usize> },
    #[error("interval undefined for {found} observations")]
    Observations { found: u64, source: StudentsTError },
    #[error("fit statistics require more than {parameters} finite pairs, found {found}")]
    Pairs { found: u64, parameters: u32 },
    #[error("{found} {sample}")]
    Degenerate { found: usize, sample: Sample },
    #[error("{0} is zero")]
    Zero(Moment),
    #[error(transparent)]
    Sketch(#[from] Error),
}

impl From<StatsError> for NEVec<StatsError> {
    fn from(error: StatsError) -> Self { Self::new(error) }
}

impl LogpError for StatsError {
    fn is_recoverable(&self) -> bool { self.is_not_finite() }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod calibration;
pub mod descriptive;
mod inference;
mod sampling;
mod sensitivity;
mod sketches;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use calibration::{Convergence, Fit, Trace, calibrate, calibrated, convergence, fit};
pub use inference::{Interval, bootstrap, interval};
pub use sampling::{Design, Window, WindowError, sample};
pub use sensitivity::{Effects, Indices, Levels, LevelsError, Morris, Saltelli, Sensitivity};
pub use sketches::Summary;
