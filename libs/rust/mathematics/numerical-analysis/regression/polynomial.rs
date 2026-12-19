use core::iter;

use itertools::{Itertools as _, izip};
use nalgebra::{DMatrix, DVector};
use nonempty_collections::NEVec;
use num_dual::DualNum;
use statrs::function::factorial::binomial;
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use super::diagnostics::Uncertainty;
use super::least_squares::{refused_slopes, robust, scaled, scales};
use super::{Estimate, EstimationError, Options};
use crate::roots::SearchControl;
use crate::{AnalysisError, Input, Observations, Polynomial, Prediction, design};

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

pub fn fit(observations: &Observations, exponents: DMatrix<u8>, options: Options, hooks: SearchControl<'_>) -> Result<(Polynomial, Estimate), NEVec<EstimationError>> {
    let Observations { sites, values, .. } = observations;
    let (dimensions, points) = sites.shape();
    let terms = exponents.ncols();
    [(exponents.nrows() == dimensions).ok_or(AnalysisError::Shape { input: Input::Exponents, expected: dimensions, found: exponents.nrows() }), observations.determines(terms)]
        .into_iter()
        .map(|check| check.map_err(EstimationError::from))
        .collect::<Validated<(), _>>()
        .ok()?;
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
                Some((min, max)) => (f64::midpoint(min, max), max / 2.0 - min / 2.0),
                None => (0.0, coordinates.amax()),
            };
            (offset, Some(span).filter(|&value| value > 0.0).unwrap_or(1.0))
        })
        .unzip();
    let weights = scales(observations);
    let conditioned = design(&exponents, &sites.map_with_location(|axis, _, value| (value - offsets[axis]) / spans[axis]).as_view());
    let target = DMatrix::from_fn(points, values.nrows(), |row, column| values[(column, row)] * weights[row]);
    let solved = robust(&scaled(&conditioned, &weights), &target, options, hooks)?.estimate();
    let multiplicities = powers.iter().map(|term| indexed.partition_point(|other| other <= term) - indexed.partition_point(|other| other < term)).collect_vec();
    let raw = DMatrix::from_fn(terms, terms, |lower, upper| match (lower == upper, powers[lower] == powers[upper]) {
        (false, true) => 0.0,
        (diagonal, _) => {
            let multiplicity = if diagonal { 1 } else { multiplicities[lower] };
            izip!(powers[lower], powers[upper], &offsets, &spans)
                .try_fold(1.0 / multiplicity as f64, |factor, (&held, &exponent, &offset, &span)| {
                    let rest = exponent.checked_sub(held)?;
                    Some(factor * binomial(u64::from(exponent), u64::from(held)) * (-offset / span).powi(i32::from(rest)) * span.recip().powi(i32::from(held)))
                })
                .unwrap_or_default()
        }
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

fn terms<T>(exponents: &DMatrix<u8>, sites: &DMatrix<T>, refusals: impl IntoIterator<Item = Result<(), EstimationError>>) -> Result<DMatrix<T>, NEVec<EstimationError>>
where T: DualNum<Primitive = f64> {
    iter::once((sites.nrows() == exponents.nrows()).ok_or(AnalysisError::Shape { input: Input::Sites, expected: exponents.nrows(), found: sites.nrows() }.into()))
        .chain(refusals)
        .collect::<Validated<(), _>>()
        .ok()?;
    let terms = design(exponents, &sites.as_view());
    refused_slopes(&terms).collect::<Validated<(), _>>().ok()?;
    Ok(terms)
}

pub fn evaluate<T>(polynomial: &Polynomial, sites: &DMatrix<T>) -> Result<DMatrix<T>, NEVec<EstimationError>>
where T: DualNum<Primitive = f64> {
    let Polynomial { exponents, coefficients } = polynomial;
    let refusals = iter::once((coefficients.nrows() == exponents.ncols()).ok_or(AnalysisError::Shape { input: Input::Coefficients, expected: exponents.ncols(), found: coefficients.nrows() }.into()))
        .chain(coefficients.iter().positions(|coefficient| !coefficient.is_finite()).map(|entry| {
            let (term, response) = coefficients.vector_to_matrix_index(entry);
            Err(AnalysisError::Value { index: vec![term, response] }.into())
        }));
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
