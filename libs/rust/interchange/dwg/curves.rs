use core::cmp::Ordering;
use core::f64::consts::TAU;
use core::iter;
use std::borrow::Cow;

use acadrust::entities::{BoundaryEdge, BoundaryPath, EntityType, Face3D, Hatch, HatchStyleType, LwPolyline, LwVertex, PolylineEdge, Spline, SplineEdge, SplineFlags, VertexFlags};
use acadrust::types::{Matrix3, Matrix4, Transform, Vector2, Vector3};
use itertools::{Either, Itertools as _};
use kurbo::{Affine, Arc, BezPath, Cap, Circle, Join, Line, ParamCurve, PathEl, PathSeg, Point, Shape as _, Stroke, StrokeOpts, SvgArc, Vec2, segments, stroke};
use linesweeper::FillRule;
use rasm_drawing::LineworkError;
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::Dashes;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::splines::nurbs;
use crate::{CadError, Refusal, Subject};

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const NOISE: f64 = f64::EPSILON * 64.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub(crate) fn transform(frame: Affine) -> Transform {
    let [across_x, across_y, up_x, up_y, origin_x, origin_y] = frame.as_coeffs();
    Transform::from_matrix(Matrix4 { m: [[across_x, up_x, 0.0, origin_x], [across_y, up_y, 0.0, origin_y], [0.0, 0.0, 1.0, 0.0], [0.0, 0.0, 0.0, 1.0]] })
}

pub(crate) fn plane(frame: &Transform, normal: Vector3, origin: Vector3) -> Affine {
    let Matrix3 { m: [[x_x, y_x, _], [x_y, y_y, _], [x_z, y_z, _]] } = Matrix3::arbitrary_axis(normal);
    let [x, y] = [Vector3::new(x_x, x_y, x_z), Vector3::new(y_x, y_y, y_z)].map(|axis| frame.apply_rotation(axis));
    let origin = frame.apply(origin);
    Affine::new([x.x, x.y, y.x, y.y, origin.x, origin.y])
}

pub(crate) fn ocs(frame: &Transform, normal: Vector3, elevation: f64) -> Affine { plane(frame, normal, normal.normalize() * elevation) }

