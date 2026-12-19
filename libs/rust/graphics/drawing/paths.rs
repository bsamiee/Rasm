use kurbo::{BezPath, PathEl, PathSeg, Point, Vec2, flatten};
use linesweeper::Error;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::ConstZero as _;
use uom::si::angle::radian;
use uom::si::f64::Angle;

// --- [MODELS] --------------------------------------------------------------------------

#[nutype::nutype(validate(predicate = |angle: &Angle| (Angle::ZERO..=Angle::HALF_TURN).contains(angle)), derive(Debug, Clone, Copy, PartialEq, PartialOrd))]
pub struct Deflection(Angle);

#[nutype::nutype(validate(with = finite, error = Error), derive(Debug, Clone, PartialEq, Deref))]
pub struct Path(BezPath);

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn finite(path: &BezPath) -> Result<(), Error> {
    match path {
        path if path.is_finite() => Ok(()),
        path if path.is_nan() => Err(Error::NaN),
        _ => Err(Error::Infinity),
    }
}

pub(crate) fn tangents(segment: &PathSeg) -> Option<(Vec2, Vec2)> {
    let mut edges = match *segment {
        PathSeg::Line(line) => [line.p1 - line.p0, Vec2::ZERO, Vec2::ZERO],
        PathSeg::Quad(quad) => [quad.p1 - quad.p0, quad.p2 - quad.p1, Vec2::ZERO],
        PathSeg::Cubic(cubic) => [cubic.p1 - cubic.p0, cubic.p2 - cubic.p1, cubic.p3 - cubic.p2],
    }
    .into_iter()
    .filter(|&edge| edge != Vec2::ZERO);
    let first = edges.next()?;
    let normalized = |edge: Vec2| {
        let magnitude = edge.x.abs().max(edge.y.abs());
        Vec2::new(edge.x / magnitude, edge.y / magnitude)
    };
    Some((normalized(first), normalized(edges.next_back().unwrap_or(first))))
}

pub(crate) fn deflection(incoming: Vec2, outgoing: Vec2) -> Angle { Angle::new::<radian>(incoming.cross(outgoing).atan2(incoming.dot(outgoing)).abs()) }

pub(crate) fn polyline(elements: &[PathEl], tolerance: StrictlyPositiveFinite) -> Vec<[f64; 2]> {
    let origin = elements.first().and_then(PathEl::end_point).map(|Point { x, y }| [x, y]);
    let mut points = Vec::new();
    flatten(elements.iter().copied(), tolerance.get(), |element| {
        let end = element.end_point().map(|Point { x, y }| [x, y]).or_else(|| origin.filter(|first| points.last() != Some(first)));
        points.extend(end);
    });
    points
}
