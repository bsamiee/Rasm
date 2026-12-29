use core::hint::select_unpredictable;
use core::num::NonZero;
use core::{cmp, iter};

use average::{Covariance, Variance};
use itertools::Itertools as _;
use nalgebra::{DMatrix, DMatrixView, DVector};
use nonempty_collections::{NEBTreeMap, NonEmptyIterator as _};
use rand::RngExt as _;
use rand::seq::SliceRandom as _;
use rand_core::Rng;
use rayon::iter::{IndexedParallelIterator as _, IntoParallelIterator as _, IntoParallelRefMutIterator as _, ParallelIterator as _};

use crate::errors::{Moment, Sample};
use crate::sampling::{Window, sobol_point};
use crate::{Bounds, StatsError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Sensitivity<'space, K, E> {
    pub dimensions: NEBTreeMap<&'space K, E>,
    pub non_finite: u64,
}

// --- [SOBOL]

#[derive(Debug, Clone)]
pub struct Indices {
    pub first: Covariance,
    pub total: Variance,
    pub variance: Variance,
}

#[derive(Debug)]
pub struct Saltelli<'space, K> {
    space: &'space NEBTreeMap<K, Bounds>,
    pub mut(self) points: DMatrix<f64>,
}

impl<'space, K> Saltelli<'space, K> {
    #[must_use]
    pub fn new(space: &'space NEBTreeMap<K, Bounds>, window: Window, seed: u32) -> Self {
        let dimensions = space.len().get();
        let width = dimensions + 2;
        let mut points = DMatrix::zeros(dimensions, window.iter().count() * width);
        iter::zip(window.iter(), points.as_mut_slice().chunks_exact_mut(dimensions * width)).for_each(|(index, group)| {
            let (primary, rest) = group.split_at_mut(dimensions);
            let (hybrids, secondary) = rest.split_at_mut(dimensions * dimensions);
            iter::chain(primary.iter_mut(), secondary.iter_mut()).set_from(sobol_point(iter::chain(space.values(), space.values()), index, seed));
            hybrids.chunks_exact_mut(dimensions).enumerate().for_each(|(factor, hybrid)| {
                hybrid.copy_from_slice(primary);
                hybrid[factor] = secondary[factor];
            });
        });
        Self { space, points }
    }

    pub fn indices(&self, outputs: DMatrixView<'_, f64>) -> Result<Vec<Result<Sensitivity<'space, K, Indices>, StatsError>>, StatsError>
    where K: Ord + Sync {
        let width = self.space.len().get() + 2;
        grouped(self.points.ncols(), outputs, width, |output, groups| {
            let row = outputs.row(output);
            let variance = [0, width - 1].into_iter().flat_map(|slot| groups.iter().map(move |&start| row[start + slot])).collect::<Variance>();
            (variance.population_variance() > 0.0).ok_or(StatsError::Zero(Moment::Variance))?;
            let indices = |(factor, key): (usize, &'space K)| {
                let (first, total) = groups
                    .iter()
                    .map(|&start| {
                        let delta = row[start + 1 + factor] - row[start];
                        ((row[start + width - 1], delta), (delta * 0.5) * delta)
                    })
                    .collect();
                (key, Indices { first, total, variance: variance.clone() })
            };
            Ok(self.space.keys().enumerate().map(indices).collect())
        })
    }
}

// --- [MORRIS]

#[derive(Debug, Clone)]
pub struct Effects {
    pub signed: Variance,
    pub absolute: Variance,
}

#[nutype::nutype(validate(greater_or_equal = 2, predicate = |levels| levels.is_multiple_of(2)), derive(Debug, Clone, Copy, PartialEq, Eq))]
pub struct Levels(u16);

#[derive(Debug)]
pub struct Morris<'space, K> {
    space: &'space NEBTreeMap<K, Bounds>,
    pub mut(self) points: DMatrix<f64>,
    steps: Box<[(usize, f64)]>,
}

