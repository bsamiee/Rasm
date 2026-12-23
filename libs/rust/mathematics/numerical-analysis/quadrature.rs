use core::f64::consts::{FRAC_PI_2, PI, TAU};
use core::iter;
use core::num::NonZero;
use core::ops::ControlFlow;
use core::range::RangeInclusive;
use std::collections::BTreeMap;

use bilby::{GaussHermite, GaussJacobi, GaussLaguerre, GaussLegendre, QuadratureRule};
use dashu::base::{BitTest as _, ConversionError};
use dashu::float::round::mode::HalfEven;
use dashu::float::{Context, FBig, Repr};
use itertools::{Either, Itertools as _};
use libm::frexp;
use nalgebra::{DVector, DVectorView, MatrixXx3, Rotation3, UnitVector3, Vector3};
use nonempty_collections::{IntoNonEmptyIterator, NEVec, NonEmptyIterator as _, nev};
use num_dual::DualNum;
use ordered_float::NotNan;
use rasm_stats::Bounds;
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use crate::errors::{AnalysisError, Input, Placement, joined};
use crate::roots::TOLERANCE;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DOMAINS]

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

// --- [INTEGRALS]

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

// --- [COORDINATE_MAPS]

enum Chart {
    Cartesian,
    Triangle { affine: Either<MatrixXx3<f64>, MatrixXx3<FBig<HalfEven>>>, area: (f64, isize) },
    Spherical(Option<Rotation3<f64>>),
}

impl Chart {
    fn domain(domain: Domain) -> Result<(Self, NEVec<RangeInclusive<f64>>), NEVec<AnalysisError>> {
        Ok(match domain {
            Domain::Box(bounds) => (Self::Cartesian, bounds.into_nonempty_iter().map(Bounds::into_inner).collect()),
            Domain::Triangle(vertices) => {
                let precise = vertices
                    .iter()
                    .copied()
                    .enumerate()
                    .map(|(entry, coordinate)| {
                        exact(coordinate).ok_or_else(|| {
                            let (dimension, point) = vertices.vector_to_matrix_index(entry);
                            AnalysisError::Site { dimension, point, placement: Placement::Unrepresentable }
                        })
                    })
                    .collect::<Validated<Vec<_>, _>>()
                    .ok()?;
                let precise = MatrixXx3::from_vec(precise);
                let origin = precise.column(0);
                let (first, second) = (precise.column(1) - &origin, precise.column(2) - &origin);
                let determinant = first.dot(&first) * second.dot(&second) - first.dot(&second).sqr();
                let context = Context::<HalfEven>::new(f64::MANTISSA_DIGITS.strict_cast::<usize>());
                let area = context.unwrap_fp(context.sqrt(determinant.repr()));
                let exponent = area.repr().exponent() + area.repr().significand().bit_len().strict_cast::<isize>();
                let area = ((area >> exponent).to_f64().value(), exponent);
                let precise_affine = MatrixXx3::from_columns(&[origin.clone_owned(), first, second]);
                let coordinates = precise_affine.map(|value| value.to_f64().value());
                let affine = match coordinates {
                    finite if finite.iter().all(|coordinate| coordinate.is_finite()) => Either::Left(finite),
                    _ => Either::Right(precise_affine),
                };
                (Self::Triangle { affine, area }, nev![RangeInclusive { start: 0.0, last: 1.0 }; 2])
            }
            Domain::Hemisphere(axis) => {
                let rotation = Rotation3::rotation_between(&Vector3::z(), &axis.into_inner()).unwrap_or_else(|| Rotation3::from_axis_angle(&Vector3::x_axis(), PI));
                (Self::Spherical(Some(rotation)), nev![RangeInclusive { start: 0.0, last: FRAC_PI_2 }, RangeInclusive { start: 0.0, last: TAU }])
            }
            Domain::Sphere => (Self::Spherical(None), nev![RangeInclusive { start: 0.0, last: PI }, RangeInclusive { start: 0.0, last: TAU }]),
        })
    }

