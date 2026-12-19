use core::iter;

use kurbo::{Affine, BezPath, Line, PathSeg, Point, QuadSpline, Shape as _};
use nonempty_collections::NEVec;
use rasm_drawing::Placement;
use rasm_drawing::text::{Anchor, Baseline};
use typed_floats::tf64::PositiveFinite;

use crate::error::indexed;
use crate::graphics::{joined, stroked, transformed};
use crate::paths::polyline;
use crate::terminators::{Head, Terminator, tipped};
use crate::text::{Frame, Label, Typesetter};
use crate::{Content, DraftingError, Graphics, drawn};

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
    let (side, anchor) = match legs.iter().map(|leg| elbow.x - (*placement * leg.tip).x).sum::<f64>() {
        lean if lean < 0.0 => (-1.0_f64, Anchor::End),
        _ => (1.0_f64, Anchor::Start),
    };
    let along = |distance: f64| Point::new(side.mul_add(distance, elbow.x), elbow.y);
    let end = along(style.leader.landing.get());
    let underline = match content {
        Content::Label(label) if label.frame == Some(Frame::Underline) => Some(Content::Label(Label { frame: None, ..label.clone() })),
        Content::Label(_) | Content::Symbol(_) | Content::Control(_) => None,
    };
    let (at, baseline) = underline.as_ref().map_or((end, Baseline::Middle), |_| (Point::new(end.x, end.y - style.gap.get()), Baseline::Bottom));
    let drawn = drawn(typesetter, style, placement, underline.as_ref().unwrap_or(content), at, anchor, baseline)?;
    let extent = drawn.bounds(Affine::IDENTITY);
    let [near, far] = match (drawn.masks.iter().all(|mask| mask.contours.is_empty()), anchor) {
        (true, Anchor::Start | Anchor::Middle | Anchor::End) => [end.x; 2],
        (false, Anchor::Start | Anchor::Middle) => [extent.x0, extent.x1],
        (false, Anchor::End) => [extent.x1, extent.x0],
    };
    let reach = end.x - near;
    let landing = Line::new(elbow, underline.map_or(end, |_| Point::new(far + reach, end.y)));
    let terminator = &style.leader.terminator;
    let mut outline = landing.to_path(style.tolerance.get());
    let heads = indexed(legs.iter().map(|Leg { tip, vertices, head }| {
        let tip = *placement * *tip;
        let points = vertices.iter().map(|&vertex| *placement * vertex);
        let path = match curve {
            Curve::Straight => polyline(iter::once(tip).chain(points).chain(iter::once(elbow))),
            Curve::Spline => {
                let approach = along(-0.5 * points.clone().next_back().unwrap_or(tip).distance(elbow));
                BezPath::from_path_segments(QuadSpline::new(iter::once(tip).chain(points).chain([approach, elbow]).collect()).to_quads().map(PathSeg::Quad))
            }
        };
        let head = tipped(terminator, head.unwrap_or(terminator.head), path.segments(), style.tolerance);
        outline.extend(path);
        head.map_err(NEVec::from)
    }))
    .map(|elements| Graphics { elements, .. });
    joined([stroked(outline, &style.pen, None)], [heads, transformed(drawn, Affine::translate((reach, 0.0)))])
}
