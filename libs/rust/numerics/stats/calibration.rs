use core::cell::LazyCell;
use core::fmt::Debug;
use core::iter;
use core::ops::ControlFlow;
use std::collections::HashMap;

use average::{Mean, Variance};
use itertools::{Either, Itertools as _};
use nalgebra::{DMatrix, DMatrixView, DVector, DVectorView};
use nonempty_collections::{NEBTreeMap, NEVec, NonEmptyIterator as _};
use num_complex::Complex64;
use num_dual::DualNum;
use nuts_rs::{Chain as _, CpuLogpFunc, CpuMath, CpuMathError, EuclideanAdaptOptions, HasDims, NutsSettings, Progress, Settings};
use rand::rngs::ChaCha8Rng;
use rand::{Rng, SeedableRng as _};
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use rustfft::FftPlanner;
use serde::Serialize;
use statrs::distribution::{ContinuousCDF as _, Normal};
use statrs::statistics::{Data, OrderStatistics as _, RankTieBreaker};
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use crate::{Bounds, Moment, Sample, Space, StatsError};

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

struct Posterior<'call, K, F> {
    space: &'call Space<K>,
    density: &'call F,
    scratch: (Vec<f64>, Vec<(f64, f64, f64)>),
}

impl<K, F> HasDims for Posterior<'_, K, F>
where F: Fn(&[f64], &mut [f64]) -> f64
{
    fn dim_sizes(&self) -> HashMap<String, u64> { HashMap::from([(String::from("unconstrained_parameter"), nalgebra::convert(self.dim()))]) }
}