    fn dimension(&self, coordinates: usize) -> usize {
        match self {
            Self::Cartesian => coordinates,
            Self::Triangle { affine: Either::Left(affine), .. } => affine.nrows(),
            Self::Triangle { affine: Either::Right(affine), .. } => affine.nrows(),
            Self::Spherical(_) => 3,
        }
    }

    fn locate(&self, nodes: &[(f64, (f64, isize))], point: &mut DVector<f64>) -> Option<(f64, isize)> {
        Some(match self {
            Self::Cartesian => {
                iter::zip(point.iter_mut(), nodes).for_each(|(coordinate, &(node, _))| *coordinate = node);
                (1.0, 0)
            }
            Self::Triangle { affine, area } => {
                let (along, across) = (nodes[0].0, nodes[1].0);
                match affine {
                    Either::Left(affine) => point.iter_mut().enumerate().for_each(|(row, coordinate)| {
                        *coordinate = affine[(row, 2)].mul_add((1.0 - along) * across, affine[(row, 1)].mul_add(along, affine[(row, 0)]));
                    }),
                    Either::Right(affine) => {
                        let (along, across) = (exact(along)?, exact(across)?);
                        let precise = affine * Vector3::new(FBig::ONE, along.clone(), (FBig::ONE - along) * across);
                        iter::zip(point.iter_mut(), precise.iter()).for_each(|(coordinate, value)| *coordinate = value.to_f64().value());
                    }
                }
                mass([*area, (1.0 - along, 0)])
            }
            Self::Spherical(rotation) => {
                let ((radius, height), (sideways, forward)) = (nodes[0].0.sin_cos(), nodes[1].0.sin_cos());
                let direction = Vector3::new(radius * forward, radius * sideways, height);
                point.copy_from(&rotation.as_ref().map_or(direction, |rotation| rotation.transform_vector(&direction)));
                (radius, 0)
            }
        })
    }

    fn measure<T>(
        &self,
        bounds: &NEVec<RangeInclusive<f64>>,
        rule: &GaussLegendre,
        outputs: usize,
        integrand: &impl Fn(DVectorView<'_, f64>) -> DVector<T>,
        norm: &impl Fn(&T) -> f64,
    ) -> Result<DVector<T>, AnalysisError>
    where
        T: DualNum<Primitive = f64>,
    {
        let interval = || bounds.iter().copied().collect();
        let mut point = DVector::zeros(self.dimension(bounds.len().get()));
        bounds
            .iter()
            .map(|&RangeInclusive { start, last }| {
                let (middle, (half, width)) = (f64::midpoint(start, last), half_width(start, last));
                iter::zip(rule.nodes(), rule.weights()).map(move |(&node, &weight)| (half.mul_add(node, middle), mass([(weight, 0), width])))
            })
            .multi_cartesian_product()
            .map(|nodes| {
                let jacobian = self.locate(&nodes, &mut point).ok_or_else(|| AnalysisError::Function { interval: interval() })?;
                Ok::<_, AnalysisError>((integrand(point.column(0)), mass(nodes.iter().map(|&(_, weight)| weight).chain(iter::once(jacobian)))))
            })
            .process_results(|nodes| summed(Some(outputs), nodes, interval, norm))?
    }
}

// --- [REFINEMENT]

struct Piece<'chart, T> {
    chart: &'chart Chart,
    bounds: NEVec<RangeInclusive<f64>>,
    estimate: DVector<T>,
}

