#![feature(control_flow_into_value, default_field_values, float_conversions, integer_casts, nonpoison_mutex, sync_nonpoison, try_blocks_heterogeneous)]

use core::borrow::Borrow;
use core::cell::Cell;
use core::iter;
use core::num::NonZero;

use itertools::Itertools as _;
use kiddo::kd_tree::ConstructionError;
use nalgebra::{Isometry3, Point3};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use parry3d_f64::bounding_volume::Aabb;
use parry3d_f64::math::Pose;
use parry3d_f64::partitioning::{Bvh, BvhBuildStrategy, BvhNode, BvhWorkspace};
use parry3d_f64::shape::{ShapeType, SharedShape};
use rayon::iter::{IndexedParallelIterator, IntoParallelRefIterator as _, ParallelIterator as _};
use validated::Validated;

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_LEAF_COUNT: usize = 0x3FFF_FFFF;

// --- [MODELS] --------------------------------------------------------------------------

#[derive_where::derive_where(Debug, Clone)]
#[derive(derive_more::AsRef)]
pub struct Assembly {
    elements: Vec<Option<(Pose, SharedShape)>>,
    #[as_ref]
    bvh: Bvh,
    #[derive_where(skip(Debug, Clone))]
    workspace: Option<Box<BvhWorkspace>>,
}

impl Assembly {
    pub fn new<I>(strategy: BvhBuildStrategy, elements: I) -> Result<Self, NEVec<ProximityError>>
    where I: IntoIterator<Item = (Isometry3<f64>, SharedShape)> {
        let elements = elements.into_iter().map(|(pose, shape)| Some((Pose::from(pose), shape))).collect::<Vec<_>>();
        Validated::from((elements.len() <= MAX_LEAF_COUNT).ok_or(ProximityError::Capacity { count: elements.len() }))
            .map2(Validated::from(bounds(elements.par_iter().map(Option::as_ref))), |(), bounds| Self {
                elements,
                bvh: Bvh::from_iter(strategy, bounds.into_iter().flatten().enumerate()),
                workspace: None,
            })
            .ok()
    }

    pub fn place<I>(&mut self, changes: I) -> Result<(), NEVec<ProximityError>>
    where I: IntoIterator<Item = (usize, Option<(Isometry3<f64>, SharedShape)>)> {
        let changes = changes.into_iter().map(|(index, element)| (index, element.map(|(pose, shape)| (Pose::from(pose), shape)))).collect::<Vec<_>>();
        let slots = changes.iter().map(|&(index, _)| index.saturating_add(1)).fold(self.elements.len(), usize::max);
        let bounds = Validated::from((slots <= MAX_LEAF_COUNT).ok_or(ProximityError::Capacity { count: slots }))
            .map2(Validated::from(bounds(changes.par_iter().map(|(_, element)| element.as_ref()))), |(), bounds| bounds)
            .ok()?;
        let needed = changes.iter().filter_map(|(index, element)| element.as_ref().map(|_| index + 1)).fold(self.elements.len(), usize::max);
        self.elements.resize_with(needed, || None);
        let refit = iter::zip(changes, bounds)
            .map(|((index, element), aabb)| {
                let leaf = index.strict_cast::<u32>();
                match aabb {
                    Some(aabb) => {
                        self.bvh.insert_or_update_partially(aabb, leaf, 0.0);
                        self.elements[index] = element;
                        true
                    }
                    None if self.elements.get_mut(index).and_then(Option::take).is_some() => {
                        self.bvh.remove(leaf);
                        true
                    }
                    None => false,
                }
            })
            .reduce(core::ops::BitOr::bitor)
            .unwrap_or(false);
        _ = refit.then(|| {
            let workspace = self.workspace.get_or_insert_default();
            self.bvh.refit_parallel(workspace);
            self.bvh.optimize_incremental(workspace);
        });
        Ok(())
    }

    fn element(&self, leaf: u32) -> Option<(usize, &Pose, &SharedShape)> {
        let index = leaf.strict_cast::<usize>();
        self.elements[index].as_ref().map(|(pose, shape)| (index, pose, shape))
    }

    fn nearest<T>(&self, limit: f64, aabb_cost: impl Fn(&BvhNode, f64) -> f64, leaf_cost: impl Fn(u32, f64) -> Option<(f64, T)>) -> Option<(f64, T)> {
        let selected = Cell::new(None::<(u32, f64, T)>);
        _ = self.bvh.find_best(limit, aabb_cost, |leaf, best| {
            let (cost, value) = leaf_cost(leaf, best)?;
            let previous = selected.take();
            let wins = cost < limit && previous.as_ref().is_none_or(|&(index, distance, _)| cost.total_cmp(&distance).then(leaf.cmp(&index)).is_lt());
            selected.set(wins.then_some((leaf, cost, value)).or(previous));
            wins.then(|| cost.next_up())
        });
        selected.into_inner().map(|(_, cost, value)| (cost, value))
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Shortfall {
    #[display("no correspondence inside the bound")]
    Unmatched,
    #[display("no rigid fit from collinear or coincident correspondences")]
    Degenerate,
}

#[derive(Debug, thiserror::Error)]
pub enum ProximityError {
    #[error("{count} elements exceed the {MAX_LEAF_COUNT} leaf limit of the bounding volume hierarchy")]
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

fn bounds<'element>(elements: impl IndexedParallelIterator<Item = Option<&'element (Pose, SharedShape)>>) -> Result<Vec<Option<Aabb>>, ProximityError> {
    let bounds = elements.map(|element| element.map(|(pose, shape)| shape.compute_aabb(pose))).collect::<Vec<_>>();
    finite(bounds.iter().map(|aabb| aabb.is_none_or(|aabb| [aabb.mins, aabb.maxs].iter().all(|&corner| representable(&Point3::from(corner)))))).map(|()| bounds)
}

fn representable(point: &Point3<f64>) -> bool { nalgebra::distance_squared(point, &-point).is_finite() }

fn bounded<I>(points: I) -> Result<(), ProximityError>
where I: IntoIterator<Item: Borrow<Point3<f64>>> {
    finite(points.into_iter().map(|point| representable(point.borrow())))
}

fn finite(verdicts: impl IntoIterator<Item = bool>) -> Result<(), ProximityError> {
    verdicts.into_iter().positions(|finite| !finite).try_into_nonempty_iter().map(NonEmptyIterator::collect::<NEVec<_>>).map_or(Ok(()), |indices| Err(ProximityError::NonFinite { indices }))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod cloud;
pub mod contacts;
pub mod projections;
pub mod rays;
pub mod registration;
