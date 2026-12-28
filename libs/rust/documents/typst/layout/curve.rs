use kurbo::{PathEl, QuadBez};
use typst::layout::{Abs, Point};
use typst::visualize::{Curve, CurveItem, Geometry, Shape};

// --- [CONVERSION] ----------------------------------------------------------------------

pub(crate) fn curve(elements: impl IntoIterator<Item = PathEl>) -> Curve {
    let point = |p: kurbo::Point| Point::new(Abs::pt(p.x), Abs::pt(p.y));
    Curve(elements.into_iter().scan((kurbo::Point::ZERO, kurbo::Point::ZERO), |(cursor, start), element| {
        let from = core::mem::replace(cursor, element.end_point().unwrap_or(*start));
        Some(match element {
            PathEl::MoveTo(p) => {
                *start = p;
                CurveItem::Move(point(p))
            }
            PathEl::LineTo(p) => CurveItem::Line(point(p)),
            PathEl::QuadTo(a, b) => {
                let cubic = QuadBez::new(from, a, b).raise();
                CurveItem::Cubic(point(cubic.p1), point(cubic.p2), point(b))
            }
            PathEl::CurveTo(a, b, c) => CurveItem::Cubic(point(a), point(b), point(c)),
            PathEl::ClosePath => CurveItem::Close,
        })
    }).collect())
}

pub(crate) fn elements(curve: &Curve, point: impl Fn(Point) -> kurbo::Point) -> impl Iterator<Item = PathEl> {
    curve.0.iter().map(move |item| match *item {
        CurveItem::Move(to) => PathEl::MoveTo(point(to)),
        CurveItem::Line(to) => PathEl::LineTo(point(to)),
        CurveItem::Cubic(a, b, to) => PathEl::CurveTo(point(a), point(b), point(to)),
        CurveItem::Close => PathEl::ClosePath,
    })
}

// --- [PICKING] -------------------------------------------------------------------------

pub(crate) fn contains(shape: &Shape, point: Point) -> bool {
    let path = match &shape.geometry {
        Geometry::Curve(path) => path,
        Geometry::Rect(size) => &Curve::rect(*size),
        Geometry::Line(end) => &Curve(vec![CurveItem::Move(Point::zero()), CurveItem::Line(*end)]),
    };
    shape.fill.is_some() && !matches!(shape.geometry, Geometry::Line(_)) && path.contains(shape.fill_rule, point)
        || shape.stroke.as_ref().is_some_and(|stroke| stroke.thickness > Abs::zero() && path.stroke_contains(stroke, point))
}
