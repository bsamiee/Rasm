use core::iter;
use core::num::NonZero;
use core::range::RangeInclusive;

use average::{Skewness, Variance};
use nonempty_collections::NESlice;
use rand::RngExt as _;
use rand_core::{Rng, SeedableRng};
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use statrs::distribution::{ContinuousCDF as _, Normal, StudentsT};
use statrs::statistics::{Data, OrderStatistics as _};

use crate::{OpenUnitInterval, Sample, StatsError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Interval {
    Percentile,
    Bca,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tails(confidence: OpenUnitInterval) -> [f64; 2] {
    let level = confidence.into_inner();
    [-level, level].map(|signed| f64::midpoint(1.0, signed))
}

pub fn interval(moments: &Variance, confidence: OpenUnitInterval) -> Result<RangeInclusive<f64>, StatsError> {
    let distribution = StudentsT::new(0.0, 1.0, moments.len() as f64 - 1.0).map_err(|source| StatsError::Observations { found: moments.len(), source })?;
    let lower = distribution.inverse_cdf(tails(confidence)[0]);
    let [start, last] = [lower, -lower].map(|quantile| quantile.mul_add(moments.error(), moments.mean()));
    Ok(RangeInclusive { start, last })
}

pub fn bootstrap<T, R, F>(
    sample: &NESlice<'_, T>,
    statistic: F,
    block: NonZero<usize>,
    resamples: NonZero<usize>,
    method: Interval,
    confidence: OpenUnitInterval,
    rng: &mut R,
) -> Result<RangeInclusive<f64>, StatsError>
where
    T: Clone + Sync,
    R: Rng + SeedableRng + Send,
    F: Fn(&mut [T]) -> f64 + Sync,
{
    fn finite<'estimate>(estimates: impl IntoIterator<Item = &'estimate f64>) -> Result<(), StatsError> {
        let found = estimates.into_iter().filter(|estimate| !estimate.is_finite()).count();
        (found == 0).ok_or(StatsError::Degenerate { found, sample: Sample::Resamples })
    }
    let count = sample.len().get();
    let estimates = iter::repeat_with(|| rng.fork())
        .take(resamples.get())
        .collect::<Vec<R>>()
        .into_par_iter()
        .map_init(
            || Vec::with_capacity(count),
            |resample, mut fork| {
                resample.clear();
                resample.extend(
                    iter::repeat_with(|| fork.random_range(0..count))
                        .flat_map(|start| {
                            let (before, after) = sample.as_ref().split_at(start);
                            iter::chain(after, before).take(block.get())
                        })
                        .take(count)
                        .cloned(),
                );
                statistic(resample)
            },
        )
        .collect::<Vec<f64>>();
    finite(&estimates)?;
    let levels = match method {
        Interval::Percentile => tails(confidence),
        Interval::Bca => {
            let blocks = count.div_ceil(block.get());
            let groups = blocks.min(resamples.get());
            let edge = |group: usize| {
                let block_index = group.strict_cast::<u128>() * blocks.strict_cast::<u128>() / groups.strict_cast::<u128>();
                block_index.strict_cast::<usize>().saturating_mul(block.get()).min(count)
            };
            let jackknife = (0..groups)
                .into_par_iter()
                .map_init(
                    || Vec::with_capacity(count),
                    |leftover, group| {
                        let [start, last] = [group, group + 1].map(edge);
                        leftover.clear();
                        leftover.extend(sample.iter().take(start).chain(sample.iter().skip(last)).cloned());
                        (!leftover.is_empty()).then(|| statistic(leftover))
                    },
                )
                .flatten()
                .collect::<Vec<f64>>();
            let full = statistic(&mut sample.iter().cloned().collect::<Vec<_>>());
            finite(iter::once(&full).chain(&jackknife))?;
            let twice_below = estimates.iter().map(|&estimate| usize::from(estimate < full) + usize::from(estimate <= full)).sum::<usize>();
            let below = twice_below as f64 * 0.5 / resamples.get() as f64;
            (0.0 < below && below < 1.0).ok_or(StatsError::Degenerate { found: resamples.get(), sample: Sample::Bias })?;
            let normal = Normal::standard();
            let bias = normal.inverse_cdf(below);
            let acceleration = match jackknife.iter().map(|estimate| estimate.abs()).reduce(f64::max) {
                Some(scale) if scale > 0.0 => {
                    let moments = jackknife.into_iter().map(|estimate| estimate / scale).collect::<Skewness>();
                    -moments.skewness() / (6.0 * (moments.len() as f64).sqrt())
                }
                _ => 0.0,
            };
            let critical = -normal.inverse_cdf(tails(confidence)[0]);
            let [start, last] = [-critical, critical].map(|quantile| {
                let shifted = bias + quantile;
                let denominator = acceleration.mul_add(-shifted, 1.0);
                (denominator > 0.0).then(|| normal.cdf(bias + shifted / denominator)).ok_or(StatsError::Degenerate { found: resamples.get(), sample: Sample::Adjustment })
            });
            [start?, last?]
        }
    };
    let mut ordered = Data::new(estimates);
    let [start, last] = levels.map(|level| ordered.quantile(level));
    Ok(RangeInclusive { start, last })
}