pub(crate) fn path(entity: &EntityType, frame: &Transform, tolerance: StrictlyPositiveFinite) -> Result<Option<BezPath>, Refusal> {
    fn connected(mut points: impl Iterator<Item = Point>, closed: bool) -> Option<BezPath> {
        let start = points.next()?;
        Some(iter::once(PathEl::MoveTo(start)).chain(points.map(PathEl::LineTo)).chain(closed.then_some(PathEl::ClosePath)).collect())
    }
    let projected = |vertex| point(frame.apply(vertex));
    let splined = |spline: &Spline| -> Result<Option<BezPath>, Refusal> {
        let weights = Some(spline.weights.as_slice()).filter(|weights| spline.flags.rational && !weights.is_empty());
        let path = match (spline.control_points.as_slice(), spline.fit_points.as_slice()) {
            ([], []) => Ok(None),
            ([], [_, ..]) => Err(Refusal::Fitted),
            (control, _) =>
                nurbs(usize::try_from(spline.degree)?, &control.iter().copied().map(projected).collect::<Vec<_>>(), weights, &spline.knots, tolerance.get()).map(Some).ok_or(Refusal::Unsupported),
        }?;
        Ok(path.map(|mut path| {
            (spline.flags.closed || spline.flags.periodic).then(|| path.close_path());
            path
        }))
    };
    let edges = |face: &Face3D| -> BezPath {
        let corners = [face.first_corner, face.second_corner, face.third_corner, face.fourth_corner].map(projected);
        let invisible = [face.invisible_edges.is_first_invisible(), face.invisible_edges.is_second_invisible(), face.invisible_edges.is_third_invisible(), face.invisible_edges.is_fourth_invisible()];
        let sides = corners.into_iter().circular_array_windows().zip(invisible).filter(|([from, to], _)| from != to).map(|([from, to], hidden)| (from, to, hidden)).collect::<Vec<_>>();
        match sides.iter().position(|&(_, _, hidden)| hidden) {
            None => iter::chain(sides.first().map(|&(from, ..)| PathEl::MoveTo(from)), sides.iter().map(|&(_, to, _)| PathEl::LineTo(to))).chain(sides.first().map(|_| PathEl::ClosePath)).collect(),
            Some(seam) => sides
                .iter()
                .cycle()
                .skip(seam + 1)
                .zip(sides.iter().cycle().skip(seam).map(|&(_, _, hidden)| hidden))
                .take(sides.len())
                .filter(|((_, _, hidden), _)| !hidden)
                .flat_map(|(&(from, to, _), resumed)| iter::chain(resumed.then_some(PathEl::MoveTo(from)), iter::once(PathEl::LineTo(to))))
                .collect(),
        }
    };
    match entity {
        EntityType::Line(line) => Ok(Some(Line::new(projected(line.start), projected(line.end)).to_path(0.0))),
        EntityType::Arc(arc) => Ok(Some(framed(ocs(frame, arc.normal, arc.center.z), tolerance.get(), |local| {
            Arc::new(point(arc.center), (arc.radius, arc.radius), arc.start_angle, sweep(arc.start_angle, arc.end_angle), 0.0).to_path(local)
        }))),
        EntityType::Circle(circle) => Ok(Some(framed(ocs(frame, circle.normal, circle.center.z), tolerance.get(), |local| Circle::new(point(circle.center), circle.radius).to_path(local)))),
        EntityType::Ellipse(ellipse) => {
            let normal = ellipse.normal.normalize();
            let [major, minor] = [ellipse.major_axis, normal.cross(&ellipse.major_axis) * ellipse.minor_axis_ratio].map(|axis| frame.apply_rotation(axis));
            let center = projected(ellipse.center);
            let affine = Affine::new([major.x, major.y, minor.x, minor.y, center.x, center.y]);
            Ok((ellipse.major_axis.length() > 0.0 && ellipse.normal.length() > 0.0 && affine.spectral_norm().is_normal()).then(|| {
                framed(affine, tolerance.get(), |local| Arc::new(Point::ORIGIN, (1.0, 1.0), ellipse.start_parameter, sweep(ellipse.start_parameter, ellipse.end_parameter), 0.0).to_path(local))
            }))
        }
        EntityType::LwPolyline(_) | EntityType::Polyline2D(_) =>
            Ok(lightweight(entity).map(|polyline| framed(ocs(frame, polyline.normal, polyline.elevation), tolerance.get(), |local| chained(&polyline, local)))),
        EntityType::Polyline(polyline) =>
            Ok(connected(polyline.vertices.iter().filter(|vertex| vertex.flags.bits() & VertexFlags::SPLINE_CONTROL.bits() == 0).map(|vertex| projected(vertex.location)), polyline.flags.is_closed())),
        EntityType::Polyline3D(polyline) =>
            Ok(connected(polyline.vertices.iter().filter(|vertex| vertex.flags & i32::from(VertexFlags::SPLINE_CONTROL.bits()) == 0).map(|vertex| projected(vertex.position)), polyline.flags.closed)),
        EntityType::Spline(spline) => splined(spline),
        EntityType::Helix(helix) => splined(&helix.spline),
        EntityType::Face3D(face) => Ok(Some(edges(face)).filter(|path| !path.is_empty())),
        _ => Err(Refusal::Unsupported),
    }
}

