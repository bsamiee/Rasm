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

// --- [MODELS] --------------------------------------------------------------------------

#[nutype::nutype(validate(predicate = |window| window.start <= window.last), derive(Debug, Clone, Copy, PartialEq, Eq, Deref))]
pub struct Window(RangeInclusive<u16>);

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
    Ok(place(space, match design {
        Design::Random { points } => DMatrix::from_fn(dimensions.get(), points.get(), |_, _| rng.random()),
        Design::LatinHypercube { points } => {
            let count = points.get();
            let mut samples = DMatrix::zeros(dimensions.get(), count);
            let mut strata = (0..count).collect::<Vec<_>>();
            samples.row_iter_mut().for_each(|mut row| {
                strata.iter_mut().set_from(0..count);
                strata.shuffle(rng);
                row.iter_mut().set_from(strata.iter().map(|&stratum| (stratum as f64 + rng.random::<f64>()) / count as f64));
            });
            samples
        }
        Design::Sobol { window, seed } => sobol(dimensions.get(), window, seed),
        Design::Factorial { levels } => {
            let radix = NonZero::<usize>::from(levels);
            let points = radix.checked_pow(dimensions.get().saturating_cast::<u32>()).filter(|points| points.checked_mul(dimensions).is_some()).ok_or(StatsError::Factorial { levels, dimensions })?;
            let strides = iter::successors(Some(1), |stride| Some(stride * radix.get())).take(dimensions.get()).collect::<Vec<_>>();
            match NonZero::new(levels.get() - 1) {
                None => DMatrix::from_element(dimensions.get(), points.get(), 0.5),
                Some(span) => DMatrix::from_fn(dimensions.get(), points.get(), |row, point| (point / strides[dimensions.get() - 1 - row] % radix) as f64 / f64::from(span.get())),
            }
        }
    }))
}

#[must_use]
pub(crate) fn sobol(dimensions: usize, window: Window, seed: u32) -> DMatrix<f64> {
    DMatrix::from_iterator(
        dimensions,
        usize::from(window.last - window.start) + 1,
        window.iter().flat_map(|index| {
            (0_u32..).cartesian_product(0..NUM_DIMENSION_SETS_4D).flat_map(move |(block, set)| sobol_burley::sample_4d(u32::from(index), set, seed ^ block)).take(dimensions).map(f64::from)
        }),
    )
}

#[must_use]
pub(crate) fn place<K>(space: &NEBTreeMap<K, Bounds>, mut unit: DMatrix<f64>) -> DMatrix<f64> {
    unit.row_iter_mut().zip(space.values()).for_each(|(mut row, bounds)| row.apply(|coordinate| *coordinate = coordinate.mul_add(bounds.last, (1.0 - *coordinate) * bounds.start)));
    unit
}
