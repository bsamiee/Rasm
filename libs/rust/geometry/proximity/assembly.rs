use core::cell::RefCell;
use core::iter;

use nalgebra::{Isometry3, Point3};
use nonempty_collections::NEVec;
use parry3d_f64::bounding_volume::Aabb;
use parry3d_f64::math::Pose;
use parry3d_f64::partitioning::{Bvh, BvhBuildStrategy, BvhNode, BvhWorkspace};
use parry3d_f64::shape::SharedShape;
use rayon::iter::{IndexedParallelIterator as _, IntoParallelRefIterator as _, IntoParallelRefMutIterator as _, ParallelIterator};
use validated::Validated;

use crate::ProximityError;
use crate::errors::{invalid, representable};

// --- [TYPES] ---------------------------------------------------------------------------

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
    pub(super) const MAX_LEAF_COUNT: usize = u32::MAX.strict_cast::<usize>() >> 2;

    pub fn new<I>(strategy: BvhBuildStrategy, elements: I) -> Result<Self, NEVec<ProximityError>>
    where I: IntoIterator<Item = (Isometry3<f64>, SharedShape)> {
        let elements = elements.into_iter().map(|(pose, shape)| (Pose::from(pose), shape)).collect::<Vec<_>>();
        let bounds = elements.par_iter().map(|(pose, shape)| shape.compute_aabb(pose)).collect::<Vec<_>>();
        Self::capacity(elements.len(), invalid(iter::zip(&elements, &bounds).enumerate().filter_map(|(index, ((pose, _), aabb))| (!bounded(pose, aabb)).then_some(index))))?;
        Ok(Self { elements: elements.into_iter().map(Some).collect(), bvh: Bvh::from_leaves(strategy, &bounds), workspace: None })
    }

    pub(super) fn element(&self, leaf: u32) -> Option<(usize, &Pose, &SharedShape)> {
        let index = leaf.strict_cast::<usize>();
        self.elements[index].as_ref().map(|(pose, shape)| (index, pose, shape))
    }

    pub(super) fn leaf(&self, leaf: u32) -> Option<(usize, &Pose, &SharedShape, Aabb)> {
        self.element(leaf).zip(self.bvh.leaf_node(leaf).map(BvhNode::aabb)).map(|((index, pose, shape), bounds)| (index, pose, shape, bounds))
    }

    pub(super) fn leaves(&self) -> impl ParallelIterator<Item = (usize, &Pose, &SharedShape, Aabb)> {
        self.elements.par_iter().enumerate().filter_map(|(index, _)| self.leaf(index.strict_cast::<u32>()))
    }

    pub(super) fn nearest<T>(&self, limit: f64, aabb_cost: impl Fn(&BvhNode, f64) -> f64, leaf_cost: impl Fn(u32, f64) -> Option<(f64, T)>) -> Option<(f64, T)> {
        let selected = RefCell::new(None::<(u32, f64, T)>);
        _ = self.bvh.find_best(limit, aabb_cost, |leaf, best| {
            let (cost, value) = leaf_cost(leaf, best)?;
            let mut current = selected.borrow_mut();
            let wins = cost < limit && current.as_ref().is_none_or(|&(index, distance, _)| cost.total_cmp(&distance).then(leaf.cmp(&index)).is_lt());
            wins.then(|| {
                *current = Some((leaf, cost, value));
                cost.next_up()
            })
        });
        selected.into_inner().map(|(_, cost, value)| (cost, value))
    }

    pub fn place<I>(&mut self, changes: I) -> Result<(), NEVec<ProximityError>>
    where I: IntoIterator<Item = (usize, Option<(Isometry3<f64>, SharedShape)>)> {
        let mut changes = changes.into_iter().map(|(index, element)| (index, element.map(|(pose, shape)| (Pose::from(pose), shape, Aabb::new_invalid())))).collect::<Vec<_>>();
        changes.par_iter_mut().filter_map(|(_, element)| element.as_mut()).for_each(|(pose, shape, aabb)| *aabb = shape.compute_aabb(pose));
        let slots = changes.iter().map(|(index, _)| index.saturating_add(1)).max().unwrap_or_default();
        Self::capacity(slots, invalid(changes.iter().enumerate().filter_map(|(index, (_, element))| element.as_ref().filter(|(pose, _, aabb)| !bounded(pose, aabb)).map(|_| index))))?;

        let required = changes.iter().filter_map(|(index, element)| element.as_ref().map(|_| index + 1)).max();
        let refit = required.is_some() || changes.iter().any(|(index, _)| self.elements.get(*index).is_some_and(Option::is_some));
        self.elements.resize_with(self.elements.len().max(required.unwrap_or_default()), || None);
        changes.into_iter().for_each(|(index, element)| {
            let leaf = index.strict_cast::<u32>();
            match element {
                Some((pose, shape, aabb)) => {
                    self.bvh.insert_or_update_partially(aabb, leaf, 0.0);
                    self.elements[index] = Some((pose, shape));
                }
                None if let Some(slot) = self.elements.get_mut(index)
                    && slot.take().is_some() =>
                {
                    self.bvh.remove(leaf);
                }
                None => {}
            }
        });

        _ = refit.then(|| {
            let workspace = self.workspace.get_or_insert_default();
            self.bvh.refit_parallel(workspace);
            self.bvh.optimize_incremental(workspace);
        });
        Ok(())
    }

    fn capacity(count: usize, bounds: Result<(), ProximityError>) -> Result<(), NEVec<ProximityError>> {
        Validated::from((count <= Self::MAX_LEAF_COUNT).ok_or(ProximityError::Capacity { count })).map2(Validated::from(bounds), |(), ()| ()).ok()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn bounded(pose: &Pose, aabb: &Aabb) -> bool {
    pose.rotation.is_finite() && aabb.mins.cmple(aabb.maxs).all() && [pose.translation, aabb.mins, aabb.maxs].into_iter().all(|point| representable(&Point3::from(point)))
}
