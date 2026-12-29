#![feature(array_try_from_fn, const_result_trait_fn, const_trait_impl, default_field_values)]

use approx::AbsDiffEq as _;
use errors::Failure;
use nalgebra::{DMatrix, DMatrixView, DVector};
use rasm_numerical_analysis::Observations;

// --- [MODULES] -------------------------------------------------------------------------

mod affine;
mod errors;
mod influence;
mod nonlinear;
mod polynomials;
mod quadrature;
mod robust;
mod roots;
mod scattered;
mod splines;
mod uncertainty;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[track_caller]
fn assert_matrix_close<'matrix>(actual: impl Into<DMatrixView<'matrix, f64>>, expected: impl Into<DMatrixView<'matrix, f64>>, epsilon: f64) {
    let (actual, expected) = (actual.into(), expected.into());
    assert_eq!(actual.shape(), expected.shape());
    assert!(actual.iter().zip(expected.iter()).all(|(value, reference)| value.abs_diff_eq(reference, epsilon)), "expected {expected}, got {actual} with absolute tolerance {epsilon}");
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn observations(x: &[f64], y: &[f64], weights: Option<&[f64]>) -> Result<Observations, Failure> {
    Ok(Observations::new(DMatrix::from_row_slice(1, x.len(), x), DMatrix::from_row_slice(1, y.len(), y), weights.map(DVector::from_column_slice))?)
}
