#![feature(array_try_from_fn, const_result_trait_fn, const_trait_impl, default_field_values)]

use approx::assert_abs_diff_eq;
use errors::Failure;
use nalgebra::{DMatrix, DVector, Dim, IsContiguous, Matrix, RawStorage};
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
fn assert_matrix_close<R, C, ER, EC, A, B>(actual: &Matrix<f64, R, C, A>, expected: &Matrix<f64, ER, EC, B>, epsilon: f64)
where
    R: Dim,
    C: Dim,
    ER: Dim,
    EC: Dim,
    A: RawStorage<f64, R, C> + IsContiguous,
    B: RawStorage<f64, ER, EC> + IsContiguous,
{
    assert_eq!(actual.shape(), expected.shape());
    assert_abs_diff_eq!(actual.as_slice(), expected.as_slice(), epsilon = epsilon);
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn observations(x: &[f64], y: &[f64], weights: Option<&[f64]>) -> Result<Observations, Failure> {
    Ok(Observations::new(DMatrix::from_row_slice(1, x.len(), x), DMatrix::from_row_slice(1, y.len(), y), weights.map(DVector::from_column_slice))?)
}
