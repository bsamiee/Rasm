use core::iter;

use itertools::{Itertools as _, izip};
use nalgebra::{DMatrix, DMatrixView, DVector};
use nonempty_collections::NEVec;
use num_dual::DualNum;
use serde::{Deserialize, Serialize};
use statrs::function::factorial::binomial;
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use super::diagnostics::Uncertainty;
use super::least_squares::{refused_slopes, robust, scaled};
use super::{Estimate, EstimationError, Options};
use crate::errors::{AnalysisError, Input, finite};
use crate::roots::SearchControl;
use crate::{Observations, Prediction};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Polynomial {
    pub exponents: DMatrix<u8>,
    pub coefficients: DMatrix<f64>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DESIGN]

#[must_use]
pub fn total_degree(dimensions: usize, degree: u8) -> DMatrix<u8> {
    let monomials = (0..=dimensions).combinations_with_replacement(usize::from(degree));
    let terms = monomials.size_hint().0;
    let exponents = monomials.flat_map(|monomial| {
        let mut symbols = monomial.into_iter().skip_while(|&symbol| symbol == 0).peekable();
        (1..=dimensions).map(move |symbol| iter::from_fn(|| symbols.next_if_eq(&symbol)).count().strict_cast::<u8>())
    });
    DMatrix::from_iterator(dimensions, terms, exponents)
}

