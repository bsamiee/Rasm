use core::f64::consts::FRAC_1_SQRT_2;
use core::{cmp, convert, iter};

use itertools::Itertools as _;
use kurbo::{Line, Nearest, ParamCurveNearest as _, Point, Rect, Shape as _};
use nalgebra::{Point3, Unit, Vector3};
use parry3d_f64::bounding_volume::{Aabb, BoundingVolume as _};
use parry3d_f64::math::Vector;
use parry3d_f64::partitioning::{Bvh, BvhBuildStrategy, BvhNode};
use parry3d_f64::query::{Ray, RayCast as _};
use parry3d_f64::shape::Triangle;
use rasm_proximity::{Assembly, rays};
use rayon::iter::{Either, IndexedParallelIterator as _, IntoParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::InvalidNumber;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use super::edges::Feature;
use super::{EdgeKind, Frame, Prepared, Scene, ViewError};
use crate::Visibility;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(super) struct Lines {
    pub(super) vertices: Vec<Point>,
    pub(super) pieces: Vec<Piece>,
}

#[derive(Debug, Clone, Copy)]
pub(super) struct Piece {
    pub(super) ends: [usize; 2],
    pub(super) depths: [f64; 2],
    pub(super) kind: Option<EdgeKind>,
    pub(super) visibility: Visibility,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn lines(frame: &Frame, scene: &Scene, features: Vec<Feature>, tolerance: StrictlyPositiveFinite) -> Result<Lines, ViewError> {
    let tolerance = tolerance.get();
    let squared = tolerance.powi(2);
    let assembly: &Bvh = Assembly::as_ref(&scene.assembly);
    let cell = |point: Point| (point.to_vec2() / (tolerance * FRAC_1_SQRT_2)).round();
    let margins = |point: &Point3<f64>| {
        let homogeneous = frame.clip(point);
        [homogeneous.w - homogeneous.x, homogeneous.w + homogeneous.x, homogeneous.w - homogeneous.y, homogeneous.w + homogeneous.y, homogeneous.w - homogeneous.z, frame.depth(point) + tolerance]
    };
    let clipped = |Feature { ends: [start, end], kind }: Feature| {
        iter::zip(margins(&start), margins(&end))
            .try_fold([0.0_f64, 1.0_f64], |[enter, leave], (from, to)| {
                let crossing = from / (from - to);
                match (from < 0.0, to < 0.0) {
                    (true, true) => None,
                    (true, false) => Some([enter.max(crossing), leave]),
                    (false, true) => Some([enter, leave.min(crossing)]),
                    (false, false) => Some([enter, leave]),
                }
            })
            .filter(|[enter, leave]| enter < leave)
            .map(|stations| Feature { ends: stations.map(|station| start.lerp(&end, station)), kind })
    };
    let sight = |point: &Point3<f64>| {
        let normalized = frame.clip.transform_point(point);
        frame.ray(Point::new(normalized.x, normalized.y))
    };
    let overlapping = |left: &BvhNode, right: &BvhNode| left.aabb().intersects(&right.aabb());
    let meetings = assembly
        .traverse_bvtt_single_tree_parallel::<false>()
        .into_par_iter()
        .map(|(left, right)| cmp::minmax(left, right))
        .chain((0..scene.bodies.len()).into_par_iter().map(|body| [body.strict_cast::<u32>(); 2]))
        .flat_map_iter(|[left, right]| {
            let [near, far] = [left, right].map(|body| &scene.bodies[body.strict_cast::<usize>()].mesh);
            near.bvh()
                .leaf_pairs(far.bvh(), overlapping)
                .filter(move |&(first, second)| left < right || first < second)
                .filter_map(move |(first, second)| meeting(near.triangle(first), far.triangle(second)).and_then(clipped))
        });
    let segments = &features
        .into_par_iter()
        .filter_map(clipped)
        .chain(meetings)
        .filter_map(|Feature { ends: [start, end], kind }| Unit::try_new_and_get(end - start, 0.0).map(|(direction, length)| (start, end, kind, direction, length)))
        .flat_map_iter(|(start, end, kind, direction, length)| {
            let probe = Ray::new(Vector::from(start), Vector::from(direction.into_inner()));
            let along = move |node: &BvhNode| node.aabb().intersects_local_ray(&probe, length);
            let piercings = assembly
                .leaves(along)
                .map(|leaf| &scene.bodies[leaf.strict_cast::<usize>()])
                .flat_map(|Prepared { mesh, .. }| mesh.bvh().leaves(along).filter_map(|face| mesh.triangle(face).cast_local_ray(&probe, length, false)))
                .filter(|&time| tolerance < time && time < length - tolerance)
                .sorted_by(f64::total_cmp)
                .dedup_by(|&kept, &next| next - kept <= tolerance)
                .map(move |time| start + direction.scale(time));
            iter::once(start).chain(piercings).chain([end]).array_windows().map(move |ends| Feature { ends, kind })
        })
        .filter_map(|feature @ Feature { ends: [start, end], .. }| {
            let [head, tail] = [start, end].map(|point| frame.clip(&point));
            let line = Line::new(frame.picture(head)?, frame.picture(tail)?);
            (cell(line.p0) != cell(line.p1)).then_some((feature, [head.w, tail.w], line))
        })
        .collect::<Vec<_>>();
    let contour = |feature: &Feature| {
        feature.kind.is_some_and(|kind| match kind {
            EdgeKind::Crease => false,
            EdgeKind::Silhouette | EdgeKind::Boundary | EdgeKind::Cut => true,
        })
    };
    let endpoints = |segment: usize| [segment * 2, segment * 2 + 1];
    let placed = |segment: usize, line: &Line, point: Point| {
        let Nearest { distance_sq, t: station } = line.nearest(point, 0.0);
        let [first, last] = endpoints(segment);
        let length = line.length();
        (distance_sq <= squared).then_some((station, match (station * length <= tolerance, (1.0 - station) * length <= tolerance) {
            (true, _) => Some(first),
            (false, true) => Some(last),
            (false, false) => None,
        }))
    };
    let position =
        |&(Feature { ends: [start, end], .. }, [entering, leaving], _): &(Feature, [f64; 2], Line), station: f64| start.lerp(&end, station * entering / station.mul_add(entering - leaving, leaving));
    let bounds = |line: &Line| {
        let Rect { x0, y0, x1, y1 } = line.bounding_box();
        Aabb::new(Vector::new(x0, y0, 0.0), Vector::new(x1, y1, 0.0))
    };
    let (contour_indices, contour_bounds): (Vec<_>, Vec<_>) = segments.iter().enumerate().filter(|(_, (feature, ..))| contour(feature)).map(|(index, (_, _, line))| (index, bounds(line))).unzip();
    let contours = Bvh::from_leaves(BvhBuildStrategy::default(), &contour_bounds);
    let (probes, crossings): (Vec<_>, Vec<_>) = segments
        .par_iter()
        .enumerate()
        .flat_map_iter(|(index, segment @ (feature, _, line))| {
            let reach = bounds(line).loosened(tolerance);
            contours
                .leaves(move |node| node.aabb().intersects(&reach))
                .map(|leaf| contour_indices[leaf.strict_cast::<usize>()])
                .filter(move |&other| other != index && (!contour(feature) || index < other))
                .map(move |other| (other, &segments[other]))
                .flat_map(move |(other, crossed @ (_, _, over))| {
                    let node = move |point: Point| Some((point, placed(index, line, point)?, placed(other, over, point)?));
                    let contacts = [line.p0, line.p1, over.p0, over.p1].map(node);
                    let crossing = contacts.iter().all(Option::is_none).then(|| line.crossing_point(*over).and_then(node)).flatten();
                    contacts.into_iter().flatten().chain(crossing).map(move |contact| (other, crossed, contact))
                })
                .filter_map(move |(other, crossed, (point, (near, here), (far, there)))| match (here, there) {
                    (None, None) => {
                        let [own, opposite] = [frame.depth(&position(segment, near)), frame.depth(&position(crossed, far))];
                        (opposite <= own + tolerance || (contour(feature) && own <= opposite + tolerance)).then_some(Either::Right(([(index, near), (other, far)], point)))
                    }
                    (Some(vertex), None) => Some(Either::Left((other, (far, vertex)))),
                    (None, Some(vertex)) => Some(Either::Left((index, (near, vertex)))),
                    (Some(_), Some(_)) => None,
                })
        })
        .partition_map(convert::identity);
    let shared = segments.len() * 2;
    let vertices = segments.iter().flat_map(|(_, _, line)| [line.p0, line.p1]).chain(crossings.iter().map(|&(_, point)| point)).collect::<Vec<_>>();
    let stations =
        iter::chain(probes, crossings.iter().enumerate().flat_map(|(crossing, &(sides, _))| sides.into_iter().map(move |(segment, station)| (segment, (station, shared + crossing))))).into_group_map();
    let (near, far): (Vec<_>, Vec<_>) = segments
        .par_iter()
        .enumerate()
        .flat_map_iter(|(index, segment @ &(Feature { kind, .. }, _, line))| {
            let length = line.length();
            let [first, last] = endpoints(index);
            let point = move |station: f64| position(segment, station);
            iter::once((0.0, first))
                .chain(
                    stations
                        .get(&index)
                        .into_iter()
                        .flatten()
                        .copied()
                        .sorted_by(|(left, _), (right, _)| left.total_cmp(right))
                        .dedup_by(move |&(kept, _), &(next, _)| (next - kept) * length <= tolerance),
                )
                .chain([(1.0, last)])
                .array_windows()
                .map(move |[(from, tail), (to, head)]| {
                    (Piece { ends: [tail, head], depths: [from, to].map(|station| frame.depth(&point(station))), kind, visibility: Visibility::Visible }, point(f64::midpoint(from, to)))
                })
        })
        .partition_map(|(piece, middle)| {
            let (start, _) = sight(&middle);
            match Unit::try_new_and_get(middle - start, 0.0).filter(|_| frame.depth(&middle) > tolerance).map(|(direction, length)| (direction, PositiveFinite::new(length - tolerance))) {
                Some((direction, Ok(reach))) => Either::Right((piece, (start, direction, ..reach))),
                None | Some((_, Err(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite))) => Either::Left(piece),
            }
        });
    let verdicts = rays::occluded(&scene.assembly, far.par_iter().map(|&(_, cast)| cast))?;
    Ok(Lines {
        vertices,
        pieces: iter::chain(near, iter::zip(far, verdicts).map(|((piece, _), occluded)| Piece { visibility: [Visibility::Visible, Visibility::Hidden][usize::from(occluded)], ..piece })).collect(),
    })
}

fn meeting(left: Triangle, right: Triangle) -> Option<Feature> {
    let [left_normal, right_normal] = [left.robust_scaled_normal().try_normalize()?, right.robust_scaled_normal().try_normalize()?].map(Vector3::from);
    let [left_corners @ [left_anchor, ..], right_corners @ [right_anchor, ..]] = [left, right].map(|triangle| triangle.vertices().map(Point3::from));
    let axis = left_normal.cross(&right_normal);
    let order = |first: &Point3<f64>, second: &Point3<f64>| axis.dot(&(first - left_anchor)).total_cmp(&axis.dot(&(second - left_anchor)));
    let span = |triangle: [Point3<f64>; 3], anchor: Point3<f64>, normal: Vector3<f64>| {
        let shifted = triangle.map(|corner| corner - anchor);
        let flush = 64.0 * f64::EPSILON * shifted.iter().map(Vector3::amax).fold(0.0, f64::max);
        let corners = core::array::from_fn::<_, 3, _>(|index| (triangle[index], normal.dot(&shifted[index])));
        let straddles = corners.iter().any(|&(_, side)| side > flush) && corners.iter().any(|&(_, side)| side < -flush);
        let crossing = |[&(from, before), &(to, after)]: [&(Point3<f64>, f64); 2]| {
            let crosses = before.is_sign_positive() != after.is_sign_positive() && after.abs() > flush;
            let touching = before.abs() <= flush;
            touching.then_some(from).or((!touching && crosses).then(|| from.lerp(&to, before / (before - after))))
        };
        corners.iter().circular_array_windows().filter_map(crossing).collect_array::<2>().filter(|_| straddles).map(|[from, to]| cmp::minmax_by(from, to, order))
    };
    let [enter, leave] = span(left_corners, right_anchor, right_normal)?;
    let [entering, leaving] = span(right_corners, left_anchor, left_normal)?;
    let [low, high] = [cmp::max_by(enter, entering, order), cmp::min_by(leave, leaving, order)];
    (axis.norm_squared() > f64::EPSILON && order(&low, &high).is_lt()).then_some(Feature { ends: [low, high], kind: Some(EdgeKind::Crease) })
}
