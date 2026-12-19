use core::cmp::Ordering;
use core::f64::consts::TAU;
use core::iter;
use std::borrow::Cow;

use acadrust::entities::{BoundaryEdge, BoundaryPath, BoundaryPathFlags, EntityType, Face3D, Hatch, HatchStyleType, LwPolyline, LwVertex, PolylineEdge, Spline, SplineEdge, SplineFlags, VertexFlags};
use acadrust::types::{Matrix3, Vector2, Vector3};
use itertools::{Either, Itertools as _};
use kurbo::{Affine, BezPath, Cap, Circle, Join, ParamCurve, PathEl, PathSeg, Point, Shape as _, Stroke, StrokeOpts, SvgArc, Vec2, flatten, segments, stroke};
use linesweeper::FillRule;
use rasm_drawing::LineworkError;
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::Dashes;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::splines::nurbs;
use crate::{CadError, Refusal, Subject};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub(crate) fn ocs(normal: Vector3, elevation: f64) -> Affine {
    let Matrix3 { m: [[x_x, y_x, normal_x], [x_y, y_y, normal_y], _] } = Matrix3::arbitrary_axis(normal);
    Affine::new([x_x, x_y, y_x, y_y, normal_x * elevation, normal_y * elevation])
}

pub(crate) fn path(entity: &EntityType, frame: Affine, tolerance: StrictlyPositiveFinite) -> Result<Option<BezPath>, Refusal> {
    let splined = |spline: &Spline| -> Result<Option<BezPath>, Refusal> {
        let weights = Some(spline.weights.as_slice()).filter(|weights| spline.flags.rational && !weights.is_empty());
        let path = match (spline.control_points.as_slice(), spline.fit_points.as_slice()) {
            ([], []) => Ok(None),
            ([], [_, ..]) => Err(Refusal::Fitted),
            (control, _) => nurbs(usize::try_from(spline.degree)?, &control.iter().map(|&vertex| frame * point(vertex)).collect::<Vec<_>>(), weights, &spline.knots, tolerance.get())
                .map(Some)
                .ok_or(Refusal::Unsupported),
        }?;
        Ok(path.map(|mut path| {
            (spline.flags.closed || spline.flags.periodic).then(|| path.close_path());
            path
        }))
    };
    let edges = |face: &Face3D| -> BezPath {
        let corners = [face.first_corner, face.second_corner, face.third_corner, face.fourth_corner].map(|corner| frame * point(corner));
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
        EntityType::Line(line) => Ok(Some(BezPath::from_vec(vec![PathEl::MoveTo(frame * point(line.start)), PathEl::LineTo(frame * point(line.end))]))),
        EntityType::Arc(arc) => Ok(Some(framed(frame * ocs(arc.normal, arc.center.z), tolerance.get(), |local| {
            kurbo::Arc::new(point(arc.center), (arc.radius, arc.radius), arc.start_angle, sweep(arc.start_angle, arc.end_angle, true), 0.0).path_elements(local).collect()
        }))),
        EntityType::Circle(circle) =>
            Ok(Some(framed(frame * ocs(circle.normal, circle.center.z), tolerance.get(), |local| Circle::new(point(circle.center), circle.radius).path_elements(local).collect()))),
        EntityType::Ellipse(ellipse) => {
            let normal = ellipse.normal.normalize();
            let (major, minor) = (ellipse.major_axis, normal.cross(&ellipse.major_axis) * ellipse.minor_axis_ratio);
            let affine = frame * Affine::new([major.x, major.y, minor.x, minor.y, ellipse.center.x, ellipse.center.y]);
            Ok((ellipse.major_axis.length() > 0.0 && ellipse.normal.length() > 0.0 && affine.spectral_norm().is_normal()).then(|| {
                framed(affine, tolerance.get(), |local| {
                    kurbo::Arc::new(Point::ORIGIN, (1.0, 1.0), ellipse.start_parameter, sweep(ellipse.start_parameter, ellipse.end_parameter, true), 0.0).path_elements(local).collect()
                })
            }))
        }
        EntityType::LwPolyline(_) | EntityType::Polyline2D(_) | EntityType::Polyline(_) | EntityType::Polyline3D(_) =>
            Ok(lightweight(entity).map(|polyline| framed(frame * ocs(polyline.normal, polyline.elevation), tolerance.get(), |local| chained(&polyline, local)))),
        EntityType::Spline(spline) => splined(spline),
        EntityType::Helix(helix) => splined(&helix.spline),
        EntityType::Face3D(face) => Ok(Some(edges(face)).filter(|path| !path.is_empty())),
        _ => Err(Refusal::Unsupported),
    }
}

