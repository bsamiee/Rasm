use core::ops::{Bound, RangeBounds};

use glamx::DPose3;
use nalgebra::{Isometry3, Point3, Unit, Vector3};
use nonempty_collections::NEVec;
use parry3d_f64::bounding_volume::BoundingVolume as _;
use parry3d_f64::math::Vector;
use parry3d_f64::query::{self, Ray, RayCast as _, RayIntersection, ShapeCastHit, ShapeCastOptions, ShapeCastStatus, Unsupported};
use parry3d_f64::shape::{FeatureId, SharedShape, SubShapeId};
use rayon::iter::{IndexedParallelIterator, IntoParallelIterator, ParallelIterator as _};
use typed_floats::tf64::PositiveFinite;
use validated::Validated;

use crate::errors::{collect_finite, representable};
use crate::{Assembly, ProximityError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Hit {
    pub element: usize,
    pub subshape: SubShapeId,
    pub feature: FeatureId,
    pub point: Point3<f64>,
    pub normal: Vector3<f64>,
    pub time_of_impact: f64,
}

#[derive(Debug, Clone, Copy)]
pub struct RayQuery<'scene> {
    assembly: &'scene Assembly,
    interval: Option<(Ray, f64, f64)>,
}

impl RayQuery<'_> {
    #[must_use]
    pub fn first(self) -> Option<Hit> {
        let (ray, start, reach) = self.interval?;
        self.assembly
            .nearest(
                reach,
                |node, best| node.cast_ray(&ray, best),
                |(_, pose, shape), best| shape.cast_ray_and_get_normal(pose, &ray, best, false).map(|intersection| (intersection.time_of_impact, intersection)),
            )
            .map(|(_, (element, ..), intersection)| hit(&ray, start, element, intersection))
    }

    pub fn crossings(self) -> impl Iterator<Item = Hit> {
        self.interval.into_iter().flat_map(move |(ray, start, reach)| {
            self.assembly.candidates(move |node| node.aabb().intersects_local_ray(&ray, reach)).filter_map(move |(element, pose, shape)| {
                shape.cast_ray_and_get_normal(pose, &ray, reach, false).filter(|intersection| intersection.time_of_impact < reach).map(|intersection| hit(&ray, start, element, intersection))
            })
        })
    }

    #[must_use]
    pub fn sorted_crossings(self) -> Vec<Hit> {
        let mut hits = self.crossings().collect::<Vec<_>>();
        hits.sort_unstable_by(|left, right| left.time_of_impact.total_cmp(&right.time_of_impact).then(left.element.cmp(&right.element)));
        hits
    }

    #[must_use]
    pub fn occluded(self) -> bool {
        self.interval.is_some_and(|(ray, _, reach)| {
            self.assembly
                .candidates(|node| node.aabb().intersects_local_ray(&ray, reach))
                .any(|(_, pose, shape)| shape.cast_ray(pose, &ray, reach, true).is_some_and(|time_of_impact| time_of_impact < reach))
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Obstruction {
    pub element: usize,
    pub subshapes: [SubShapeId; 2],
    pub points: [Point3<f64>; 2],
    pub normal: Vector3<f64>,
    pub status: ShapeCastStatus,
    pub time_of_impact: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BATCH_QUERIES]

pub fn map_batch<'scene, R, P, T>(
    assembly: &'scene Assembly,
    rays: impl IntoParallelIterator<Item = (P, (Point3<f64>, Unit<Vector3<f64>>, R)), Iter: IndexedParallelIterator>,
    project: impl Fn(P, RayQuery<'scene>) -> T + Sync,
) -> Result<Vec<T>, ProximityError>
where
    R: RangeBounds<PositiveFinite> + Send,
    P: Send,
    T: Send,
{
    cast(rays.into_par_iter().map(|(payload, (origin, direction, interval))| (payload, Some(origin), direction, interval)), |interval, payload| project(payload, RayQuery { assembly, interval }))
}

pub fn query<'scene, R, T>(
    assembly: &'scene Assembly,
    rays: impl IntoParallelIterator<Item = (Point3<f64>, Unit<Vector3<f64>>, R), Iter: IndexedParallelIterator>,
    project: impl Fn(RayQuery<'scene>) -> T + Sync,
) -> Result<Vec<T>, ProximityError>
where
    R: RangeBounds<PositiveFinite> + Send,
    T: Send,
{
    map_batch(assembly, rays.into_par_iter().map(|ray| ((), ray)), |(), ray| project(ray))
}

fn hit(ray: &Ray, start: f64, element: usize, RayIntersection { time_of_impact, normal, feature, subshape }: RayIntersection) -> Hit {
    Hit { element, subshape, feature, point: Point3::from(ray.point_at(time_of_impact)), normal: Vector3::from(normal), time_of_impact: start + time_of_impact }
}

pub fn sweeps<R, B>(assembly: &Assembly, clearance: PositiveFinite, bodies: B) -> Result<Vec<Option<Obstruction>>, NEVec<ProximityError>>
where
    R: RangeBounds<PositiveFinite> + Send,
    B: IntoParallelIterator<Item = (Isometry3<f64>, SharedShape, Unit<Vector3<f64>>, R), Iter: IndexedParallelIterator>,
{
    let clearance = clearance.get();
    cast(
        bodies.into_par_iter().enumerate().map(|(body, (pose, shape, direction, interval))| {
            let pose = DPose3::from(pose);
            let origin = pose.is_finite().then(|| Point3::from(pose.translation));
            ((body, pose, shape), origin, direction, interval)
        }),
        |interval, (body, pose, shape)| {
            let (ray, start, reach) = interval?;
            let pose = DPose3 { translation: ray.origin, ..pose };
            let bounds = shape.compute_aabb(&pose);
            let path = Ray::new(bounds.center(), ray.dir);
            let half_extents = bounds.loosened(clearance).half_extents();

            assembly
                .nearest(
                    reach,
                    |node, best| node.aabb().add_half_extents(half_extents).cast_local_ray(&path, best, true).unwrap_or(f64::INFINITY),
                    |(element, element_pose, element_shape), best| match query::cast_shapes(&pose, ray.dir, &*shape, element_pose, Vector::ZERO, &**element_shape, ShapeCastOptions {
                        max_time_of_impact: best,
                        target_distance: clearance,
                        ..ShapeCastOptions::default()
                    }) {
                        Ok(Some(swept)) => Some((swept.time_of_impact, Ok(swept))),
                        Ok(None) => None,
                        Err(Unsupported) => Some((f64::NEG_INFINITY, Err(ProximityError::Unsupported { left: body, right: element, shapes: [shape.shape_type(), element_shape.shape_type()] }))),
                    },
                )
                .map(|(_, (element, element_pose, _), swept)| {
                    swept.map(|ShapeCastHit { time_of_impact, witness1, witness2, normal1, status, subshape1, subshape2, .. }| Obstruction {
                        element,
                        subshapes: [subshape1, subshape2],
                        points: [DPose3 { translation: ray.point_at(time_of_impact), ..pose }.transform_point(witness1), element_pose.transform_point(witness2)].map(Point3::from),
                        normal: Vector3::from(pose.transform_vector(normal1)),
                        status,
                        time_of_impact: start + time_of_impact,
                    })
                })
        },
    )?
    .into_iter()
    .map(Option::transpose)
    .collect::<Validated<Vec<_>, ProximityError>>()
    .ok()
}

// --- [RAY_INTERVALS]

fn cast<X, R, T>(rays: impl IndexedParallelIterator<Item = (X, Option<Point3<f64>>, Unit<Vector3<f64>>, R)>, answer: impl Fn(Option<(Ray, f64, f64)>, X) -> T + Sync) -> Result<Vec<T>, ProximityError>
where
    X: Send,
    R: RangeBounds<PositiveFinite> + Send,
    T: Send,
{
    collect_finite(|invalid| {
        rays.enumerate()
            .map(|(index, (input, origin, direction, interval))| {
                let prepared = match prepare(origin, direction.into_inner(), interval) {
                    Some(interval @ (_, _, reach)) => (reach > 0.0).then_some(interval),
                    None => {
                        invalid.lock().push(index);
                        None
                    }
                };
                answer(prepared, input)
            })
            .collect()
    })
}

fn prepare(origin: Option<Point3<f64>>, direction: Vector3<f64>, interval: impl RangeBounds<PositiveFinite>) -> Option<(Ray, f64, f64)> {
    let start = match interval.start_bound().map(PositiveFinite::get) {
        Bound::Included(start) => start,
        Bound::Excluded(start) => start.next_up(),
        Bound::Unbounded => 0.0,
    };
    let reach = match interval.end_bound().map(PositiveFinite::get) {
        Bound::Included(end) if start <= end => (end - start).next_up(),
        Bound::Excluded(end) if start < end => end - start,
        Bound::Unbounded => f64::INFINITY,
        Bound::Included(_) | Bound::Excluded(_) => 0.0,
    };

    let origin = origin.map(|origin| origin + direction * start).filter(|origin| representable(origin) && direction.iter().all(|coordinate| coordinate.is_finite()))?;
    Some((Ray::new(Vector::from(origin), Vector::from(direction)), start, reach))
}
