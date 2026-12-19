use core::f64::consts::FRAC_1_SQRT_2;

use itertools::Itertools as _;
use kurbo::{BezPath, Circle, Line, ParamCurve as _, ParamCurveArclen as _, PathSeg, Point, Shape as _, Triangle, Vec2};
use linesweeper::FillRule;
use rasm_drawing::Element;
use rasm_drawing::strokes::Pen;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use uom::si::angle::radian;
use uom::si::f64::Angle;

use crate::error::{DraftingError, Geometry};
use crate::graphics::{filled, oriented, stroked};
use crate::paths::{measured, polyline};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Arrowhead {
    Filled,
    Closed,
    Open,
}

// --- [MODELS] --------------------------------------------------------------------------

#[nutype::nutype(validate(predicate = |&angle: &Angle| angle.is_normal() && angle.is_sign_positive() && angle < Angle::HALF_TURN), derive(Debug, Clone, Copy, PartialEq))]
pub struct IncludedAngle(Angle);

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Head {
    Arrow { angle: IncludedAngle, arrowhead: Arrowhead },
    Oblique,
    Dot,
    Origin,
    Datum,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Terminator {
    pub size: PositiveFinite,
    pub head: Head,
    pub pen: Pen,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn terminated(terminator: &Terminator, head: Head, tip: Point, toward: Vec2, tolerance: StrictlyPositiveFinite) -> Result<Element, DraftingError> {
    (toward.is_finite() && toward != Vec2::ZERO).ok_or(DraftingError::Geometry(Geometry::Coincident))?;
    let basis = oriented(tip, toward);
    let Terminator { size, pen, .. } = terminator;
    let length = size.get();
    let accuracy = tolerance.get();
    let solid = |shape: BezPath| filled(basis * shape, FillRule::NonZero, pen.color.clone(), pen.opacity, tolerance);
    let outlined = |shape: BezPath| stroked(basis * shape, pen, None);
    let disc = || Circle::new(Point::ORIGIN, length * 0.5).to_path(accuracy);
    match head {
        Head::Arrow { angle, arrowhead } => {
            let spread = length * (angle.into_inner().get::<radian>() * 0.5).tan();
            let [left, right] = [Point::new(-length, spread), Point::new(-length, -spread)];
            match arrowhead {
                Arrowhead::Filled => solid(Triangle::new(Point::ORIGIN, left, right).to_path(accuracy)),
                Arrowhead::Closed => outlined(Triangle::new(Point::ORIGIN, left, right).to_path(accuracy)),
                Arrowhead::Open => outlined(polyline([left, Point::ORIGIN, right])),
            }
        }
        Head::Oblique => {
            let reach = length * 0.5 * FRAC_1_SQRT_2;
            outlined(Line::new((-reach, reach), (reach, -reach)).to_path(accuracy))
        }
        Head::Dot => solid(disc()),
        Head::Origin => outlined(disc()),
        Head::Datum => {
            let half = length / 3.0_f64.sqrt();
            solid(Triangle::new((0.0, half), (0.0, -half), (-length, 0.0)).to_path(accuracy))
        }
    }
}

pub(crate) fn tipped(terminator: &Terminator, head: Head, segments: impl IntoIterator<Item = PathSeg>, tolerance: StrictlyPositiveFinite) -> Result<Element, DraftingError> {
    let accuracy = tolerance.get();
    let reach = terminator.size.get().max(accuracy);
    let mut measured = measured(segments, accuracy);
    let (first, from, to) = measured.next().ok_or(DraftingError::Geometry(Geometry::Coincident))?;
    let tip = first.eval(first.inv_arclen(0.0, accuracy));
    let (segment, start, end) = match to {
        to if to >= reach => (first, from, to),
        _ => measured.filter(|&(_, start, end)| end > start).find_or_last(|&(_, _, end)| end >= reach).unwrap_or((first, from, to)),
    };
    let base = segment.eval(segment.inv_arclen((reach - start).min(end - start), accuracy));
    terminated(terminator, head, tip, tip - base, tolerance)
}