pub(crate) fn polyline(polyline: &LwPolyline, frame: Affine, tolerance: StrictlyPositiveFinite) -> Result<Either<BezPath, Region>, LineworkError> {
    fn polygon(points: impl IntoIterator<Item = Point>) -> BezPath {
        let mut points = points.into_iter();
        let path = iter::chain(points.next().map(PathEl::MoveTo), points.map(PathEl::LineTo)).chain(iter::once(PathEl::ClosePath)).collect::<BezPath>();
        match path.area().partial_cmp(&0.0) {
            Some(Ordering::Less) => path.reverse_subpaths(),
            Some(Ordering::Equal | Ordering::Greater) | None => path,
        }
    }
    let plane = frame * ocs(polyline.normal, polyline.elevation);
    let local = tolerance.get() / plane.spectral_norm();
    let variable = spans(polyline).any(|(from, _)| from.start_width != 0.0 || from.end_width != 0.0);
    let widths = |vertex: &LwVertex| if variable { (vertex.start_width, vertex.end_width) } else { (polyline.constant_width, polyline.constant_width) };
    let width = spans(polyline).next().map_or(0.0, |(from, _)| widths(from).0);
    let constant = spans(polyline).all(|(from, _)| widths(from) == (width, width));
    let pieces = spans(polyline).filter(|(from, to)| from.location != to.location).map(|(from, to)| {
        let (start, end) = widths(from);
        let (origin, target) = (planar(from.location), planar(to.location));
        let centerline = arc(origin, target, from.bulge).map_or_else(
            || {
                let delta = target - origin;
                let length = delta.x.hypot(delta.y);
                let normal = Vec2::new(delta.x / length, delta.y / length).turn_90();
                vec![(origin, normal), (target, normal)]
            },
            |curve| {
                let mut stations = Vec::new();
                flatten(curve.path_elements(local), local, |element| stations.extend(element.end_point()));
                stations.into_iter().map(|station| (station, (station - curve.center).normalize() * -curve.sweep_angle.signum())).collect()
            },
        );
        let separation = |[(low, _), (high, _)]: &[(Point, Vec2); 2]| low.distance(*high);
        let lengths = centerline.array_windows().map(separation);
        let total = lengths.clone().sum::<f64>();
        let denominator = Some(total).filter(|&total| total != 0.0).unwrap_or(1.0);
        let stations = iter::once(0.0).chain(lengths.scan(0.0, |run, segment| {
            *run += segment;
            Some(*run)
        }));
        let sides = iter::zip(&centerline, stations)
            .map(|(&(station, normal), length)| {
                let half = (length / denominator).mul_add(end - start, start) / 2.0;
                (station + normal * half, station - normal * half)
            })
            .collect::<Vec<_>>();
        (polygon(sides.iter().map(|(left, _)| *left).chain(sides.iter().rev().map(|(_, right)| *right))), (target, sides.first().copied(), sides.last().copied()))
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
                .filter_map(|[(corner, _, ends), (_, starts, _)]| {
                    ends.zip(*starts).map(|((end_left, end_right), (start_left, start_right))| [polygon([*corner, end_left, start_left]), polygon([*corner, end_right, start_right])])
                })
                .flatten();
            Some(iter::chain(outlines, joints).flat_map(BezPath::into_elements).collect())
        }
    };
    outline.map_or_else(|| Ok(Either::Left(plane * chained(polyline, local))), |outline| Region::new(plane * outline, FillRule::NonZero, tolerance).map(Either::Right))
}