pub(crate) fn polyline(polyline: &LwPolyline, frame: &Transform, tolerance: StrictlyPositiveFinite) -> Result<Either<BezPath, Region>, LineworkError> {
    fn polygon(points: impl IntoIterator<Item = Point>) -> BezPath {
        let mut points = points.into_iter();
        positively_wound(iter::chain(points.next().map(PathEl::MoveTo), points.map(PathEl::LineTo)).chain(iter::once(PathEl::ClosePath)).collect())
    }
    let plane = ocs(frame, polyline.normal, polyline.elevation);
    let local = tolerance.get() / plane.spectral_norm();
    let segments = || spans(polyline).filter(|(from, to)| from.location != to.location);
    let constant_width = polyline.constant_width;
    let widths = |vertex: &LwVertex| match constant_width {
        0.0 => (vertex.start_width, vertex.end_width),
        width => (width, width),
    };
    let width = spans(polyline).next().map_or(0.0, |(from, _)| widths(from).0);
    let constant = spans(polyline).all(|(from, _)| widths(from) == (width, width));
    let sides = |station, offset: Vec2| (station + offset, station - offset);
    let sampled = |curve: Arc, origin, target, (start, end): (f64, f64)| {
        let span = curve.sweep_angle.abs();
        let radius = curve.radii.x + start.abs().max(end.abs()) / 2.0;
        let curvature = radius.mul_add(span, (end - start).abs()) * span;
        let steps = (curvature / (8.0 * local)).sqrt().ceil().to_int_saturating::<u32>().max(1);
        let interior = (1..steps).map(|index| {
            let fraction = f64::from(index) / f64::from(steps);
            (fraction, curve.eval(fraction))
        });
        iter::once((0.0, origin))
            .chain(interior)
            .chain([(1.0, target)])
            .map(|(fraction, station)| {
                let outward = Vec2::from_angle(curve.sweep_angle.mul_add(fraction, curve.start_angle));
                let span_width = fraction.mul_add(end, (1.0 - fraction) * start);
                sides(station, outward * (-curve.sweep_angle.signum() * span_width / 2.0))
            })
            .collect()
    };
    let pieces = segments().map(|(from, to)| {
        let span_widths @ (start, end) = widths(from);
        let (origin, target) = (planar(from.location), planar(to.location));
        let edges = match arc(origin, target, from.bulge) {
            None => {
                let delta = target - origin;
                let length = delta.x.hypot(delta.y);
                let normal = Vec2::new(-delta.y / length, delta.x / length);
                vec![sides(origin, normal * (start / 2.0)), sides(target, normal * (end / 2.0))]
            }
            Some(curve) => sampled(curve, origin, target, span_widths),
        };
        (polygon(edges.iter().map(|(left, _)| *left).chain(edges.iter().rev().map(|(_, right)| *right))), (target, edges[0], edges[edges.len() - 1]))
    });
    let outline = match (constant, width) {
        (true, 0.0) => None,
        (true, width) => Some(stroke(chained(polyline, local).iter(), &Stroke::new(width).with_caps(Cap::Butt).with_join(Join::Miter), &StrokeOpts::default(), local)),
        _ => {
            let (outlines, seams) = pieces.unzip::<_, _, Vec<_>, Vec<_>>();
            let joints = seams
                .iter()
                .circular_array_windows()
                .take(seams.len().saturating_sub(usize::from(!polyline.is_closed)))
                .flat_map(|[&(corner, _, (end_left, end_right)), &(_, (start_left, start_right), _)]| [polygon([corner, end_left, start_left]), polygon([corner, end_right, start_right])]);
            Some(iter::chain(outlines, joints).flat_map(BezPath::into_elements).collect())
        }
    };
    outline.map_or_else(|| Ok(Either::Left(plane * chained(polyline, local))), |outline| Region::new(plane * outline, FillRule::NonZero, tolerance).map(Either::Right))
}

