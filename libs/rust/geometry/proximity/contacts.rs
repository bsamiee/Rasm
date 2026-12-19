use core::ops::Mul;

use nalgebra::{Point3, Vector3};
use nonempty_collections::NEVec;
use parry3d_f64::bounding_volume::{Aabb, BoundingVolume as _};
use parry3d_f64::math::{Pose, Vector};
use parry3d_f64::partitioning::BvhNode;
use parry3d_f64::query::{self, Contact, ShapeDistance, Unsupported};
use parry3d_f64::shape::{Shape, SharedShape, SubShapeId, TypedCompositeShape as _};
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use typed_floats::tf64::PositiveFinite;
use validated::Validated;

use crate::{Assembly, ProximityError};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Interference {
    Contact { points: [Point3<f64>; 2], normal: Vector3<f64>, dist: f64, subshapes: [SubShapeId; 2] },
    Nested { point: Point3<f64>, inner: usize },
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Clash {
    pub left: usize,
    pub right: usize,
    pub interference: Interference,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn clashes(assembly: &Assembly, other: Option<&Assembly>, clearance: PositiveFinite, rule: impl Fn(usize, usize) -> bool + Sync) -> Result<Vec<Clash>, NEVec<ProximityError>> {
    let prediction = clearance.get();
    let candidates = other.unwrap_or(assembly);
    (0..assembly.elements.len())
        .into_par_iter()
        .filter_map(|slot| leaf(assembly, slot.strict_cast::<u32>()))
        .flat_map_iter(|element @ (_, _, _, aabb)| {
            let reach = aabb.loosened(prediction);
            candidates.bvh.leaves(move |node| reach.intersects(&node.aabb())).filter_map(move |partner| leaf(candidates, partner)).map(move |candidate| (element, candidate))
        })
        .filter(|&((index, ..), (partner, ..))| (other.is_some() || index < partner) && rule(index, partner))
        .filter_map(|(element, candidate)| clash(element, candidate, prediction).transpose())
        .collect::<Validated<Vec<Clash>, ProximityError>>()
        .ok()
}

pub fn separations(assembly: &Assembly, other: Option<&Assembly>, max_distance: Option<PositiveFinite>, rule: impl Fn(usize, usize) -> bool + Sync) -> Result<Vec<Clash>, NEVec<ProximityError>> {
    let candidates = other.unwrap_or(assembly);
    (0..assembly.elements.len())
        .into_par_iter()
        .filter_map(|slot| leaf(assembly, slot.strict_cast::<u32>()))
        .filter_map(|element @ (index, pose, shape, aabb)| {
            let (_, nearest) = candidates.nearest(
                max_distance.map_or(f64::INFINITY, |bound| bound.get().next_up()),
                |node, _| {
                    let bounds = node.aabb();
                    (aabb.mins - bounds.maxs).max(bounds.mins - aabb.maxs).max(Vector::ZERO).length()
                },
                |partner, _| {
                    let candidate @ (_, candidate_pose, candidate_shape, _) = leaf(candidates, partner).filter(|&(partner, ..)| (other.is_some() || partner != index) && rule(index, partner))?;
                    Some(match query::distance(pose, &**shape, candidate_pose, &**candidate_shape) {
                        Ok(ShapeDistance { distance, .. }) => (distance, Ok(candidate)),
                        Err(Unsupported) => (f64::NEG_INFINITY, Err(unsupported(element, candidate))),
                    })
                },
            )?;
            nearest.and_then(|candidate| clash(element, candidate, f64::INFINITY)).transpose()
        })
        .collect::<Validated<Vec<Clash>, ProximityError>>()
        .ok()
}

fn leaf(owner: &Assembly, index: u32) -> Option<(usize, &Pose, &SharedShape, Aabb)> {
    owner.element(index).zip(owner.bvh.leaf_node(index).map(BvhNode::aabb)).map(|((element, pose, shape), aabb)| (element, pose, shape, aabb))
}

fn clash(element: (usize, &Pose, &SharedShape, Aabb), candidate: (usize, &Pose, &SharedShape, Aabb), clearance: f64) -> Result<Option<Clash>, ProximityError> {
    fn enclosed_witness(pose: &Pose, shape: &dyn Shape, (outer_pose, outer_shape, outer_aabb): (&Pose, &SharedShape, Aabb)) -> Option<Vector> {
        shape.as_composite_shape().map_or_else(
            || {
                let bounds = shape.compute_aabb(pose);
                outer_aabb.contains(&bounds).then(|| shape.project_point(pose, bounds.maxs, false).point).filter(|&point| outer_shape.contains_point(outer_pose, point))
            },
            |parts| {
                let local = outer_aabb.transform_by(&pose.inverse());
                parts.bvh().intersect_aabb(&local).find_map(|part| {
                    parts
                        .map_untyped_part_at(part, |placement, part, _| {
                            let world = placement.into_iter().copied().fold(*pose, Mul::mul);
                            enclosed_witness(&world, part, (outer_pose, outer_shape, outer_aabb))
                        })
                        .flatten()
                })
            },
        )
    }

    let witness = |Contact { point1, point2, normal1, dist, subshape1, subshape2, .. }: Contact| Interference::Contact {
        points: [point1, point2].map(Point3::from),
        normal: Vector3::from(normal1),
        dist,
        subshapes: [subshape1, subshape2],
    };
    let nested = |(inner, inner_pose, inner_shape, _): (usize, &Pose, &SharedShape, Aabb), (_, outer_pose, outer_shape, outer_aabb): (usize, &Pose, &SharedShape, Aabb)| {
        enclosed_witness(inner_pose, &**inner_shape, (outer_pose, outer_shape, outer_aabb)).map(|point| Interference::Nested { point: Point3::from(point), inner })
    };
    let contact =
        query::contact(element.1, &**element.2, candidate.1, &**candidate.2, f64::INFINITY).map_err(|Unsupported| unsupported(element, candidate))?.filter(|contact| contact.dist <= clearance);
    Ok(contact
        .filter(|contact| contact.dist <= 0.0)
        .map(witness)
        .or_else(|| nested(element, candidate))
        .or_else(|| nested(candidate, element))
        .or_else(|| contact.map(witness))
        .map(|interference| Clash { left: element.0, right: candidate.0, interference }))
}

fn unsupported((left, _, shape, _): (usize, &Pose, &SharedShape, Aabb), (right, _, candidate, _): (usize, &Pose, &SharedShape, Aabb)) -> ProximityError {
    ProximityError::Unsupported { left, right, shapes: [shape.shape_type(), candidate.shape_type()] }
}