impl<T: DualNum<Primitive = f64>> Piece<'_, T> {
    fn bisect(
        &self,
        measured: &impl Fn(&Chart, &NEVec<RangeInclusive<f64>>) -> Result<DVector<T>, AnalysisError>,
        norm: &impl Fn(&T) -> f64,
        order: usize,
    ) -> Result<([Self; 2], Integral<T>), NEVec<AnalysisError>> {
        let evaluations = self.bounds.iter().fold(2, |cost: usize, _| cost.saturating_mul(order)).saturating_mul(self.bounds.len().get());
        self.bounds
            .nonempty_iter()
            .enumerate()
            .map(|(axis, range)| {
                let middle = f64::midpoint(range.start, range.last);
                let (mut left, mut right) = (self.bounds.clone(), self.bounds.clone());
                left[axis].last = middle;
                right[axis].start = middle;
                Validated::from(measured(self.chart, &left)).map2(Validated::from(measured(self.chart, &right)), |first, last| {
                    let estimate = &first + &last;
                    let error = magnitude(&(&self.estimate - &estimate), norm);
                    let children = [Self { chart: self.chart, bounds: left, estimate: first }, Self { chart: self.chart, bounds: right, estimate: last }];
                    (children, Integral { estimate, error, evaluations })
                })
            })
            .reduce(|left, right| {
                left.map2(right, |first, last| match first.1.error.total_cmp(&last.1.error) {
                    core::cmp::Ordering::Greater | core::cmp::Ordering::Equal => first,
                    core::cmp::Ordering::Less => last,
                })
            })
            .ok()
    }
}

struct Refinement<'chart, T> {
    pieces: BTreeMap<(NotNan<f64>, usize, usize), Piece<'chart, T>>,
    integral: Integral<T>,
}

