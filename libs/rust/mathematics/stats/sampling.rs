use core::alloc::Layout;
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
        Design::Random { points } => DMatrix::from_iterator(dimensions.get(), points.get(), iter::repeat_n(space.values().into_iter(), points.get()).flatten().map(|bounds| bounds.at(rng.random()))),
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
        Design::Sobol { window, seed } => DMatrix::from_iterator(dimensions.get(), window.iter().count(), window.iter().flat_map(|index| sobol_point(space.values(), index, seed))),
        Design::Factorial { levels } => {
            let radix = NonZero::<usize>::from(levels);
            let points = radix.saturating_pow(dimensions.get().saturating_cast());
            Layout::array::<f64>(points.saturating_mul(dimensions).get()).map_err(|_| StatsError::Factorial { levels, dimensions })?;
            let span = NonZero::new(levels.get() - 1).map(|value| f64::from(value.get()));
            let coordinate = |digit: usize| span.map_or(0.5, |width| digit as f64 / width);
            let strides = iter::successors(Some(points.get() / radix), |&stride| Some(stride / radix));
            let rows = iter::zip(space.values(), strides).flat_map(|(bounds, stride)| (0..points.get()).map(move |point| bounds.at(coordinate(point / stride % radix))));
            DMatrix::from_row_iterator(dimensions.get(), points.get(), rows)
        }
    })
}

pub(super) fn sobol_point<'space>(bounds: impl IntoIterator<Item = &'space Bounds>, index: u16, seed: u32) -> impl Iterator<Item = f64> {
    let units = (0_u32..).cartesian_product(0..NUM_DIMENSION_SETS_4D).flat_map(move |(block, set)| sobol_burley::sample_4d(u32::from(index), set, seed ^ block));
    iter::zip(bounds, units).map(|(bounds, unit)| bounds.at(f64::from(unit)))
}
