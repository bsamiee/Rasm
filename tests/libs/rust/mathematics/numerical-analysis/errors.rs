use core::panic::Location;

use nonempty_collections::NEVec;
use rasm_numerical_analysis::AnalysisError;
use rasm_numerical_analysis::quadrature::ExponentError;
use rasm_numerical_analysis::regression::EstimationError;
use rasm_stats::BoundsError;
use statrs::distribution::StudentsTError;
use typed_floats::InvalidNumber;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Analysis(AnalysisError),
    #[display("multiple analysis errors: {_0:?}")]
    Many(#[error(not(source))] NEVec<AnalysisError>),
    Bounds(BoundsError),
    Exponent(ExponentError),
    #[display("multiple regression errors: {_0:?}")]
    Regression(#[error(not(source))] NEVec<EstimationError>),
    Fit(EstimationError),
    Float(InvalidNumber),
    Band(StudentsTError),

    #[display("reference normal matrix is singular without row {_0}")]
    Singular(#[error(not(source))] usize),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
