use core::cell::RefCell;
use core::iter;

use glamx::DPose3;
use nalgebra::{Isometry3, Point3};
use nonempty_collections::NEVec;
use parry3d_f64::bounding_volume::Aabb;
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
    elements: Vec<Option<(DPose3, SharedShape)>>,
    #[as_ref]
    bvh: Bvh,
    #[derive_where(skip(Debug, Clone))]
    workspace: Option<Box<BvhWorkspace>>,
}

impl Assembly {
    pub(super) const MAX_LEAF_COUNT: usize = u32::MAX.strict_cast::<usize>() >> 2;

    pub fn new<I>(strategy: BvhBuildStrategy, elements: I) -> Result<Self, NEVec<ProximityError>>
    where I: IntoIterator<Item = (Isometry3<f64>, SharedShape)> {
        let elements = elements.into_iter().map(|(pose, shape)| (DPose3::from(pose), shape)).collect::<Vec<_>>();
        let bounds = elements.par_iter().map(|(pose, shape)| shape.compute_aabb(pose)).collect::<Vec<_>>();
        Self::capacity(elements.len(), iter::zip(&elements, &bounds).map(|((pose, _), aabb)| bounded(pose, aabb)))?;
        Ok(Self { elements: elements.into_iter().map(Some).collect(), bvh: Bvh::from_leaves(strategy, &bounds), workspace: None })
    }

    fn element(&self, leaf: u32) -> Option<(usize, &DPose3, &SharedShape)> {
        let index = leaf.strict_cast::<usize>();
        self.elements[index].as_ref().map(|(pose, shape)| (index, pose, shape))
    }

    pub(super) fn leaf(&self, leaf: u32) -> Option<(usize, &DPose3, &SharedShape, Aabb)> {
        let (index, pose, shape) = self.element(leaf)?;
        Some((index, pose, shape, self.bvh.leaf_node(leaf)?.aabb()))
    }

    pub(super) fn leaves(&self) -> impl ParallelIterator<Item = (usize, &DPose3, &SharedShape, Aabb)> {
        self.elements.par_iter().enumerate().filter_map(|(index, _)| self.leaf(index.strict_cast::<u32>()))
    }

    pub(super) fn candidates(&self, intersects: impl Fn(&BvhNode) -> bool) -> impl Iterator<Item = (usize, &DPose3, &SharedShape)> { self.bvh.leaves(intersects).filter_map(|leaf| self.element(leaf)) }

    pub(super) fn nearest<T>(
        &self,
        limit: f64,
        aabb_cost: impl Fn(&BvhNode, f64) -> f64,
        leaf_cost: impl Fn((usize, &DPose3, &SharedShape), f64) -> Option<(f64, T)>,
    ) -> Option<(f64, (usize, &DPose3, &SharedShape), T)> {
        let selected = RefCell::new(None::<(f64, (usize, &DPose3, &SharedShape), T)>);
        _ = self.bvh.find_best(limit, aabb_cost, |leaf, best| {
            let element = self.element(leaf)?;
            let (cost, value) = leaf_cost(element, best)?;
            let mut current = selected.borrow_mut();
            let wins = cost < limit && current.as_ref().is_none_or(|&(distance, (index, ..), _)| cost.total_cmp(&distance).then(element.0.cmp(&index)).is_lt());
            wins.then(|| {
                *current = Some((cost, element, value));
                cost.next_up()
            })
        });
        selected.into_inner()
    }

    pub fn place<I>(&mut self, changes: I) -> Result<(), NEVec<ProximityError>>
    where I: IntoIterator<Item = (usize, Option<(Isometry3<f64>, SharedShape)>)> {
        let mut changes = changes.into_iter().map(|(index, element)| (index, element.map(|(pose, shape)| (DPose3::from(pose), shape, Aabb::new_invalid())))).collect::<Vec<_>>();
        changes.par_iter_mut().filter_map(|(_, element)| element.as_mut()).for_each(|(pose, shape, aabb)| *aabb = shape.compute_aabb(pose));
        let (slots, required) = changes.iter().fold((0_usize, 0_usize), |(slots, required), (index, element)| {
            let end = index.saturating_add(1);
            (slots.max(end), element.as_ref().map_or(required, |_| required.max(end)))
        });
        Self::capacity(slots, changes.iter().map(|(_, element)| element.as_ref().is_none_or(|(pose, _, aabb)| bounded(pose, aabb))))?;

        let refit = required > 0 || changes.iter().any(|(index, _)| self.elements.get(*index).is_some_and(Option::is_some));
        self.elements.resize_with(self.elements.len().max(required), || None);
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

    fn capacity(count: usize, bounds: impl Iterator<Item = bool>) -> Result<(), NEVec<ProximityError>> {
        let bounds = invalid(bounds.enumerate().filter_map(|(index, valid)| (!valid).then_some(index)).collect());
        Validated::from((count <= Self::MAX_LEAF_COUNT).ok_or(ProximityError::Capacity { count })).map2(Validated::from(bounds), |(), ()| ()).ok()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn bounded(pose: &DPose3, aabb: &Aabb) -> bool {
    pose.rotation.is_finite() && aabb.mins.cmple(aabb.maxs).all() && [pose.translation, aabb.mins, aabb.maxs].into_iter().all(|point| representable(&Point3::from(point)))
}
