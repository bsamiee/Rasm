use core::iter;
use core::num::NonZero;

use average::{Covariance, Variance};
use itertools::Itertools as _;
use nalgebra::{DMatrix, DMatrixView};
use nonempty_collections::{NEBTreeMap, NonEmptyIterator as _};
use rand::RngExt as _;
use rand::seq::SliceRandom as _;
use rand_core::Rng;
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};

use crate::descriptive::symmetric;
use crate::errors::{Moment, Sample};
use crate::sampling::{Window, place, sobol};
use crate::{Bounds, StatsError};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Sensitivity<'space, K, E> {
    pub dimensions: NEBTreeMap<&'space K, E>,
    pub non_finite: u64,
}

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
        let pairs = sobol(dimensions * 2, window, seed);
        Self {
            space,
            points: place(
                space,
                DMatrix::from_fn(dimensions, pairs.ncols() * width, |row, column| {
                    let slot = column % width;
                    pairs[(row + dimensions * usize::from(slot == row + 1 || slot == width - 1), column / width)]
                }),
            ),
        }
    }

    pub fn indices(&self, outputs: DMatrixView<'_, f64>) -> Result<Vec<Result<Sensitivity<'space, K, Indices>, StatsError>>, StatsError>
    where K: Ord + Sync {
        let width = self.space.len().get() + 2;
        grouped(self.points.ncols(), outputs, width, |output, groups| {
            let value = |group, slot| outputs[(output, group * width + slot)];
            let variance = [0, width - 1].into_iter().flat_map(|slot| groups.iter().map(move |&group| value(group, slot))).collect::<Variance>();
            (variance.population_variance() > 0.0).ok_or(StatsError::Zero(Moment::Variance))?;
            Ok(self
                .space
                .keys()
                .enumerate()
                .map(|(dimension, key)| {
                    let (first, total) = groups
                        .iter()
                        .map(|&group| {
                            let delta = value(group, dimension + 1) - value(group, 0);
                            ((value(group, width - 1), delta), (delta * 0.5) * delta)
                        })
                        .collect();
                    (key, Indices { first, total, variance: variance.clone() })
                })
                .collect())
        })
    }
}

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
        let count = usize::from(trajectories.get()) + surplus.map_or_default(|extra| usize::from(extra.get()));
        let mut ranks = (0..dimensions).collect::<Vec<_>>();
        let mut candidates = Vec::with_capacity(count * dimensions);
        (0..count).for_each(|_| {
            ranks.iter_mut().set_from(0..dimensions);
            ranks.shuffle(rng);
            candidates.extend(ranks.iter().map(|&rank| {
                let level = f64::from(rng.random_range(0..half)) / span;
                let falling = usize::from(!rng.random_bool(0.5));
                (rank, [level, level + jump][falling], [jump, -jump][falling])
            }));
        });
        let points = |moves: &[(usize, f64, f64)]| {
            DMatrix::from_fn(dimensions, moves.len() / dimensions * width, |row, column| {
                let (rank, start, delta) = moves[column / width * dimensions + row];
                match column % width {
                    point if point > rank => start + delta,
                    _ => start,
                }
            })
        };
        let chosen = match surplus {
            Some(_) => {
                let pool = points(&candidates);
                let slices = Vec::from_fn(count, |group| pool.columns(group * width, width));
                let squared =
                    symmetric(&slices, Some(0.0), |left, right| left.column_iter().cartesian_product(right.column_iter()).map(|(point, other)| point.metric_distance(&other)).sum::<f64>().powi(2));
                let seed = squared.column_sum().argmax().0;
                let mut scores = squared.column(seed).into_owned();
                scores[seed] = f64::NEG_INFINITY;
                (1..trajectories.get()).for_each(|_| {
                    let pick = scores.argmax().0;
                    scores.axpy(1.0, &squared.column(pick), 1.0);
                    scores[pick] = f64::NEG_INFINITY;
                });
                iter::zip(candidates.chunks_exact(dimensions), scores.iter()).filter(|&(_, &score)| score == f64::NEG_INFINITY).flat_map(|(moves, _)| moves.iter().copied()).collect()
            }
            None => candidates,
        };
        Self { space, points: place(space, points(&chosen)), steps: chosen.into_iter().map(|(rank, _, delta)| (rank, delta)).collect() }
    }

    pub fn effects(&self, outputs: DMatrixView<'_, f64>) -> Result<Vec<Result<Sensitivity<'space, K, Effects>, StatsError>>, StatsError>
    where K: Ord + Sync {
        let dimensions = self.space.len().get();
        let width = dimensions + 1;
        grouped(self.points.ncols(), outputs, width, |output, groups| {
            Ok(self
                .space
                .keys()
                .enumerate()
                .map(|(dimension, key)| {
                    let (signed, absolute) = groups
                        .iter()
                        .map(|&group| {
                            let (position, delta) = self.steps[group * dimensions + dimension];
                            let before = group * width + position;
                            let effect = (outputs[(output, before + 1)] - outputs[(output, before)]) / delta;
                            (effect, effect.abs())
                        })
                        .collect();
                    (key, Effects { signed, absolute })
                })
                .collect())
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
                columns.extend((0..groups).filter(|&group| row.columns(group * width, width).iter().all(|run| run.is_finite())));
                let failed = groups - columns.len();
                (!columns.is_empty()).ok_or(StatsError::Degenerate { found: failed, sample: Sample::Groups })?;
                Ok(Sensitivity { dimensions: estimate(output, columns)?, non_finite: failed.strict_cast::<u64>() })
            },
        )
        .collect())
}