pub fn design<T>(exponents: &DMatrix<u8>, sites: &DMatrixView<'_, T>) -> Result<DMatrix<T>, AnalysisError>
where T: DualNum<Primitive = f64> {
    Input::Sites.expects(exponents.nrows(), sites.nrows())?;
    let powers = iter::zip(exponents.row_iter(), sites.row_iter())
        .map(|(row, coordinates)| {
            let degrees = row.iter().copied().sorted_unstable().dedup().collect_vec();
            let indices = row.iter().map(|power| degrees.partition_point(|held| held < power)).collect_vec();
            let table = DMatrix::from_fn(sites.ncols(), degrees.len(), |point, power| coordinates[point].powi(i32::from(degrees[power])));
            (indices, table)
        })
        .collect_vec();
    Ok(DMatrix::from_fn(sites.ncols(), exponents.ncols(), |point, term| powers.iter().map(|(indices, powers)| powers[(point, indices[term])].clone()).product::<T>()))
}

// --- [FITTING]

pub fn fit(observations: &Observations, exponents: DMatrix<u8>, options: Options, hooks: SearchControl<'_>) -> Result<(Polynomial, Estimate), NEVec<EstimationError>> {
    let sites = &observations.sites;
    let dimensions = sites.nrows();
    let terms = exponents.ncols();
    [Input::Exponents.expects(dimensions, exponents.nrows()), observations.determines(terms)].into_iter().map(|check| check.map_err(EstimationError::from)).collect::<Validated<(), _>>().ok()?;

    let powers = exponents.column_iter().map(<&[u8]>::from).collect_vec();
    let indexed = powers.iter().copied().sorted_unstable().collect_vec();
    let mut derivatives = indexed.iter().flat_map(|&term| term.iter().positions(|&exponent| exponent > 0).map(move |axis| (term, axis)));
    let can_center = derivatives.all(|(term, axis)| {
        let lowered = (&term[..axis], term[axis] - 1, &term[axis + 1..]);
        indexed.binary_search_by(|other| (&other[..axis], other[axis], &other[axis + 1..]).cmp(&lowered)).is_ok()
    });
    let (offsets, spans): (Vec<_>, Vec<_>) = sites
        .row_iter()
        .map(|coordinates| {
            let limits = can_center.then(|| (coordinates.min(), coordinates.max()));
            let (offset, span) = match limits {
                Some((min, max)) => {
                    let offset = f64::midpoint(min, max);
                    (offset, (max - offset).max(offset - min))
                }
                None => (0.0, coordinates.amax()),
            };
            (offset, Some(span).filter(|&value| value > 0.0).unwrap_or(1.0))
        })
        .unzip();

    let conditioned = design(&exponents, &sites.map_with_location(|axis, _, value| (value - offsets[axis]) / spans[axis]).as_view()).map_err(EstimationError::from)?;
    let solved = robust(&scaled(&conditioned, &observations.scales), &observations.weighted_targets(), options, hooks)?.estimate();

    let multiplicities = powers.iter().map(|term| indexed.partition_point(|other| other <= term) - indexed.partition_point(|other| other < term)).collect_vec();
    let raw = DMatrix::from_fn(terms, terms, |lower, upper| {
        let share = match (powers[lower], powers[upper]) {
            _ if lower == upper => Some(1.0),
            (term, source) if term != source => Some((multiplicities[lower] as f64).recip()),
            _ => None,
        };
        share
            .and_then(|share| {
                izip!(powers[lower], powers[upper], &offsets, &spans).try_fold(share, |factor, (&held, &exponent, &offset, &span)| {
                    let rest = exponent.checked_sub(held)?;
                    Some(factor * binomial(u64::from(exponent), u64::from(held)) * (-offset / span).powi(i32::from(rest)) * span.recip().powi(i32::from(held)))
                })
            })
            .unwrap_or_default()
    });
    let null_space = &raw * &solved.null_space;
    (raw.iter().chain(null_space.iter()).all(|entry| entry.is_finite()))
        .ok_or_else(|| EstimationError::Overflow { parameters: &raw * &solved.parameters, residual: solved.residuals.norm_squared() })?;
    let (null_space, transform) = match null_space.ncols() {
        0 => (null_space, raw),
        _ => {
            let orthogonal = null_space.qr().q();
            let transform = match solved.lambda {
                0.0 => &raw - &orthogonal * orthogonal.tr_mul(&raw),
                _ => raw,
            };
            (orthogonal, transform)
        }
    };
    let parameters = &transform * &solved.parameters;
    let pseudoinverse = &transform * &solved.pseudoinverse;
    (parameters.iter().chain(pseudoinverse.iter()).chain(null_space.iter()).all(|entry| entry.is_finite()))
        .ok_or_else(|| EstimationError::Overflow { parameters: parameters.clone(), residual: solved.residuals.norm_squared() })?;
    Ok((Polynomial { exponents, coefficients: parameters.clone() }, Estimate { parameters, null_space, pseudoinverse, ..solved }))
}

// --- [PREDICTION]

pub fn evaluate<T>(polynomial: &Polynomial, sites: &DMatrix<T>) -> Result<DMatrix<T>, NEVec<EstimationError>>
where T: DualNum<Primitive = f64> {
    let Polynomial { exponents, coefficients } = polynomial;
    let refusals = iter::once(Input::Coefficients.expects(exponents.ncols(), coefficients.nrows()))
        .chain(finite(coefficients.iter(), |entry| {
            let (term, response) = coefficients.vector_to_matrix_index(entry);
            AnalysisError::Value { index: vec![term, response] }
        }))
        .map(|result| result.map_err(EstimationError::from));
    terms(exponents, sites, refusals).map(|terms| (&terms * coefficients.map(T::from)).transpose())
}

pub fn predict<T>(polynomial: &Polynomial, uncertainty: &Uncertainty, sites: &DMatrix<T>, weights: Option<&[StrictlyPositiveFinite]>) -> Result<Prediction<T>, NEVec<EstimationError>>
where T: DualNum<Primitive = f64> {
    let parameters = polynomial.exponents.ncols();
    let refusals =
        iter::once((uncertainty.parameters.len() == parameters).ok_or(AnalysisError::Shape { input: Input::Coefficients, expected: parameters, found: uncertainty.parameters.len() }.into()))
            .chain(uncertainty.refused(sites.ncols(), weights));
    let terms = terms(&polynomial.exponents, sites, refusals)?;
    let weighted = &terms * uncertainty.covariance.map(T::from);
    Ok(Prediction {
        mean: &terms * uncertainty.parameters.map(T::from),
        variance: DVector::from_iterator(sites.ncols(), iter::zip(weighted.row_iter(), terms.row_iter()).map(|(covariance, basis)| covariance.dot(&basis))),
        noise: uncertainty.noises(weights, sites.ncols()).map(T::from),
        freedom: uncertainty.freedom,
    })
}

fn terms<T>(exponents: &DMatrix<u8>, sites: &DMatrix<T>, refusals: impl IntoIterator<Item = Result<(), EstimationError>>) -> Result<DMatrix<T>, NEVec<EstimationError>>
where T: DualNum<Primitive = f64> {
    iter::once((sites.nrows() == exponents.nrows()).ok_or(AnalysisError::Shape { input: Input::Sites, expected: exponents.nrows(), found: sites.nrows() }.into()))
        .chain(refusals)
        .collect::<Validated<(), _>>()
        .ok()?;
    let terms = design(exponents, &sites.as_view()).map_err(EstimationError::from)?;
    refused_slopes(&terms).collect::<Validated<(), _>>().ok()?;
    Ok(terms)
}
