#![feature(default_field_values)]

use approx::assert_abs_diff_eq;
use nalgebra::{DMatrix, DVector, Dim, IsContiguous, Matrix, RawStorage};
use nonempty_collections::NEVec;
use rasm_numerical_analysis::{AnalysisError, Observations};
use rasm_regression::RegressionError;
use rasm_stats::{BoundsError, OpenUnitIntervalError};
use typed_floats::InvalidNumber;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error("invalid observations: {0:?}")]
    Observations(NEVec<AnalysisError>),
    #[error("regression errors: {0:?}")]
    Regression(NEVec<RegressionError>),
    #[error(transparent)]
    Single(#[from] RegressionError),
    #[error(transparent)]
    Bounds(#[from] BoundsError),
    #[error(transparent)]
    Probability(#[from] OpenUnitIntervalError),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error(transparent)]
    Band(#[from] statrs::distribution::StudentsTError),
    #[error("reference normal matrix is singular")]
    Singular,
}

impl From<NEVec<AnalysisError>> for Failure {
    fn from(value: NEVec<AnalysisError>) -> Self { Self::Observations(value) }
}

impl From<NEVec<RegressionError>> for Failure {
    fn from(value: NEVec<RegressionError>) -> Self { Self::Regression(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn assert_matrix_close<R, C, A, B>(actual: &Matrix<f64, R, C, A>, expected: &Matrix<f64, R, C, B>, epsilon: f64)
where
    R: Dim,
    C: Dim,
    A: RawStorage<f64, R, C> + IsContiguous,
    B: RawStorage<f64, R, C> + IsContiguous,
{
    assert_eq!(actual.shape(), expected.shape());
    assert_abs_diff_eq!(actual.as_slice(), expected.as_slice(), epsilon = epsilon);
}

fn observations(x: &[f64], y: &[f64], weights: Option<&[f64]>) -> Result<Observations, Failure> {
    Ok(Observations::new(DMatrix::from_row_slice(1, x.len(), x), DMatrix::from_row_slice(1, y.len(), y), weights.map(DVector::from_column_slice))?)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod influence;
mod linear;
mod nonlinear;
mod robust;
mod uncertainty;
