use core::num::NonZero;
use std::sync::nonpoison::Mutex;

use kiddo::kd_tree::ConstructionError;
use nalgebra::{Isometry3, Point3};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use parry3d_f64::shape::ShapeType;

use crate::Assembly;
use crate::registration::Shortfall;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum ProximityError {
    #[error("{count} elements exceed the {} leaf limit of the bounding volume hierarchy", Assembly::MAX_LEAF_COUNT)]
    Capacity { count: usize },
    #[error("{} inputs hold non-finite or overflowing coordinates, first at index {}", .indices.len(), .indices.first())]
    NonFinite { indices: NEVec<usize> },
    #[error("non-finite initial pose {pose}")]
    Pose { pose: Isometry3<f64> },

    #[error("query point {point} lies inside compound element {element}, which has no signed depth")]
    Compound { point: usize, element: usize },
    #[error("no query between the shapes of inputs {left} and {right}")]
    Unsupported { left: usize, right: usize, shapes: [ShapeType; 2] },

    #[error("{shortfall} at iteration {iteration}")]
    Unfitted { iteration: NonZero<usize>, shortfall: Shortfall },

    #[error(transparent)]
    Tree(#[from] ConstructionError),
}

impl From<ProximityError> for NEVec<ProximityError> {
    fn from(value: ProximityError) -> Self { Self::new(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn bounded<'point>(points: impl IntoIterator<Item = &'point Point3<f64>>) -> Result<(), ProximityError> {
    invalid(points.into_iter().enumerate().filter_map(|(index, point)| (!representable(point)).then_some(index)))
}

pub(super) fn collect_finite<T>(run: impl FnOnce(&Mutex<Vec<usize>>) -> T) -> Result<T, ProximityError> {
    let indices = Mutex::new(Vec::new());
    let output = run(&indices);
    let mut indices = indices.into_inner();
    indices.sort_unstable();
    NEVec::try_from_vec(indices).map_or(Ok(output), |indices| Err(ProximityError::NonFinite { indices }))
}

pub(super) fn invalid(indices: impl Iterator<Item = usize>) -> Result<(), ProximityError> {
    indices.try_into_nonempty_iter().map(NonEmptyIterator::collect::<NEVec<_>>).map_or(Ok(()), |indices| Err(ProximityError::NonFinite { indices }))
}

pub(super) fn representable(point: &Point3<f64>) -> bool { nalgebra::distance_squared(point, &-point).is_finite() }