pub(crate) fn boundary(hatch: &Hatch, frame: Affine, tolerance: StrictlyPositiveFinite, subject: &Subject) -> Result<Region, CadError> {
    let plane = frame * ocs(hatch.normal, hatch.elevation);
    let local = tolerance.get() / plane.spectral_norm();
    let geometry = |edge: &BoundaryEdge| match edge {
        BoundaryEdge::Line(line) => Ok(BezPath::from_vec(vec![PathEl::MoveTo(planar(line.start)), PathEl::LineTo(planar(line.end))])),
        BoundaryEdge::CircularArc(arc) => {
            let swept = sweep(arc.start_angle, arc.end_angle, arc.counter_clockwise);
            Ok(kurbo::Arc::new(planar(arc.center), (arc.radius, arc.radius), arc.start_angle, swept, 0.0).path_elements(local).collect())
        }
        BoundaryEdge::EllipticArc(arc) => {
            let (major, center) = (planar(arc.major_axis_endpoint).to_vec2(), planar(arc.center));
            let minor = major.turn_90() * arc.minor_axis_ratio;
            let swept = sweep(arc.start_angle, arc.end_angle, arc.counter_clockwise);
            Ok(framed(Affine::new([major.x, major.y, minor.x, minor.y, center.x, center.y]), local, |within| {
                kurbo::Arc::new(Point::ORIGIN, (1.0, 1.0), arc.start_angle, swept, 0.0).path_elements(within).collect()
            }))
        }
        BoundaryEdge::Spline(spline) if spline.control_points.is_empty() && !spline.fit_points.is_empty() => Err(Refusal::Fitted),
        BoundaryEdge::Spline(spline) => {
            let points = spline.control_points.iter().copied().map(point).collect::<Vec<_>>();
            let elevations = spline.control_points.iter().map(|vertex| vertex.z);
            let weights = spline.rational.then(|| elevations.collect::<Vec<_>>());
            nurbs(usize::try_from(spline.degree)?, &points, weights.as_deref(), &spline.knots, local).ok_or(Refusal::Unsupported)
        }
        BoundaryEdge::Polyline(polyline) => Ok(chained(
            &LwPolyline {
                vertices: polyline.vertices.iter().map(|vertex| LwVertex::with_bulge(Vector2::new(vertex.x, vertex.y), vertex.z)).collect(),
                is_closed: polyline.is_closed,
                ..LwPolyline::new()
            },
            local,
        )),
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
    let (rule, deepest) = match hatch.style {
        HatchStyleType::Normal => (FillRule::EvenOdd, None),
        HatchStyleType::Outer => (FillRule::EvenOdd, Some(1)),
        HatchStyleType::Ignore => (FillRule::NonZero, Some(0)),
    };
    let depth = |index: usize, start: Point| loops.iter().take(index).chain(loops.iter().skip(index + 1)).filter(|other| other.winding(start) != 0).count();
    let kept = loops
        .iter()
        .enumerate()
        .filter(|&(index, path)| deepest.is_none_or(|limit| path.elements().first().and_then(PathEl::end_point).is_none_or(|start| depth(index, start) <= limit)))
        .flat_map(|(_, path)| path.iter())
        .collect::<BezPath>();
    Region::new(plane * kept, rule, tolerance).map_err(|source| CadError::Geometry { subject: subject.clone(), source })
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
            let edge = if pieces.iter().all(|piece| matches!(piece, PathSeg::Line(_))) {
                BoundaryEdge::Polyline(PolylineEdge { vertices: corners(&pieces, true).map(|corner| Vector3::new(corner.x, corner.y, 0.0)).collect(), is_closed: true })
            } else {
                let spline = cubic(&pieces, true);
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
            };
            let mut flags = BoundaryPathFlags::default();
            flags.set_external(contour.outer);
            flags.set_polyline(matches!(edge, BoundaryEdge::Polyline(_)));
            BoundaryPath { flags, edges: vec![edge], boundary_handles: Vec::new() }
        })
        .collect()
}

