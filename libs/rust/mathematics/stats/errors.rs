use core::num::NonZero;

use datasketches::error::Error;
use nonempty_collections::NEVec;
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

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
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
    fn from(value: StatsError) -> Self { Self::new(value) }
}
