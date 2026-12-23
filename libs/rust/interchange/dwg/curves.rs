use core::cmp::Ordering;
use core::f64::consts::TAU;
use core::iter;

use acadrust::entities::{BoundaryEdge, BoundaryPath, EntityType, Face3D, Hatch, HatchStyleType, LwPolyline, LwVertex, PolylineEdge, Spline, SplineEdge, SplineFlags, VertexFlags};
use acadrust::types::{Matrix3, Matrix4, Transform, Vector2, Vector3};
use itertools::{Either, Itertools as _};
use kurbo::{Affine, Arc, BezPath, Cap, Circle, Join, Line, ParamCurve as _, PathEl, PathSeg, Point, Shape as _, Stroke, StrokeOpts, SvgArc, Vec2, segments, stroke};
use linesweeper::FillRule;
use rasm_drawing::LineworkError;
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::Dashes;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::splines::nurbs;
use crate::{CadError, Refusal, Subject};

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const NOISE: f64 = f64::EPSILON * 64.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATES]

#[must_use]
pub(crate) fn transform(frame: Affine) -> Transform {
    let [across_x, across_y, up_x, up_y, origin_x, origin_y] = frame.as_coeffs();
    Transform::from_matrix(Matrix4 { m: [[across_x, up_x, 0.0, origin_x], [across_y, up_y, 0.0, origin_y], [0.0, 0.0, 1.0, 0.0], [0.0, 0.0, 0.0, 1.0]] })
}

pub(crate) fn ocs(frame: &Transform, normal: Vector3, elevation: f64) -> Affine { plane(frame, normal, normal.normalize() * elevation) }

pub(crate) fn plane(frame: &Transform, normal: Vector3, origin: Vector3) -> Affine {
    let axes = Matrix3::arbitrary_axis(normal);
    let [x, y] = [Vector3::UNIT_X, Vector3::UNIT_Y].map(|axis| frame.apply_rotation(axes * axis));
    let origin = frame.apply(origin);
    Affine::new([x.x, x.y, y.x, y.y, origin.x, origin.y])
}

const fn planar(vector: Vector2) -> Point { Point::new(vector.x, vector.y) }

const fn point(vector: Vector3) -> Point { Point::new(vector.x, vector.y) }

// --- [PROJECTION]

