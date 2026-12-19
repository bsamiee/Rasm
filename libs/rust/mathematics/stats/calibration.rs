use core::cell::{Cell, LazyCell};
use core::cmp::Ordering;
use core::fmt::Debug;
use core::iter;
use core::ops::ControlFlow;
use std::collections::HashMap;

use average::{Mean, Variance};
use itertools::Itertools as _;
use nalgebra::{DMatrix, DMatrixView};
use nonempty_collections::{NEBTreeMap, NEVec, NonEmptyIterator as _};
use num_complex::Complex64;
use nuts_rs::{Chain as _, CpuLogpFunc, CpuMath, CpuMathError, EuclideanAdaptOptions, HasDims, NutsSettings, Progress, Settings};
use rand::rngs::ChaCha8Rng;
use rand_core::{Rng, SeedableRng as _};
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use rustfft::FftPlanner;
use serde_core::Serialize;
use statrs::distribution::{ContinuousCDF as _, Normal};
use statrs::statistics::{Data, OrderStatistics as _, RankTieBreaker};
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use crate::{Bounds, Moment, Sample, StatsError};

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
                *slope = slope.mul_add(jacobian.exp(), change);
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
        .map(|(expected, found)| (expected == found).ok_or(StatsError::Shape { expected, found }))
        .into_iter()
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
    let constrain = |(z, &(bounds, log_span)): (f64, &(Bounds, f64))| bounded(z, bounds, log_span).0;
    positions
        .into_par_iter()
        .map(|(chain, position)| -> Result<Trace, StatsError> {
            let failed = |source| StatsError::Sampler { chain, source };
            let mut rng = ChaCha8Rng::seed_from_u64(settings.seed());
            rng.set_stream(chain);
            let posterior = Posterior { coordinates: &coordinates, density: &density, constrained: vec![0.0; dimensions], jacobians: vec![(0.0, 0.0); dimensions] };
            let mut sampler = settings.new_chain(chain, CpuMath::new(posterior), &mut rng).map_err(failed)?;
            sampler.set_position(&position).map_err(failed)?;
            let mut draws = Vec::new();
            let progress = iter::repeat_with(|| sampler.draw().map_err(failed)).take(settings.hint_num_tune().saturating_add(settings.hint_num_draws())).process_results(|drawn| {
                drawn
                    .take_while_inclusive(|(_, progress)| stop(progress).is_continue())
                    .filter(|(_, progress)| !progress.tuning)
                    .map(|(draw, progress)| {
                        draws.extend(iter::zip(draw, &coordinates).map(constrain));
                        progress
                    })
                    .collect::<Vec<_>>()
            })?;
            Ok(Trace { draws: DMatrix::from_vec(dimensions, progress.len(), draws), progress })
        })
        .collect::<Validated<Vec<Trace>, StatsError>>()
        .ok()
}

