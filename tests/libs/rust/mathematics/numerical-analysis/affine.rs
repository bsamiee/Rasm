use core::array;

use nalgebra::{ArrayStorage, DMatrix, DVector, Matrix2, Matrix5x2, Vector2, Vector5, matrix, vector};
use rasm_numerical_analysis::Observations;
use rasm_numerical_analysis::regression::polynomial::Polynomial;
use rasm_numerical_analysis::regression::{Estimate, Options, polynomial};
use rasm_numerical_analysis::roots::SearchControl;

use crate::{Failure, observations};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn deleted_rows() -> Result<([Vector2<f64>; SITES.len()], Vector5<f64>), Failure> {
    let coefficients = array::try_from_fn(|row| {
        let retained = DESIGN.remove_row(row);
        retained.tr_mul(&retained).lu().solve(&retained.tr_mul(&TARGET.remove_row(row))).ok_or(Failure::Singular(row))
    })?;
    let squared_residuals = Vector5::from(array::from_fn(|row| (TARGET[row] - (DESIGN.row(row) * coefficients[row])[0]).powi(2)));
    Ok((coefficients, squared_residuals))
}

// --- [FIXTURES] ------------------------------------------------------------------------

const SITES: [f64; 5] = [-2.0, -1.0, 0.0, 1.0, 2.0];
pub(super) const DESIGN: Matrix5x2<f64> = Matrix5x2::from_array_storage(ArrayStorage([[1.0; SITES.len()], SITES]));
pub(super) const INVERSE_GRAM: Matrix2<f64> = matrix![0.2, 0.0; 0.0, 0.1];
pub(super) const TARGET: Vector5<f64> = vector![1.0, 1.0, 4.0, 7.0, 7.0];

pub(super) fn fit() -> Result<(Polynomial, Estimate), Failure> {
    Ok(polynomial::fit(&observations(&SITES, TARGET.as_slice(), None)?, DMatrix::from_row_slice(1, 2, &[0, 1]), Options { .. }, SearchControl::default())?)
}

pub(super) fn weighted_observations(readings: Vec<(i32, u32)>) -> Result<Observations, Failure> {
    let count = readings.len();
    let (values, weights) = readings.into_iter().map(|(value, weight)| (f64::from(value), f64::from(weight))).unzip();
    Ok(Observations::new(DMatrix::from_fn(1, count, |_, site| site as f64), DMatrix::from_vec(1, count, values), Some(DVector::from_vec(weights)))?)
}