pub(crate) fn path(entity: &EntityType, frame: &Transform, tolerance: StrictlyPositiveFinite) -> Result<Option<BezPath>, Refusal> {
    fn connected(mut points: impl Iterator<Item = Point>, closed: bool) -> Option<BezPath> {
        let start = points.next()?;
        Some(iter::once(PathEl::MoveTo(start)).chain(points.map(PathEl::LineTo)).chain(closed.then_some(PathEl::ClosePath)).collect())
    }

    let projected = |vertex| point(frame.apply(vertex));
    let splined = |spline: &Spline| -> Result<Option<BezPath>, Refusal> {
        let weights = Some(spline.weights.as_slice()).filter(|weights| spline.flags.rational && !weights.is_empty());
        let weight_at = |index| weights.map_or(1.0, |weights| weights[index]);
        let path = match (spline.control_points.as_slice(), spline.fit_points.as_slice()) {
            ([], []) => Ok(None),
            ([], [_, ..]) => Err(Refusal::Fitted),
            (control, _) => {
                let degree = usize::try_from(spline.degree)?;
                weights.is_none_or(|weights| weights.len() == control.len()).then_some(()).ok_or(Refusal::Unsupported)?;
                let controls = control.iter().copied().enumerate().map(|(index, control)| (projected(control), weight_at(index)));
                nurbs(degree, &controls, &spline.knots, tolerance.get()).map(Some).ok_or(Refusal::Unsupported)
            }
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
        EntityType::LwPolyline(_) | EntityType::Polyline2D(_) => Ok(lightweight(entity, frame).map(|(plane, closed, _, vertices)| {
            let local = tolerance.get() / plane.spectral_norm();
            plane * bulged(vertices.map(|vertex| (planar(vertex.location), vertex.bulge)), closed, local)
        })),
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

pub(crate) fn polyline(entity: &EntityType, frame: &Transform, tolerance: StrictlyPositiveFinite) -> Result<Option<Either<BezPath, Region>>, LineworkError> {
    fn polygon(points: impl IntoIterator<Item = Point>) -> BezPath {
        let mut points = points.into_iter();
        positively_wound(iter::chain(points.next().map(PathEl::MoveTo), points.map(PathEl::LineTo)).chain(iter::once(PathEl::ClosePath)).collect())
    }

    lightweight(entity, frame)
        .map(|(plane, closed, constant_width, vertices)| {
            let local = tolerance.get() / plane.spectral_norm();
            let first = closed.then(|| vertices.clone().next()).flatten();
            let spans = || vertices.clone().chain(first).tuple_windows::<(LwVertex, LwVertex)>();
            let chained = || bulged(vertices.clone().map(|vertex| (planar(vertex.location), vertex.bulge)), closed, local);
            let widths = |vertex: LwVertex| match constant_width {
                0.0 => (vertex.start_width, vertex.end_width),
                width => (width, width),
            };
            let width = spans().next().map_or(0.0, |(from, _)| widths(from).0);
            let constant = spans().all(|(from, _)| widths(from) == (width, width));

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
            let pieces = spans().filter(|(from, to)| from.location != to.location).map(|(from, to)| {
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
                (true, width) => Some(stroke(chained().iter(), &Stroke::new(width).with_caps(Cap::Butt).with_join(Join::Miter), &StrokeOpts::default(), local)),
                _ => {
                    let (outlines, seams) = pieces.unzip::<_, _, Vec<_>, Vec<_>>();
                    let joints = seams
                        .iter()
                        .circular_array_windows()
                        .take(seams.len().saturating_sub(usize::from(!closed)))
                        .flat_map(|[&(corner, _, (end_left, end_right)), &(_, (start_left, start_right), _)]| [polygon([corner, end_left, start_left]), polygon([corner, end_right, start_right])]);
                    Some(iter::chain(outlines, joints).flat_map(BezPath::into_elements).collect())
                }
            };
            outline.map_or_else(|| Ok(Either::Left(plane * chained())), |outline| Region::new(plane * outline, FillRule::NonZero, tolerance).map(Either::Right))
        })
        .transpose()
}

pub(crate) fn boundary(hatch: &Hatch, plane: Affine, tolerance: StrictlyPositiveFinite, subject: &Subject) -> Result<Region, CadError> {
    let local = tolerance.get() / plane.spectral_norm();
    let directed = |start, end, counter_clockwise| {
        let swept = sweep(start, end);
        if counter_clockwise { (start, swept) } else { (-start, -swept) }
    };
    let splined = |spline: &SplineEdge| {
        let vertices = spline.control_points.iter().copied();
        let controls = match spline {
            spline if spline.rational => Either::Left(vertices.map(|vertex| (point(vertex), vertex.z))),
            _ => Either::Right(vertices.map(|vertex| (point(vertex), 1.0))),
        };
        nurbs(usize::try_from(spline.degree)?, &controls, &spline.knots, local).ok_or(Refusal::Unsupported)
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
        BoundaryEdge::Spline(spline) => splined(spline),
        BoundaryEdge::Polyline(polyline) => Ok(bulged(polyline.vertices.iter().map(|&vertex| (point(vertex), vertex.z)), polyline.is_closed, local)),
    };

    let stitched = |contour: &mut BezPath, element| match (element, contour.current_position()) {
        (PathEl::MoveTo(start), None) => contour.move_to(start),
        (PathEl::MoveTo(start), Some(previous)) if previous != start => contour.line_to(start),
        (PathEl::MoveTo(_) | PathEl::ClosePath, _) => (),
        (PathEl::LineTo(_) | PathEl::QuadTo(..) | PathEl::CurveTo(..), _) => contour.push(element),
    };
    let mut outline = BezPath::new();
    hatch
        .paths
        .iter()
        .try_for_each(|path| -> Result<(), Refusal> {
            let mut contour = BezPath::new();
            path.edges.iter().try_for_each(|edge| -> Result<(), Refusal> {
                geometry(edge)?.into_iter().for_each(|element| stitched(&mut contour, element));
                Ok(())
            })?;
            (!contour.is_empty()).then(|| contour.close_path());
            let contour = match hatch.style {
                HatchStyleType::Ignore => positively_wound(contour),
                HatchStyleType::Normal | HatchStyleType::Outer => contour,
            };
            outline.extend(contour.into_iter().map(|element| plane * element));
            Ok(())
        })
        .map_err(|reason| CadError::Refused { subject: subject.clone(), reason })?;

    let rule = match hatch.style {
        HatchStyleType::Ignore => FillRule::NonZero,
        HatchStyleType::Normal | HatchStyleType::Outer => FillRule::EvenOdd,
    };
    let misshapen = |source| CadError::Geometry { subject: subject.clone(), source };
    let region = Region::new(outline, rule, tolerance).map_err(misshapen)?;
    match hatch.style {
        HatchStyleType::Outer => {
            let outer = region.contours.iter().filter(|contour| contour.parent.is_none_or(|parent| region.contours[parent.0].parent.is_none()));
            Region::new(outer.flat_map(|contour| contour.path.iter()).collect::<BezPath>(), FillRule::NonZero, tolerance).map_err(misshapen)
        }
        HatchStyleType::Normal | HatchStyleType::Ignore => Ok(region),
    }
}

fn lightweight<'entity>(entity: &'entity EntityType, frame: &Transform) -> Option<(Affine, bool, f64, impl Iterator<Item = LwVertex> + Clone + use<'entity>)> {
    let width = |stated, inherited| match stated {
        0.0 => inherited,
        stated => stated,
    };
    match entity {
        EntityType::LwPolyline(polyline) => Some((ocs(frame, polyline.normal, polyline.elevation), polyline.is_closed, polyline.constant_width, Either::Left(polyline.vertices.iter().copied()))),
        EntityType::Polyline2D(polyline) => Some((
            ocs(frame, polyline.normal, polyline.elevation),
            polyline.flags.is_closed(),
            0.0,
            Either::Right(polyline.vertices.iter().filter(|vertex| vertex.flags.bits() & VertexFlags::SPLINE_CONTROL.bits() == 0).map(move |vertex| {
                let (start_width, end_width) = (width(vertex.start_width, polyline.start_width), width(vertex.end_width, polyline.end_width));
                LwVertex { location: Vector2::new(vertex.location.x, vertex.location.y), bulge: vertex.bulge, start_width, end_width, vertex_id: vertex.id }
            })),
        )),
        _ => None,
    }
}

fn bulged(vertices: impl Iterator<Item = (Point, f64)> + Clone, closed: bool, tolerance: f64) -> BezPath {
    let first = vertices.clone().next();
    let start = first.map(|(point, _)| PathEl::MoveTo(point));
    let elements = vertices.chain(first.filter(|_| closed)).tuple_windows().flat_map(|((from, bulge), (to, _))| match arc(from, to, bulge) {
        Some(curve) => Either::Left(curve.append_iter(tolerance)),
        None => Either::Right(iter::once(PathEl::LineTo(to))),
    });
    iter::chain(start, elements).chain(start.filter(|_| closed).map(|_| PathEl::ClosePath)).collect()
}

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

// --- [AUTHORING]

pub(crate) fn curves(path: &BezPath) -> impl Iterator<Item = EntityType> {
    path.subpaths().filter_map(|elements| {
        let closed = matches!(elements.last(), Some(PathEl::ClosePath));
        let pieces = segments(elements.iter().copied());
        let first = pieces.clone().next()?.start();
        Some(match elements {
            elements if linear(elements) => EntityType::LwPolyline(LwPolyline {
                vertices: corners(pieces, closed).map(|corner| LwVertex::new(Vector2::new(corner.x, corner.y))).collect(),
                is_closed: closed,
                ..LwPolyline::new()
            }),
            _ => EntityType::Spline(cubic(pieces, first, closed)),
        })
    })
}

#[must_use]
pub(crate) fn loops(region: &Region) -> Vec<BoundaryPath> {
    region
        .contours
        .iter()
        .map(|contour| {
            let pieces = contour.path.segments();
            let edge = match pieces.clone().next() {
                Some(first) if !linear(contour.path.elements()) => {
                    let spline = cubic(pieces, first.start(), true);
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
                _ => BoundaryEdge::Polyline(PolylineEdge { vertices: corners(pieces, true).map(|corner| Vector3::new(corner.x, corner.y, 0.0)).collect(), is_closed: true }),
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

fn linear(path: &[PathEl]) -> bool { path.iter().all(|element| matches!(element, PathEl::MoveTo(_) | PathEl::LineTo(_) | PathEl::ClosePath)) }

fn corners(pieces: impl Iterator<Item = PathSeg> + Clone, closed: bool) -> impl Iterator<Item = Point> {
    let last = (!closed).then(|| pieces.clone().last()).flatten().map(|piece| piece.end());
    pieces.map(|piece| piece.start()).chain(last)
}

fn cubic(pieces: impl Iterator<Item = PathSeg>, first: Point, closed: bool) -> Spline {
    let control_points = iter::once(first)
        .chain(pieces.flat_map(|piece| {
            let cubic = piece.to_cubic();
            [cubic.p1, cubic.p2, cubic.p3]
        }))
        .map(|control| Vector3::new(control.x, control.y, 0.0))
        .collect::<Vec<_>>();
    let degree = 3;
    let count = (control_points.len() - 1) / degree;
    Spline {
        degree: 3,
        flags: SplineFlags { closed, planar: true, ..SplineFlags::new() },
        knots: iter::successors(Some(0.0_f64), |knot| Some(knot + 1.0))
            .take(count + 1)
            .enumerate()
            .flat_map(|(index, knot)| iter::repeat_n(knot, degree + usize::from(index == 0 || index == count)))
            .collect(),
        control_points,
        ..Spline::new()
    }
}
