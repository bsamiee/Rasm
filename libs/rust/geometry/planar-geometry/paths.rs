use core::marker::ConstParamTy;
use core::num::NonZero;
use core::{cmp, iter};

use cavalier_contours::core::math::{self, Vector2};
use cavalier_contours::polyline::internal::pline_intersects::{self, OverlappingSlice, sort_and_join_overlapping_intersects};
use cavalier_contours::polyline::{
    self, FindIntersectsOptions, PlineBasicIntersect, PlineCreation as _, PlineIntersectVisitContext, PlineIntersectsCollection, PlineSegIntr, PlineSource as _, PlineVertex, PlineViewData,
};
use cavalier_contours::shape_algorithms::IndexedPolyline;
use either::Either;
use geo_types::LineString;
use itertools::Itertools as _;
use nalgebra::{Point2, Reflection2, Similarity2, UnitVector2};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use static_aabb2d_index::{Control, NeighborPriorityQueue};
use typed_floats::tf64::{NonNaNFinite, StrictlyPositiveFinite};

use crate::regions::{Region, Scaling, boundary};
use crate::{Defect, PlanarError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, ConstParamTy)]
pub enum Closure {
    Open,
    Closed,
}

#[derive(Debug, Clone)]
pub struct Polyline<const CLOSURE: Closure> {
    pub(crate) mut(self) outline: IndexedPolyline<f64>,
    lengths: NEVec<f64>,
}

impl<const CLOSURE: Closure> Polyline<CLOSURE> {
    pub fn new<I>(vertices: I, tolerance: StrictlyPositiveFinite) -> Result<Self, PlanarError>
    where I: IntoIterator<Item = (Point2<f64>, f64)> {
        indexed(vertices.into_iter().map(|(position, bulge)| PlineVertex::new(position.x, position.y, bulge)), tolerance)
    }

    pub fn from_line_string(line: &LineString<f64>, tolerance: StrictlyPositiveFinite) -> Result<Self, PlanarError> { indexed(straight(line), tolerance) }

    #[must_use]
    pub fn length(&self) -> f64 { *self.lengths.last() }

    #[must_use]
    pub fn signed_area(&self) -> f64 { signed_area(&self.outline.polyline) }

    pub fn vertices(&self) -> impl Iterator<Item = (Point2<f64>, f64)> { self.outline.polyline.iter_vertexes().map(|vertex| (Point2::new(vertex.x, vertex.y), vertex.bulge)) }

    pub fn points(&self, tolerance: StrictlyPositiveFinite) -> Result<Vec<Point2<f64>>, PlanarError> { flattened(&self.outline.polyline, tolerance).map(|points| points.map(Point2::from).collect()) }

    pub fn to_line_string(&self, tolerance: StrictlyPositiveFinite) -> Result<LineString<f64>, PlanarError> {
        let path = &self.outline.polyline;
        let closing = (CLOSURE == Closure::Closed).then(|| path.at(0)).map(|first| [first.x, first.y]);
        flattened(path, tolerance).map(|points| points.chain(closing).collect())
    }

