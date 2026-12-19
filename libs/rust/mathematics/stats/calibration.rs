use core::cell::{Cell, LazyCell};
use core::fmt::Debug;
use core::iter;
use core::ops::ControlFlow;
use std::collections::HashMap;

use average::{Mean, Variance};
use itertools::{EitherOrBoth, Itertools as _};
use nalgebra::{DMatrix, DMatrixView};
use nonempty_collections::{NEBTreeMap, NEVec, NonEmptyIterator as _};
use num_complex::Complex64;
use nuts_rs::{Chain as _, CpuLogpFunc, CpuMath, CpuMathError, EuclideanAdaptOptions, HasDims, LogpError, NutsSettings, Progress, Settings};
use rand::rngs::ChaCha8Rng;
use rand_core::{Rng, SeedableRng as _};
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use rustfft::{Fft, FftPlanner};
use serde_core::Serialize;
use statrs::distribution::{ContinuousCDF as _, Normal};
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use crate::descriptive::type8;
use crate::errors::{Moment, Sample};
use crate::{Bounds, StatsError};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Trace {
    pub draws: DMatrix<f64>,
    pub progress: Vec<Progress>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Convergence {
    pub rhat: f64,
    pub ess_bulk: f64,
    pub ess_tail: f64,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Fit {
    pub nmbe: f64,
    pub cv_rmse: f64,
    pub non_finite: u64,
}

impl Fit {
    #[must_use]
    pub const fn within(self, nmbe: StrictlyPositiveFinite, cv_rmse: StrictlyPositiveFinite) -> bool { self.nmbe.abs() <= nmbe.get() && self.cv_rmse <= cv_rmse.get() }
}

struct Posterior<'call, F> {
    coordinates: &'call [(Bounds, f64)],
    density: &'call F,
    constrained: Vec<f64>,
    jacobians: Vec<(f64, f64)>,
}

impl LogpError for StatsError {
    fn is_recoverable(&self) -> bool { matches!(self, Self::NotFinite) }
}

impl<F> HasDims for Posterior<'_, F>
where F: Fn(&[f64], &mut [f64]) -> f64
{
    fn dim_sizes(&self) -> HashMap<String, u64> { HashMap::from([(String::from("unconstrained_parameter"), self.dim().strict_cast::<u64>())]) }
}

impl<F> CpuLogpFunc for Posterior<'_, F>
where F: Fn(&[f64], &mut [f64]) -> f64
{
    type LogpError = StatsError;
    type FlowParameters = ();
    type ExpandedVector = ();

    fn dim(&self) -> usize { self.coordinates.len() }

    fn logp(&mut self, position: &[f64], gradient: &mut [f64]) -> Result<f64, Self::LogpError> {
        itertools::izip!(position, self.coordinates, &mut self.constrained, &mut self.jacobians).for_each(|(&z, &(bounds, log_span), slot, jacobians)| {
            let (x, jacobian, change) = bounded(z, bounds, log_span);
            *slot = x;
            *jacobians = (jacobian, change);
        });
        let density = (self.density)(&self.constrained, gradient);
        iter::zip(gradient, &self.jacobians)
            .try_fold(0.0_f64, |total, (slope, &(jacobian, change))| {
                *slope = match jacobian.exp() {
                    scale if scale.is_normal() => slope.mul_add(scale, change),
                    _ => (slope.abs().ln() + jacobian).exp().copysign(*slope) + change,
                };
                slope.is_finite().then_some(total + jacobian)
            })
            .map(|jacobian| density + jacobian)
            .filter(|logp| logp.is_finite())
            .ok_or(StatsError::NotFinite)
    }

    fn expand_vector<R>(&mut self, _rng: &mut R, _array: &[f64]) -> Result<Self::ExpandedVector, CpuMathError>
    where R: Rng + ?Sized {
        Ok(())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POSTERIOR]

pub fn calibrate<K, F, S, M>(
    space: &NEBTreeMap<K, Bounds>,
    settings: &NutsSettings<EuclideanAdaptOptions<M>>,
    starts: DMatrixView<'_, f64>,
    density: F,
    stop: S,
) -> Result<Vec<Trace>, NEVec<StatsError>>
where
    F: Fn(&[f64], &mut [f64]) -> f64 + Sync,
    S: Fn(&Progress) -> ControlFlow<()> + Sync,
    M: Debug + Default + Copy + Serialize,
    NutsSettings<EuclideanAdaptOptions<M>>: Settings,
{
    Settings::validate(settings).map_err(StatsError::Settings)?;
    let dimensions = space.len().get();
    [(dimensions, starts.nrows()), (settings.num_chains(), starts.ncols())]
        .into_iter()
        .map(|(expected, found)| (expected == found).ok_or(StatsError::Shape { expected, found }))
        .collect::<Validated<(), StatsError>>()
        .ok()?;
    let positions = iter::zip(0_u64.., starts.column_iter())
        .map(|(chain, start)| {
            iter::zip(start, space.values())
                .enumerate()
                .map(|(dimension, (&x, bounds))| (bounds.start < x && x < bounds.last).then(|| (x - bounds.start).ln() - (bounds.last - x).ln()).ok_or(StatsError::Start { chain, dimension }))
                .collect::<Validated<Vec<f64>, StatsError>>()
                .map(|position| (chain, position))
        })
        .collect::<Validated<Vec<_>, StatsError>>()
        .ok()?;
    let coordinates = space.values().into_iter().map(|&bounds| (bounds, (bounds.last - bounds.start).ln())).collect::<Vec<_>>();
    let span = settings.hint_num_tune().saturating_add(settings.hint_num_draws());
    positions
        .into_par_iter()
        .map(|(chain, position)| -> Result<Trace, StatsError> {
            let failed = |source| StatsError::Sampler { chain, source };
            let mut rng = ChaCha8Rng::seed_from_u64(settings.seed());
            rng.set_stream(chain);
            let posterior = Posterior { coordinates: &coordinates, density: &density, constrained: vec![0.0; dimensions], jacobians: vec![(0.0, 0.0); dimensions] };
            let mut sampler = settings.new_chain(chain, CpuMath::new(posterior), &mut rng).map_err(failed)?;
            sampler.set_position(&position).map_err(failed)?;
            iter::repeat_with(|| sampler.draw().map_err(failed)).take(span).process_results(|drawn| retained(drawn, &coordinates, &stop))
        })
        .collect::<Validated<Vec<Trace>, StatsError>>()
        .ok()
}

fn retained(draws: impl Iterator<Item = (Box<[f64]>, Progress)>, coordinates: &[(Bounds, f64)], stop: impl Fn(&Progress) -> ControlFlow<()>) -> Trace {
    let dimensions = coordinates.len();
    let mut samples = Vec::new();
    let progress: Vec<_> = draws
        .take_while_inclusive(|(_, progress)| stop(progress).is_continue())
        .filter(|(_, progress)| !progress.tuning)
        .scan(None::<Box<[f64]>>, |previous, (draw, progress)| {
            match previous.as_deref() {
                Some(prior) if iter::zip(prior, &draw).all(|(left, right)| left.to_bits() == right.to_bits()) => samples.extend_from_within(samples.len() - dimensions..),
                _ => {
                    samples.extend(iter::zip(&draw, coordinates).map(|(&z, &(bounds, log_span))| bounded(z, bounds, log_span).0));
                    *previous = Some(draw);
                }
            }
            Some(progress)
        })
        .collect();
    Trace { draws: DMatrix::from_vec(dimensions, progress.len(), samples), progress }
}

fn bounded(z: f64, bounds: Bounds, log_span: f64) -> (f64, f64, f64) {
    let magnitude = z.abs();
    let odds = (-magnitude).exp();
    let log_denominator = odds.ln_1p();
    let (edge, opposite) = match z {
        value if value.is_sign_negative() => (bounds.start, bounds.last),
        _ => (bounds.last, bounds.start),
    };
    let x = match odds {
        odds if odds.is_normal() => {
            let tail = odds / (1.0 + odds);
            tail.mul_add(opposite, (1.0 - tail) * edge)
        }
        _ => edge + (log_span - magnitude - log_denominator).exp().copysign(opposite - edge),
    };
    (x.clamp(bounds.start.next_up(), bounds.last.next_down()), log_span - log_denominator.mul_add(2.0, magnitude), (-0.5 * z).tanh())
}

// --- [DIAGNOSTICS]

pub fn convergence<'space, K>(space: &'space NEBTreeMap<K, Bounds>, traces: &[Trace]) -> Result<NEBTreeMap<&'space K, Convergence>, StatsError>
where K: Ord {
    let dimensions = space.len().get();
    let length = traces
        .iter()
        .map(|Trace { draws, .. }| (draws.nrows() == dimensions).then_some(draws.ncols()).ok_or(StatsError::Shape { expected: dimensions, found: draws.nrows() }))
        .process_results(|lengths| lengths.min().unwrap_or_default())?;
    let half = length / 2;
    (half >= 2).ok_or(StatsError::Degenerate { found: length, sample: Sample::Draws })?;
    let chains = traces.len() * 2;
    let padded = (half * 2 - 1).next_power_of_two();
    let stages = padded.ilog2().strict_cast::<usize>();
    let total = half * chains;
    let size = total as f64;
    let split = |scores: &mut [f64]| {
        let (within, between): (Mean, Variance) = scores
            .chunks_exact_mut(half)
            .map(|chain| {
                let moments = chain.iter().collect::<Variance>();
                chain.iter_mut().for_each(|draw| *draw -= moments.mean());
                (moments.sample_variance(), moments.mean())
            })
            .collect();
        let within = within.mean();
        (within, within.mul_add((half - 1) as f64 / half as f64, between.sample_variance()))
    };
    let mut workspace = None;
    let mut effective = |values: &[f64], (within, plus)| {
        let centered = DMatrixView::from_slice(values, half, chains);
        let workspace = &mut workspace;
        let spectrum = LazyCell::new(move || {
            let (fft, storage) = workspace.get_or_insert_with(|| {
                let fft = FftPlanner::<f64>::new().plan_fft_forward(padded);
                let storage = vec![Complex64::ZERO; 2 * padded + fft.get_inplace_scratch_len()];
                (fft, storage)
            });
            let (power, work) = storage.split_at_mut(padded);
            let (buffer, scratch) = work.split_at_mut(padded);
            power.fill(Complex64::ZERO);
            values.chunks_exact(2 * half).for_each(|pair| add_power(fft.as_ref(), pair, buffer, power, scratch));
            fft.process_with_scratch(power, scratch);
            &*power
        });
        let autocorrelation = |lag: usize| {
            let lagged = match lag {
                lag if lag <= stages => centered.rows_range(..half - lag).dot(&centered.rows_range(lag..)),
                lag => spectrum[lag].re / padded as f64,
            };
            (plus - within + lagged / size) / plus
        };
        match within {
            variance if variance > 0.0 => {
                let pairs =
                    iter::once(1.0).chain((1..half).map(autocorrelation)).tuples().take(half / 2).map(|(even, odd)| even + odd).take_while(|&pair| pair > 0.0).scan(f64::INFINITY, |minimum, pair| {
                        *minimum = minimum.min(pair);
                        Some(*minimum)
                    });
                size / 2.0_f64.mul_add(pairs.sum::<f64>(), -1.0).max(size.log10().recip())
            }
            _ => 0.0,
        }
    };
    let mut sorted = Vec::with_capacity(total);
    let mut centered = vec![0.0; total];
    space
        .keys()
        .enumerate()
        .map(|(dimension, key)| {
            sorted.clear();
            traces
                .iter()
                .enumerate()
                .cartesian_product(iter::chain(0..half, length - half..length))
                .enumerate()
                .map(|(index, ((trace, Trace { draws, .. }), draw))| {
                    let value = draws[(dimension, draw)];
                    value.is_finite().then_some((index, value)).ok_or(StatsError::Draw { trace, dimension, draw })
                })
                .process_results(|draws| sorted.extend(draws))?;
            sorted.sort_unstable_by(|(_, left), (_, right)| left.total_cmp(right));
            let tied = |left: &(usize, f64), right: &(usize, f64)| left.1.partial_cmp(&right.1).is_some_and(core::cmp::Ordering::is_eq);
            rank_scores(&mut centered, sorted.chunk_by(tied).map(|group| (group, &[][..])));
            let bulk = split(&mut centered);
            let ess_bulk = effective(&centered, bulk);
            let neighbors = |lower: u128, upper: u128| Some((sorted[lower.strict_cast::<usize>()].1, sorted[upper.strict_cast::<usize>()].1));
            let [low, median, high] = [0.05, 0.5, 0.95].map(|tail| type8(total.strict_cast::<u128>(), tail, neighbors).unwrap_or(f64::NAN));
            let [below, above] = [low, high].map(|quantile| {
                let (inside, outside) = sorted.split_at(sorted.partition_point(|&(_, value)| value <= quantile));
                inside.iter().for_each(|&(index, _)| centered[index] = 1.0);
                outside.iter().for_each(|&(index, _)| centered[index] = 0.0);
                let moments = split(&mut centered);
                effective(&centered, moments)
            });
            let scale = match (sorted[0].1 - median).abs().max((sorted[total - 1].1 - median).abs()) {
                f64::INFINITY => 0.5,
                _ => 1.0,
            };
            sorted.iter_mut().for_each(|(_, value)| *value = value.mul_add(scale, -median * scale));
            let split_at = sorted.partition_point(|&(_, value)| value.is_sign_negative());
            let (left, right) = sorted.split_at(split_at);
            let folded = left.chunk_by(tied).rev().merge_join_by(right.chunk_by(tied), |left, right| (-left[0].1).total_cmp(&right[0].1)).map(EitherOrBoth::or_default);
            rank_scores(&mut centered, folded);
            let [bulk_rhat, folded_rhat] = [bulk, split(&mut centered)].map(|(within, plus)| (plus / within).sqrt());
            let rhat = match bulk_rhat.max(folded_rhat) {
                value if value.is_nan() => f64::INFINITY,
                value => value,
            };
            Ok((key, Convergence { rhat, ess_bulk, ess_tail: below.min(above) }))
        })
        .collect()
}

fn rank_scores<'draw>(scores: &mut [f64], groups: impl Iterator<Item = (&'draw [(usize, f64)], &'draw [(usize, f64)])>) {
    let normal = Normal::standard();
    let denominator = scores.len() as f64 + 0.25;
    groups
        .scan(0, |passed, (left, right)| {
            let start = *passed + 1;
            *passed += left.len() + right.len();
            Some((left, right, f64::midpoint(start as f64, *passed as f64)))
        })
        .for_each(|(left, right, rank)| {
            let score = normal.inverse_cdf((rank - 0.375) / denominator);
            iter::chain(left, right).for_each(|&(index, _)| scores[index] = score);
        });
}