impl<'chart, T: DualNum<Primitive = f64>> Refinement<'chart, T> {
    fn update(
        mut self,
        index: usize,
        (children, subdivision): ([Piece<'chart, T>; 2], Integral<T>),
        previous: Option<(NotNan<f64>, DVector<T>)>,
        norm: &impl Fn(&T) -> f64,
    ) -> Result<Self, AnalysisError> {
        let Integral { estimate, error, evaluations } = subdivision;
        let share = NotNan::new(error / 2.0).ok().filter(|share| share.is_finite()).ok_or_else(|| AnalysisError::Integral { estimate: magnitude(&estimate, norm), error })?;
        let (replaced, change) = match previous {
            Some((held, coarse)) => (held.into_inner(), estimate - coarse),
            None => (0.0, estimate),
        };
        self.integral.estimate += change;
        self.integral.error = (self.integral.error - replaced).max(0.0) + error;
        self.integral.evaluations = self.integral.evaluations.saturating_add(evaluations);
        self.pieces.extend(children.into_iter().enumerate().map(|(side, piece)| ((share, index, side), piece)));
        Ok(self)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INTEGRATION]

pub fn integrate<F, T, I>(integrand: F, parts: I, settings: Settings, norm: impl Fn(&T) -> f64) -> Result<Integral<T>, NEVec<AnalysisError>>
where
    F: Fn(DVectorView<'_, f64>) -> DVector<T>,
    T: DualNum<Primitive = f64>,
    I: IntoNonEmptyIterator<Item = Domain>,
{
    let charts = joined(parts.into_nonempty_iter().into_iter().map(Chart::domain))?;
    let rule = GaussLegendre::new(settings.degree.get()).map_err(AnalysisError::from)?;

    let (first, span) = &charts[0];
    let nodes = span.iter().map(|range| (f64::midpoint(range.start, range.last), (1.0, 0))).collect::<Vec<_>>();
    let refused = || AnalysisError::Function { interval: span.iter().copied().collect() };
    let mut origin = DVector::zeros(first.dimension(nodes.len()));
    first.locate(&nodes, &mut origin).ok_or_else(refused)?;
    let probe = integrand(origin.column(0));
    magnitude(&probe, &norm).is_finite().ok_or_else(refused)?;
    let outputs = probe.len();

    let order = rule.order();
    let measured = |chart: &Chart, bounds: &NEVec<RangeInclusive<f64>>| chart.measure(bounds, &rule, outputs, &integrand, &norm);
    let initial = Refinement { pieces: BTreeMap::new(), integral: Integral { estimate: DVector::zeros(outputs), error: 0.0, evaluations: 1 } };
    let refinement = joined(charts.iter().map(|(chart, bounds)| {
        let estimate = measured(chart, bounds)?;
        let (children, mut integral) = Piece { chart, bounds: bounds.clone(), estimate }.bisect(&measured, &norm, order)?;
        let evaluations = bounds.iter().fold(1_usize, |cost, _| cost.saturating_mul(order));
        integral.evaluations = integral.evaluations.saturating_add(evaluations);
        Ok((children, integral))
    }))?
    .into_iter()
    .enumerate()
    .try_fold(initial, |state, (index, part)| state.update(index, part, None, &norm))?;

    let Refinement { integral, .. } = (refinement.pieces.len()..settings.limit.get())
        .try_fold(refinement, |mut state, index| match state.pieces.last_entry() {
            Some(entry) if !converged(&state.integral, settings, &norm) => {
                let ((share, ..), piece) = entry.remove_entry();
                piece
                    .bisect(&measured, &norm, order)
                    .and_then(|part| state.update(index, part, Some((share, piece.estimate)), &norm).map_err(NEVec::from))
                    .map_or_else(|errors| ControlFlow::Break(Err(errors)), ControlFlow::Continue)
            }
            _ => ControlFlow::Break(Ok(state)),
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
            let evaluated = iter::zip(nodes, weights).map(|(&node, &weight)| (integrand(node.mul_add(half, middle)), mass([(weight, 0), extent])));
            summed(width, evaluated, || vec![span], &norm).map(|sum| (sum, nodes.len()))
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

// --- [ESTIMATES]

fn summed<T>(
    outputs: Option<usize>,
    nodes: impl IntoIterator<Item = (DVector<T>, (f64, isize))>,
    interval: impl Fn() -> Vec<RangeInclusive<f64>>,
    norm: &impl Fn(&T) -> f64,
) -> Result<DVector<T>, AnalysisError>
where
    T: DualNum<Primitive = f64>,
{
    let mut nodes = nodes.into_iter().peekable();
    let outputs = outputs.unwrap_or_else(|| nodes.peek().map_or(0, |(first, _)| first.len()));
    let (low, high) = (f64::MIN_EXP.strict_cast::<isize>(), (f64::MAX_EXP - 1).strict_cast::<isize>());
    let sum = nodes.try_fold(DVector::<T>::zeros(outputs), |sum, (output, weight)| {
        Input::Integrand.expects(outputs, output.len())?;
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

fn accepted<T>(integral: Integral<T>, settings: Settings, norm: &impl Fn(&T) -> f64) -> Result<Integral<T>, AnalysisError>
where T: DualNum<Primitive = f64> {
    converged(&integral, settings, norm).ok_or_else(|| AnalysisError::Integral { estimate: magnitude(&integral.estimate, norm), error: integral.error }).map(|()| integral)
}

fn converged<T>(Integral { estimate, error, .. }: &Integral<T>, settings: Settings, norm: &impl Fn(&T) -> f64) -> bool
where T: DualNum<Primitive = f64> {
    let size = magnitude(estimate, norm);
    size.is_finite() && error.is_finite() && *error <= settings.absolute.map_or_default(f64::from).max(settings.relative.get() * size)
}

fn magnitude<T>(values: &DVector<T>, norm: &impl Fn(&T) -> f64) -> f64
where T: DualNum<Primitive = f64> {
    values.iter().map(norm).fold(0.0, f64::maximum)
}

// --- [COORDINATES_AND_WEIGHTS]

fn exact(value: f64) -> Option<FBig<HalfEven>> {
    match Repr::try_from(value) {
        Ok(repr) if repr.is_finite() => Some(FBig::from_repr_const(repr)),
        Ok(_) | Err(ConversionError::OutOfBounds | ConversionError::LossOfPrecision) => None,
    }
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

fn mass(factors: impl IntoIterator<Item = (f64, isize)>) -> (f64, isize) {
    factors.into_iter().fold((1.0, 0_isize), |(mantissa, exponent), (factor, shift)| {
        let (factor, carry) = frexp(factor);
        let (mantissa, offset) = frexp(mantissa * factor);
        (mantissa, exponent + shift + carry.strict_cast::<isize>() + offset.strict_cast::<isize>())
    })
}
