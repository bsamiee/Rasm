use core::iter;
use std::borrow::Cow;

use kurbo::{Affine, BezPath, Line, PathSeg, Point, QuadSpline, Shape as _};
use nonempty_collections::NEVec;
use rasm_drawing::{Anchor, Baseline, Placement};
use typed_floats::tf64::PositiveFinite;

use crate::text::{Frame, Label, Typesetter};
use crate::{Content, DraftingError, Graphics, Head, Terminator, bounds, drawn, indexed, joined, polyline, stroked, tipped, transformed};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Curve {
    Straight,
    Spline,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Style {
    pub terminator: Terminator,
    pub landing: PositiveFinite,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Leg {
    pub tip: Point,
    pub vertices: Vec<Point> = Vec::new(),
    pub head: Option<Head> = None,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Leader {
    pub legs: NEVec<Leg>,
    pub elbow: Point,
    pub content: Content,
    pub curve: Curve = Curve::Straight,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn draw(typesetter: &mut Typesetter, style: &crate::Style, placement: Placement, leader: &Leader) -> Result<Graphics, NEVec<DraftingError>> {
    let Leader { legs, elbow, content, curve } = leader;
    let elbow = *placement * *elbow;
    let tips = legs.iter().map(|leg| *placement * leg.tip).collect::<Vec<_>>();
    let (side, anchor) = match tips.iter().map(|tip| elbow.x - tip.x).sum::<f64>() {
        lean if lean < 0.0 => (-1.0_f64, Anchor::End),
        _ => (1.0_f64, Anchor::Start),
    };
    let along = |distance: f64| Point::new(side.mul_add(distance, elbow.x), elbow.y);
    let end = along(style.leader.landing.get());
    let (underlined, body) = match content {
        Content::Label(label) if label.frame == Some(Frame::Underline) => (true, Cow::Owned(Content::Label(Label { frame: None, ..label.clone() }))),
        Content::Label(_) | Content::Symbol(_) | Content::Control(_) => (false, Cow::Borrowed(content)),
    };
    let (at, baseline) = underlined.then(|| (Point::new(end.x, end.y - style.gap.get()), Baseline::Bottom)).unwrap_or((end, Baseline::Middle));
    let drawn = drawn(typesetter, style, placement, &body, at, anchor, baseline)?;
    let extent = bounds(&drawn, Affine::IDENTITY);
    let [near, far] = match (drawn.masks.iter().all(|mask| mask.contours.is_empty()), anchor) {
        (true, Anchor::Start | Anchor::Middle | Anchor::End) => [end.x; 2],
        (false, Anchor::Start | Anchor::Middle) => [extent.x0, extent.x1],
        (false, Anchor::End) => [extent.x1, extent.x0],
    };
    let reach = end.x - near;
    let landing = Line::new(elbow, underlined.then(|| Point::new(far + reach, end.y)).unwrap_or(end));
    let paths = iter::zip(legs.iter(), tips)
        .map(|(Leg { vertices, .. }, tip)| {
            let points = vertices.iter().map(|vertex| *placement * *vertex);
            match curve {
                Curve::Straight => polyline(iter::once(tip).chain(points).chain(iter::once(elbow))),
                Curve::Spline => {
                    let approach = along(-0.5 * points.clone().next_back().unwrap_or(tip).distance(elbow));
                    BezPath::from_path_segments(QuadSpline::new(iter::once(tip).chain(points).chain([approach, elbow]).collect()).to_quads().map(PathSeg::Quad))
                }
            }
        })
        .collect::<Vec<_>>();
    let terminator = &style.leader.terminator;
    let heads = indexed(iter::zip(legs.iter(), &paths).map(|(leg, path)| tipped(terminator, leg.head.unwrap_or(terminator.head), path.segments(), style.tolerance).map_err(NEVec::from)))
        .map(|elements| Graphics { elements, .. });
    let outline = landing.path_elements(style.tolerance.get()).chain(paths.iter().flat_map(BezPath::iter)).collect::<BezPath>();
    joined([stroked(outline, &style.pen, None)], [heads, transformed(drawn, Affine::translate((reach, 0.0)))])
}
