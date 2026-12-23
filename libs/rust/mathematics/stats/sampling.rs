use core::iter;
use core::num::NonZero;
use core::range::RangeInclusive;

use itertools::Itertools as _;
use nalgebra::DMatrix;
use nonempty_collections::NEBTreeMap;
use rand::RngExt as _;
use rand::seq::SliceRandom as _;
use rand_core::Rng;
use sobol_burley::NUM_DIMENSION_SETS_4D;

use crate::{Bounds, StatsError};

// --- [TYPES] ---------------------------------------------------------------------------

#[nutype::nutype(validate(predicate = |window| window.start <= window.last), derive(Debug, Clone, Copy, PartialEq, Eq, Deref))]
pub struct Window(RangeInclusive<u16>);

impl Window {
    pub(super) fn points(self) -> usize { usize::from(self.last - self.start) + 1 }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Design {
    Random { points: NonZero<usize> },
    LatinHypercube { points: NonZero<usize> },
    Sobol { window: Window, seed: u32 },
    Factorial { levels: NonZero<u16> },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn sample<K, R>(space: &NEBTreeMap<K, Bounds>, design: Design, rng: &mut R) -> Result<DMatrix<f64>, StatsError>
where R: Rng + ?Sized {
    let dimensions = space.len();
    Ok(match design {
        Design::Random { points } =>
            DMatrix::from_iterator(dimensions.get(), points.get(), space.values().into_iter().cycle().take(dimensions.get() * points.get()).map(|bounds| bounds.at(rng.random()))),
        Design::LatinHypercube { points } => {
            let count = points.get();
            let mut samples = DMatrix::zeros(dimensions.get(), count);
            let mut strata = (0..count).collect::<Vec<_>>();
            iter::zip(samples.row_iter_mut(), space.values()).for_each(|(mut row, bounds)| {
                strata.iter_mut().set_from(0..count);
                strata.shuffle(rng);
                row.iter_mut().set_from(strata.iter().map(|&stratum| bounds.at((stratum as f64 + rng.random::<f64>()) / count as f64)));
            });
            samples
        }
        Design::Sobol { window, seed } =>
            DMatrix::from_iterator(dimensions.get(), window.points(), window.iter().flat_map(|index| iter::zip(space.values(), sobol_point(index, seed)).map(|(bounds, unit)| bounds.at(unit)))),
        Design::Factorial { levels } => {
            let radix = NonZero::<usize>::from(levels);
            let points = radix.checked_pow(dimensions.get().saturating_cast::<u32>()).filter(|points| points.checked_mul(dimensions).is_some()).ok_or(StatsError::Factorial { levels, dimensions })?;
            place(space, match NonZero::new(levels.get() - 1) {
                None => DMatrix::from_element(dimensions.get(), points.get(), 0.5),
                Some(span) => {
                    let strides = iter::successors(Some(1), |stride| Some(stride * radix.get())).take(dimensions.get()).collect::<Vec<_>>();
                    DMatrix::from_fn(dimensions.get(), points.get(), |row, point| (point / strides[dimensions.get() - 1 - row] % radix) as f64 / f64::from(span.get()))
                }
            })
        }
    })
}

pub(super) fn sobol_point(index: u16, seed: u32) -> impl Iterator<Item = f64> {
    (0_u32..).cartesian_product(0..NUM_DIMENSION_SETS_4D).flat_map(move |(block, set)| sobol_burley::sample_4d(u32::from(index), set, seed ^ block)).map(f64::from)
}

#[must_use]
pub(super) fn place<K>(space: &NEBTreeMap<K, Bounds>, mut unit: DMatrix<f64>) -> DMatrix<f64> {
    unit.as_mut_slice().chunks_exact_mut(space.len().get()).for_each(|point| {
        iter::zip(space.values(), point).for_each(|(bounds, coordinate)| *coordinate = bounds.at(*coordinate));
    });
    unit
}
