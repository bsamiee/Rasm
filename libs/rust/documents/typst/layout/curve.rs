use kurbo::{PathEl, QuadBez};
use typst::layout::{Abs, FrameItem, GroupItem, Point, Transform};
use typst::visualize::{Curve, CurveItem, FillRule, Geometry};

use super::frame::{item_ink, project_frames};

// --- [CONVERSION] ----------------------------------------------------------------------

pub(crate) fn curve(elements: impl IntoIterator<Item = PathEl>) -> Curve {
    let point = |vertex: kurbo::Point| Point::new(Abs::pt(vertex.x), Abs::pt(vertex.y));
    Curve(
        elements
            .into_iter()
            .scan((kurbo::Point::ZERO, kurbo::Point::ZERO), |(cursor, start), element| {
                let from = core::mem::replace(cursor, element.end_point().unwrap_or(*start));
                Some(match element {
                    PathEl::MoveTo(to) => {
                        *start = to;
                        CurveItem::Move(point(to))
                    }
                    PathEl::LineTo(to) => CurveItem::Line(point(to)),
                    PathEl::QuadTo(control, to) => {
                        let cubic = QuadBez::new(from, control, to).raise();
                        CurveItem::Cubic(point(cubic.p1), point(cubic.p2), point(to))
                    }
                    PathEl::CurveTo(first, second, to) => CurveItem::Cubic(point(first), point(second), point(to)),
                    PathEl::ClosePath => CurveItem::Close,
                })
            })
            .collect(),
    )
}

pub(crate) fn elements(curve: &Curve, point: impl Fn(Point) -> kurbo::Point) -> impl Iterator<Item = PathEl> {
    curve.0.iter().map(move |item| match *item {
        CurveItem::Move(to) => PathEl::MoveTo(point(to)),
        CurveItem::Line(to) => PathEl::LineTo(point(to)),
        CurveItem::Cubic(first, second, to) => PathEl::CurveTo(point(first), point(second), point(to)),
        CurveItem::Close => PathEl::ClosePath,
    })
}

// --- [PICKING] -------------------------------------------------------------------------

pub(crate) fn contains(item: &FrameItem, point: Point) -> bool {
    match item {
        FrameItem::Group(group) => inside(group, group.transform, point).is_some_and(|local| {
            project_frames(
                [(&group.frame, true)],
                |visible, child, transform| visible && inside(child, transform, local).is_some(),
                |&visible, child, transform| (visible && contains(child, local.transform(transform.invert()?))).then_some(()),
            )
            .next()
            .is_some()
        }),
        FrameItem::Shape(shape, _) => {
            let path = match &shape.geometry {
                Geometry::Curve(path) => path,
                Geometry::Rect(size) => &Curve::rect(*size),
                Geometry::Line(end) => &Curve(vec![CurveItem::Move(Point::zero()), CurveItem::Line(*end)]),
            };
            shape.fill.is_some() && !matches!(shape.geometry, Geometry::Line(_)) && path.contains(shape.fill_rule, point)
                || shape.stroke.as_ref().is_some_and(|stroke| stroke.thickness > Abs::zero() && path.stroke_contains(stroke, point))
        }
        _ => item_ink(item, Transform::identity(), None).is_some_and(|rect| (rect.min.x..=rect.max.x).contains(&point.x) && (rect.min.y..=rect.max.y).contains(&point.y)),
    }
}

fn inside(group: &GroupItem, transform: Transform, point: Point) -> Option<Point> {
    let local = point.transform(transform.invert()?);
    group.clip.as_ref().is_none_or(|path| path.contains(FillRule::default(), local)).then_some(local)
}
