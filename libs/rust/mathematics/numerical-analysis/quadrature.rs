use core::f64::consts::{FRAC_PI_2, PI, TAU};
use core::iter;
use core::num::NonZero;
use core::ops::ControlFlow;
use core::range::RangeInclusive;
use std::collections::BTreeMap;

use bilby::{GaussHermite, GaussJacobi, GaussLaguerre, GaussLegendre, QuadratureRule};
use dashu::base::BitTest as _;
use dashu::float::round::mode::HalfEven;
use dashu::float::{Context, FBig, Repr};
use dashu::integer::IBig;
use itertools::{Either, Itertools as _};
use libm::frexp;
use nalgebra::{DVector, DVectorView, MatrixXx3, Rotation3, UnitVector3, Vector3};
use nonempty_collections::{IntoNonEmptyIterator, NEVec, NonEmptyIterator as _, nev};
use num_dual::DualNum;
use num_traits::Float as _;
use ordered_float::{FloatIsNan, NotNan};
use rasm_stats::Bounds;
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use crate::{AnalysisError, Input, TOLERANCE, joined, refused_sites};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub enum Domain {
    Box(NEVec<Bounds>),
    Triangle(MatrixXx3<f64>),
    Hemisphere(UnitVector3<f64>),
    Sphere,
}

