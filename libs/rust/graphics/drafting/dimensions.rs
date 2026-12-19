use core::f64::consts::{FRAC_PI_2, TAU};
use core::{cmp, fmt, iter};
use std::sync::Arc;

use itertools::{Either, EitherOrBoth, Itertools as _};
use kurbo::{Affine, Axis, Circle, Line, ParamCurve, ParamCurveArclen as _, PathEl, Point, Shape, Vec2};
use nonempty_collections::NEVec;
use rasm_drawing::regions::Region;
use rasm_drawing::text::{Anchor, Baseline};
use rasm_drawing::{Element, Placement, Side};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use uom::marker;
use uom::si::angle::radian;
use uom::si::f64::{Angle, Length};
use uom::si::{self, Quantity, SI};

use crate::errors::{Geometry, indexed};
use crate::graphics::{directed, joined, readable, transformed};
use crate::notation::{self, Sign};
use crate::paths::polyline;
use crate::terminators::{Head, Terminator, terminated};
use crate::text::{Frame, Label, Lettering, Typesetter, fraction, labelled};
use crate::{DraftingError, Graphics, symbols};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Orientation {
    Aligned,
    Unidirectional,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Size {
    #[display("R")]
    Radius,
    #[display("CR")]
    ControlledRadius,
    #[display("SR")]
    SphericalRadius,
    #[display("⌀")]
    Diameter,
    #[display("S⌀")]
    SphericalDiameter,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Sweep {
    Interior,
    Reflex,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Style {
    pub terminator: Terminator,
    pub orientation: Orientation = Orientation::Aligned,
    pub overshoot: PositiveFinite,
    pub overrun: Option<PositiveFinite> = None,
    pub substitute: Option<Head> = None,
    pub stack_size: Option<StrictlyPositiveFinite> = None,
    pub alternate: Option<notation::Linear> = None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Arrangement {
    Chain,
    Parallel { spacing: PositiveFinite },
    Running,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tolerancing<Q> {
    Deviations([Q; 2]),
    Limits([Q; 2]),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Extension {
    Drawn,
    Fixed(PositiveFinite),
    Suppressed,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Measure {
    Linear {
        origin: Point,
        ends: NEVec<Point>,
        direction: Option<Angle> = None,
        oblique: Option<Angle> = None,
        offset: f64,
        arrangement: Arrangement = Arrangement::Chain,
        tolerancing: Option<Tolerancing<Length>> = None,
    },
    Angular {
        first: Line,
        second: Line,
        radius: PositiveFinite,
        sweep: Sweep = Sweep::Interior,
        tolerancing: Option<Tolerancing<Angle>> = None,
    },
    Radial {
        circle: Circle,
        at: Angle,
        size: Size,
        jog: Option<Point> = None,
        tolerancing: Option<Tolerancing<Length>> = None,
    },
    ArcLength {
        arc: kurbo::Arc,
        offset: f64,
        tolerancing: Option<Tolerancing<Length>> = None,
    },
    Ordinate {
        origin: Point,
        feature: Point,
        axis: Axis,
        end: Point,
        tolerancing: Option<Tolerancing<Length>> = None,
    },
    Level {
        datum: f64,
        instance: symbols::Instance,
        slot: Arc<str>,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub struct Dimension {
    pub measure: Measure,
    pub stated: Option<Arc<str>> = None,
    pub prefix: Option<Arc<str>> = None,
    pub suffix: Option<Arc<str>> = None,
    pub frame: Option<Frame> = None,
    pub position: Option<Point> = None,
    pub extensions: [Extension; 2] = [Extension::Drawn; 2],
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn draw(typesetter: &mut Typesetter, style: &crate::Style, placement: Placement, dimension: &Dimension) -> Result<Graphics, NEVec<DraftingError>> {
    fn written<D, N, V>(
        style: &crate::Style,
        dimension: &Dimension,
        symbol: Option<&dyn fmt::Display>,
        tolerancing: Option<&Tolerancing<Quantity<D, SI<f64>, f64>>>,
        measured: Quantity<D, SI<f64>, f64>,
        nominal: impl Fn(Quantity<D, SI<f64>, f64>) -> N,
        deviation: impl Fn(Quantity<D, SI<f64>, f64>, Sign) -> V,
    ) -> [Option<Label>; 4]
    where
        D: si::Dimension + ?Sized,
        D::Kind: marker::Add + marker::Neg,
        N: fmt::Display,
        V: fmt::Display,
    {
        let ordered = |[first, second]: [Quantity<D, SI<f64>, f64>; 2]| cmp::minmax_by(first, second, |left, right| left.value.total_cmp(&right.value));
        let framed = |content: String| Label { content: content.into(), frame: dimension.frame, .. };
        let plain = |content: Arc<str>| Label { content, .. };
        let nominal = &nominal;
        let base = || fmt::from_fn(move |formatter| write!(formatter, "{}{}", symbol.iter().format(""), dimension.stated.as_deref().map_or_else(|| Either::Right(nominal(measured)), Either::Left)));
        let (head, stack) = match tolerancing {
            None => (Some(framed(base().to_string())), None),
            Some(Tolerancing::Deviations(deviations)) => match ordered(*deviations) {
                [lower, upper] if upper == -lower && upper.value > 0.0 => (Some(framed(format!("{} ±{}", base(), deviation(upper, Sign::Negative)))), None),
                [lower, upper] => (
                    Some(framed(base().to_string())),
                    Some(Label {
                        content: format!("{}\n{}", deviation(upper, Sign::Explicit), deviation(lower, Sign::Explicit)).into(),
                        lettering: style.dimension.stack_size.map(|size| Lettering { size, ..style.lettering.clone() }),
                        ..
                    }),
                ),
            },
            Some(Tolerancing::Limits(deviations)) => {
                let [lower, upper] = ordered(*deviations);
                (symbol.map(|symbol| plain(symbol.to_string().into())), Some(framed(format!("{}\n{}", nominal(measured + upper), nominal(measured + lower)))))
            }
        };
        [dimension.prefix.clone().map(plain), head, stack, dimension.suffix.clone().map(plain)]
    }
    fn spanned<C>(
        typesetter: &mut Typesetter,
        style: &crate::Style,
        labels: &[Option<Label>],
        curve: &C,
        heads: EitherOrBoth<(), ()>,
        position: Option<Point>,
    ) -> Result<Graphics, NEVec<DraftingError>>
    where
        C: Span,
    {
        let accuracy = style.tolerance.get();
        let settings = &style.dimension;
        let [size, overshoot] = [settings.terminator.size, settings.overshoot].each_ref().map(PositiveFinite::get);
        let length = curve.span_length(accuracy);
        (length.is_finite() && length > 0.0).ok_or(DraftingError::Geometry(Geometry::Coincident))?;
        let endpoints = <[_; 2]>::from(heads.left_and_right());
        let arrow_count = endpoints.into_iter().flatten().map(|()| 1.0).sum::<f64>();
        let along = curve.direction(0.5);
        let strip = row(typesetter, style, labels)?;
        let (width, place) = text_basis(&strip, settings.orientation, along);
        let text_inside = width <= length;
        let tail = (size + overshoot) / length;
        let overrun = settings.overrun.map_or_default(|overrun| overrun.get() / length);
        let (turn, head, extent) = match settings.substitute {
            _ if arrow_count.mul_add(size, width) <= length => (1.0, settings.terminator.head, overrun),
            Some(substitute) => (1.0, substitute, overrun),
            None => (-1.0, settings.terminator.head, tail),
        };
        let [before, after] = endpoints.map(|arrow| arrow.map_or_default(|()| extent));
        let end = 1.0 + after;
        let middle = curve.eval(0.5);
        let (basis, underline) = match position {
            Some(at) => (place(at, Anchor::Middle), None),
            None if text_inside => (place(middle, Anchor::Middle), None),
            None => {
                let outer = curve.eval(end);
                let closing = curve.direction(end);
                let (outside_width, place_outside) = text_basis(&strip, settings.orientation, closing);
                (place_outside(outer, Anchor::Start), (settings.orientation == Orientation::Aligned).then_some(PathEl::LineTo(outer + closing * outside_width)))
            }
        };
        let text = transformed(strip, basis)?;
        let crossing = position.is_none() && text_inside && settings.orientation == Orientation::Unidirectional;
        let leader = position.map(|at| Line::new(middle, at));
        let region = (crossing || leader.is_some()).then(|| Region::union(&text.masks, style.tolerance)).transpose().map_err(DraftingError::from)?;
        let outside = |element: Element| match &region {
            Some(kept) => Element::Clip { region: kept.clone(), keep: Side::Outside, elements: vec![element].into() },
            None => element,
        };
        let mut path = curve.subsegment(-before..end).into_path(accuracy);
        path.extend(underline);
        let line = style.stroke(path).map(|stroke| match stroke {
            stroke if crossing => outside(stroke),
            stroke => stroke,
        });
        let leg = leader.map(|segment| style.stroke(segment).map(outside));
        let arrows = iter::zip(endpoints, [(0.0, -turn), (1.0, turn)])
            .filter_map(|(arrow, (at, sign))| arrow.map(|()| terminated(&settings.terminator, head, curve.eval(at), curve.direction(at) * sign, style.tolerance)));
        joined(iter::once(line).chain(leg).chain(arrows), [Ok(text)])
    }
    let nominal = |length: Length| {
        fmt::from_fn(move |formatter| {
            write!(formatter, "{}", notation::linear(&style.linear, length, Sign::Negative))?;
            style.dimension.alternate.as_ref().map_or(Ok(()), |alternate| write!(formatter, " [{}]", notation::linear(alternate, length, Sign::Negative)))
        })
    };
    let lengths = |symbol: Option<&dyn fmt::Display>, tolerancing: Option<&Tolerancing<Length>>, measured: Length| {
        written(style, dimension, symbol, tolerancing, measured, nominal, |length, sign| notation::linear(&style.linear, length, sign))
    };
    let position = dimension.position.map(|at| *placement * at);
    let [gap, overshoot] = [style.gap, style.dimension.overshoot].each_ref().map(PositiveFinite::get);
    let extended = |extension: Extension, feature: Point, foot: Point| {
        let reach = feature.distance(foot);
        let start = match extension {
            Extension::Suppressed => None,
            Extension::Drawn => (reach > gap).then_some(gap / reach),
            Extension::Fixed(length) => (reach > 0.0).then_some(1.0 - (length.get() - overshoot) / reach),
        }?;
        Some(style.stroke(Line::new(feature, foot).subsegment(start..overshoot / reach + 1.0)))
    };
    let beside = |shaper: &mut Typesetter, labels: &[Option<Label>], at: Point, direction: Vec2| {
        row(shaper, style, labels).and_then(|strip| {
            let (_, place) = text_basis(&strip, style.dimension.orientation, direction);
            transformed(strip, place(at, Anchor::Start))
        })
    };
    match &dimension.measure {
        Measure::Linear { origin, ends, direction, oblique, offset, arrangement, tolerancing } => {
            let measuring = direction.map_or_else(|| (*ends.last() - *origin).normalize(), |angle| Vec2::from_angle(angle.get::<radian>()));
            let paper = directed(*placement, measuring).normalize();
            paper.is_finite().ok_or(DraftingError::Geometry(Geometry::Coincident))?;
            let start = *placement * *origin;
            let normal = paper.turn_90();
            let leaning = oblique.map_or(normal, |angle| directed(*placement, Vec2::from_angle(angle.get::<radian>())).normalize());
            let lean = normal.dot(leaning);
            (lean.is_finite() && lean != 0.0).ok_or(DraftingError::Geometry(Geometry::Parallel))?;
            let foot = |point: Point, level: f64| {
                let at = *placement * point;
                at + leaning * ((level - normal.dot(at - start)) / lean)
            };
            let labels = |first: Point, second: Point| lengths(None, tolerancing.as_ref(), *style.unit * measuring.dot(second - first).abs());
            let mut span =
                |first: Point, second: Point, level: f64| spanned(typesetter, style, &labels(first, second), &Line::new(foot(first, level), foot(second, level)), EitherOrBoth::Both((), ()), position);
            let points = iter::once(*origin).chain(ends.iter().copied());
            let flush = || Either::Left(points.clone().map(|point| (point, *offset)));
            let (reaches, spans) = match arrangement {
                Arrangement::Chain => (flush(), indexed(points.clone().array_windows().map(|[first, second]| span(first, second, *offset)))),
                Arrangement::Parallel { spacing } => {
                    let step = spacing.get().copysign(*offset);
                    let levels = iter::successors(Some(*offset), move |level| Some(level + step)).take(ends.len().get());
                    (
                        Either::Right(iter::once((*origin, levels.clone().last().unwrap_or(*offset))).chain(ends.iter().copied().zip(levels.clone()))),
                        indexed(iter::zip(ends.iter(), levels).map(|(&end, level)| span(*origin, end, level))),
                    )
                }
                Arrangement::Running => {
                    let base = foot(*origin, *offset);
                    let outward = normal * 1.0_f64.copysign(*offset);
                    let terminator = &style.dimension.terminator;
                    let zero = beside(typesetter, &[Some(Label { content: nominal(*style.unit * 0.0).to_string().into(), .. })], base + outward * overshoot, outward);
                    let mut marked = |end: Point| {
                        let tip = foot(end, *offset);
                        joined([terminated(terminator, terminator.head, tip, (tip - base).normalize(), style.tolerance)], [beside(
                            typesetter,
                            &labels(*origin, end),
                            tip + outward * overshoot,
                            outward,
                        )])
                    };
                    let ranges = iter::once(0.0).chain(ends.iter().map(|&point| paper.dot(foot(point, *offset) - base)));
                    let [low, high] = ranges.minmax_by(f64::total_cmp).into_option().map_or_default(<[f64; 2]>::from).map(|distance| base + paper * distance);
                    let spans = joined([style.stroke(Line::new(low, high)), terminated(terminator, Head::Origin, base, paper, style.tolerance)], [zero, indexed(ends.iter().map(|&end| marked(end)))]);
                    (flush(), spans)
                }
            };
            let [first, rest] = dimension.extensions;
            joined(
                reaches.enumerate().filter_map(|(index, (point, level))| {
                    extended(
                        match index {
                            0 => first,
                            _ => rest,
                        },
                        *placement * point,
                        foot(point, level),
                    )
                }),
                [spans],
            )
        }
        Measure::Angular { first, second, radius, sweep, tolerancing } => {
            let vertex = first.crossing_point(*second).filter(|vertex| vertex.is_finite()).ok_or(DraftingError::Geometry(Geometry::Parallel))?;
            let ray = |line: &Line| cmp::max_by(line.p1, line.p0, |left, right| left.distance(vertex).total_cmp(&right.distance(vertex))) - vertex;
            let swept = |from: Vec2, to: Vec2| {
                let interior = from.cross(to).atan2(from.dot(to));
                match sweep {
                    Sweep::Interior => interior,
                    Sweep::Reflex => interior - TAU.copysign(interior),
                }
            };
            let [model_first, model_second] = [first, second].map(ray);
            let [paper_first, paper_second] = [model_first, model_second].map(|direction| directed(*placement, direction).normalize());
            (paper_first.is_finite() && paper_second.is_finite()).ok_or(DraftingError::Geometry(Geometry::Coincident))?;
            let center = *placement * vertex;
            let reach = radius.get();
            let curve = kurbo::Arc::new(center, Vec2::splat(reach), paper_first.atan2(), swept(paper_first, paper_second), 0.0);
            let labels = written(
                style,
                dimension,
                None,
                tolerancing.as_ref(),
                Angle::new::<radian>(swept(model_first, model_second).abs()),
                |angle| notation::angular(&style.angular, angle, Sign::Negative),
                |angle, sign| notation::angular(&style.angular, angle, sign),
            );
            let [first_extension, rest_extension] = dimension.extensions;
            joined(
                [(first, paper_first, first_extension), (second, paper_second, rest_extension)].into_iter().filter_map(|(line, direction, extension)| {
                    let [low, high] = cmp::minmax_by(direction.dot(*placement * line.p0 - center), direction.dot(*placement * line.p1 - center), f64::total_cmp);
                    extended(extension, center + direction * reach.clamp(low, high), center + direction * reach)
                }),
                [spanned(typesetter, style, &labels, &curve, EitherOrBoth::Both((), ()), position)],
            )
        }
        Measure::Radial { circle, at, size, jog, tolerancing } => {
            let spoke = Vec2::from_angle(at.get::<radian>());
            let center = *placement * circle.center;
            let [rim, opposite] = [circle.radius, -circle.radius].map(|distance| *placement * (circle.center + spoke * distance));
            let measured = match size {
                Size::Radius | Size::ControlledRadius | Size::SphericalRadius => circle.radius,
                Size::Diameter | Size::SphericalDiameter => circle.radius * 2.0,
            };
            let labels = lengths(Some(size), tolerancing.as_ref(), *style.unit * measured.abs());
            let (start, heads, jog) = match (size, jog) {
                (Size::Radius | Size::ControlledRadius | Size::SphericalRadius, None) => (center, EitherOrBoth::Right(()), None),
                (Size::Radius | Size::ControlledRadius | Size::SphericalRadius, Some(relocated)) => {
                    let stand_in = *placement * *relocated;
                    let direction = (rim - center).normalize();
                    let shift = direction * ((rim - stand_in).dot(direction) * 0.4);
                    let knee = rim - shift;
                    (knee, EitherOrBoth::Right(()), Some(style.stroke(polyline([stand_in, stand_in + shift, knee]))))
                }
                (Size::Diameter | Size::SphericalDiameter, None | Some(_)) => (opposite, EitherOrBoth::Both((), ()), None),
            };
            joined(jog, [spanned(typesetter, style, &labels, &Line::new(start, rim), heads, position)])
        }
        Measure::ArcLength { arc, offset, tolerancing } => {
            let accuracy = style.tolerance.get();
            let center = *placement * arc.center;
            let [start, middle, end] = [arc.start(), arc.eval(0.5), arc.end()].map(|point| *placement * point);
            let radius = center.distance(start) + offset;
            (radius.is_finite() && radius > 0.0).ok_or(DraftingError::Geometry(Geometry::Extent))?;
            let [from, to] = [start, end].map(|point| point - center);
            let side = arc.sweep_angle.signum() * arc.radii.x.signum() * arc.radii.y.signum() * placement.determinant().signum();
            let tail = match arc.sweep_angle.rem_euclid(TAU) {
                0.0 => 0.0,
                _ => (side * from.cross(to).atan2(from.dot(to))).rem_euclid(TAU),
            };
            let sweep = arc.sweep_angle.abs().div_euclid(TAU).mul_add(TAU, tail).copysign(side);
            let bisector = match (end - start).normalize().turn_90() {
                across if across.is_finite() => across * across.dot(middle - center).signum(),
                _ => (middle - center).normalize(),
            };
            bisector.is_finite().ok_or(DraftingError::Geometry(Geometry::Coincident))?;
            let discriminant = |point: Point| {
                let relative = point - center;
                let projected = relative.dot(bisector);
                projected.mul_add(projected, radius.mul_add(radius, -relative.hypot2()))
            };
            let parallel = (sweep.abs() <= FRAC_PI_2 && [start, end].into_iter().all(|point| discriminant(point) >= 0.0)).then_some(bisector);
            let foot = |point: Point| {
                let relative = point - center;
                parallel.map_or_else(|| center + relative.normalize() * radius, |direction| point + direction * (discriminant(point).sqrt() - relative.dot(direction)))
            };
            let [near, far] = [start, end].map(foot);
            let [opening, closing] = [near, far].map(|point| point - center);
            let amount = parallel.map_or(sweep, |_| opening.cross(closing).atan2(opening.dot(closing)));
            let curve = kurbo::Arc::new(center, Vec2::splat(radius), opening.atan2(), amount, 0.0);
            let model_accuracy = accuracy / placement.spectral_norm();
            let length = arc.span_length(model_accuracy);
            let labels = lengths(Some(&"⌒"), tolerancing.as_ref(), *style.unit * length);
            let [first, rest] = dimension.extensions;
            joined([extended(first, start, near), extended(rest, end, far)].into_iter().flatten(), [spanned(typesetter, style, &labels, &curve, EitherOrBoth::Both((), ()), position)])
        }
        Measure::Ordinate { origin, feature, axis, end, tolerancing } => {
            let [base, tip] = [feature, end].map(|&point| *placement * point);
            let [measuring, leading] = [axis.pack_vec2(1.0, 0.0), axis.pack_vec2(0.0, 1.0)].map(|direction| directed(*placement, direction).normalize());
            let basis = Affine::new([measuring.x, measuring.y, leading.x, leading.y, base.x, base.y]);
            let offset = basis.inverse() * tip;
            (offset.y.abs() > gap).ok_or(DraftingError::Geometry(Geometry::Gap))?;
            let jog = (offset.x.abs() * 0.5).min(offset.y.abs().mul_add(0.5, -gap).max(0.0)).copysign(offset.y);
            let leader = polyline(
                [Point::new(0.0, gap.copysign(offset.y)), Point::new(0.0, offset.y.mul_add(0.5, -jog)), Point::new(offset.x, offset.y.mul_add(0.5, jog)), offset]
                    .into_iter()
                    .dedup()
                    .map(|point| basis * point),
            );
            let outward = leading * 1.0_f64.copysign(offset.y);
            let labels = lengths(None, tolerancing.as_ref(), *style.unit * (feature.get_coord(*axis) - origin.get_coord(*axis)));
            joined([style.stroke(leader)], [beside(typesetter, &labels, tip, outward)])
        }
        Measure::Level { datum, instance, slot } => {
            let content = Arc::<str>::from(format!(
                "{}{}{}",
                dimension.prefix.iter().format(""),
                dimension.stated.as_deref().map_or_else(|| Either::Right(notation::linear(&style.linear, *style.unit * (instance.at.y - datum), Sign::Explicit)), Either::Left),
                dimension.suffix.iter().format("")
            ));
            symbols::draw(typesetter, style, placement, instance, instance.at, Some((slot, &content)))
        }
    }
}

fn row(typesetter: &mut Typesetter, style: &crate::Style, labels: &[Option<Label>]) -> Result<Graphics, NEVec<DraftingError>> {
    labels
        .iter()
        .flatten()
        .scan(0.0, |cursor, label| {
            Some(labelled(typesetter, style, label, Point::ORIGIN, Vec2::new(1.0, 0.0), Anchor::Start, Baseline::Middle).and_then(|set| {
                let extent = set.bounds(Affine::IDENTITY);
                let shift = *cursor - extent.x0;
                *cursor += extent.width();
                transformed(set, Affine::translate((shift, 0.0)))
            }))
        })
        .collect()
}

fn text_basis(graphics: &Graphics, orientation: Orientation, line: Vec2) -> (f64, impl Fn(Point, Anchor) -> Affine + use<>) {
    let (rotation, start, width, rise) = match orientation {
        Orientation::Aligned => {
            let reading = readable(line);
            let extent = graphics.bounds(Affine::IDENTITY);
            let start = match reading.dot(line) {
                along if along < 0.0 => -extent.x1,
                _ => extent.x0,
            };
            (Affine::rotate(reading.atan2()), start, extent.width(), reading.turn_90() * -extent.y1)
        }
        Orientation::Unidirectional => {
            let extent = graphics.bounds(Affine::rotate(-line.atan2()));
            (Affine::IDENTITY, extent.x0, extent.width(), line.turn_90() * -extent.center().y)
        }
    };
    (width, move |at, anchor| rotation.then_translate((at - line * width.mul_add(fraction(anchor), start) + rise).to_vec2()))
}

trait Span: ParamCurve + Shape {
    fn span_length(&self, accuracy: f64) -> f64;
    fn direction(&self, at: f64) -> Vec2;
}

impl Span for Line {
    fn span_length(&self, _: f64) -> f64 { self.length() }

    fn direction(&self, _: f64) -> Vec2 { (self.p1 - self.p0).normalize() }
}

impl Span for kurbo::Arc {
    fn span_length(&self, accuracy: f64) -> f64 {
        let sweep = self.sweep_angle.abs();
        match (self.radii.x.abs(), self.radii.y.abs()) {
            (major, minor) if (major - minor).abs() * sweep <= 2.0 * accuracy => major.midpoint(minor) * sweep,
            _ => self.path_segments(accuracy).map(|segment| segment.arclen(accuracy)).sum(),
        }
    }

    fn direction(&self, at: f64) -> Vec2 {
        let (sine, cosine) = self.sweep_angle.mul_add(at, self.start_angle).sin_cos();
        Vec2::from_angle(self.x_rotation).rotate_scale(Vec2::new(-self.radii.x * sine, self.radii.y * cosine).normalize()) * self.sweep_angle.signum()
    }
}