pub(crate) fn boundary(hatch: &Hatch, plane: Affine, tolerance: StrictlyPositiveFinite, subject: &Subject) -> Result<Region, CadError> {
    let local = tolerance.get() / plane.spectral_norm();
    let directed = |start, end, counter_clockwise| {
        let swept = sweep(start, end);
        if counter_clockwise { (start, swept) } else { (-start, -swept) }
    };
    let geometry = |edge: &BoundaryEdge| match edge {
        BoundaryEdge::Line(line) => Ok(Line::new(planar(line.start), planar(line.end)).to_path(0.0)),
        BoundaryEdge::CircularArc(arc) => {
            let (start, swept) = directed(arc.start_angle, arc.end_angle, arc.counter_clockwise);
            Ok(Arc::new(planar(arc.center), (arc.radius, arc.radius), start, swept, 0.0).to_path(local))
        }
        BoundaryEdge::EllipticArc(arc) => {
            let (major, center) = (planar(arc.major_axis_endpoint).to_vec2(), planar(arc.center));
            let minor = major.turn_90() * arc.minor_axis_ratio;
            let (start, swept) = directed(arc.start_angle, arc.end_angle, arc.counter_clockwise);
            Ok(framed(Affine::new([major.x, major.y, minor.x, minor.y, center.x, center.y]), local, |within| Arc::new(Point::ORIGIN, (1.0, 1.0), start, swept, 0.0).to_path(within)))
        }
        BoundaryEdge::Spline(spline) if spline.control_points.is_empty() && !spline.fit_points.is_empty() => Err(Refusal::Fitted),
        BoundaryEdge::Spline(spline) => {
            let points = spline.control_points.iter().copied().map(point).collect::<Vec<_>>();
            let elevations = spline.control_points.iter().map(|vertex| vertex.z);
            let weights = spline.rational.then(|| elevations.collect::<Vec<_>>());
            nurbs(usize::try_from(spline.degree)?, &points, weights.as_deref(), &spline.knots, local).ok_or(Refusal::Unsupported)
        }
        BoundaryEdge::Polyline(polyline) => Ok(bulged(polyline.vertices.iter().map(|&vertex| (point(vertex), vertex.z)), polyline.is_closed, local)),
    };
    let stitched = |contour: &mut BezPath, element| match (element, contour.current_position()) {
        (PathEl::MoveTo(start), None) => contour.move_to(start),
        (PathEl::MoveTo(start), Some(previous)) if previous != start => contour.line_to(start),
        (PathEl::MoveTo(_) | PathEl::ClosePath, _) => (),
        (PathEl::LineTo(_) | PathEl::QuadTo(..) | PathEl::CurveTo(..), _) => contour.push(element),
    };
    let loops = hatch
        .paths
        .iter()
        .map(|path| {
            let mut contour = BezPath::new();
            path.edges.iter().try_for_each(|edge| -> Result<(), Refusal> {
                geometry(edge)?.into_iter().for_each(|element| stitched(&mut contour, element));
                Ok(())
            })?;
            (!contour.is_empty()).then(|| contour.close_path());
            Ok(contour)
        })
        .collect::<Result<Vec<_>, _>>()
        .map_err(|reason| CadError::Refused { subject: subject.clone(), reason })?;
    let path = loops
        .into_iter()
        .map(|path| match hatch.style {
            HatchStyleType::Ignore => positively_wound(path),
            HatchStyleType::Normal | HatchStyleType::Outer => path,
        })
        .flat_map(BezPath::into_elements)
        .collect::<BezPath>();
    let rule = match hatch.style {
        HatchStyleType::Ignore => FillRule::NonZero,
        HatchStyleType::Normal | HatchStyleType::Outer => FillRule::EvenOdd,
    };
    let misshapen = |source| CadError::Geometry { subject: subject.clone(), source };
    let region = Region::new(plane * path, rule, tolerance).map_err(misshapen)?;
    match hatch.style {
        HatchStyleType::Outer => {
            let outer = region.contours.iter().filter(|contour| contour.parent.is_none_or(|parent| region.contours[parent.0].parent.is_none()));
            Region::new(outer.flat_map(|contour| contour.path.iter()).collect::<BezPath>(), FillRule::NonZero, tolerance).map_err(misshapen)
        }
        HatchStyleType::Normal | HatchStyleType::Ignore => Ok(region),
    }
}

