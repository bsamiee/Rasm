use nalgebra::Point3;
use nonempty_collections::NEVec;
use parry3d_f64::math::{Pose, Vector};
use parry3d_f64::query::{PointProjection, PointQuery as _};
use parry3d_f64::shape::{SharedShape, SubShapeId};
use rayon::iter::{IndexedParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::tf64::PositiveFinite;
use validated::Validated;

use crate::errors::bounded;
use crate::{Assembly, ProximityError};

// --- [MODELS] --------------------------------------------------------------------------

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
    points.par_iter().enumerate().map(|(index, &point)| nearest_surface(assembly, index, point, max_distance)).collect::<Validated<Vec<_>, _>>().ok()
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
                    let projection = surface(shape, pose, target, f64::INFINITY)?;
                    Some(signed(element, projection, projection.point.distance(target), shape.contains_point(pose, target))).filter(|projection| projection.distance <= tolerance)
                })
                .collect::<Vec<_>>();
            projections.sort_unstable_by(|left, right| left.distance.total_cmp(&right.distance).then(left.element.cmp(&right.element)));
            projections
        })
        .collect())
}

pub(super) fn nearest_surface(assembly: &Assembly, index: usize, point: Point3<f64>, max_distance: Option<PositiveFinite>) -> Result<Option<Projection>, ProximityError> {
    let target = Vector::from(point);
    assembly
        .nearest(
            max_distance.map_or(f64::INFINITY, |bound| bound.get().next_up()),
            |node, _| node.aabb().distance_to_local_point(target, true),
            |leaf, best| {
                let element @ (_, pose, shape) = assembly.element(leaf)?;
                surface(shape, pose, target, best).map(|projection| (projection.point.distance(target), (element, projection)))
            },
        )
        .map(|(distance, ((element, pose, shape), projection))| match shape.as_compound() {
            Some(compound) if compound.contains_point(pose, target) => Err(ProximityError::Compound { point: index, element }),
            Some(_) | None => Ok(signed(element, projection, distance, projection.is_inside)),
        })
        .transpose()
}

fn surface(shape: &SharedShape, pose: &Pose, target: Vector, bound: f64) -> Option<PointProjection> {
    match shape.as_ball() {
        Some(ball) if (target - pose.translation).length_squared() == 0.0 => (ball.radius <= bound).then(|| PointProjection::new(true, pose.transform_point(Vector::X * ball.radius))),
        Some(_) | None => shape.project_point_with_max_dist(pose, target, false, bound),
    }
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
