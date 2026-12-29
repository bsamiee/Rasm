use glamx::DPose3;
use nalgebra::{Point3, Vector3};
use nonempty_collections::NEVec;
use parry3d_f64::bounding_volume::{Aabb, BoundingVolume as _};
use parry3d_f64::math::Vector;
use parry3d_f64::partitioning::BvhNode;
use parry3d_f64::query::{self, Contact, ShapeDistance, Unsupported};
use parry3d_f64::shape::{Shape, SharedShape, SubShapeId, TypedCompositeShape as _};
use rayon::iter::ParallelIterator as _;
use typed_floats::tf64::PositiveFinite;
use validated::Validated;

use crate::{Assembly, ProximityError};

// --- [TYPES] ---------------------------------------------------------------------------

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
    assembly
        .leaves()
        .flat_map_iter(|element @ (_, _, _, aabb)| {
            let reach = BvhNode::leaf(aabb.loosened(prediction), 0);
            candidates.as_ref().leaves(move |node| node.intersects(&reach)).filter_map(move |partner| candidates.leaf(partner)).map(move |candidate| (element, candidate))
        })
        .filter(|&((index, ..), (partner, ..))| (other.is_some() || index < partner) && rule(index, partner))
        .filter_map(|(element, candidate)| clash(element, candidate, prediction).transpose())
        .collect::<Validated<Vec<Clash>, ProximityError>>()
        .ok()
}

pub fn separations(assembly: &Assembly, other: Option<&Assembly>, max_distance: Option<PositiveFinite>, rule: impl Fn(usize, usize) -> bool + Sync) -> Result<Vec<Clash>, NEVec<ProximityError>> {
    let candidates = other.unwrap_or(assembly);
    assembly
        .leaves()
        .filter_map(|element @ (index, pose, shape, aabb)| {
            let (_, nearest) = candidates.nearest(
                max_distance.map_or(f64::INFINITY, |bound| bound.get().next_up()),
                |node, _| {
                    let bounds = node.aabb();
                    (aabb.mins - bounds.maxs).max(bounds.mins - aabb.maxs).max(Vector::ZERO).length()
                },
                |partner, _| {
                    let (candidate, candidate_pose, candidate_shape) = candidates.element(partner).filter(|&(partner, ..)| (other.is_some() || partner != index) && rule(index, partner))?;
                    Some(match query::distance(pose, &**shape, candidate_pose, &**candidate_shape) {
                        Ok(ShapeDistance { distance, .. }) => (distance, Ok(partner)),
                        Err(Unsupported) => (f64::NEG_INFINITY, Err(ProximityError::Unsupported { left: index, right: candidate, shapes: [shape.shape_type(), candidate_shape.shape_type()] })),
                    })
                },
            )?;
            nearest.map(|partner| candidates.leaf(partner)).and_then(|partner| partner.map_or(Ok(None), |candidate| clash(element, candidate, f64::INFINITY))).transpose()
        })
        .collect::<Validated<Vec<Clash>, ProximityError>>()
        .ok()
}

fn clash(element: (usize, &DPose3, &SharedShape, Aabb), candidate: (usize, &DPose3, &SharedShape, Aabb), clearance: f64) -> Result<Option<Clash>, ProximityError> {
    fn enclosed_witness(pose: &DPose3, shape: &dyn Shape, bounds: Aabb, outer @ (outer_pose, outer_shape, outer_aabb): (&DPose3, &SharedShape, Aabb)) -> Option<Vector> {
        match shape.as_composite_shape() {
            None => outer_aabb.contains(&bounds).then(|| shape.project_point(pose, bounds.maxs, false).point).filter(|&point| outer_shape.contains_point(outer_pose, point)),
            Some(parts) => {
                let local = outer_aabb.transform_by(&pose.inverse());
                let compose = |&placement: &DPose3| *pose * placement;
                parts.bvh().intersect_aabb(&local).find_map(|part| {
                    parts.map_untyped_part_at(part, |placement, part, _| {
                        let pose = placement.map_or(*pose, compose);
                        enclosed_witness(&pose, part, part.compute_aabb(&pose), outer)
                    })?
                })
            }
        }
    }

    let witness = |Contact { point1, point2, normal1, dist, subshape1, subshape2, .. }: Contact| Interference::Contact {
        points: [point1, point2].map(Point3::from),
        normal: Vector3::from(normal1),
        dist,
        subshapes: [subshape1, subshape2],
    };
    let nested = |(inner, inner_pose, inner_shape, inner_bounds): (usize, &DPose3, &SharedShape, Aabb), (_, outer_pose, outer_shape, outer_aabb): (usize, &DPose3, &SharedShape, Aabb)| {
        enclosed_witness(inner_pose, &**inner_shape, inner_bounds, (outer_pose, outer_shape, outer_aabb)).map(|point| Interference::Nested { point: Point3::from(point), inner })
    };
    let prediction = match (element.2.as_composite_shape(), candidate.2.as_composite_shape()) {
        (None, None) => f64::INFINITY,
        _ => {
            let scale = (element.1.translation - candidate.1.translation).abs().max_element().max(element.3.extents().max_element()).max(candidate.3.extents().max_element());
            scale.mul_add(f64::EPSILON, clearance).next_up()
        }
    };
    let contact = query::contact(element.1, &**element.2, candidate.1, &**candidate.2, prediction)
        .map_err(|Unsupported| ProximityError::Unsupported { left: element.0, right: candidate.0, shapes: [element.2.shape_type(), candidate.2.shape_type()] })?
        .filter(|contact| contact.dist <= clearance);

    Ok(contact
        .filter(|contact| contact.dist <= 0.0)
        .map(witness)
        .or_else(|| nested(element, candidate))
        .or_else(|| nested(candidate, element))
        .or_else(|| contact.map(witness))
        .map(|interference| Clash { left: element.0, right: candidate.0, interference }))
}
