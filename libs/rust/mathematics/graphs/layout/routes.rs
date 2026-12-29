use core::cmp::{self, Ordering};
use core::iter;

use itertools::Itertools as _;
use kurbo::{BezPath, DEFAULT_ACCURACY, Ellipse, Line, ParamCurve as _, PathEl, Point, QuadBez, Rect, Shape as _, Size, Vec2};
use manatee::Anchor;
use nonempty_collections::{IntoNonEmptyIterator as _, NonEmptyIterator as _};
use petgraph::stable_graph::{EdgeIndex, NodeIndex};

use super::{CurveStyle, Extent, Interpolation, Shape};

// --- [TYPES] ---------------------------------------------------------------------------

impl Shape {
    fn border(self, frame: Rect, toward: Point) -> Point {
        let center = frame.center();
        let Vec2 { x: dx, y: dy } = toward - center;
        let relative = |distance: f64, span: f64| match distance {
            0.0 => 0.0,
            _ => (distance / span).abs(),
        };
        let (x, y) = (relative(dx, frame.width()), relative(dy, frame.height()));
        let radius = match self {
            Self::Rectangle => x.max(y),
            Self::Ellipse => x.hypot(y),
            Self::Diamond => x + y,
        };
        match radius {
            radius if radius.is_finite() && radius > 0.0 => center + Vec2::new(dx / radius, dy / radius) * 0.5,
            _ => center,
        }
    }

    pub(super) fn outline(self, frame: Rect) -> BezPath {
        let center = frame.center();
        match self {
            Self::Rectangle => frame.to_path(DEFAULT_ACCURACY),
            Self::Ellipse => Ellipse::from_rect(frame).to_path(DEFAULT_ACCURACY),
            Self::Diamond => BezPath::from_vec(vec![
                PathEl::MoveTo(Point::new(center.x, frame.y0)),
                PathEl::LineTo(Point::new(frame.x1, center.y)),
                PathEl::LineTo(Point::new(center.x, frame.y1)),
                PathEl::LineTo(Point::new(frame.x0, center.y)),
                PathEl::ClosePath,
            ]),
        }
    }
}