#[must_use]
pub(crate) fn curves(path: &BezPath) -> Vec<EntityType> {
    path.subpaths()
        .filter_map(|elements| {
            let closed = matches!(elements.last(), Some(PathEl::ClosePath));
            let pieces = segments(elements.iter().copied()).collect::<Vec<_>>();
            match &pieces {
                [] => None,
                lines if lines.iter().all(|piece| matches!(piece, PathSeg::Line(_))) => Some(EntityType::LwPolyline(LwPolyline {
                    vertices: corners(lines, closed).map(|corner| LwVertex::new(Vector2::new(corner.x, corner.y))).collect(),
                    is_closed: closed,
                    ..LwPolyline::new()
                })),
                curved => Some(EntityType::Spline(cubic(curved, closed))),
            }
        })
        .collect()
}

#[must_use]
pub(crate) fn loops(region: &Region) -> Vec<BoundaryPath> {
    region
        .contours
        .iter()
        .map(|contour| {
            let pieces = contour.path.segments().collect::<Vec<_>>();
            let edge = match pieces.as_slice() {
                lines if lines.iter().all(|piece| matches!(piece, PathSeg::Line(_))) =>
                    BoundaryEdge::Polyline(PolylineEdge { vertices: corners(lines, true).map(|corner| Vector3::new(corner.x, corner.y, 0.0)).collect(), is_closed: true }),
                curved => {
                    let spline = cubic(curved, true);
                    BoundaryEdge::Spline(SplineEdge {
                        degree: spline.degree,
                        rational: false,
                        periodic: false,
                        knots: spline.knots,
                        control_points: spline.control_points.into_iter().map(|control| Vector3 { z: 1.0, ..control }).collect(),
                        fit_points: Vec::new(),
                        start_tangent: Vector2::ZERO,
                        end_tangent: Vector2::ZERO,
                    })
                }
            };
            let mut path = BoundaryPath::new();
            path.flags.set_external(contour.outer);
            path.add_edge(edge);
            path
        })
        .collect()
}

pub(crate) fn signed(dashes: &Dashes, offset: f64) -> impl Iterator<Item = f64> + Clone {
    let lengths = dashes.iter().copied();
    let phase = offset.rem_euclid(lengths.clone().sum());
    let located = lengths.clone().scan(0.0, |position, length| {
        let start = *position;
        *position += length;
        Some((start, *position))
    });
    let (index, within) =
        located.enumerate().find_map(|(index, (start, end))| (phase.partial_cmp(&start) == Some(Ordering::Equal) || phase < end).then_some((index, phase - start))).unwrap_or_default();
    let runs = || lengths.clone().zip([1.0, -1.0].into_iter().cycle()).map(|(length, sign)| length * sign);
    let (before, mut after) = (runs().take(index), runs().skip(index));
    let run = (within > 0.0).then(|| after.next()).flatten();
    iter::chain(run.map(|run| (-run.signum()).mul_add(within, run)), after).chain(before).chain(run.map(|run| run.signum() * within))
}

pub(crate) fn lightweight(entity: &EntityType) -> Option<Cow<'_, LwPolyline>> {
    let width = |stated, inherited| match stated {
        0.0 => inherited,
        stated => stated,
    };
    match entity {
        EntityType::LwPolyline(polyline) => Some(Cow::Borrowed(polyline)),
        EntityType::Polyline2D(polyline) => Some(Cow::Owned(LwPolyline {
            vertices: polyline
                .vertices
                .iter()
                .filter(|vertex| vertex.flags.bits() & VertexFlags::SPLINE_CONTROL.bits() == 0)
                .map(|vertex| {
                    let (start_width, end_width) = (width(vertex.start_width, polyline.start_width), width(vertex.end_width, polyline.end_width));
                    LwVertex { location: Vector2::new(vertex.location.x, vertex.location.y), bulge: vertex.bulge, start_width, end_width, vertex_id: vertex.id }
                })
                .collect(),
            is_closed: polyline.flags.is_closed(),
            elevation: polyline.elevation,
            normal: polyline.normal,
            ..LwPolyline::new()
        })),
        _ => None,
    }
}

