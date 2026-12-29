use core::cmp::Ordering;
use core::iter;
use core::num::NonZero;
use core::range::RangeInclusive;

use average::{Skewness, Variance};
use nonempty_collections::NESlice;
use rand::RngExt as _;
use rand_core::{Rng, SeedableRng};
use rayon::iter::{IntoParallelIterator as _, ParallelBridge as _, ParallelIterator as _};
use statrs::distribution::{Continuous as _, ContinuousCDF as _, Normal, StudentsT, StudentsTError};
use statrs::function::beta::inv_beta_reg;
use statrs::function::erf::erf_inv;

use crate::descriptive::type8;
use crate::errors::Sample;
use crate::{OpenUnitInterval, StatsError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Interval {
    Percentile,
    Bca,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PARAMETRIC_INTERVALS]

impl OpenUnitInterval {
    pub fn critical_value(self, freedom: f64) -> Result<f64, StudentsTError> {
        let distribution = StudentsT::new(0.0, 1.0, freedom)?;
        let normal = self.normal_score();
        let square = normal * normal;
        let inverse = freedom.recip();
        Ok(match self.into_inner() {
            _ if (square + 1.0) * inverse <= 2.0 * f64::EPSILON.cbrt() => {
                let first = (square + 1.0) / 4.0;
                let second = 5.0_f64.mul_add(square, 16.0).mul_add(square, 3.0) / 96.0;
                inverse.mul_add(normal * second.mul_add(inverse, first), normal)
            }
            level if freedom <= f64::EPSILON => {
                let half = -(-level).ln_1p() / (2.0 * freedom);
                2.0 * freedom.sqrt() * half.sinh() * half.cosh()
            }
            level if level < f64::EPSILON.sqrt() * freedom.min(1.0) => level / (2.0 * distribution.pdf(0.0)),
            level if level <= 0.5 => {
                let beta = inv_beta_reg(0.5, freedom * 0.5, level);
                (freedom * beta / (1.0 - beta)).sqrt()
            }
            _ => -distribution.inverse_cdf(self.tails()[0]),
        })
    }

    fn normal_score(self) -> f64 { core::f64::consts::SQRT_2 * erf_inv(self.into_inner()) }

    fn tails(self) -> [f64; 2] {
        let level = self.into_inner();
        [-level, level].map(|signed| f64::midpoint(1.0, signed))
    }
}

pub fn interval(moments: &Variance, confidence: OpenUnitInterval) -> Result<RangeInclusive<f64>, StatsError> {
    let found = moments.len();
    let critical = confidence.critical_value(found.saturating_sub(1) as f64).map_err(|source| StatsError::Observations { found, source })?;
    let (error, mean) = (moments.error(), moments.mean());
    let [start, last] = [-critical, critical].map(|quantile| quantile.mul_add(error, mean));
    Ok(RangeInclusive { start, last })
}

// --- [BOOTSTRAP]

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
    let mut estimates = iter::repeat_with(|| rng.fork())
        .take(resamples.get())
        .par_bridge()
        .map_init(
            || Vec::with_capacity(count),
            |resample, mut fork| {
                copy_sample(
                    resample,
                    iter::repeat_with(|| fork.random_range(0..count))
                        .flat_map(|start| {
                            let (before, after) = sample.as_ref().split_at(start);
                            iter::chain(after, before).take(block.get())
                        })
                        .take(count),
                );
                statistic(resample)
            },
        )
        .collect::<Vec<f64>>();
    finite(&estimates)?;

    let levels = match method {
        Interval::Percentile => confidence.tails(),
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
                        leftover.truncate(count - (last - start));
                        copy_sample(leftover, iter::chain(&sample.as_ref()[..start], &sample.as_ref()[last..]));
                        (!leftover.is_empty()).then(|| statistic(leftover))
                    },
                )
                .flatten()
                .collect::<Vec<f64>>();
            let full = statistic(&mut sample.as_ref().to_vec());
            finite(iter::once(&full).chain(&jackknife))?;

            let twice_below = estimates.iter().map(|&estimate| usize::from(estimate < full) + usize::from(estimate <= full)).sum::<usize>();
            let twice_above = 2 * resamples.get() - twice_below;
            let tail = twice_below.min(twice_above);
            (tail > 0).ok_or(StatsError::Degenerate { found: resamples.get(), sample: Sample::Bias })?;
            let normal = Normal::standard();
            let narrow_tail = normal.inverse_cdf(tail as f64 * 0.5 / resamples.get() as f64);
            let bias = match twice_below.cmp(&twice_above) {
                Ordering::Less | Ordering::Equal => narrow_tail,
                Ordering::Greater => -narrow_tail,
            };

            let acceleration = match jackknife.iter().map(|estimate| estimate.abs()).reduce(f64::max) {
                Some(scale) if scale > 0.0 => {
                    let moments = jackknife.into_iter().map(|estimate| estimate / scale).collect::<Skewness>();
                    -moments.skewness() / (6.0 * (moments.len() as f64).sqrt())
                }
                _ => 0.0,
            };

            let critical = confidence.normal_score();
            [-critical, critical].try_map(|quantile| {
                let shifted = bias + quantile;
                let denominator = acceleration.mul_add(-shifted, 1.0);
                (denominator > 0.0).then(|| normal.cdf(bias + shifted / denominator)).ok_or(StatsError::Degenerate { found: resamples.get(), sample: Sample::Adjustment })
            })?
        }
    };
    Ok(empirical_interval(&mut estimates, levels))
}

fn copy_sample<'sample, T>(buffer: &mut Vec<T>, mut selected: impl Iterator<Item = &'sample T>)
where T: Clone + 'sample {
    iter::zip(buffer.iter_mut(), selected.by_ref()).for_each(|(slot, observation)| slot.clone_from(observation));
    buffer.extend(selected.cloned());
}

fn empirical_interval(estimates: &mut [f64], levels: [f64; 2]) -> RangeInclusive<f64> {
    let count = estimates.len().strict_cast::<u128>();
    let [start, last] = levels.map(|level| {
        type8(count, level, |lower, upper| {
            let rank = (count / 2).clamp(lower, upper);
            let (before, &mut value, after) = estimates.select_nth_unstable_by(rank.strict_cast(), f64::total_cmp);
            Some(match rank {
                rank if rank > lower => (before.iter().copied().max_by(f64::total_cmp)?, value),
                rank if rank < upper => (value, after.iter().copied().min_by(f64::total_cmp)?),
                _ => (value, value),
            })
        })
        .unwrap_or(f64::NAN)
    });
    RangeInclusive { start, last }
}