fn bounded(z: f64, bounds: Bounds, log_span: f64) -> (f64, f64, f64) {
    let magnitude = z.abs();
    let odds = (-magnitude).exp();
    let denominator = 1.0 + odds;
    let [rising, falling] = if z.is_sign_negative() { [odds, 1.0] } else { [1.0, odds] }.map(|side| side / denominator);
    (rising.mul_add(bounds.last, falling * bounds.start).clamp(bounds.start.next_up(), bounds.last.next_down()), log_span - odds.ln_1p().mul_add(2.0, magnitude), falling - rising)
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
    let [split_length, size, bins] = [half, half * chains, padded].map(|count| count as f64);
    let normal = Normal::standard();
    let scores = |data: &mut Data<Vec<f64>>| data.ranks(RankTieBreaker::Average).into_iter().map(|rank| normal.inverse_cdf((rank - 0.375) / (size + 0.25))).collect::<Vec<_>>();
    let split = |values: Vec<f64>| {
        let moments = values.chunks_exact(half).map(|chain| chain.iter().collect::<Variance>()).collect::<Vec<_>>();
        let within = moments.iter().map(Variance::sample_variance).collect::<Mean>().mean();
        let plus = within.mul_add((split_length - 1.0) / split_length, moments.iter().map(Variance::mean).collect::<Variance>().sample_variance());
        (Some((plus / within).sqrt()).filter(|rhat| !rhat.is_nan()), (within > 0.0).then_some((values, moments, within, plus)))
    };
    let transform = LazyCell::new(|| FftPlanner::<f64>::new().plan_fft_forward(padded));
    let squared_spectrum = |centered: &DMatrix<f64>| {
        let [mut buffer, mut power] = core::array::from_fn(|_| vec![Complex64::ZERO; padded]);
        let mut scratch = vec![Complex64::ZERO; transform.get_inplace_scratch_len()];
        centered.column_iter().for_each(|chain| {
            buffer.iter_mut().set_from(chain.iter().copied().map(Complex64::from).chain(iter::repeat(Complex64::ZERO)));
            transform.process_with_scratch(&mut buffer, &mut scratch);
            iter::zip(&mut power, &buffer).for_each(|(sum, sample)| sum.re += sample.norm_sqr());
        });
        transform.process_with_scratch(&mut power, &mut scratch);
        power
    };
    let ess = |(values, moments, within, plus): (Vec<f64>, Vec<Variance>, f64, f64)| {
        let mut centered = DMatrix::from_vec(half, chains, values);
        centered.column_iter_mut().zip(moments).for_each(|(mut chain, moment)| chain.add_scalar_mut(-moment.mean()));
        let spectrum = LazyCell::new(|| squared_spectrum(&centered));
        let autocorrelation = |lag: usize| {
            let lagged = match lag.cmp(&stages) {
                Ordering::Less | Ordering::Equal => centered.rows_range(..half - lag).dot(&centered.rows_range(lag..)),
                Ordering::Greater => spectrum[lag].re / bins,
            };
            1.0 - (within - lagged / size) / plus
        };
        let pairs = iter::once(1.0 + autocorrelation(1))
            .chain((1..half / 2).map(|pair| autocorrelation(pair * 2) + autocorrelation(pair * 2 + 1)))
            .scan(f64::INFINITY, |floor, sum| {
                *floor = floor.min(sum);
                (sum > 0.0).then_some(*floor)
            })
            .sum::<f64>();
        size / 2.0_f64.mul_add(pairs, -1.0).max(size.log10().recip())
    };
    space
        .keys()
        .enumerate()
        .map(|(dimension, key)| {
            let values = traces
                .iter()
                .enumerate()
                .cartesian_product(iter::chain(0..half, length - half..length))
                .map(|((trace, Trace { draws, .. }), draw)| Some(draws[(dimension, draw)]).filter(|value| value.is_finite()).ok_or(StatsError::Draw { trace, dimension, draw }))
                .collect::<Result<Vec<_>, _>>()?;
            let mut ordered = Data::new(values.clone());
            let (rhat, bulk) = split(scores(&mut ordered));
            let [low, median, high] = [0.05, 0.5, 0.95].map(|tail| ordered.quantile(tail));
            let (folded, _) = split(scores(&mut Data::new(values.iter().map(|value| (value - median).abs()).collect())));
            let [below, above] = [low, high].map(|quantile| split(values.iter().map(|&value| f64::from(value <= quantile)).collect()).1.map_or(0.0, ess));
            Ok((key, Convergence { rhat: rhat.map_or(f64::INFINITY, |rhat| folded.map_or(rhat, |folded| rhat.max(folded))), ess_bulk: bulk.map_or(0.0, ess), ess_tail: below.min(above) }))
        })
        .collect()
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
    let correction = count / (count - f64::from(parameters));
    Ok(Fit { nmbe: residuals.mean() / scale * correction, cv_rmse: squares.mean().sqrt() / scale * correction.sqrt(), non_finite: inspected.get() - measurements.len() })
}