fn spans(polyline: &LwPolyline) -> impl Iterator<Item = (&LwVertex, &LwVertex)> {
    polyline.vertices.iter().circular_array_windows().map(<(&LwVertex, &LwVertex)>::from).take(polyline.vertices.len().saturating_sub(usize::from(!polyline.is_closed)))
}

fn chained(polyline: &LwPolyline, tolerance: f64) -> BezPath { bulged(polyline.vertices.iter().map(|vertex| (planar(vertex.location), vertex.bulge)), polyline.is_closed, tolerance) }

fn bulged(vertices: impl ExactSizeIterator<Item = (Point, f64)> + Clone, closed: bool, tolerance: f64) -> BezPath {
    let start = vertices.clone().next().map(|(point, _)| PathEl::MoveTo(point));
    let edges = vertices.len().saturating_sub(usize::from(!closed));
    let elements = vertices.circular_array_windows().take(edges).flat_map(|[(from, bulge), (to, _)]| match arc(from, to, bulge) {
        Some(curve) => Either::Left(curve.append_iter(tolerance)),
        None => Either::Right(iter::once(PathEl::LineTo(to))),
    });
    iter::chain(start, elements).chain(start.filter(|_| closed).map(|_| PathEl::ClosePath)).collect()
}

fn cubic(pieces: &[PathSeg], closed: bool) -> Spline {
    let count = pieces.len();
    Spline {
        degree: 3,
        flags: SplineFlags { closed, planar: true, ..SplineFlags::new() },
        knots: iter::successors(Some(0.0_f64), |knot| Some(knot + 1.0))
            .take(count + 1)
            .enumerate()
            .flat_map(|(index, knot)| iter::repeat_n(knot, 3 + usize::from(index == 0 || index == count)))
            .collect(),
        control_points: iter::chain(
            pieces.first().map(ParamCurve::start),
            pieces.iter().flat_map(|piece| {
                let cubic = piece.to_cubic();
                [cubic.p1, cubic.p2, cubic.p3]
            }),
        )
        .map(|control| Vector3::new(control.x, control.y, 0.0))
        .collect(),
        ..Spline::new()
    }
}

fn corners(pieces: &[PathSeg], closed: bool) -> impl Iterator<Item = Point> { pieces.iter().map(ParamCurve::start).chain(pieces.last().filter(|_| !closed).map(ParamCurve::end)) }

fn arc(from: Point, to: Point, bulge: f64) -> Option<Arc> {
    (bulge != 0.0)
        .then(|| {
            let delta = to - from;
            let radius = (delta.x.hypot(delta.y) / 2.0) * (bulge.abs() / 2.0 + 0.5 / bulge.abs());
            SvgArc { from, to, radii: Vec2::new(radius, radius), x_rotation: 0.0, large_arc: bulge.abs() > 1.0, sweep: bulge > 0.0 }
        })
        .as_ref()
        .and_then(Arc::from_svg_arc)
}

fn sweep(start: f64, end: f64) -> f64 {
    let delta = end - start;
    match delta.rem_euclid(TAU) {
        0.0 if delta != 0.0 => TAU,
        swept => swept,
    }
}

fn framed(affine: Affine, tolerance: f64, local: impl FnOnce(f64) -> BezPath) -> BezPath { affine * local(tolerance / affine.spectral_norm()) }

fn positively_wound(path: BezPath) -> BezPath {
    match path.area().partial_cmp(&0.0) {
        Some(Ordering::Less) => path.reverse_subpaths(),
        Some(Ordering::Equal | Ordering::Greater) | None => path,
    }
}

const fn point(vector: Vector3) -> Point { Point::new(vector.x, vector.y) }

const fn planar(vector: Vector2) -> Point { Point::new(vector.x, vector.y) }
