use core::f64::consts::PI;
use core::{fmt, iter};

use itertools::{EitherOrBoth, Itertools as _};
use kurbo::{Affine, Arc, BezPath, Circle, Line, ParamCurve as _, ParamCurveArclen as _, ParamCurveArea as _, PathEl, PathSeg, Point, Rect, Shape as _, Size, Vec2};
use linesweeper::FillRule;
use nonempty_collections::NEVec;
use rasm_drawing::strokes::{Linetype, Pen};
use rasm_drawing::text::{Anchor, Baseline};
use rasm_drawing::{Path, Placement};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use uom::si::f64::{Angle, Length};
use validated::Validated;

use crate::errors::{Geometry, indexed, validated};
use crate::graphics::{directed, filled, joined, located, oriented, stroked, transformed};
use crate::notation::{self, Sign};
use crate::paths::{edges, measured, polyline, stations, tangent, units};
use crate::terminators::{Head, terminated, tipped};
use crate::text::{Label, Typesetter, labelled};
use crate::{DraftingError, Graphics, Style};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub enum Breakline {
    Zigzag { stations: NEVec<f64> },
    Wavy,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Mark {
    Cloud {
        boundary: Path,
        arc: StrictlyPositiveFinite,
    },
    Break {
        line: Line,
        size: PositiveFinite,
        form: Breakline,
    },
    Arrow {
        path: Path,
        start: Option<Head> = None,
        label: Option<Label> = None,
    },
    Bar {
        at: Point,
        angle: Angle,
        divisions: NEVec<Length>,
        subdivisions: Vec<Length> = Vec::new(),
        height: PositiveFinite,
        linear: Option<notation::Linear> = None,
    },
    Center {
        circle: Circle,
        size: PositiveFinite,
        overshoot: Option<PositiveFinite> = None,
        linetype: Option<Linetype> = None,
    },
    Axis {
        line: Line,
        overshoot: PositiveFinite,
        linetype: Option<Linetype> = None,
        bubbles: Option<EitherOrBoth<Label, Label>> = None,
    },
    Cut {
        path: Path,
        pen: Pen,
        end: PositiveFinite,
        linetype: Option<Linetype> = None,
        labels: Option<EitherOrBoth<Label, Label>> = None,
    },
    Insulation {
        path: Path,
        thickness: Length,
    },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn draw(typesetter: &mut Typesetter, style: &Style, placement: Placement, mark: &Mark) -> Result<Graphics, NEVec<DraftingError>> {
    let accuracy = style.tolerance.get();
    let mut beyond = |label: &Label, tip: Point, outward: Vec2| -> Result<Graphics, NEVec<DraftingError>> {
        let set = labelled(typesetter, style, label, Point::ORIGIN, Vec2::new(1.0, 0.0), Anchor::Middle, Baseline::Middle)?;
        let middle = set.bounds(Affine::IDENTITY).center();
        let reach = set.bounds(oriented(middle, outward).inverse()).x1;
        transformed(set, Affine::translate(tip + outward * reach - middle))
    };
    match mark {
        Mark::Cloud { boundary, arc } => {
            let scalloped = |elements: &[PathEl]| -> Result<Vec<PathEl>, DraftingError> {
                let ring = kurbo::segments(elements.iter().copied().chain((!matches!(elements.last(), Some(PathEl::ClosePath))).then_some(PathEl::ClosePath)));
                let measured = measured(ring, accuracy).collect::<Vec<_>>();
                let perimeter = measured.last().map_or_default(|&(_, _, to)| to);
                (perimeter > 0.0).ok_or(DraftingError::Geometry(Geometry::Coincident))?;
                let count = (perimeter / arc.get()).round().max(2.0).to_int_saturating::<u32>();
                let step = perimeter / f64::from(count);
                let sample = |(segment, parameter): (PathSeg, f64)| segment.eval(parameter);
                let points = stations(&measured, (0..count).map(|index| f64::from(index) * step), accuracy)
                    .map(|station| station.map(sample))
                    .collect::<Option<Vec<_>>>()
                    .and_then(NEVec::try_from_vec)
                    .ok_or(DraftingError::Geometry(Geometry::Coincident))?;
                let sweep = PI.copysign(measured.iter().map(|&(segment, ..)| segment.signed_area()).sum());
                Ok(iter::once(PathEl::MoveTo(*points.first()))
                    .chain(points.iter().copied().circular_array_windows().flat_map(|[start, end]| {
                        let middle = start.midpoint(end);
                        Arc::new(middle, Vec2::splat(start.distance(end) * 0.5), (start - middle).atan2(), sweep, 0.0).append_iter(accuracy)
                    }))
                    .chain(iter::once(PathEl::ClosePath))
                    .collect())
            };
            indexed::<_, Vec<_>>((*placement * &**boundary).subpaths().map(|elements| scalloped(elements).map_err(NEVec::from)))
                .and_then(|rings| style.stroke(rings.into_iter().flatten().collect::<BezPath>()).map(|stroke| Graphics { elements: vec![stroke], .. }).map_err(NEVec::from))
        }
        Mark::Break { line, size, form } => {
            let [start, end] = [line.p0, line.p1].map(|point| *placement * point);
            let length = start.distance(end);
            (length > 0.0).ok_or(DraftingError::Geometry(Geometry::Coincident))?;
            let size = size.get();
            let reach = size * 0.5;
            let broken = match form {
                Breakline::Zigzag { stations } => {
                    let centers = indexed::<_, Vec<_>>(
                        stations.iter().map(|&station| (0.0..=1.0).contains(&station).then_some(station * length).ok_or(DraftingError::Geometry(Geometry::Station)).map_err(NEVec::from)),
                    )?
                    .into_iter()
                    .sorted_by(f64::total_cmp)
                    .collect::<Vec<_>>();
                    let fits_ends = centers.iter().all(|&center| center >= reach && center <= length - reach);
                    let fits_neighbors = centers.array_windows().all(|&[left, right]| right - left >= size);
                    (fits_ends && fits_neighbors).ok_or(DraftingError::Geometry(Geometry::Gap))?;
                    polyline(
                        iter::once(Point::ORIGIN)
                            .chain(
                                centers
                                    .into_iter()
                                    .flat_map(|center| [(center - reach, 0.0), (reach.mul_add(-0.5, center), -reach), (reach.mul_add(0.5, center), reach), (center + reach, 0.0)].map(Point::from)),
                            )
                            .chain(iter::once(Point::new(length, 0.0))),
                    )
                }
                Breakline::Wavy => {
                    let count = match size {
                        size if size >= accuracy => (length / size).round().max(1.0).to_int_saturating::<u32>(),
                        _ => 1,
                    };
                    let span = length / f64::from(count);
                    iter::once(PathEl::MoveTo(Point::ORIGIN))
                        .chain(iter::zip(0..count, [-size, size].into_iter().cycle()).map(|(index, crest)| {
                            let from = f64::from(index) * span;
                            PathEl::QuadTo(Point::new(0.5_f64.mul_add(span, from), crest), Point::new(from + span, 0.0))
                        }))
                        .collect::<BezPath>()
                }
            };
            style.stroke(oriented(start, end - start) * broken).map(|stroke| Graphics { elements: vec![stroke], .. }).map_err(NEVec::from)
        }
        Mark::Arrow { path, start, label } => {
            let path = *placement * &**path;
            let tip = |head: Head, outline: &BezPath| {
                indexed(outline.subpaths().map(|elements| tipped(&style.arrow, head, kurbo::segments(elements.iter().copied()), style.tolerance).map_err(NEVec::from)))
                    .map(|elements| Graphics { elements, .. })
            };
            let text = label.as_ref().map(|label| {
                let segment = path.segments().next().ok_or(DraftingError::Geometry(Geometry::Coincident))?;
                let chord = (segment.end() - segment.start()).normalize();
                let direction = chord.is_finite().then_some(chord).or_else(|| tangent(segment, 0.5)).ok_or(DraftingError::Geometry(Geometry::Coincident))?;
                labelled(typesetter, style, label, segment.eval(0.5) - direction.turn_90() * style.gap.get(), direction, Anchor::Middle, Baseline::Bottom)
            });
            let ending = tip(style.arrow.head, &path.reverse_subpaths());
            let opening = start.map(|head| tip(head, &path));
            joined([style.stroke(path)], iter::once(ending).chain(opening).chain(text))
        }
        Mark::Bar { at, angle, divisions, subdivisions, height, linear } => {
            let (origin, direction) = located(placement, *at, *angle);
            let linear = linear.as_ref().unwrap_or(&style.linear);
            let scale = direction.length();
            let thickness = height.get();
            let lengths = indexed::<_, Vec<_>>(iter::chain(subdivisions, divisions.iter()).map(|&division| {
                let length = units(division, style.unit);
                (length.is_finite() && length > 0.0).then_some(length).ok_or_else(|| DraftingError::Geometry(Geometry::Extent).into())
            }))?;
            let positions = edges(lengths).collect::<Vec<_>>();
            let left = positions[subdivisions.len()];
            let basis = oriented(origin, direction) * Affine::FLIP_Y * Affine::translate((-left * scale, 0.0));
            let solid = positions.array_windows().step_by(2).flat_map(|&[from, to]| Rect::new(from * scale, 0.0, to * scale, thickness).path_elements(accuracy)).collect::<BezPath>();
            let ticks = positions
                .iter()
                .enumerate()
                .map(|(index, &position)| (position * scale, (index == 0 || index >= subdivisions.len()).then(|| notation::linear(linear, *style.unit * (position - left).abs(), Sign::Negative))));
            joined([filled(basis * solid, FillRule::NonZero, style.pen.color.clone(), style.pen.opacity, style.tolerance)], [graduated(
                typesetter,
                style,
                basis,
                Size::new(positions.last().map_or_default(|&position| position * scale), thickness),
                ticks,
                (direction.normalize(), Anchor::Middle, Baseline::Bottom),
            )])
        }
        Mark::Center { circle, size, overshoot, linetype } => {
            let center = *placement * circle.center;
            let axes = [Vec2::new(1.0, 0.0), Vec2::new(0.0, 1.0)].map(|axis| directed(*placement, axis).normalize());
            let crossed = |reach: f64| axes.iter().flat_map(|&axis| Line::new(center - axis * reach, center + axis * reach).path_elements(accuracy)).collect::<BezPath>();
            let radius = circle.radius * placement.determinant().abs().sqrt();
            joined(iter::once(style.stroke(crossed(size.get()))).chain(overshoot.map(|run| stroked(crossed(radius + run.get()), &style.pen, linetype.clone()))), [])
        }
        Mark::Axis { line, overshoot, linetype, bubbles } => {
            let [start, end] = [line.p0, line.p1].map(|point| *placement * point);
            let direction = (end - start).normalize();
            direction.is_finite().ok_or(DraftingError::Geometry(Geometry::Coincident))?;
            let run = direction * overshoot.get();
            let [first, last] = [start - run, end + run];
            let (opening, closing) = bubbles.as_ref().map_or((None, None), |ends| ends.as_ref().left_and_right());
            joined(
                [stroked(Line::new(first, last).to_path(accuracy), &style.pen, linetype.clone())],
                [(opening, first, -direction), (closing, last, direction)].into_iter().filter_map(|(label, tip, outward)| label.map(|label| beyond(label, tip, outward))),
            )
        }
        Mark::Cut { path, pen, end, linetype, labels } => {
            let path = *placement * &**path;
            let reach = end.get();
            let measured = measured(path.segments(), accuracy).collect::<Vec<_>>();
            let (&(first, ..), &(last, _, length)) = measured.first().zip(measured.last()).ok_or(DraftingError::Geometry(Geometry::Coincident))?;
            (length > reach * 2.0).ok_or(DraftingError::Geometry(Geometry::Gap))?;
            let corners = measured
                .array_windows()
                .filter(|&&[(before, ..), (after, ..)]| {
                    before.end() == after.start() && tangent(before, 1.0).zip(tangent(after, 0.0)).is_some_and(|(left, right)| (left - right).length() * reach > accuracy)
                })
                .map(|&[(_, _, joint), _]| (joint - reach, joint + reach));
            let thick = BezPath::from_path_segments(
                iter::once((0.0, reach))
                    .chain(corners)
                    .chain(iter::once((length - reach, length)))
                    .coalesce(|(start, stop), (next, next_stop)| match next {
                        next if next <= stop => Ok((start, stop.max(next_stop))),
                        _ => Err(((start, stop), (next, next_stop))),
                    })
                    .flat_map(|(from, to)| {
                        measured[measured.partition_point(|&(_, _, stop)| stop <= from)..].iter().take_while(move |&&(_, start, _)| start < to).map(move |&segment| (from, to, segment))
                    })
                    .map(|(from, to, (segment, start, stop))| {
                        let [low, high] = [from, to].map(|at| segment.inv_arclen((at - start).clamp(0.0, stop - start), accuracy));
                        segment.subsegment(low..high)
                    }),
            );
            let (opening, closing) = labels.as_ref().map_or((None, None), |ends| ends.as_ref().left_and_right());
            let opening_dir = tangent(first, 0.0).ok_or(DraftingError::Geometry(Geometry::Coincident))?;
            let closing_dir = tangent(last, 1.0).ok_or(DraftingError::Geometry(Geometry::Coincident))?;
            let views = [(first.start(), opening_dir.turn_90(), opening), (last.end(), closing_dir.turn_90(), closing)];
            let arrows =
                views.iter().flat_map(|&(base, view, _)| [style.stroke(Line::new(base, base + view * reach)), terminated(&style.arrow, style.arrow.head, base + view * reach, view, style.tolerance)]);
            joined(
                iter::chain([stroked(path, &style.pen, linetype.clone()), stroked(thick, pen, None)], arrows),
                views.into_iter().filter_map(|(base, view, label)| label.map(|label| beyond(label, base + view * reach, view))),
            )
        }
        Mark::Insulation { path, thickness } => {
            let path = *placement * &**path;
            let half = units(*thickness, style.unit) * placement.determinant().abs().sqrt() * 0.5;
            (half.is_finite() && half >= accuracy).ok_or(DraftingError::Geometry(Geometry::Extent))?;
            let measured = measured(path.segments(), accuracy).collect::<Vec<_>>();
            let length = measured.last().map_or_default(|&(_, _, to)| to);
            let count = (length / half).floor().to_int_saturating::<u32>();
            (count > 0).ok_or(DraftingError::Geometry(Geometry::Extent))?;
            let distances = (0..=count).map(|index| (f64::from(index) * half).min(length));
            let loops = iter::zip(stations(&measured, distances, accuracy), [-half, half].into_iter().cycle())
                .map(|(station, crest)| {
                    let (segment, parameter) = station?;
                    let along = tangent(segment, parameter)?;
                    Some((segment.eval(parameter) + along.turn_90() * crest, along))
                })
                .collect::<Option<Vec<_>>>()
                .ok_or(DraftingError::Geometry(Geometry::Coincident))?;
            let reach = half * 0.75;
            let batt = iter::chain(
                loops.first().map(|&(point, _)| PathEl::MoveTo(point)),
                loops.array_windows().map(|&[(from, leaving), (to, arriving)]| PathEl::CurveTo(from - leaving * reach, to + arriving * reach, to)),
            )
            .collect::<BezPath>();
            style.stroke(batt).map(|stroke| Graphics { elements: vec![stroke], .. }).map_err(NEVec::from)
        }
    }
}

pub(crate) fn graduated<I, T>(
    typesetter: &mut Typesetter,
    style: &Style,
    basis: Affine,
    size: Size,
    ticks: I,
    (direction, anchor, baseline): (Vec2, Anchor, Baseline),
) -> Result<Graphics, NEVec<DraftingError>>
where
    I: IntoIterator<Item = (f64, Option<T>)>,
    T: fmt::Display,
{
    let accuracy = style.tolerance.get();
    let gap = style.gap.get();
    let Size { width: length, height: thickness } = size;
    let mut outline = Rect::new(0.0, 0.0, length, thickness).to_path(accuracy);
    let labels = ticks
        .into_iter()
        .filter_map(|(position, content)| {
            outline.extend(Line::new((position, thickness), (position, thickness + gap)).path_elements(accuracy));
            content
                .map(|content| labelled(typesetter, style, &Label { content: content.to_string().into(), .. }, basis * Point::new(position, gap.mul_add(2.0, thickness)), direction, anchor, baseline))
        })
        .map(validated)
        .collect::<Validated<Graphics, _>>();
    let bar = style.mask(basis * Rect::new(0.0, 0.0, length, thickness + gap).to_path(accuracy));
    Validated::from(style.stroke(basis * outline)).map3(Validated::from(bar), labels, |stroke, bar, texts| [Graphics { elements: vec![stroke], masks: vec![bar] }, texts].into_iter().collect()).ok()
}
