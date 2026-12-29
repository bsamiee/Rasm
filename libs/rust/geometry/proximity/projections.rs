use glamx::DPose3;
use nalgebra::{Point3, Unit, Vector3};
use nonempty_collections::NEVec;
use parry3d_f64::math::Vector;
use parry3d_f64::query::{PointProjection, PointQuery as _};
use parry3d_f64::shape::{FeatureId, SharedShape, SubShapeId};
use rayon::iter::{IndexedParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::tf64::PositiveFinite;
use validated::Validated;

use crate::errors::bounded;
use crate::{Assembly, ProximityError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Projection {
    pub element: usize,
    pub subshape: SubShapeId,
    pub point: Point3<f64>,
    pub distance: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn project(assembly: &Assembly, points: &[Point3<f64>], max_distance: Option<PositiveFinite>) -> Result<Vec<Option<Projection>>, NEVec<ProximityError>> {
    bounded(points)?;
    points
        .par_iter()
        .enumerate()
        .map(|(index, &point)| nearest_surface(assembly, index, point, max_distance, false).map(|result| result.map(|(projection, _)| projection)))
        .collect::<Validated<Vec<_>, _>>()
        .ok()
}

pub(super) fn nearest_surface(
    assembly: &Assembly,
    index: usize,
    point: Point3<f64>,
    max_distance: Option<PositiveFinite>,
    estimate_normal: bool,
) -> Result<Option<(Projection, Option<Unit<Vector3<f64>>>)>, ProximityError> {
    let target = Vector::from(point);
    let normal_at = |pose: &DPose3, shape: &SharedShape, projection: PointProjection, feature| {
        let witness = pose.inverse_transform_point(projection.point);
        let direction = shape.feature_normal_at_point(projection.subshape, feature, witness).map_or(target - projection.point, |normal| pose.transform_vector(normal));
        Unit::try_new(Vector3::from(direction), 0.0)
    };

    assembly
        .nearest(
            max_distance.map_or(f64::INFINITY, |bound| bound.get().next_up()),
            |node, _| node.aabb().distance_to_local_point(target, true),
            |leaf, best| {
                let element @ (_, pose, shape) = assembly.element(leaf)?;
                surface(shape, pose, target, best, estimate_normal).map(|(distance, projection, feature)| (distance, (element, projection, feature)))
            },
        )
        .map(|(distance, ((element, pose, shape), projection, feature))| match shape.as_compound() {
            Some(compound) if compound.contains_point(pose, target) => Err(ProximityError::Compound { point: index, element }),
            Some(_) | None => {
                let normal = estimate_normal.then(|| normal_at(pose, shape, projection, feature)).flatten();
                Ok((signed(element, projection, distance, projection.is_inside), normal))
            }
        })
        .transpose()
}

pub fn containing(assembly: &Assembly, points: &[Point3<f64>], tolerance: PositiveFinite) -> Result<Vec<Vec<Projection>>, ProximityError> {
    let tolerance = tolerance.get();
    bounded(points)?;
    Ok(points
        .par_iter()
        .copied()
        .map(Vector::from)
        .map(|target| {
            let mut projections = assembly
                .as_ref()
                .leaves(|node| node.aabb().distance_to_local_point(target, true) <= tolerance)
                .filter_map(|leaf| {
                    let (element, pose, shape) = assembly.element(leaf)?;
                    let (distance, projection, _) = surface(shape, pose, target, f64::INFINITY, false)?;
                    let inside = match shape.as_composite_shape() {
                        Some(_) => shape.contains_point(pose, target),
                        None => projection.is_inside,
                    };
                    (inside || distance <= tolerance).then(|| signed(element, projection, distance, inside))
                })
                .collect::<Vec<_>>();
            projections.sort_unstable_by(|left, right| left.distance.total_cmp(&right.distance).then(left.element.cmp(&right.element)));
            projections
        })
        .collect())
}

fn surface(shape: &SharedShape, pose: &DPose3, target: Vector, bound: f64, estimate_normal: bool) -> Option<(f64, PointProjection, FeatureId)> {
    let (projection, feature) = match shape.as_ball() {
        Some(ball) if target == pose.translation => (PointProjection::new(true, pose.transform_point(Vector::X * ball.radius)), FeatureId::Face(0)),
        _ if estimate_normal && shape.as_composite_shape().is_none() && shape.as_heightfield().is_none() => shape.project_point_and_get_feature(pose, target),
        _ => (shape.project_point_with_max_dist(pose, target, false, bound)?, FeatureId::Unknown),
    };
    let distance = projection.point.distance(target);
    (distance <= bound).then_some((distance, projection, feature))
}

fn signed(element: usize, projection: PointProjection, distance: f64, inside: bool) -> Projection {
    Projection {
        element,
        subshape: projection.subshape,
        point: Point3::from(projection.point),
        distance: match distance {
            magnitude if inside => -magnitude,
            magnitude => magnitude,
        },
    }
}