pub(crate) fn signed(dashes: &Dashes, offset: f64) -> impl Iterator<Item = f64> {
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
    let drawn = |flags: i32| flags & i32::from(VertexFlags::SPLINE_CONTROL.bits()) == 0;
    let lowered = |vertices: Vec<LwVertex>, is_closed: bool, elevation: f64, normal: Vector3| Some(Cow::Owned(LwPolyline { vertices, is_closed, elevation, normal, ..LwPolyline::new() }));
    match entity {
        EntityType::LwPolyline(polyline) => Some(Cow::Borrowed(polyline)),
        EntityType::Polyline2D(polyline) => lowered(
            polyline
                .vertices
                .iter()
                .filter(|vertex| drawn(i32::from(vertex.flags.bits())))
                .map(|vertex| {
                    let (start_width, end_width) = match (vertex.start_width, vertex.end_width) {
                        (0.0, 0.0) => (polyline.start_width, polyline.end_width),
                        stated => stated,
                    };
                    LwVertex { location: Vector2::new(vertex.location.x, vertex.location.y), bulge: vertex.bulge, start_width, end_width, vertex_id: vertex.id }
                })
                .collect(),
            polyline.flags.is_closed(),
            polyline.elevation,
            polyline.normal,
        ),
        EntityType::Polyline(polyline) => lowered(
            polyline.vertices.iter().filter(|vertex| drawn(i32::from(vertex.flags.bits()))).map(|vertex| LwVertex::new(Vector2::new(vertex.location.x, vertex.location.y))).collect(),
            polyline.flags.is_closed(),
            0.0,
            Vector3::UNIT_Z,
        ),
        EntityType::Polyline3D(polyline) => lowered(
            polyline.vertices.iter().filter(|vertex| drawn(vertex.flags)).map(|vertex| LwVertex::new(Vector2::new(vertex.position.x, vertex.position.y))).collect(),
            polyline.flags.closed,
            0.0,
            Vector3::UNIT_Z,
        ),
        _ => None,
    }
}

fn spans(polyline: &LwPolyline) -> impl Iterator<Item = (&LwVertex, &LwVertex)> {
    polyline.vertices.iter().circular_array_windows().map(<(&LwVertex, &LwVertex)>::from).take(polyline.vertices.len().saturating_sub(usize::from(!polyline.is_closed)))
}

fn chained(polyline: &LwPolyline, tolerance: f64) -> BezPath {
    let start = polyline.vertices.first().map(|vertex| PathEl::MoveTo(planar(vertex.location)));
    let bulged = spans(polyline).flat_map(|(from, to)| {
        let (origin, target) = (planar(from.location), planar(to.location));
        let curve = arc(origin, target, from.bulge);
        curve.map(|bend| bend.append_iter(tolerance)).into_iter().flatten().chain(curve.is_none().then_some(PathEl::LineTo(target)))
    });
    iter::chain(start, bulged).chain(start.and_then(|_| polyline.is_closed.then_some(PathEl::ClosePath))).collect()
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

fn arc(from: Point, to: Point, bulge: f64) -> Option<kurbo::Arc> {
    let radius = from.distance(to) * bulge.mul_add(bulge, 1.0) / (4.0 * bulge.abs());
    (bulge != 0.0).then_some(SvgArc { from, to, radii: Vec2::new(radius, radius), x_rotation: 0.0, large_arc: bulge.abs() > 1.0, sweep: bulge > 0.0 }).as_ref().and_then(kurbo::Arc::from_svg_arc)
}

fn sweep(start: f64, end: f64, counter_clockwise: bool) -> f64 {
    let turn = |delta: f64| match delta.rem_euclid(TAU) {
        0.0 => TAU,
        angle => angle,
    };
    match (end - start, counter_clockwise) {
        (0.0, _) => 0.0,
        (delta, true) => turn(delta),
        (delta, false) => -turn(-delta),
    }
}

fn framed(affine: Affine, tolerance: f64, local: impl FnOnce(f64) -> BezPath) -> BezPath { affine * local(tolerance / affine.spectral_norm()) }

const fn point(vector: Vector3) -> Point { Point::new(vector.x, vector.y) }

const fn planar(vector: Vector2) -> Point { Point::new(vector.x, vector.y) }
