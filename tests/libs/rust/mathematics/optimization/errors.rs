use core::panic::Location;

use itertools::Either;
use nonempty_collections::NEVec;
use rasm_optimization::OptimizeError;
use rasm_optimization::linear::CoverageError;
use rasm_stats::BoundsError;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Optimize(OptimizeError),
    #[display("optimization failures: {_0:?}")]
    Many(#[error(not(source))] NEVec<OptimizeError>),
    Bounds(BoundsError),
    Coverage(CoverageError),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}

impl From<Either<!, NEVec<OptimizeError>>> for Failure {
    fn from(value: Either<!, NEVec<OptimizeError>>) -> Self {
        match value {
            Either::Left(never) => never,
            Either::Right(errors) => Self::Many(errors),
        }
    }
}
