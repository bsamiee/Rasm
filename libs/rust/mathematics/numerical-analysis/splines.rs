use core::iter;
use core::num::NonZero;
use core::range::RangeInclusive;

use csaps::CubicSmoothingSpline;
use itertools::{Itertools as _, izip};
use nalgebra::{DMatrixView, DVector};
use ndarray::{Array1, Array2, ArrayD, ArrayRef1, ArrayRef2, ArrayView, ArrayView1, ArrayView2, ArrayViewD, Axis, Dimension, IxDyn, Slice, Zip, concatenate};
use nonempty_collections::{NESlice, NEVec};
use rasm_stats::Bounds;
use strict_num::NormalizedF64;
use typed_floats::as_const;
use validated::Validated;

use crate::Observations;
use crate::errors::{AnalysisError, Input, Placement, RootSource, finite, joined, refused_sites};
use crate::observations::refused_weights;
use crate::roots::{SearchControl, minimum, real};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Method {
    Smoothing(Option<NormalizedF64>),
    Gcv,
    Monotone,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Extrapolation {
    Refuse,
    Clamp,
    Linear,
    Cubic,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Reading {
    Value,
    Derivative(NonZero<u8>),
    Integral(RangeInclusive<f64>),
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GridAxis<'data> {
    pub sites: ArrayView1<'data, f64>,
    pub weights: Option<ArrayView1<'data, f64>> = None,
    pub method: Method = Method::Smoothing(None),
    pub period: Option<f64> = None,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SplineAxis {
    pub breaks: Box<[f64]>,
    pub span: RangeInclusive<f64>,
    pub period: Option<f64>,
    pub smooth: Option<f64>,
    pub freedom: Option<f64>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Spline {
    pub mut(self) axes: Vec<SplineAxis>,
    pub mut(self) coefficients: ArrayD<f64>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Spline {
    pub fn grid<D>(axes: NESlice<'_, GridAxis<'_>>, values: ArrayView<'_, f64, D>, hooks: SearchControl<'_>) -> Result<Self, NEVec<AnalysisError>>
    where D: Dimension {
        let smoothed = |sites: ArrayView1<'_, f64>, weights: Option<ArrayView1<'_, f64>>, lanes: ArrayView2<'_, f64>, smooth: Option<f64>| -> Result<(Array2<f64>, Option<f64>), AnalysisError> {
            let fitted = CubicSmoothingSpline::new(sites, lanes).with_optional_weights(weights).with_optional_smooth(smooth).make()?;
            fitted.spline().map(|spline| (spline.coeffs().to_owned(), fitted.smooth())).ok_or(AnalysisError::Underdetermined { found: sites.len(), needed: 2 })
        };
        let monotone = |widths: &[f64], lane: ArrayView1<'_, f64>| -> Vec<f64> {
            let secants = iter::zip(widths, lane.iter().array_windows()).map(|(width, [start, last])| (last - start) / width).collect::<Vec<_>>();
            let edge = |near: f64, far: f64, width: f64, next: f64| {
                let scale = width.max(next);
                let share = (width / scale) / (width / scale + next / scale);
                let slope = share.mul_add(-far, share.mul_add(near, near));
                match slope {
                    _ if near == 0.0 || slope.is_sign_negative() != near.is_sign_negative() => 0.0,
                    _ if near.is_sign_negative() != far.is_sign_negative() && slope.abs() > 3.0 * near.abs() => 3.0 * near,
                    _ => slope,
                }
            };
            let interior = iter::zip(widths.array_windows(), secants.array_windows()).map(|(&[before, after], &pair)| match pair {
                [0.0, _] | [_, 0.0] => 0.0,
                [left, right] if left.is_sign_negative() == right.is_sign_negative() => {
                    let scale = before.max(after);
                    let share = (after / scale) / (before / scale + after / scale);
                    let first = (1.0 + share) / 3.0;
                    let slope = left.abs().min(right.abs());
                    left.signum() * (slope / first.mul_add(slope / left.abs(), (1.0 - first) * (slope / right.abs())))
                }
                _ => 0.0,
            });
            let slopes = match (widths.first_chunk().zip(secants.first_chunk()), widths.last_chunk().zip(secants.last_chunk())) {
                (Some((&[width, next], &[near, far])), Some((&[last_next, last_width], &[last_far, last_near]))) =>
                    iter::once(edge(near, far, width, next)).chain(interior).chain(iter::once(edge(last_near, last_far, last_width, last_next))).collect::<Vec<_>>(),
                _ => vec![secants[0]; 2],
            };
            let rows = izip!(widths, &secants, slopes.array_windows(), lane.iter())
                .map(|(&width, &secant, &[start, last], &value)| [((start - secant) + (last - secant)) / width / width, 2.0_f64.mul_add(secant - start, secant - last) / width, start, value])
                .collect::<Vec<_>>();
            (0..4).flat_map(|block| rows.iter().map(move |row| row[block])).collect()
        };
        let fitted_value = |constants: &ArrayRef2<f64>, endpoint: &ArrayRef2<f64>, row, point: usize| match point.checked_sub(constants.ncols()) {
            Some(boundary) => endpoint[(row, boundary)],
            None => constants[(row, point)],
        };
        let cross_validated = |sites: ArrayView1<'_, f64>, weights: Option<ArrayView1<'_, f64>>, lanes: ArrayView2<'_, f64>| -> Result<(Array2<f64>, Option<f64>, f64), AnalysisError> {
            let points = sites.len();
            let responses = Array2::from_shape_fn((points + lanes.nrows(), points), |(lane, point)| match lane.checked_sub(points) {
                Some(lane) => lanes[(lane, point)],
                None => f64::from(lane == point),
            });
            let weight = |point: usize| weights.map_or(1.0, |axis| axis[point]);
            let scored = |smooth| -> Result<_, AnalysisError> {
                let fit = CubicSmoothingSpline::new(sites, responses.view()).with_optional_weights(weights).with_smooth(smooth).make()?;
                let spline = fit.spline().ok_or(AnalysisError::Underdetermined { found: points, needed: 2 })?;
                let pieces = spline.pieces();
                let coefficients = spline.coeffs();
                let constants = coefficients.slice_axis(Axis(1), Slice::from((spline.order() - 1) * pieces..));
                let endpoint = fit.evaluate(sites.slice_axis_move(Axis(0), Slice::from(pieces..)))?;
                let freedom = constants.diag().iter().copied().chain(iter::once(endpoint[(pieces, 0)])).map(|entry| 1.0 - entry).sum::<f64>().max(f64::EPSILON * points as f64);
                let lack = Zip::indexed(lanes).fold(0.0, |sum, (lane, point), observed| (observed - fitted_value(&constants, &endpoint, points + lane, point)).powi(2).mul_add(weight(point), sum));
                Ok((fit, (lack / freedom) * (points as f64 / freedom), points as f64 - freedom))
            };
            let reach = -f64::EPSILON.ln();
            let bracket = RangeInclusive { start: -reach, last: reach };
            let interval = Bounds::try_new(bracket).map_err(|source| AnalysisError::Root { bracket, source: RootSource::Bounds(source) })?;
            let smoothing = |exponent: f64| (1.0 + exponent.exp()).recip();
            let tolerance = as_const!(StrictlyPositiveFinite, f64::from(almost::F32_TOLERANCE));
            let (exponent, _) = minimum(|exponent| scored(smoothing(exponent)).map(|(_, score, _)| score), interval, tolerance, hooks)?;
            let (fit, _, freedom) = scored(smoothing(exponent))?;
            let spline = fit.spline().ok_or(AnalysisError::Underdetermined { found: points, needed: 2 })?;
            Ok((spline.coeffs().slice_axis(Axis(0), Slice::from(points..)).to_owned(), fit.smooth(), freedom))
        };
        let values = values.into_dyn();
        let refused_axes = iter::zip(&axes, values.shape()).enumerate().flat_map(|(dimension, (axis, &expected))| {
            let found = axis.sites.len();
            let span = axis.sites.last().zip(axis.sites.first()).map_or_default(|(last, first)| last - first);
            iter::chain(
                [
                    (Input::AxisSites { dimension }).expects(expected, found),
                    (found > 1).ok_or(AnalysisError::Underdetermined { found, needed: 2 }),
                    axis.weights.map_or(Ok(()), |weights| (Input::AxisWeights { dimension }).expects(found, weights.len())),
                    axis.period.map_or(Ok(()), |period| (period.is_finite() && span < period).ok_or(AnalysisError::Period { dimension, span, period })),
                ],
                finite(axis.sites, move |point| AnalysisError::Site { dimension, point, placement: Placement::Unrepresentable }),
            )
            .chain(
                axis.sites
                    .iter()
                    .array_windows()
                    .positions(|[earlier, later]| later <= earlier)
                    .map(move |window| Err(AnalysisError::Site { dimension, point: window + 1, placement: Placement::Unordered })),
            )
            .chain(refused_weights(Some(dimension), axis.weights.into_iter().flatten()))
        });
        iter::once(Input::Axes.expects(values.ndim(), axes.len().get()))
            .chain(refused_axes)
            .chain(values.indexed_iter().filter(|(_, value)| !value.is_finite()).map(|(index, _)| Err(AnalysisError::Value { index: index.slice().to_vec() })))
            .collect::<Validated<(), _>>()
            .ok()?;
        let last = values.ndim() - 1;
        let rotation = IxDyn(&iter::once(last).chain(0..last).collect::<Vec<_>>());
        let (coefficients, mut axes) = axes.into_iter().rev().try_fold((values.to_owned(), Vec::with_capacity(last + 1)), |(current, mut fitted), axis| -> Result<_, AnalysisError> {
            let (sites, weights, current) = match axis.period {
                Some(period) => (
                    [-period, 0.0, period].into_iter().cartesian_product(axis.sites.iter()).map(|(offset, site)| site + offset).collect::<Box<[_]>>(),
                    axis.weights.map(|weights| iter::repeat_n(weights, 3).flatten().copied().collect::<Array1<_>>()),
                    concatenate(Axis(last), &[current.view(), current.view(), current.view()])?,
                ),
                None => (axis.sites.iter().copied().collect::<Box<[_]>>(), axis.weights.map(|weights| weights.to_owned()), current),
            };
            let outer = &current.shape()[..last];
            let lanes = current.to_shape((outer.iter().product::<usize>(), sites.len()))?;
            let knots = ArrayView1::from(&*sites);
            let weights = weights.as_deref().map(ArrayRef1::view);
            let (coefficients, smooth, freedom) = match axis.method {
                Method::Smoothing(smooth) => smoothed(knots, weights, lanes.view(), smooth.map(NormalizedF64::get)).map(|(coefficients, smooth)| (coefficients, smooth, None))?,
                Method::Gcv if sites.len() == 2 => smoothed(knots, weights, lanes.view(), None).map(|(coefficients, smooth)| (coefficients, smooth, Some(sites.len() as f64)))?,
                Method::Gcv => cross_validated(knots, weights, lanes.view()).map(|(coefficients, smooth, freedom)| (coefficients, smooth, Some(freedom)))?,
                Method::Monotone => {
                    let widths = sites.array_windows().map(|&[start, end]| end - start).collect::<Vec<_>>();
                    (Array2::from_shape_vec((lanes.nrows(), 4 * widths.len()), lanes.rows().into_iter().flat_map(|lane| monotone(&widths, lane)).collect())?, None, None)
                }
            };
            let shape = outer.iter().copied().chain(iter::once(coefficients.ncols())).collect::<Vec<_>>();
            let reshaped = coefficients.as_standard_layout().into_owned().into_shape_with_order(IxDyn(&shape))?.permuted_axes(rotation.clone());
            let (&start, &end) = axis.sites.first().zip(axis.sites.last()).ok_or(AnalysisError::Underdetermined { found: axis.sites.len(), needed: 2 })?;
            fitted.push(SplineAxis { breaks: sites, span: RangeInclusive { start, last: axis.period.map_or(end, |period| start + period) }, period: axis.period, smooth, freedom });
            Ok((reshaped, fitted))
        })?;
        axes.reverse();
        Ok(Self { axes, coefficients })
    }

    pub fn curve(observations: &Observations, method: Method, period: Option<f64>, hooks: SearchControl<'_>) -> Result<Self, NEVec<AnalysisError>> {
        let Observations { sites, values, weights, .. } = observations;
        [Input::Sites.expects(1, sites.nrows()), Input::Responses.expects(1, values.nrows())].into_iter().collect::<Validated<(), _>>().ok()?;
        let axes = NEVec::new(GridAxis { sites: ArrayView1::from(sites.as_slice()), weights: Some(ArrayView1::from(weights.as_slice())), method, period });
        Self::grid(axes.as_nonempty_slice(), ArrayView1::from(values.as_slice()), hooks)
    }

    // --- [READINGS]

    pub fn evaluate(&self, sites: DMatrixView<'_, f64>, readings: &[Reading], extrapolation: Extrapolation) -> Result<DVector<f64>, NEVec<AnalysisError>> {
        fn contract(coefficients: &ArrayViewD<'_, f64>, terms: &[Vec<(usize, f64)>], weight: f64) -> f64 {
            match terms.split_first() {
                Some((choices, remaining)) => choices.iter().map(|&(index, factor)| contract(&coefficients.index_axis(Axis(0), index), remaining, weight * factor)).sum(),
                None => coefficients[[]] * weight,
            }
        }
        let dimensions = self.axes.len();
        iter::chain([Input::Sites.expects(dimensions, sites.nrows()), Input::Readings.expects(dimensions, readings.len())], refused_sites(&sites, |coordinate: &f64| coordinate.is_finite()))
            .collect::<Validated<(), _>>()
            .ok()?;
        joined(
            sites
                .column_iter()
                .map(|site| {
                    iter::zip(self.axes.iter().enumerate(), iter::zip(readings, site.iter()))
                        .map(|((dimension, axis), (&reading, &at))| axis.functionals(dimension, self.coefficients.shape()[dimension], reading, at, extrapolation))
                        .collect::<Validated<Vec<_>, _>>()
                        .ok()
                })
                .map_ok(|terms| contract(&self.coefficients.view(), &terms, 1.0)),
        )
        .map(DVector::from_vec)
    }

    pub fn crossings(&self, level: f64, derivative: u8) -> Result<Vec<f64>, NEVec<AnalysisError>> {
        let [axis] = self.axes.as_array::<1>().ok_or(AnalysisError::Shape { input: Input::Axes, expected: 1, found: self.axes.len() })?;
        let pieces = axis.breaks.len() - 1;
        let order = self.coefficients.len() / pieces;
        let times = usize::from(derivative);
        let found = axis.breaks.array_windows().enumerate().map(|(piece, &[start, last])| {
            let shifted = (times..order)
                .map(|exponent| self.coefficients[[(order - 1 - exponent) * pieces + piece]].mul_add(Self::falling(exponent, times), -level * f64::from(exponent == times)))
                .collect::<Vec<_>>();
            match real(&shifted, RangeInclusive { start: 0.0, last: last - start }) {
                Ok(roots) => Ok(roots.into_iter().map(|root| root + start).collect::<Vec<_>>()),
                Err(errors) if errors.iter().all(|error| matches!(error, AnalysisError::Zero)) => Ok(Vec::new()),
                Err(errors) => Err(errors),
            }
        });
        joined(found).map(|roots| roots.into_iter().flatten().filter(|at| axis.span.contains(at)).dedup_by(|&left, &right| almost::equal(left, right)).collect())
    }

    fn falling(exponent: usize, times: usize) -> f64 { (exponent - times + 1..=exponent).map(|factor| factor as f64).product() }
}

impl SplineAxis {
    fn functionals(&self, dimension: usize, width: usize, reading: Reading, at: f64, extrapolation: Extrapolation) -> Result<Vec<(usize, f64)>, AnalysisError> {
        let Self { breaks, span, period, .. } = self;
        let pieces = breaks.len() - 1;
        let order = width / pieces;
        let local = |position: f64, power: usize| {
            let piece = breaks[..pieces].partition_point(|&start| start <= position).saturating_sub(1);
            let distance = position - breaks[piece];
            (power..order).rev().map(move |exponent| ((order - 1 - exponent) * pieces + piece, Spline::falling(exponent, power) * distance.powi((exponent - power).strict_cast::<i32>())))
        };
        let outside = |position| AnalysisError::Outside { dimension, at: position };
        let at = period.map_or(at, |period| {
            let offset = match at - span.start {
                difference if difference.is_finite() => difference,
                _ => at.rem_euclid(period) - span.start.rem_euclid(period),
            };
            span.start + offset.rem_euclid(period)
        });
        let edge = at.clamp(span.start, span.last);
        let derivative = match reading {
            Reading::Derivative(times) => NonZero::<usize>::from(times).get(),
            Reading::Value | Reading::Integral(_) => 0,
        };
        match (reading, extrapolation) {
            (Reading::Integral(interval), Extrapolation::Refuse | Extrapolation::Clamp | Extrapolation::Linear | Extrapolation::Cubic) => {
                [interval.start, interval.last].into_iter().find(|end| !span.contains(end)).map_or(Ok(()), |end| Err(outside(end)))?;
                Ok(breaks
                    .array_windows()
                    .enumerate()
                    .map(|(piece, &[start, last])| (piece, start, interval.start.max(start), interval.last.min(last)))
                    .filter(|&(_, _, lower, upper)| upper > lower)
                    .cartesian_product(0..order)
                    .map(|((piece, start, lower, upper), block)| {
                        let exponent = order - block;
                        (block * pieces + piece, (upper - lower) * monomial_mean(lower - start, upper - start, exponent))
                    })
                    .collect())
            }
            (Reading::Value | Reading::Derivative(_), Extrapolation::Cubic) => Ok(local(at, derivative).collect()),
            (Reading::Value | Reading::Derivative(_), Extrapolation::Refuse | Extrapolation::Clamp | Extrapolation::Linear) if span.contains(&at) => Ok(local(at, derivative).collect()),
            (Reading::Value | Reading::Derivative(_), Extrapolation::Refuse) => Err(outside(at)),
            (Reading::Value, Extrapolation::Clamp) => Ok(local(edge, 0).collect()),
            (Reading::Value, Extrapolation::Linear) => Ok(local(edge, 0).chain(local(edge, 1).map(|(index, weight)| (index, weight * (at - edge)))).collect()),
            (Reading::Derivative(times), Extrapolation::Linear) if times == NonZero::<u8>::MIN => Ok(local(edge, 1).collect()),
            (Reading::Derivative(_), Extrapolation::Clamp | Extrapolation::Linear) => Ok(Vec::new()),
        }
    }
}

fn monomial_mean(lower: f64, upper: f64, exponent: usize) -> f64 {
    let (sum, _) = (1..exponent).fold((1.0, 1.0), |(sum, power), _| {
        let power = power * lower;
        (upper.mul_add(sum, power), power)
    });
    sum / exponent as f64
}