impl<K, F> CpuLogpFunc for Posterior<'_, K, F>
where F: Fn(&[f64], &mut [f64]) -> f64
{
    type LogpError = StatsError;
    type FlowParameters = ();
    type ExpandedVector = ();

    fn dim(&self) -> usize { self.space.len().get() }

    fn logp(&mut self, position: &[f64], gradient: &mut [f64]) -> Result<f64, Self::LogpError> {
        self.scratch.0.clear();
        self.scratch.1.clear();
        self.scratch.extend(iter::zip(position, self.space.values()).map(|(&z, bounds)| {
            let ((x, rising), (jacobian, bending)) = num_dual::first_derivative(|dual| bounded(dual, bounds), z);
            (x, (rising, bending, jacobian))
        }));
        let (constrained, slopes) = &self.scratch;
        let density = (self.density)(constrained, gradient);
        for (slope, &(rising, bending, _)) in iter::zip(&mut *gradient, slopes) {
            *slope = slope.mul_add(rising, bending);
        }
        let jacobian = iter::zip(&*gradient, slopes).try_fold(0.0_f64, |total, (slope, (_, _, jacobian))| slope.is_finite().then_some(total + jacobian));
        jacobian.map(|jacobian| density + jacobian).filter(|logp| logp.is_finite()).ok_or(StatsError::NotFinite)
    }

    fn expand_vector<R>(&mut self, _rng: &mut R, _array: &[f64]) -> Result<Self::ExpandedVector, CpuMathError>
    where R: Rng + ?Sized {
        Ok(())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POSTERIOR]

pub fn calibrate<K, F, S, M>(space: &Space<K>, settings: &NutsSettings<EuclideanAdaptOptions<M>>, starts: DMatrixView<'_, f64>, density: F, stop: S) -> Result<Vec<Trace>, NEVec<StatsError>>
where
    K: Sync,
    F: Fn(&[f64], &mut [f64]) -> f64 + Sync,
    S: Fn(&Progress) -> ControlFlow<()> + Sync,
    M: Debug + Default + Copy + Serialize,
    NutsSettings<EuclideanAdaptOptions<M>>: Settings,
{
    Settings::validate(settings).map_err(|source| NEVec::new(StatsError::Settings(source)))?;
    let dimensions = space.len().get();
    let shaped = [(dimensions, starts.nrows()), (settings.num_chains(), starts.ncols())].map(|(expected, found)| (expected == found).ok_or(StatsError::Shape { expected, found }));
    shaped.into_iter().collect::<Validated<(), StatsError>>().ok()?;
    let positions = iter::zip(0_u64.., starts.column_iter())
        .map(|(chain, start)| {
            let position = iter::zip(start, space.values())
                .enumerate()
                .map(|(dimension, (&x, bounds))| (bounds.start < x && x < bounds.last).then(|| (x - bounds.start).ln() - (bounds.last - x).ln()).ok_or(StatsError::Start { chain, dimension }));
            position.collect::<Validated<Vec<f64>, StatsError>>().map(|position| (chain, position))
        })
        .collect::<Validated<Vec<_>, StatsError>>()
        .ok()?;
    positions
        .into_par_iter()
        .map(|(chain, position)| -> Result<Trace, StatsError> {
            let failed = |source| StatsError::Sampler { chain, source };
            let mut rng = ChaCha8Rng::seed_from_u64(settings.seed());
            rng.set_stream(chain);
            let posterior = Posterior { space, density: &density, scratch: (Vec::new(), Vec::new()) };
            let mut sampler = settings.new_chain(chain, CpuMath::new(posterior), &mut rng).map_err(failed)?;
            sampler.set_position(&position).map_err(failed)?;
            let (draws, progress): (Vec<_>, Vec<_>) = iter::repeat_with(|| sampler.draw().map_err(failed))
                .take(settings.hint_num_tune().saturating_add(settings.hint_num_draws()))
                .process_results(|drawn| drawn.take_while_inclusive(|(_, progress)| stop(progress).is_continue()).filter(|(_, progress)| !progress.tuning).unzip())?;
            let constrained = draws.into_iter().flat_map(|draw| iter::zip(draw, space.values()).map(|(z, bounds)| bounded(z, bounds).0));
            Ok(Trace { draws: DMatrix::from_iterator(dimensions, progress.len(), constrained), progress })
        })
        .collect::<Validated<Vec<Trace>, StatsError>>()
        .ok()
}

fn bounded<D>(z: D, bounds: &Bounds) -> (D, D)
where D: DualNum<Primitive = f64> + Copy {
    let magnitude = z.abs();
    let softplus = (-magnitude).exp().ln_1p();
    let [rising, falling] = [z, -z].map(|signed| ((signed - magnitude) / 2.0 - softplus).exp());
    (rising * bounds.last + falling * bounds.start, -(magnitude + softplus * 2.0) + (bounds.last - bounds.start).ln())
}

// --- [DIAGNOSTICS]

pub fn convergence<'space, K>(space: &'space Space<K>, traces: &[Trace]) -> Result<NEBTreeMap<&'space K, Convergence>, StatsError>
where K: Ord {
    let dimensions = space.len().get();
    traces.iter().try_for_each(|trace| (trace.draws.nrows() == dimensions).ok_or(StatsError::Shape { expected: dimensions, found: trace.draws.nrows() }))?;
    let length = traces.iter().map(|trace| trace.draws.ncols()).min().unwrap_or_default();
    let half = length / 2;
    (half >= 2).ok_or(StatsError::Degenerate { found: length, sample: Sample::Draws })?;
    let chains = traces.len() * 2;
    let padded = (half * 2 - 1).next_power_of_two();
    let stages = nalgebra::convert::<u32, usize>(padded.ilog2());
    let [split_length, size, bins] = [half, half * chains, padded].map(nalgebra::convert::<usize, f64>);
    let normal = Normal::standard();
    let scores = |data: &mut Data<Vec<f64>>| data.ranks(RankTieBreaker::Average).into_iter().map(|rank| normal.inverse_cdf((rank - 0.375) / (size + 0.25))).collect::<Vec<_>>();
    let split = |values: Vec<f64>| {
        let moments = values.chunks_exact(half).map(|chain| chain.iter().collect::<Variance>()).collect::<Vec<_>>();
        let within = moments.iter().map(Variance::sample_variance).collect::<Mean>().mean();
        let plus = within.mul_add((split_length - 1.0) / split_length, moments.iter().map(Variance::mean).collect::<Variance>().sample_variance());
        let rhat = match (within, plus) {
            (0.0, 0.0) => None,
            (0.0, _) => Some(f64::INFINITY),
            _ => Some((plus / within).sqrt()),
        };
        (rhat, (values, moments, within, plus))
    };
    let transform = LazyCell::new(|| FftPlanner::<f64>::new().plan_fft_forward(padded));
    let (mut buffer, mut scratch) = (Vec::new(), Vec::new());
    let mut ess = |(values, moments, within, plus): (Vec<f64>, Vec<Variance>, f64, f64)| {
        if within == 0.0 {
            return 0.0;
        }
        let means = moments.iter().flat_map(|chain| iter::repeat_n(chain.mean(), half));
        let centered = DMatrix::from_vec(half, chains, iter::zip(values, means).map(|(value, mean)| value - mean).collect());
        let spectrum = LazyCell::new(|| {
            scratch.resize(transform.get_inplace_scratch_len(), Complex64::ZERO);
            let mut power = DVector::<Complex64>::zeros(padded);
            for chain in centered.column_iter() {
                buffer.clear();
                buffer.extend(chain.iter().copied().map(Complex64::from));
                buffer.resize(padded, Complex64::ZERO);
                transform.process_with_scratch(&mut buffer, &mut scratch);
                power.zip_apply(&DVectorView::from_slice(&buffer, padded), |total, value| *total += value.norm_sqr());
            }
            transform.process_with_scratch(power.as_mut_slice(), &mut scratch);
            power
        });
        let autocorrelation = |lag: usize| {
            let lagged = if lag <= stages { centered.rows_range(..half - lag).dot(&centered.rows_range(lag..)) } else { spectrum[lag].re / bins };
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
            let kept = traces.iter().enumerate().cartesian_product(iter::chain(0..half, length - half..length));
            let finite = kept.map(|((trace, Trace { draws, .. }), draw)| Some(draws[(dimension, draw)]).filter(|value| value.is_finite()).ok_or(StatsError::Draw { trace, dimension, draw }));
            let values = finite.collect::<Result<Vec<_>, _>>()?;
            let mut ordered = Data::new(values.clone());
            let (rhat, bulk) = split(scores(&mut ordered));
            let [low, median, high] = [0.05, 0.5, 0.95].map(|tail| ordered.quantile(tail));
            let (folded, _) = split(scores(&mut Data::new(values.iter().map(|value| (value - median).abs()).collect())));
            let [below, above] = [low, high].map(|quantile| ess(split(values.iter().map(|&value| f64::from(value <= quantile)).collect()).1));
            let rhat = rhat.unwrap_or(f64::INFINITY);
            Ok((key, Convergence { rhat: folded.map_or(rhat, |folded| rhat.max(folded)), ess_bulk: ess(bulk), ess_tail: below.min(above) }))
        })
        .collect()
}

// --- [GRADING]

pub fn fit(pairs: impl IntoIterator<Item = (f64, f64)>, parameters: u32) -> Result<Fit, StatsError> {
    let ((measurements, residuals, squares), skipped): ((Mean, Mean, Mean), Vec<()>) = pairs.into_iter().partition_map(|(measured, simulated)| {
        let residual = measured - simulated;
        let squared = residual.powi(2);
        if measured.is_finite() && squared.is_finite() { Either::Left((measured, residual, squared)) } else { Either::Right(()) }
    });
    (measurements.len() > u64::from(parameters)).ok_or(StatsError::Pairs { found: measurements.len(), parameters })?;
    let scale = measurements.mean().abs();
    (scale > 0.0).ok_or(StatsError::Zero(Moment::Mean))?;
    let count = nalgebra::convert::<u64, f64>(measurements.len());
    let correction = count / (count - f64::from(parameters));
    Ok(Fit { nmbe: residuals.mean() / scale * correction, cv_rmse: squares.mean().sqrt() / scale * correction.sqrt(), non_finite: nalgebra::convert::<usize, u64>(skipped.len()) })
}

#[must_use]
pub const fn calibrated(fit: Fit, nmbe: StrictlyPositiveFinite, cv_rmse: StrictlyPositiveFinite) -> bool { fit.nmbe.abs() <= nmbe.get() && fit.cv_rmse <= cv_rmse.get() }
