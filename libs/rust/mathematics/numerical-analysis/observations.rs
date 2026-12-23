use core::iter;

use nalgebra::{DMatrix, DVector};
use nonempty_collections::NEVec;
use num_dual::DualNum;
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use crate::errors::{AnalysisError, Input, finite, refused_sites};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Observations {
    pub mut(self) sites: DMatrix<f64>,
    pub mut(self) values: DMatrix<f64>,

    pub(crate) mut(self) scales: DVector<f64>,
    pub mut(self) weights: DVector<f64>,
}

impl Observations {
    pub fn new(sites: DMatrix<f64>, values: DMatrix<f64>, weights: Option<DVector<f64>>) -> Result<Self, NEVec<AnalysisError>> {
        let points = sites.ncols();
        let weights = weights.unwrap_or_else(|| DVector::repeat(points, 1.0));
        iter::chain(
            [(Input::Values, values.ncols()), (Input::Weights, weights.len())].map(|(input, found)| input.expects(points, found)),
            refused_sites(&sites, |coordinate: &f64| coordinate.is_finite()),
        )
        .chain(finite(values.iter(), |entry| {
            let (response, point) = values.vector_to_matrix_index(entry);
            AnalysisError::Value { index: vec![response, point] }
        }))
        .chain(refused_weights(None, weights.iter()))
        .collect::<Validated<(), _>>()
        .ok()
        .map(|()| Self { sites, values, scales: weights.map(f64::sqrt), weights })
    }

    pub fn determines(&self, parameters: usize) -> Result<(), AnalysisError> {
        (self.sites.ncols() > parameters).ok_or(AnalysisError::Underdetermined { found: self.sites.ncols(), needed: parameters.saturating_add(1) })
    }

    pub(crate) fn weighted_targets(&self) -> DMatrix<f64> { DMatrix::from_fn(self.sites.ncols(), self.values.nrows(), |point, response| self.values[(response, point)] * self.scales[point]) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn refused_weights<'weights>(dimension: Option<usize>, weights: impl IntoIterator<Item = &'weights f64>) -> impl Iterator<Item = Result<(), AnalysisError>> {
    weights.into_iter().enumerate().filter_map(move |(point, &weight)| StrictlyPositiveFinite::try_from(weight).err().map(|_| Err(AnalysisError::Weight { dimension, point, weight })))
}

pub(crate) fn weighted_residual<D>(prediction: D, observed: f64, scale: f64) -> D
where D: DualNum<Primitive = f64> {
    match prediction.re() - observed {
        difference if difference.is_finite() => (prediction - observed) * scale,
        _ => prediction.mul_add(D::from(scale), D::from(-observed * scale)),
    }
}