impl Interpolation {
    pub(super) fn path(self, points: &[Point]) -> BezPath {
        match (self, points) {
            (Self::Basis, &[first, second, _, ..]) => iter::once(PathEl::MoveTo(first))
                .chain(iter::once(PathEl::LineTo(first.lerp(second, 1.0 / 6.0))))
                .chain(
                    points
                        .iter()
                        .copied()
                        .chain(points.last().copied())
                        .array_windows()
                        .map(|[before, control, after]| PathEl::CurveTo(before.lerp(control, 1.0 / 3.0), before.lerp(control, 2.0 / 3.0), before.midpoint(after).lerp(control, 2.0 / 3.0))),
                )
                .chain(points.last().copied().map(PathEl::LineTo))
                .collect(),
            (Self::Cardinal(tension), &[first, _, _, ..]) => {
                let scale = (1.0 - tension.get()) / 6.0;
                let tangents = iter::once(Vec2::ZERO).chain(points.array_windows().map(|&[before, _, after]| (after - before) * scale)).chain(iter::once(Vec2::ZERO));
                iter::once(PathEl::MoveTo(first))
                    .chain(iter::zip(points.iter().copied(), tangents).array_windows().map(|[(start, outgoing), (finish, incoming)]| PathEl::CurveTo(start + outgoing, finish - incoming, finish)))
                    .collect()
            }
            (Self::Linear | Self::Basis | Self::Cardinal(_), [first, rest @ ..]) => iter::once(PathEl::MoveTo(*first)).chain(rest.iter().copied().map(PathEl::LineTo)).collect(),
            (Self::Linear | Self::Basis | Self::Cardinal(_), []) => BezPath::new(),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn offsets<S>(step: f64, edges: Vec<(EdgeIndex, NodeIndex, NodeIndex, S)>) -> impl Iterator<Item = (EdgeIndex, NodeIndex, NodeIndex, S, f64)> {
    let series = move |base: f64| iter::successors(Some(base), move |offset| Some(offset + step));
    edges.into_iter().into_group_map_by(|&(_, source, target, _)| cmp::minmax(source, target)).into_iter().flat_map(move |([low, high], group)| {
        let (base, skipped) = match group.len() % 2 {
            0 => (step / 2.0, 0),
            _ => (0.0, 1),
        };
        let fanned = series(base).flat_map(|offset| [offset, -offset]).skip(skipped);
        iter::zip(group, iter::zip(fanned, series(step))).map(move |((index, source, target, style), (offset, extra))| {
            let shift = match (low == high, source == low) {
                (true, _) => extra,
                (false, true) => offset,
                (false, false) => -offset,
            };
            (index, source, target, style, shift)
        })
    })
}

pub(super) fn route(
    source: (Rect, Shape, Option<Anchor>),
    target: (Rect, Shape, Option<Anchor>),
    (curve_style, offset): (CurveStyle, f64),
    nesting: Option<Ordering>,
    interpolation: Interpolation,
    label: Option<Extent>,
) -> (BezPath, Option<Rect>) {
    let normal = |side: Anchor| match side {
        Anchor::Left => Vec2::new(-1.0, 0.0),
        Anchor::Right => Vec2::new(1.0, 0.0),
        Anchor::Top => Vec2::new(0.0, -1.0),
        Anchor::Bottom => Vec2::new(0.0, 1.0),
    };
    let half = |size: Size, axis: Vec2| Vec2::new(axis.x.abs(), axis.y.abs()).dot(size.to_vec2()) / 2.0;
    let port = |frame: Rect, side: Anchor| frame.center() + normal(side) * half(frame.size(), normal(side));
    let aim = |(frame, _, anchor): (Rect, Shape, Option<Anchor>)| anchor.map_or_else(|| frame.center(), |side| port(frame, side));
    let end = |(frame, shape, anchor): (Rect, Shape, Option<Anchor>), toward: Point| anchor.map_or_else(|| shape.border(frame, toward), |side| port(frame, side));

    let centered = |center: Point| label.map(|extent| Rect::from_center_size(center, extent.into_inner()));
    let straight = |(start, finish): (Point, Point)| (interpolation.path(&[start, finish]), centered(start.midpoint(finish)));
    let contained = |(outer, outer_shape, outer_anchor): (Rect, Shape, Option<Anchor>), (inner, inner_shape, inner_anchor): (Rect, Shape, Option<Anchor>), spread: f64| {
        let depth = |side: Anchor, from: Point| normal(side).dot(port(outer, side) - from);
        let side = match (outer_anchor, inner_anchor) {
            (Some(side), _) | (None, Some(side)) => side,
            (None, None) => [Anchor::Top, Anchor::Right, Anchor::Bottom, Anchor::Left]
                .into_nonempty_iter()
                .min_by(|&first, &second| depth(first, port(inner, first)).total_cmp(&depth(second, port(inner, second)))),
        };
        let finish = port(inner, inner_anchor.unwrap_or(side));
        let shift = normal(side).turn_90() * spread;
        let start = outer_anchor.map_or_else(|| finish + normal(side) * depth(side, finish), |anchor| port(outer, anchor));
        (outer_shape.border(outer, start + shift), inner_shape.border(inner, finish + shift))
    };

    let ((first, _, tail), (_, _, head)) = (source, target);
    let (from, to) = (aim(source), aim(target));
    let delta = to - from;
    let diagonal = delta.x != 0.0 && delta.y != 0.0;
    match (curve_style, nesting) {
        (CurveStyle::Straight | CurveStyle::Segments, Some(Ordering::Equal)) => {
            let outward = normal(tail.or(head).unwrap_or(Anchor::Right));
            let (depth, width) = (half(first.size(), outward), half(first.size(), outward.turn_90()));
            let [rise, crest, apex, trough, fall] = [(2.0 / 3.0, -1.0), (5.0 / 6.0, -1.0), (1.0, 0.0), (5.0 / 6.0, 1.0), (2.0 / 3.0, 1.0)]
                .map(|(along, across): (f64, f64)| first.center() + outward * (width + offset).mul_add(along, depth) + outward.turn_90() * (offset.mul_add(0.5, width) * across));
            (
                interpolation.path(&[end(source, rise), rise, crest, apex, trough, fall, end(target, fall)]),
                label.map(Extent::into_inner).map(|size| Rect::from_center_size(apex + outward * half(size, outward), size)),
            )
        }
        (CurveStyle::Straight, None) if offset != 0.0 && delta.hypot2() > 0.0 => {
            let control = from.midpoint(to) + delta.normalize().turn_90() * (2.0 * offset);
            let quadratic = QuadBez::new(end(source, control), control, end(target, control));
            (quadratic.to_path(DEFAULT_ACCURACY), centered(quadratic.eval(0.5)))
        }
        (CurveStyle::Segments, None) if delta.hypot2() > 0.0 && (offset != 0.0 || diagonal) => {
            let corner = match (diagonal, tail) {
                (false, _) => from.midpoint(to),
                (true, Some(Anchor::Top | Anchor::Bottom)) => Point::new(from.x, to.y),
                (true, Some(Anchor::Left | Anchor::Right) | None) => Point::new(to.x, from.y),
            };
            let bend = corner + delta.normalize().turn_90() * offset;
            (interpolation.path(&[end(source, bend), bend, end(target, bend)]), centered(bend))
        }
        (CurveStyle::Straight | CurveStyle::Segments, Some(Ordering::Greater)) => straight(contained(source, target, offset)),
        (CurveStyle::Straight | CurveStyle::Segments, Some(Ordering::Less)) => {
            let (finish, start) = contained(target, source, -offset);
            straight((start, finish))
        }
        (CurveStyle::Straight | CurveStyle::Segments, None) => straight((end(source, to), end(target, from))),
    }
}

pub(super) fn crossing(outline: &BezPath, span: Line) -> Option<Point> {
    outline.segments().flat_map(|side| side.intersect_line(span)).map(|hit| hit.line_t).min_by(f64::total_cmp).map(|line_t| span.eval(line_t))
}
