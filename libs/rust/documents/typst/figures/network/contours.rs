use kurbo::{Affine, PathEl, Point, Rect, RoundedRect, Shape as _};
use merman_layout_shoal::{Direction, GroupGeometry, GroupSpec, NodeSpec, RoutePoint, ShapeContourHint, Side};
use typst::layout::Size;
use typst::visualize::{Curve, Geometry};

use super::axis;
use crate::layout::curve::curve;

// --- [CONTOURS] ------------------------------------------------------------------------

pub(super) fn fit(hint: ShapeContourHint, body: merman_layout_shoal::Size, minimum: merman_layout_shoal::Size) -> merman_layout_shoal::Size {
    let width = minimum.width.max(body.width);
    let height = minimum.height.max(body.height);
    let bounds = merman_layout_shoal::Size { width, height };
    let x = body.width / width.max(f64::MIN_POSITIVE);
    let y = body.height / height.max(f64::MIN_POSITIVE);
    let scale = |factor: f64| {
        let factor = factor.max(1.0);
        merman_layout_shoal::Size { width: width * factor, height: height * factor }
    };
    let horizontal = |measured: merman_layout_shoal::Size| {
        let offset = body.height / 2.0;
        let inset = [Side::Left, Side::Right].into_iter().flat_map(|side| [-offset, offset].map(|offset| hint.inset_at(measured, side, offset))).fold(0.0, f64::max);
        merman_layout_shoal::Size { width: width.max(inset.mul_add(2.0, body.width)), height }
    };
    match hint {
        ShapeContourHint::Rectangle => bounds,
        ShapeContourHint::Diamond | ShapeContourHint::OffsetDiamond { .. } => scale(x + y),
        ShapeContourHint::Ellipse => scale(x.hypot(y)),
        ShapeContourHint::Stadium if height > width => {
            let inset = hint.inset_at(bounds, Side::Top, body.width / 2.0);
            merman_layout_shoal::Size { height: height.max(inset.mul_add(2.0, body.height)), width }
        }
        ShapeContourHint::Stadium => horizontal(bounds),
        ShapeContourHint::Slanted { top_left, top_right, bottom_left, bottom_right } => {
            let width = width.max(f64::from(top_left) + f64::from(top_right)).max(f64::from(bottom_left) + f64::from(bottom_right));
            let content = horizontal(merman_layout_shoal::Size { width, height });
            merman_layout_shoal::Size { width: width.max(content.width), height }
        }
        ShapeContourHint::Rounded { rx, .. } | ShapeContourHint::Hexagon { shoulder: rx } => horizontal(merman_layout_shoal::Size { width: width.max(2.0 * rx), height }),
    }
}

pub(super) fn oriented(spec: &NodeSpec, groups: &[GroupSpec], solved: &[GroupGeometry], direction: Direction) -> (ShapeContourHint, bool) {
    let scope = match spec.parent {
        Some(id) if groups[id.0.strict_cast::<usize>()].flow_relative_children_follow_parent => solved[id.0.strict_cast::<usize>()].parent,
        parent => parent,
    };
    let flow = scope.map_or(direction, |id| solved[id.0.strict_cast::<usize>()].effective_direction);
    let transpose = spec.flow_relative_axis.is_some_and(|original| original != axis(flow));
    let hint = match spec.contour {
        ShapeContourHint::Rounded { rx, ry } if transpose => ShapeContourHint::Rounded { rx: ry, ry: rx },
        ShapeContourHint::OffsetDiamond { x, y } if transpose => ShapeContourHint::OffsetDiamond { x: y, y: x },
        hint => hint,
    };
    (hint, transpose)
}

// --- [PORTS] ---------------------------------------------------------------------------

pub(super) fn contact(rect: merman_layout_shoal::Rect, hint: ShapeContourHint, side: Side, offset: f64) -> RoutePoint {
    let center = rect.center();
    let inset = hint.inset_at(merman_layout_shoal::Size { width: rect.width, height: rect.height }, side, offset);
    let (x, y) = match side {
        Side::Left => (rect.x + inset, center.y + offset),
        Side::Right => (rect.x + rect.width - inset, center.y + offset),
        Side::Top => (center.x + offset, rect.y + inset),
        Side::Bottom => (center.x + offset, rect.y + rect.height - inset),
    };
    RoutePoint::new(x, y, side.axis())
}

// --- [PAINT] ---------------------------------------------------------------------------

pub(super) fn contour(hint: ShapeContourHint, size: Size) -> Geometry {
    let (width, height) = (size.x.to_pt(), size.y.to_pt());
    let rounded = |rx: f64, ry: f64| {
        let (rx, ry) = (rx.min(width / 2.0), ry.min(height / 2.0));
        match (rx > 0.0, ry > 0.0) {
            (true, true) => {
                let rect = Rect::new(0.0, 0.0, width / rx, height / ry);
                let path = Affine::scale_non_uniform(rx, ry) * RoundedRect::from_rect(rect, 1.0).to_path(0.001);
                Geometry::Curve(curve(path))
            }
            _ => Geometry::Rect(size),
        }
    };
    match hint {
        ShapeContourHint::Rectangle => Geometry::Rect(size),
        ShapeContourHint::Ellipse => Geometry::Curve(Curve::ellipse(size)),
        ShapeContourHint::Rounded { rx, ry } => rounded(rx, ry),
        ShapeContourHint::Stadium => rounded(width.min(height) / 2.0, width.min(height) / 2.0),
        ShapeContourHint::Diamond | ShapeContourHint::OffsetDiamond { .. } => polygon((width / 2.0, 0.0), [(width, height / 2.0), (width / 2.0, height), (0.0, height / 2.0)]),
        ShapeContourHint::Hexagon { shoulder } => {
            let inset = shoulder.clamp(0.0, width / 2.0);
            polygon((inset, 0.0), [(width - inset, 0.0), (width, height / 2.0), (width - inset, height), (inset, height), (0.0, height / 2.0)])
        }
        ShapeContourHint::Slanted { top_left, top_right, bottom_left, bottom_right } =>
            polygon((f64::from(top_left), 0.0), [(width - f64::from(top_right), 0.0), (width - f64::from(bottom_right), height), (f64::from(bottom_left), height)]),
    }
}

fn polygon(first: (f64, f64), rest: impl IntoIterator<Item = (f64, f64)>) -> Geometry {
    Geometry::Curve(curve(core::iter::once(PathEl::MoveTo(Point::from(first))).chain(rest.into_iter().map(|point| PathEl::LineTo(Point::from(point)))).chain([PathEl::ClosePath])))
}