impl<'space, K> Morris<'space, K> {
    #[must_use]
    pub fn new<R>(space: &'space NEBTreeMap<K, Bounds>, trajectories: NonZero<u16>, surplus: Option<NonZero<u16>>, levels: Levels, rng: &mut R) -> Self
    where R: Rng + ?Sized {
        let dimensions = space.len().get();
        let grid = levels.into_inner();
        let half = grid / 2;
        let span = f64::from(grid - 1);
        let jump = f64::from(half) / span;
        let width = dimensions + 1;
        let retained = NonZero::<usize>::from(trajectories);
        let surplus = surplus.map(NonZero::<usize>::from);
        let count = retained.get() + surplus.map_or_default(NonZero::get);
        let mut ranks = (0..dimensions).collect::<Vec<_>>();
        let mut pool = DMatrix::zeros(dimensions, count * width);
        let mut steps = Vec::with_capacity(count * dimensions);
        (0..count).for_each(|group| {
            ranks.iter_mut().set_from(0..dimensions);
            ranks.shuffle(rng);
            iter::zip(&ranks, pool.columns_mut(group * width, width).row_iter_mut()).for_each(|(&rank, mut row)| {
                let level = rng.random_range(0..grid);
                let start = f64::from(level) / span;
                let delta = select_unpredictable(level < half, jump, -jump);
                let (mut before, mut after) = row.columns_range_pair_mut(..rank + 1, rank + 1..);
                before.fill(start);
                after.fill(start + delta);
                steps.push((rank, delta));
            });
        });

        let mut points = match surplus {
            Some(extra) => {
                let block = dimensions * width;
                select_trajectories(&pool, width, trajectories).enumerate().for_each(|(slot, group)| {
                    pool.as_mut_slice().copy_within(group * block..(group + 1) * block, slot * block);
                    steps.copy_within(group * dimensions..(group + 1) * dimensions, slot * dimensions);
                });
                steps.truncate(retained.get() * dimensions);
                pool.remove_columns(retained.get() * width, extra.get() * width)
            }
            None => pool,
        };
        iter::zip(space.values(), points.row_iter_mut()).for_each(|(bounds, mut row)| row.apply(|coordinate| *coordinate = bounds.at(*coordinate)));
        Self { space, points, steps: steps.into_boxed_slice() }
    }

    pub fn effects(&self, outputs: DMatrixView<'_, f64>) -> Result<Vec<Result<Sensitivity<'space, K, Effects>, StatsError>>, StatsError>
    where K: Ord + Sync {
        let dimensions = self.space.len().get();
        let width = dimensions + 1;
        grouped(self.points.ncols(), outputs, width, |output, groups| {
            let effects = |(dimension, key): (usize, &'space K)| {
                let (signed, absolute) = groups
                    .iter()
                    .map(|&start| {
                        let (position, delta) = self.steps[start / width * dimensions + dimension];
                        let before = start + position;
                        let effect = (outputs[(output, before + 1)] - outputs[(output, before)]) / delta;
                        (effect, effect.abs())
                    })
                    .collect();
                (key, Effects { signed, absolute })
            };
            Ok(self.space.keys().enumerate().map(effects).collect())
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn select_trajectories(pool: &DMatrix<f64>, width: usize, trajectories: NonZero<u16>) -> impl Iterator<Item = usize> + use<> {
    let count = pool.ncols() / width;
    let squared = |left: usize, right: usize| {
        let [left, right] = cmp::minmax(left, right).map(|group| pool.columns(group * width, width));
        left.column_iter().cartesian_product(right.column_iter()).map(|(point, other)| point.metric_distance(&other)).sum::<f64>().powi(2)
    };
    let mut scores = DVector::<f64>::zeros(count);
    let mut distances = Vec::with_capacity(count - 1);
    (1..count).for_each(|right| {
        (0..right).into_par_iter().map(|left| squared(left, right)).collect_into_vec(&mut distances);
        scores[right] = distances.iter().sum();
        iter::zip(scores.iter_mut(), &distances).for_each(|(score, distance)| *score += distance);
    });

    (1..trajectories.get()).for_each(|round| {
        let pick = scores.argmax().0;
        (round == 1).then(|| scores.fill(0.0));
        scores[pick] = f64::NEG_INFINITY;
        scores.as_mut_slice().par_iter_mut().enumerate().filter(|(_, score)| !matches!(**score, f64::NEG_INFINITY)).for_each(|(group, score)| *score += squared(group, pick));
    });
    let last = scores.argmax().0;
    scores[last] = f64::NEG_INFINITY;
    Vec::from(scores.data).into_iter().positions(|score| matches!(score, f64::NEG_INFINITY))
}

fn grouped<'space, K, E>(
    points: usize,
    outputs: DMatrixView<'_, f64>,
    width: usize,
    estimate: impl Fn(usize, &[usize]) -> Result<NEBTreeMap<&'space K, E>, StatsError> + Sync,
) -> Result<Vec<Result<Sensitivity<'space, K, E>, StatsError>>, StatsError>
where
    K: Sync,
    E: Send,
{
    (outputs.ncols() == points).ok_or(StatsError::Shape { expected: points, found: outputs.ncols() })?;
    let groups = outputs.ncols() / width;
    Ok((0..outputs.nrows())
        .into_par_iter()
        .map_init(
            || Vec::with_capacity(groups),
            |columns, output| {
                let row = outputs.row(output);
                columns.clear();
                columns.extend((0..points).step_by(width).filter(|&start| row.columns(start, width).iter().all(|run| run.is_finite())));
                let failed = groups - columns.len();
                (!columns.is_empty()).ok_or(StatsError::Degenerate { found: failed, sample: Sample::Groups })?;
                Ok(Sensitivity { dimensions: estimate(output, columns)?, non_finite: failed.strict_cast::<u64>() })
            },
        )
        .collect())
}