#[nutype::nutype(const_fn, validate(finite, greater = -1.0), derive(Debug, Clone, Copy, PartialEq))]
pub struct Exponent(f64);

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Weight {
    Jacobi { interval: Bounds, alpha: Exponent, beta: Exponent },
    Laguerre { alpha: Exponent },
    Hermite,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Settings {
    pub degree: NonZero<usize> = NonZero::new(10).unwrap(),
    pub absolute: Option<StrictlyPositiveFinite> = None,
    pub relative: StrictlyPositiveFinite = TOLERANCE,
    pub limit: NonZero<usize> = NonZero::new(50).unwrap(),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Integral<T> {
    pub estimate: DVector<T>,
    pub error: f64,
    pub evaluations: usize,
}

enum Chart {
    Cartesian,
    Triangle { affine: Either<MatrixXx3<f64>, MatrixXx3<FBig<HalfEven>>>, area: (f64, isize) },
    Spherical(Option<Rotation3<f64>>),
}

impl Chart {
    fn point(&self, nodes: &[(f64, (f64, isize))]) -> (DVector<f64>, (f64, isize)) {
        match self {
            Self::Cartesian => (DVector::from_iterator(nodes.len(), nodes.iter().map(|&(node, _)| node)), (1.0, 0)),
            Self::Triangle { affine, area } => {
                let (along, across) = (nodes[0].0, nodes[1].0);
                let coordinates = affine.as_ref().either(
                    |affine| DVector::from_fn(affine.nrows(), |row, _| affine[(row, 2)].mul_add((1.0 - along) * across, affine[(row, 1)].mul_add(along, affine[(row, 0)]))),
                    |affine| {
                        let coordinates = affine * Vector3::new(FBig::ONE, exact(along), (FBig::ONE - exact(along)) * exact(across));
                        DVector::from_iterator(coordinates.len(), coordinates.iter().map(rounded))
                    },
                );
                (coordinates, mass([*area, (1.0 - along, 0)]))
            }
            Self::Spherical(rotation) => {
                let ((radius, height), (sideways, forward)) = (nodes[0].0.sin_cos(), nodes[1].0.sin_cos());
                let direction = Vector3::new(radius * forward, radius * sideways, height);
                (DVector::from_column_slice(rotation.as_ref().map_or(direction, |rotation| rotation.transform_vector(&direction)).as_slice()), (radius, 0))
            }
        }
    }
}

struct Piece<'chart, T> {
    chart: &'chart Chart,
    bounds: NEVec<RangeInclusive<f64>>,
    depth: usize,
    estimate: DVector<T>,
}

struct Refinement<'chart, T> {
    pieces: BTreeMap<(NotNan<f64>, usize, usize), Piece<'chart, T>>,
    integral: Integral<T>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn exact(value: f64) -> FBig<HalfEven> {
    let (mantissa, exponent, sign) = value.integer_decode();
    FBig::from_repr_const(Repr::new(IBig::from(mantissa) * sign, isize::from(exponent)))
}

fn rounded(precise: &FBig<HalfEven>) -> f64 { precise.to_f64().value() }

fn mass(factors: impl IntoIterator<Item = (f64, isize)>) -> (f64, isize) {
    factors.into_iter().fold((1.0, 0_isize), |(mantissa, exponent), (factor, shift)| {
        let (factor, carry) = frexp(factor);
        let (mantissa, offset) = frexp(mantissa * factor);
        (mantissa, exponent + shift + carry.strict_cast::<isize>() + offset.strict_cast::<isize>())
    })
}

fn half_width(start: f64, last: f64) -> (f64, (f64, isize)) {
    match last - start {
        width if width.is_finite() => {
            let (mantissa, exponent) = frexp(width);
            (width / 2.0, (mantissa, (exponent - 1).strict_cast::<isize>()))
        }
        _ => {
            let half = last / 2.0 - start / 2.0;
            let (mantissa, exponent) = frexp(half);
            (half, (mantissa, exponent.strict_cast::<isize>()))
        }
    }
}

fn magnitude<T>(values: &DVector<T>, norm: &impl Fn(&T) -> f64) -> f64
where T: DualNum<Primitive = f64> {
    values.iter().map(norm).fold(0.0, f64::maximum)
}

fn converged<T>(Integral { estimate, error, .. }: &Integral<T>, settings: Settings, norm: &impl Fn(&T) -> f64) -> bool
where T: DualNum<Primitive = f64> {
    let size = magnitude(estimate, norm);
    size.is_finite() && *error <= settings.absolute.map_or_default(f64::from).max(settings.relative.get() * size)
}

fn accepted<T>(integral: Integral<T>, settings: Settings, norm: &impl Fn(&T) -> f64) -> Result<Integral<T>, AnalysisError>
where T: DualNum<Primitive = f64> {
    converged(&integral, settings, norm).ok_or_else(|| AnalysisError::Integral { estimate: magnitude(&integral.estimate, norm), error: integral.error }).map(|()| integral)
}

fn summed<T>(
    outputs: usize,
    nodes: impl IntoIterator<Item = (DVector<T>, (f64, isize))>,
    interval: impl Fn() -> Vec<RangeInclusive<f64>>,
    norm: &impl Fn(&T) -> f64,
) -> Result<DVector<T>, AnalysisError>
where
    T: DualNum<Primitive = f64>,
{
    let (low, high) = (f64::MIN_EXP.strict_cast::<isize>(), (f64::MAX_EXP - 1).strict_cast::<isize>());
    let sum = nodes.into_iter().try_fold(DVector::<T>::zeros(outputs), |sum, (output, weight)| {
        (output.len() == outputs).ok_or(AnalysisError::Shape { input: Input::Integrand, expected: outputs, found: output.len() })?;
        magnitude(&output, norm).is_finite().ok_or_else(|| AnalysisError::Function { interval: interval() })?;
        Ok::<_, AnalysisError>(
            sum + iter::successors(Some(weight), |&(_, rest)| Some((1.0, rest - rest.clamp(low, high))).filter(|&(_, next)| next != 0)).fold(output, |values, (mantissa, rest)| {
                let factor = mantissa * (rest.clamp(low, high) as f64).exp2();
                values.apply_into(|value| *value *= factor)
            }),
        )
    })?;
    magnitude(&sum, norm).is_finite().ok_or_else(|| AnalysisError::Function { interval: interval() }).map(|()| sum)
}

pub fn integrate<F, T, I>(integrand: F, parts: I, settings: Settings, norm: impl Fn(&T) -> f64) -> Result<Integral<T>, NEVec<AnalysisError>>
where
    F: Fn(DVectorView<'_, f64>) -> DVector<T>,
    T: DualNum<Primitive = f64>,
    I: IntoNonEmptyIterator<Item = Domain>,
{
    fn split<'chart, T>(
        piece: &Piece<'chart, T>,
        measured: &impl Fn(&Chart, &NEVec<RangeInclusive<f64>>) -> Result<(DVector<T>, usize), AnalysisError>,
        norm: &impl Fn(&T) -> f64,
    ) -> Result<([Piece<'chart, T>; 2], Integral<T>), NEVec<AnalysisError>>
    where
        T: DualNum<Primitive = f64>,
    {
        let axis = piece.depth % piece.bounds.len();
        let (left, right) = piece
            .bounds
            .nonempty_iter()
            .enumerate()
            .map(|(index, &bounds)| {
                let middle = f64::midpoint(bounds.start, bounds.last);
                if index == axis { (RangeInclusive { last: middle, ..bounds }, RangeInclusive { start: middle, ..bounds }) } else { (bounds, bounds) }
            })
            .unzip();
        Validated::from(measured(piece.chart, &left))
            .map2(Validated::from(measured(piece.chart, &right)), |(left_estimate, left_count), (right_estimate, right_count)| {
                let total = &left_estimate + &right_estimate;
                let error = magnitude(&(&piece.estimate - &total), norm);
                let child = |bounds, estimate| Piece { chart: piece.chart, bounds, depth: piece.depth + 1, estimate };
                ([child(left, left_estimate), child(right, right_estimate)], Integral { estimate: total, error, evaluations: left_count.saturating_add(right_count) })
            })
            .ok()
    }
    fn insert<'chart, T>(
        Refinement { mut pieces, integral: Integral { estimate, error, evaluations } }: Refinement<'chart, T>,
        index: usize,
        (halves, part): ([Piece<'chart, T>; 2], Integral<T>),
        parent: Option<(NotNan<f64>, Piece<'chart, T>)>,
        norm: &impl Fn(&T) -> f64,
    ) -> Result<Refinement<'chart, T>, AnalysisError>
    where
        T: DualNum<Primitive = f64>,
    {
        let share = NotNan::new(part.error / 2.0).map_err(|FloatIsNan| AnalysisError::Integral { estimate: magnitude(&estimate, norm), error: part.error })?;
        let (released, estimate) = match parent {
            Some((held, piece)) => (held.into_inner(), estimate - piece.estimate),
            None => (0.0, estimate),
        };
        pieces.extend(iter::zip(0.., halves).map(|(side, piece)| ((share, index, side), piece)));
        Ok(Refinement { pieces, integral: Integral { estimate: estimate + part.estimate, error: error - released + part.error, evaluations: evaluations.saturating_add(part.evaluations) } })
    }
    let parts = parts.into_nonempty_iter().collect::<NEVec<_>>();
    parts
        .iter()
        .filter_map(|part| match part {
            Domain::Triangle(vertices) => Some(vertices),
            Domain::Box(_) | Domain::Hemisphere(_) | Domain::Sphere => None,
        })
        .flat_map(|vertices| refused_sites(vertices, |coordinate: &f64| coordinate.is_finite()))
        .collect::<Validated<(), _>>()
        .ok()?;
    let (charts, spans): (NEVec<_>, NEVec<_>) = parts
        .into_nonempty_iter()
        .map(|domain| match domain {
            Domain::Box(bounds) => (Chart::Cartesian, bounds.into_nonempty_iter().map(Bounds::into_inner).collect::<NEVec<_>>()),
            Domain::Triangle(vertices) => {
                let precise = vertices.map(exact);
                let origin = precise.column(0);
                let affine = MatrixXx3::from_columns(&[origin.clone_owned(), precise.column(1) - &origin, precise.column(2) - &origin]);
                let (first, second) = (affine.column(1), affine.column(2));
                let determinant = first.dot(&first) * second.dot(&second) - first.dot(&second).sqr();
                let context = Context::<HalfEven>::new(f64::MANTISSA_DIGITS.strict_cast::<usize>());
                let area = context.unwrap_fp(context.sqrt(determinant.repr()));
                let exponent = area.repr().exponent() + area.repr().significand().bit_len().strict_cast::<isize>();
                let area = ((area >> exponent).to_f64().value(), exponent);
                let coordinates = MatrixXx3::from_iterator(affine.nrows(), affine.iter().map(rounded));
                let affine = if coordinates.iter().all(|coordinate| coordinate.is_finite()) { Either::Left(coordinates) } else { Either::Right(affine) };
                (Chart::Triangle { affine, area }, nev![RangeInclusive { start: 0.0, last: 1.0 }; 2])
            }
            Domain::Hemisphere(axis) =>
                (Chart::Spherical(Some(Rotation3::rotation_between(&Vector3::z(), &axis.into_inner()).unwrap_or_else(|| Rotation3::from_axis_angle(&Vector3::x_axis(), PI)))), nev![
                    RangeInclusive { start: 0.0, last: FRAC_PI_2 },
                    RangeInclusive { start: 0.0, last: TAU }
                ]),
            Domain::Sphere => (Chart::Spherical(None), nev![RangeInclusive { start: 0.0, last: PI }, RangeInclusive { start: 0.0, last: TAU }]),
        })
        .unzip();
    let rule = GaussLegendre::new(settings.degree.get()).map_err(AnalysisError::from)?;
    let outputs = {
        let (mapping, bounds) = (charts.first(), spans.first());
        let nodes = bounds.iter().map(|range| (f64::midpoint(range.start, range.last), (1.0, 0))).collect::<Vec<_>>();
        let (origin, _) = mapping.point(&nodes);
        let probe = integrand(origin.column(0));
        magnitude(&probe, &norm).is_finite().ok_or_else(|| AnalysisError::Function { interval: bounds.iter().copied().collect() })?;
        probe.len()
    };
    let measured = |mapping: &Chart, bounds: &NEVec<RangeInclusive<f64>>| -> Result<(DVector<T>, usize), AnalysisError> {
        let nodes = bounds
            .iter()
            .map(|&RangeInclusive { start, last }| {
                let (middle, (half, width)) = (f64::midpoint(start, last), half_width(start, last));
                iter::zip(rule.nodes(), rule.weights()).map(move |(&node, &weight)| (half.mul_add(node, middle), mass([(weight, 0), width])))
            })
            .multi_cartesian_product()
            .map(|nodes| {
                let (point, jacobian) = mapping.point(&nodes);
                (integrand(point.column(0)), mass(nodes.iter().map(|&(_, weight)| weight).chain(iter::once(jacobian))))
            });
        summed(outputs, nodes, || bounds.iter().copied().collect(), &norm).map(|sum| (sum, iter::repeat_n(rule.order(), bounds.len().get()).fold(1, usize::saturating_mul)))
    };
    let refinement = joined(iter::zip(&charts, spans).map(|(mapping, bounds)| {
        let (estimate, whole) = measured(mapping, &bounds)?;
        split(&Piece { chart: mapping, bounds, depth: 0, estimate }, &measured, &norm).map(|(halves, part)| (halves, Integral { evaluations: part.evaluations.saturating_add(whole), ..part }))
    }))?
    .into_iter()
    .enumerate()
    .try_fold(Refinement { pieces: BTreeMap::new(), integral: Integral { estimate: DVector::zeros(outputs), error: 0.0, evaluations: 1 } }, |state, (index, subdivision)| {
        insert(state, index, subdivision, None, &norm)
    })?;
    let Refinement { integral, .. } = (refinement.pieces.len()..settings.limit.get())
        .try_fold(refinement, |mut state, index| match state.pieces.pop_last() {
            Some(((share, ..), piece)) if !converged(&state.integral, settings, &norm) => split(&piece, &measured, &norm)
                .and_then(|subdivision| insert(state, index, subdivision, Some((share, piece)), &norm).map_err(NEVec::from))
                .map_or_else(|errors| ControlFlow::Break(Err(errors)), ControlFlow::Continue),
            Some(_) | None => ControlFlow::Break(Ok(state)),
        })
        .map_continue(Ok)
        .into_value()?;
    accepted(integral, settings, &norm).map_err(NEVec::from)
}

pub fn weighted<F, T>(integrand: F, weighting: Weight, settings: Settings, norm: impl Fn(&T) -> f64) -> Result<Integral<T>, AnalysisError>
where
    F: Fn(f64) -> DVector<T>,
    T: DualNum<Primitive = f64>,
{
    let (span, (half, extent), middle) = match weighting {
        Weight::Jacobi { interval, .. } => (interval.into_inner(), half_width(interval.start, interval.last), f64::midpoint(interval.start, interval.last)),
        Weight::Laguerre { .. } => (RangeInclusive { start: 0.0, last: f64::INFINITY }, (1.0, (1.0, 0)), 0.0),
        Weight::Hermite => (RangeInclusive { start: f64::NEG_INFINITY, last: f64::INFINITY }, (1.0, (1.0, 0)), 0.0),
    };
    let measured = |degree: NonZero<usize>, width: Option<usize>| -> Result<(DVector<T>, usize), AnalysisError> {
        let summed_over = |QuadratureRule { nodes, weights }: &QuadratureRule<f64>| {
            let mut evaluated = iter::zip(nodes, weights).map(|(&node, &weight)| (integrand(node.mul_add(half, middle)), mass([(weight, 0), extent]))).peekable();
            let width = match (width, evaluated.peek()) {
                (Some(width), _) => width,
                (None, Some((first, _))) => first.len(),
                (None, None) => 0,
            };
            summed(width, evaluated, || vec![span], &norm).map(|sum| (sum, degree.get()))
        };
        match weighting {
            Weight::Jacobi { alpha, beta, .. } => summed_over(GaussJacobi::new(degree.get(), alpha.into_inner(), beta.into_inner())?.rule()),
            Weight::Laguerre { alpha } => summed_over(GaussLaguerre::new(degree.get(), alpha.into_inner())?.rule()),
            Weight::Hermite => summed_over(GaussHermite::new(degree.get())?.rule()),
        }
    };
    let ceiling = settings.degree.get().saturating_mul(settings.limit.get());
    let doubled = |degree: &NonZero<usize>| degree.checked_mul(const { NonZero::new(2).unwrap() }).filter(|next| next.get() <= ceiling);
    let (coarse, cost) = measured(settings.degree, None)?;
    iter::successors(doubled(&settings.degree), doubled)
        .try_fold(Integral { estimate: coarse, error: f64::INFINITY, evaluations: cost }, |current, degree| {
            match measured(degree, Some(current.estimate.len())).map(|(estimate, count)| {
                let error = magnitude(&(&current.estimate - &estimate), &norm);
                Integral { estimate, error, evaluations: current.evaluations.saturating_add(count) }
            }) {
                Err(error) => ControlFlow::Break(Err(error)),
                Ok(next) if converged(&next, settings, &norm) => ControlFlow::Break(Ok(next)),
                Ok(next) => ControlFlow::Continue(next),
            }
        })
        .map_continue(|last| accepted(last, settings, &norm))
        .into_value()
}