    pub fn transformed(&self, placement: &Similarity2<f64>, mirror: Option<&Reflection2<f64>>, tolerance: StrictlyPositiveFinite) -> Result<Self, PlanarError> {
        indexed(placed(&self.outline.polyline, placement, mirror), tolerance)
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Clearance {
    pub point: Point2<f64>,
    pub tangent: UnitVector2<f64>,
    pub distance: f64,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Station<const N: usize> {
    pub point: Point2<f64>,
    pub lengths: [f64; N],
    pub tangents: [UnitVector2<f64>; N],
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONSTRUCTION]

fn indexed<const CLOSURE: Closure>(vertices: impl Iterator<Item = PlineVertex<f64>>, tolerance: StrictlyPositiveFinite) -> Result<Polyline<CLOSURE>, PlanarError> {
    checked::<CLOSURE>(vertices, tolerance).map(measured).map_err(|defect| PlanarError::Invalid { defect })
}

pub(crate) fn checked<const CLOSURE: Closure>(vertices: impl Iterator<Item = PlineVertex<f64>>, tolerance: StrictlyPositiveFinite) -> Result<IndexedPolyline<f64>, Defect> {
    let outline = spatially_indexed(normalized::<CLOSURE>(vertices, tolerance)?);
    match CLOSURE {
        Closure::Open => Ok(outline),
        Closure::Closed => {
            let scaling = Scaling::of([&outline.polyline]);
            let framed = scaling.indexed(&outline);
            let reach = scaling.length(tolerance.get());
            (!collapsed(&framed.polyline, reach)).then_some(()).ok_or(Defect::Collapsed)?;
            let restored = scaling.inverse();
            pline_intersects::all_self_intersects_as_basic(&framed.polyline, &framed.spatial_index, true, reach)
                .into_iter()
                .map(|PlineBasicIntersect { point, .. }| restored.point(point))
                .map(|point| Point2::new(point.x, point.y))
                .try_into_nonempty_iter()
                .map(NonEmptyIterator::collect::<NEVec<_>>)
                .map_or(Ok(outline), |points| Err(Defect::SelfIntersecting { points }))
        }
    }
}

pub(crate) fn normalized<const CLOSURE: Closure>(vertices: impl Iterator<Item = PlineVertex<f64>>, tolerance: StrictlyPositiveFinite) -> Result<polyline::Polyline<f64>, Defect> {
    let source = polyline::Polyline::from_iter(vertices, CLOSURE == Closure::Closed);
    source.iter_vertexes().position(|vertex| ![vertex.x, vertex.y, vertex.bulge].into_iter().all(f64::is_finite)).map_or(Ok(()), |vertex| Err(Defect::NonFinite { vertex }))?;
    let distinct = source.remove_repeat_pos(tolerance.get()).unwrap_or(source);
    (distinct.vertex_count() > 1).then_some(distinct).ok_or(Defect::Collapsed)
}

pub(crate) fn spatially_indexed(polyline: polyline::Polyline<f64>) -> IndexedPolyline<f64> { IndexedPolyline { spatial_index: polyline.create_aabb_index(), polyline } }

pub(crate) fn measured<const CLOSURE: Closure>(outline: IndexedPolyline<f64>) -> Polyline<CLOSURE> {
    let mut lengths = NEVec::with_capacity(NonZero::<usize>::MIN.saturating_add(outline.polyline.segment_count()), 0.0);
    lengths.extend(outline.polyline.iter_segments().scan(0.0, |length, (start, end)| {
        *length += segment_length(start, end);
        Some(*length)
    }));
    Polyline { outline, lengths }
}

pub(crate) fn surviving<const CLOSURE: Closure>(vertices: impl Iterator<Item = PlineVertex<f64>>, tolerance: StrictlyPositiveFinite) -> Result<Option<IndexedPolyline<f64>>, PlanarError> {
    match checked::<CLOSURE>(vertices, tolerance) {
        Ok(outline) => Ok(Some(outline)),
        Err(Defect::Collapsed) => Ok(None),
        Err(defect @ (Defect::NonFinite { .. } | Defect::SelfIntersecting { .. } | Defect::Unenclosed | Defect::Overlapping)) => Err(PlanarError::Invalid { defect }),
    }
}

pub(crate) fn signed_area(outline: &polyline::Polyline<f64>) -> f64 {
    match (outline.is_closed(), outline.iter_vertexes().next()) {
        (true, Some(first)) => outline
            .iter_segments()
            .map(|(start, end)| {
                let chord = end.pos() - start.pos();
                let correction = match start.bulge {
                    _ if start.bulge_is_zero() => 0.0,
                    bulge if bulge.abs() < f64::EPSILON.sqrt().sqrt().sqrt() => {
                        let squared = bulge * bulge;
                        let coefficient = squared.mul_add(1.0 / 315.0, -1.0 / 105.0).mul_add(squared, 1.0 / 15.0).mul_add(squared, 1.0 / 3.0);
                        let length = chord.x.hypot(chord.y);
                        (coefficient * bulge * length) * length
                    }
                    bulge => {
                        let radius = chord.x.hypot(chord.y) * (bulge / 4.0 + bulge.recip() / 4.0).abs();
                        let sweep = math::angle_from_bulge(bulge);
                        (0.5 * (sweep - sweep.sin()) * radius) * radius
                    }
                };
                0.5_f64.mul_add((start.pos() - first.pos()).perp_dot(chord), correction)
            })
            .sum(),
        _ => 0.0,
    }
}

pub(crate) fn collapsed(outline: &polyline::Polyline<f64>, reach: f64) -> bool {
    2.0 * signed_area(outline).abs() <= reach * outline.iter_segments().map(|(start, end)| segment_length(start, end)).sum::<f64>()
}

// --- [REPRESENTATIONS]

pub(crate) fn flattened(polyline: &polyline::Polyline<f64>, tolerance: StrictlyPositiveFinite) -> Result<impl ExactSizeIterator<Item = [f64; 2]> + '_, PlanarError> {
    let vertices = match polyline.iter_segments().find(|(start, _)| !start.bulge_is_zero()) {
        None => Either::Left(polyline.vertex_data.iter().copied()),
        Some(_) => Either::Right(polyline.arcs_to_approx_lines(tolerance.get()).ok_or(PlanarError::Flattening { tolerance })?.vertex_data.into_iter()),
    };
    Ok(vertices.map(|vertex| [vertex.x, vertex.y]))
}

pub(crate) fn placed<'source>(
    outline: &'source polyline::Polyline<f64>,
    placement: &'source Similarity2<f64>,
    mirror: Option<&'source Reflection2<f64>>,
) -> impl Iterator<Item = PlineVertex<f64>> + Clone {
    outline.vertex_data.iter().map(move |vertex| {
        let (position, bulge) = match mirror {
            Some(reflection) => {
                let mut coordinates = nalgebra::Vector2::new(vertex.x, vertex.y);
                reflection.reflect(&mut coordinates);
                (Point2::from(coordinates), -vertex.bulge)
            }
            None => (Point2::new(vertex.x, vertex.y), vertex.bulge),
        };
        let moved = placement.transform_point(&position);
        PlineVertex::new(moved.x, moved.y, bulge)
    })
}

pub(crate) fn straight(line: &LineString<f64>) -> impl Iterator<Item = PlineVertex<f64>> { line.coords().map(|coord| PlineVertex::new(coord.x, coord.y, 0.0)) }

// --- [POSITION_QUERIES]

#[must_use]
pub fn clearance(region: &Region, point: Point2<f64>, tolerance: StrictlyPositiveFinite) -> Option<Clearance> {
    (point.x.is_finite() && point.y.is_finite()).then_some(())?;
    let shape = &region.shape;
    let at = Vector2::new(point.x, point.y);
    let mut pending = NeighborPriorityQueue::new();
    let mut best: Option<(usize, &IndexedPolyline<f64>, usize, Vector2<f64>, f64)> = None;
    shape.plines_index.visit_neighbors(point.x, point.y, &mut |index: usize, squared: f64| match best {
        Some((.., nearest)) if squared.is_finite() && squared.sqrt() > nearest => Control::Break(()),
        Some(_) | None => {
            let outline = boundary(shape, index);
            let (closest, near, distance) = nearest(outline, at, tolerance, &mut pending);
            best = best.filter(|&(ring, .., nearest)| nearest.total_cmp(&distance).then(ring.cmp(&index)).is_le()).or(Some((index, outline, closest, near, distance)));
            Control::Continue
        }
    });

    best.map(|(_, outline, index, near, distance)| {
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

#[must_use]
pub fn closest<const CLOSURE: Closure>(polyline: &Polyline<CLOSURE>, point: Point2<f64>, tolerance: StrictlyPositiveFinite) -> Station<1> {
    let (index, near, _) = nearest(&polyline.outline, Vector2::new(point.x, point.y), tolerance, &mut NeighborPriorityQueue::new());
    let (length, tangent) = along(polyline, index, near, tolerance);
    Station { point: Point2::new(near.x, near.y), lengths: [length], tangents: [tangent] }
}

fn nearest(outline: &IndexedPolyline<f64>, at: Vector2<f64>, tolerance: StrictlyPositiveFinite, pending: &mut NeighborPriorityQueue<f64>) -> (usize, Vector2<f64>, f64) {
    let IndexedPolyline { polyline: path, spatial_index } = outline;
    let projected = |index: usize| {
        let (start, end) = segment(path, index);
        let near = segment_closest(start, end, at, tolerance.get());
        (index, near, (near.x - at.x).hypot(near.y - at.y))
    };
    let mut closest: Option<(usize, Vector2<f64>, f64)> = None;
    spatial_index.visit_neighbors_with_queue(
        at.x,
        at.y,
        &mut |index: usize, squared: f64| match closest {
            Some((.., distance)) if squared.is_finite() && squared.sqrt() > distance => Control::Break(()),
            previous => {
                let found = projected(index);
                closest = Some(cmp::min_by(previous.unwrap_or(found), found, |left, right| left.2.total_cmp(&right.2).then(left.0.cmp(&right.0))));
                Control::Continue
            }
        },
        pending,
    );
    closest.unwrap_or_else(|| projected(0))
}

#[must_use]
pub fn station<const CLOSURE: Closure>(polyline: &Polyline<CLOSURE>, length: NonNaNFinite) -> Station<1> {
    let (index, point, length) = located(polyline, length.get());
    Station { point: Point2::new(point.x, point.y), lengths: [length], tangents: [tangent(segment(&polyline.outline.polyline, index), point)] }
}

fn along<const CLOSURE: Closure>(polyline: &Polyline<CLOSURE>, index: usize, point: Vector2<f64>, tolerance: StrictlyPositiveFinite) -> (f64, UnitVector2<f64>) {
    (distance_along(polyline, index, point, tolerance), tangent(segment(&polyline.outline.polyline, index), point))
}

fn distance_along<const CLOSURE: Closure>(polyline: &Polyline<CLOSURE>, index: usize, point: Vector2<f64>, tolerance: StrictlyPositiveFinite) -> f64 {
    let (start, end) = segment(&polyline.outline.polyline, index);
    let (lower, upper) = (polyline.lengths[index], polyline.lengths[index + 1]);
    let reach = tolerance.get();
    match point {
        point if point.fuzzy_eq_eps(start.pos(), reach) => lower,
        point if point.fuzzy_eq_eps(end.pos(), reach) => upper,
        _ => {
            let chord = end.pos() - start.pos();
            let span = chord.x.abs().max(chord.y.abs());
            let axis = Vector2::new(chord.x / span, chord.y / span);
            let relative = point - start.pos();
            let at = Vector2::new(relative.x / span, relative.y / span);
            let fraction = match start.bulge {
                _ if start.bulge_is_zero() => at.dot(axis) / axis.length_squared(),
                bulge => {
                    let radial = axis.perp().scale(bulge - bulge.recip()) - axis.scale(2.0);
                    let toward = radial + at.scale(4.0);
                    let sweep = radial.perp_dot(toward).atan2(radial.dot(toward)) * bulge.signum();
                    let angle = match bulge.abs() {
                        value if value > 1.0 => sweep.rem_euclid(core::f64::consts::TAU),
                        _ => sweep,
                    };
                    angle / math::angle_from_bulge(bulge).abs()
                }
            };
            fraction.clamp(0.0, 1.0).mul_add(upper - lower, lower)
        }
    }
}

fn located<const CLOSURE: Closure>(polyline: &Polyline<CLOSURE>, length: f64) -> (usize, Vector2<f64>, f64) {
    let Polyline { outline: IndexedPolyline { polyline: path, .. }, lengths } = polyline;
    let total = polyline.length();
    let target = match CLOSURE {
        Closure::Open => length.clamp(0.0, total),
        Closure::Closed => match length.rem_euclid(total) {
            target if target >= total => 0.0,
            target => target,
        },
    };
    let index = lengths[1..].partition_point(|&end| end < target);
    let (start, end) = segment(path, index);
    let (from, to) = (lengths[index], lengths[index + 1]);
    let point = match target {
        at if at <= from => start.pos(),
        at if at >= to => end.pos(),
        at => point_on_segment(start, end, (at - from) / (to - from)),
    };
    (index, point, target)
}

// --- [INTERSECTIONS_AND_SLICING]

#[must_use]
pub fn intersections<const LEFT: Closure, const RIGHT: Closure>(left: &Polyline<LEFT>, right: &Polyline<RIGHT>, tolerance: StrictlyPositiveFinite) -> Vec<Either<Station<2>, [Station<2>; 2]>> {
    let scaling = Scaling::of([&left.outline.polyline, &right.outline.polyline]);
    let (first, second) = (scaling.indexed(&left.outline), scaling.outline(&right.outline.polyline));
    let IndexedPolyline { polyline: first, spatial_index } = first.as_ref();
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
        first.find_intersects_opt(second.as_ref(), &FindIntersectsOptions { pline1_aabb_index: Some(spatial_index), pos_equal_eps: reach });
    let spans = sort_and_join_overlapping_intersects(&mut overlaps, first, second.as_ref(), reach);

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
    let IndexedPolyline { polyline: path, spatial_index } = &polyline.outline;
    let shape = &region.shape;
    let (reach, total) = (tolerance.get(), polyline.length());
    let boundaries = || {
        spatial_index
            .bounds()
            .into_iter()
            .flat_map(|bounds| shape.plines_index.query_iter(bounds.min_x - reach, bounds.min_y - reach, bounds.max_x + reach, bounds.max_y + reach))
            .map(|index| &boundary(shape, index).polyline)
    };

    let scaling = Scaling::of(iter::once(path).chain(boundaries()));
    let (framed, restored) = (scaling.indexed(&polyline.outline), scaling.inverse());
    let options = FindIntersectsOptions { pline1_aabb_index: Some(&framed.spatial_index), pos_equal_eps: scaling.length(reach) };
    let mut cuts = Vec::new();
    let mut visit = |event, source: &PlineIntersectVisitContext<f64>, _: &PlineIntersectVisitContext<f64>| {
        let mut mark = |point| {
            let distance = distance_along(polyline, source.vertex_index, restored.point(point), tolerance);
            cuts.push(match CLOSURE {
                Closure::Closed if total - distance <= reach => 0.0,
                Closure::Open | Closure::Closed => distance,
            });
        };
        match event {
            PlineSegIntr::NoIntersect => (),
            PlineSegIntr::OneIntersect { point } | PlineSegIntr::TangentIntersect { point } => mark(point),
            PlineSegIntr::TwoIntersects { point1, point2 } | PlineSegIntr::OverlappingLines { point1, point2 } | PlineSegIntr::OverlappingArcs { point1, point2 } => {
                [point1, point2].into_iter().for_each(mark);
            }
        }
    };
    boundaries().for_each(|ring| framed.polyline.visit_intersects_opt(scaling.outline(ring).as_ref(), &mut visit, &options));

    cuts.sort_unstable_by(f64::total_cmp);
    cuts.dedup_by(|after, before| (*after - *before).abs() <= reach);
    let (start, end) = match (CLOSURE, cuts.first()) {
        (Closure::Closed, Some(first)) => (None, first + total),
        (Closure::Open, _) | (Closure::Closed, None) => (Some(0.0), total),
    };
    iter::chain(start, cuts)
        .chain([end])
        .array_windows()
        .filter_map(|[start, end]| {
            sliced(polyline, [start, end], tolerance)
                .map(|piece| {
                    piece.map(|piece| {
                        let (_, middle, _) = located(polyline, f64::midpoint(start, end));
                        (piece, region.winding_number(Point2::new(middle.x, middle.y), tolerance))
                    })
                })
                .transpose()
        })
        .collect()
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

    let (start_index, start_point, _) = located(polyline, start);
    let view = match end {
        None => PlineViewData::from_new_start(path, start_point, start_index, reach),
        Some(end) => {
            let (end_index, end_point, _) = located(polyline, end);
            PlineViewData::from_slice_points(path, start_point, start_index, end_point, end_index, reach)
        }
    };
    view.map_or(Ok(None), |view| surviving::<{ Closure::Open }>(PlineViewData { inverted_direction: inverted, ..view }.view(path).iter_vertexes(), tolerance).map(|kept| kept.map(measured)))
}

// --- [SEGMENTS]

pub(crate) fn segment(path: &polyline::Polyline<f64>, index: usize) -> (PlineVertex<f64>, PlineVertex<f64>) { (path.at(index), path.at(path.next_wrapping_index(index))) }

pub(crate) fn segment_closest(start: PlineVertex<f64>, end: PlineVertex<f64>, at: Vector2<f64>, reach: f64) -> Vector2<f64> {
    let chord = end.pos() - start.pos();
    let span = chord.x.abs().max(chord.y.abs());
    let relative = at - start.pos();
    let axis = Vector2::new(chord.x / span, chord.y / span);
    let target = Vector2::new(relative.x / span, relative.y / span);
    match start.bulge {
        _ if start.bulge_is_zero() => start.pos() + chord.scale((target.dot(axis) / axis.length_squared()).clamp(0.0, 1.0)),
        bulge => start.pos() + polyline::seg_closest_point(PlineVertex::new(0.0, 0.0, bulge), PlineVertex::from_vector2(axis, end.bulge), target, reach / span).scale(span),
    }
}

fn point_on_segment(start: PlineVertex<f64>, end: PlineVertex<f64>, fraction: f64) -> Vector2<f64> {
    let chord = end.pos() - start.pos();
    match start.bulge {
        _ if start.bulge_is_zero() => math::point_from_parametric(start.pos(), end.pos(), fraction),
        bulge => {
            let (sine, cosine) = (math::angle_from_bulge(bulge) * fraction / 2.0).sin_cos();
            let offset = (sine / bulge) * ((1.0 - bulge) * (1.0 + bulge) / 2.0);
            start.pos() + chord.scale(sine.mul_add(sine, offset * cosine)) + chord.perp().scale(offset.mul_add(sine, -sine * cosine))
        }
    }
}

fn segment_length(start: PlineVertex<f64>, end: PlineVertex<f64>) -> f64 {
    let chord = end.pos() - start.pos();
    let length = chord.x.hypot(chord.y);
    match start.bulge.abs() {
        _ if start.bulge_is_zero() => length,
        bulge => length * (bulge.atan() * (bulge + bulge.recip())),
    }
}

fn tangent((start, end): (PlineVertex<f64>, PlineVertex<f64>), point: Vector2<f64>) -> UnitVector2<f64> {
    let direction = polyline::seg_tangent_vector(start, end, point);
    UnitVector2::new_unchecked(nalgebra::Vector2::new(direction.x, direction.y) / direction.x.hypot(direction.y))
}