fn add_power(fft: &dyn Fft<f64>, pair: &[f64], buffer: &mut [Complex64], power: &mut [Complex64], scratch: &mut [Complex64]) {
    let (real, imaginary) = pair.split_at(pair.len() / 2);
    let samples = iter::zip(real, imaginary).map(|(&re, &im)| Complex64::new(re, im));
    buffer.iter_mut().set_from(samples.chain(iter::repeat(Complex64::ZERO)));
    fft.process_with_scratch(buffer, scratch);
    iter::zip(power, buffer).for_each(|(sum, sample)| sum.re += sample.norm_sqr());
}

// --- [GRADING]

pub fn fit(pairs: impl IntoIterator<Item = (f64, f64)>, parameters: u32) -> Result<Fit, StatsError> {
    let inspected = Cell::new(0_u64);
    let (measurements, residuals, squares): (Mean, Mean, Mean) = pairs
        .into_iter()
        .inspect(|_| inspected.set(inspected.get() + 1))
        .filter_map(|(measured, simulated)| {
            let residual = measured - simulated;
            let squared = residual.powi(2);
            squared.is_finite().then_some((measured, residual, squared))
        })
        .collect();
    (measurements.len() > u64::from(parameters)).ok_or(StatsError::Pairs { found: measurements.len(), parameters })?;
    let scale = measurements.mean().abs();
    (scale > 0.0).ok_or(StatsError::Zero(Moment::Mean))?;
    let count = measurements.len() as f64;
    let correction = count / (measurements.len() - u64::from(parameters)) as f64;
    Ok(Fit { nmbe: residuals.mean() / scale * correction, cv_rmse: squares.mean().sqrt() / scale * correction.sqrt(), non_finite: inspected.get() - measurements.len() })
}
