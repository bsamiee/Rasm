use core::{cmp, iter};

use cavalier_contours::core::math::{self, Vector2};
use cavalier_contours::polyline::internal::pline_intersects::{OverlappingSlice, sort_and_join_overlapping_intersects};
use cavalier_contours::polyline::{self, FindIntersectsOptions, PlineBasicIntersect, PlineIntersectsCollection, PlineSource as _, PlineVertex, PlineViewData, SplitResult};
use cavalier_contours::shape_algorithms::IndexedPolyline;
use cavalier_contours::static_aabb2d_index::{Control, NeighborPriorityQueue};
use itertools::{Either, Itertools as _};
use nalgebra::{Point2, UnitVector2};
use typed_floats::tf64::{NonNaNFinite, StrictlyPositiveFinite};

use crate::{Closure, PlanarError, Polyline, Region, Scaling, boundary, measured, segment, surviving, winding_number};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Station<const N: usize> {
    pub point: Point2<f64>,
    pub lengths: [f64; N],
    pub tangents: [UnitVector2<f64>; N],
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Clearance {
    pub point: Point2<f64>,
    pub tangent: UnitVector2<f64>,
    pub distance: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn closest<const CLOSURE: Closure>(polyline: &Polyline<CLOSURE>, point: Point2<f64>, tolerance: StrictlyPositiveFinite) -> Station<1> {
    let spatial = &polyline.outline.spatial_index;
    let mut pending = NeighborPriorityQueue::with_capacity(spatial.count().min(spatial.node_size()));
    let (index, near, _) = nearest(&polyline.outline, Vector2::new(point.x, point.y), tolerance, &mut pending);
    let (length, tangent) = along(polyline, index, near, tolerance);
    Station { point: Point2::new(near.x, near.y), lengths: [length], tangents: [tangent] }
}

#[must_use]
pub fn station<const CLOSURE: Closure>(polyline: &Polyline<CLOSURE>, length: NonNaNFinite, tolerance: StrictlyPositiveFinite) -> Station<1> {
    let (index, point, length) = located(polyline, length.get(), tolerance);
    Station { point: Point2::new(point.x, point.y), lengths: [length], tangents: [tangent(segment(&polyline.outline.polyline, index), point)] }
}

#[must_use]
pub fn intersections<const LEFT: Closure, const RIGHT: Closure>(left: &Polyline<LEFT>, right: &Polyline<RIGHT>, tolerance: StrictlyPositiveFinite) -> Vec<Either<Station<2>, [Station<2>; 2]>> {
    let scaling = Scaling::of([&left.outline.polyline, &right.outline.polyline]);
    let (IndexedPolyline { polyline: first, spatial_index }, second) = (scaling.indexed(&left.outline.polyline), scaling.outline(&right.outline.polyline));
    let (reach, restored) = (scaling.length(tolerance.get()), scaling.inverse());
    let station = |framed: Vector2<f64>, on_left: usize, on_right: usize| {
        let point = restored.point(framed);
        let [(before, ahead), (after, onward)] = [along(left, on_left, point, tolerance), along(right, on_right, point, tolerance)];
        Station { point: Point2::new(point.x, point.y), lengths: [before, after], tangents: [ahead, onward] }
    };
    let along_left = |contact: &Either<Station<2>, [Station<2>; 2]>| match contact {
        Either::Left(Station { lengths: [on_left, _], .. }) => *on_left,
        Either::Right([Station { lengths: [start, _], .. }, Station { lengths: [end, _], .. }]) => start.min(*end),
    };
    let PlineIntersectsCollection { basic_intersects: crossings, overlapping_intersects: mut overlaps } =
        first.find_intersects_opt(&second, &FindIntersectsOptions { pline1_aabb_index: Some(&spatial_index), pos_equal_eps: reach });
    let spans = sort_and_join_overlapping_intersects(&mut overlaps, &first, &second, reach);
    crossings
        .into_iter()
        .map(|PlineBasicIntersect { start_index1, start_index2, point }| Either::Left(station(point, start_index1, start_index2)))
        .chain(spans.into_iter().map(|OverlappingSlice { start_indexes: (start_left, start_right), end_indexes: (end_left, end_right), view_data, .. }| {
            Either::Right([station(view_data.updated_start.pos(), start_left, start_right), station(view_data.end_point, end_left, end_right)])
        }))
        .sorted_by(|before, after| along_left(before).total_cmp(&along_left(after)))
        .collect()
}

pub fn slice<const CLOSURE: Closure>(polyline: &Polyline<CLOSURE>, lengths: [NonNaNFinite; 2], tolerance: StrictlyPositiveFinite) -> Result<Option<Polyline<{ Closure::Open }>>, PlanarError> {
    sliced(polyline, lengths.map(f64::from), tolerance)
}

pub fn pieces<const CLOSURE: Closure>(polyline: &Polyline<CLOSURE>, region: &Region, tolerance: StrictlyPositiveFinite) -> Result<Vec<(Polyline<{ Closure::Open }>, Option<i32>)>, PlanarError> {
    let Polyline { outline: IndexedPolyline { polyline: path, spatial_index }, lengths } = polyline;
    let shape = &region.shape;
    let (reach, total) = (tolerance.get(), *lengths.last());
    let scaling = Scaling::of(iter::once(path).chain(iter::chain(&shape.ccw_plines, &shape.cw_plines).map(|ring| &ring.polyline)));
    let (framed, restored) = (scaling.indexed(path), scaling.inverse());
    let cuts = spatial_index
        .bounds()
        .into_iter()
        .flat_map(|bounds| shape.plines_index.query_iter(bounds.min_x, bounds.min_y, bounds.max_x, bounds.max_y))
        .map(|index| boundary(shape, index))
        .flat_map(|boundary| {
            let PlineIntersectsCollection { basic_intersects: crossings, overlapping_intersects: overlaps } = framed
                .polyline
                .find_intersects_opt(&scaling.outline(&boundary.polyline), &FindIntersectsOptions { pline1_aabb_index: Some(&framed.spatial_index), pos_equal_eps: scaling.length(reach) });
            crossings
                .into_iter()
                .map(|PlineBasicIntersect { start_index1, point, .. }| (start_index1, point))
                .chain(overlaps.into_iter().flat_map(|overlap| [(overlap.start_index1, overlap.point1), (overlap.start_index1, overlap.point2)]))
                .map(|(index, point)| along(polyline, index, restored.point(point), tolerance).0)
                .collect_vec()
        })
        .sorted_by(f64::total_cmp)
        .dedup_by(|before, after| (after - before).abs() <= reach)
        .collect_vec();
    let spans = match (CLOSURE, cuts.as_slice()) {
        (Closure::Open, _) => iter::once(0.0).chain(cuts.iter().copied()).chain([total]).array_windows().collect_vec(),
        (Closure::Closed, []) => vec![[0.0, total]],
        (Closure::Closed, [first, ..]) => cuts.iter().copied().chain([first + total]).array_windows().collect_vec(),
    };
    spans
        .into_iter()
        .filter_map(|[start, end]| {
            sliced(polyline, [start, end], tolerance)
                .map(|piece| {
                    piece.map(|piece| {
                        let (_, middle, _) = located(polyline, f64::midpoint(start, end), tolerance);
                        (piece, winding_number(region, Point2::new(middle.x, middle.y), tolerance))
                    })
                })
                .transpose()
        })
        .collect()
}

#[must_use]
pub fn clearance(region: &Region, point: Point2<f64>, tolerance: StrictlyPositiveFinite) -> Option<Clearance> {
    (point.x.is_finite() && point.y.is_finite()).then_some(())?;
    let shape = &region.shape;
    let at = Vector2::new(point.x, point.y);
    let mut pending = NeighborPriorityQueue::new();
    let mut best: Option<(&IndexedPolyline<f64>, usize, Vector2<f64>, f64)> = None;
    shape.plines_index.visit_neighbors(point.x, point.y, &mut |index: usize, squared: f64| match best {
        Some((_, _, _, nearest)) if squared > nearest => Control::Break(()),
        Some(_) | None => {
            let outline = boundary(shape, index);
            let (closest, near, distance) = nearest(outline, at, tolerance, &mut pending);
            best = best.filter(|&(_, _, _, nearest)| distance >= nearest).or(Some((outline, closest, near, distance)));
            Control::Continue
        }
    });
    best.map(|(outline, index, near, squared)| {
        let distance = squared.sqrt();
        let inside = distance > 0.0 && shape.plines_index.query_iter(point.x, point.y, point.x, point.y).map(|ring| boundary(shape, ring).polyline.winding_number(at)).sum::<i32>() != 0;
        Clearance {
            point: Point2::new(near.x, near.y),
            tangent: tangent(segment(&outline.polyline, index), near),
            distance: match distance {
                magnitude if inside => -magnitude,
                magnitude => magnitude,
            },
        }
    })
}

fn nearest(outline: &IndexedPolyline<f64>, at: Vector2<f64>, tolerance: StrictlyPositiveFinite, pending: &mut NeighborPriorityQueue<f64>) -> (usize, Vector2<f64>, f64) {
    let IndexedPolyline { polyline: path, spatial_index } = outline;
    let projected = |index: usize| {
        let (start, end) = segment(path, index);
        let near = polyline::seg_closest_point(start, end, at, tolerance.get());
        (index, near, math::dist_squared(near, at))
    };
    let mut closest = projected(0);
    spatial_index.visit_neighbors_with_queue(
        at.x,
        at.y,
        &mut |index: usize, squared: f64| match squared {
            beyond if beyond > closest.2 => Control::Break(()),
            _ => {
                closest = cmp::min_by(closest, projected(index), |left, right| left.2.total_cmp(&right.2));
                Control::Continue
            }
        },
        pending,
    );
    closest
}

fn along<const CLOSURE: Closure>(polyline: &Polyline<CLOSURE>, index: usize, point: Vector2<f64>, tolerance: StrictlyPositiveFinite) -> (f64, UnitVector2<f64>) {
    let (start, end) = segment(&polyline.outline.polyline, index);
    let SplitResult { split_vertex, .. } = polyline::seg_split_at_point(start, end, point, tolerance.get());
    (polyline.lengths[index] - polyline::seg_length(split_vertex, end), tangent((start, end), point))
}

fn tangent((start, end): (PlineVertex<f64>, PlineVertex<f64>), point: Vector2<f64>) -> UnitVector2<f64> {
    let direction = polyline::seg_tangent_vector(start, end, point);
    UnitVector2::new_normalize(nalgebra::Vector2::new(direction.x, direction.y))
}

fn located<const CLOSURE: Closure>(polyline: &Polyline<CLOSURE>, length: f64, tolerance: StrictlyPositiveFinite) -> (usize, Vector2<f64>, f64) {
    let Polyline { outline: IndexedPolyline { polyline: path, .. }, lengths } = polyline;
    let total = *lengths.last();
    let target = match CLOSURE {
        Closure::Open => length.clamp(0.0, total),
        Closure::Closed => match length.rem_euclid(total) {
            target if target >= total => 0.0,
            target => target,
        },
    };
    let index = lengths.partition_point(|&end| end < target);
    let before = index.checked_sub(1).map_or_default(|previous| lengths[previous]);
    let (start, end) = segment(path, index);
    let point = PlineViewData::create_on_single_segment(path, index, start, end.pos(), tolerance.get())
        .and_then(|view| view.view(path).find_point_at_path_length(target - before).ok())
        .map_or_else(|| end.pos(), |(_, point)| point);
    (index, point, target)
}

fn sliced<const CLOSURE: Closure>(polyline: &Polyline<CLOSURE>, [from, to]: [f64; 2], tolerance: StrictlyPositiveFinite) -> Result<Option<Polyline<{ Closure::Open }>>, PlanarError> {
    let path = &polyline.outline.polyline;
    let (reach, total) = (tolerance.get(), *polyline.lengths.last());
    let (start, end, inverted) = match CLOSURE {
        Closure::Open => {
            let [start, end] = cmp::minmax_by(from.clamp(0.0, total), to.clamp(0.0, total), f64::total_cmp);
            (start, Some(end), to < from)
        }
        Closure::Closed => {
            let span = (to - from).rem_euclid(total);
            (from, ((to - from).abs() <= reach || (reach < span && span < total - reach)).then_some(from + span), false)
        }
    };
    let (start_index, start_point, _) = located(polyline, start, tolerance);
    let view = match end {
        None => PlineViewData::from_new_start(path, start_point, start_index, reach),
        Some(end) => {
            let (end_index, end_point, _) = located(polyline, end, tolerance);
            PlineViewData::from_slice_points(path, start_point, start_index, end_point, end_index, reach)
        }
    };
    view.map_or(Ok(None), |view| surviving::<{ Closure::Open }>(PlineViewData { inverted_direction: inverted, ..view }.view(path).iter_vertexes(), tolerance).map(|kept| kept.map(measured)))
}
