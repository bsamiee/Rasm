use core::iter;
use core::range::Range;

use itertools::Itertools as _;
use kurbo::{BezPath, ParamCurve as _, ParamCurveArclen as _, ParamCurveDeriv as _, PathEl, PathSeg, Point, Vec2};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator as _};
use rasm_drawing::PositiveLength;
use uom::si::f64::Length;
use uom::si::ratio::ratio;

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct MeasuredPath {
    pub(super) mut(self) spans: NEVec<(PathSeg, f64, f64)>,
    accuracy: f64,
}

impl MeasuredPath {
    pub(super) fn new(segments: impl IntoIterator<Item = PathSeg>, accuracy: f64) -> Option<Self> { Some(Self { spans: measured(segments, accuracy).try_into_nonempty_iter()?.collect(), accuracy }) }

    pub(super) fn stations(&self, indices: impl Iterator<Item = u32>, step: f64) -> impl Iterator<Item = (PathSeg, f64)> {
        let (first, tail) = self.spans.split_first();
        let mut remaining = tail.iter();
        let length = self.spans.last().2;
        indices.scan(first, move |span, index| {
            let at = (f64::from(index) * step).min(length);
            *span = remaining.peeking_take_while(|&&(_, from, _)| from < at).last().unwrap_or(*span);
            Some((span.0, parameter(**span, at, self.accuracy)))
        })
    }

    pub(super) fn subsegments(&self, Range { start, end }: Range<f64>) -> impl Iterator<Item = PathSeg> {
        let spans = self.spans.as_ref();
        let first = spans.partition_point(|&(_, _, to)| to <= start);
        spans[first..]
            .iter()
            .take_while(move |&&(_, from, _)| from < end)
            .map(move |&span @ (segment, ..)| segment.subsegment(parameter(span, start, self.accuracy)..parameter(span, end, self.accuracy)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn measured(segments: impl IntoIterator<Item = PathSeg>, accuracy: f64) -> impl Iterator<Item = (PathSeg, f64, f64)> {
    segments.into_iter().map(move |segment| (segment, segment.arclen(accuracy))).filter(|&(_, length)| length != 0.0).scan(0.0, |total, (segment, length)| {
        let from = *total;
        *total += length;
        Some((segment, from, *total))
    })
}

pub(super) fn parameter((segment, from, to): (PathSeg, f64, f64), at: f64, accuracy: f64) -> f64 {
    match at {
        at if at <= from => 0.0,
        at if at >= to => 1.0,
        _ => segment.inv_arclen(at - from, accuracy),
    }
}

pub(crate) fn tangent(segment: PathSeg, parameter: f64) -> Option<Vec2> {
    let vector = match segment {
        PathSeg::Line(line) => line.p1 - line.p0,
        PathSeg::Quad(_) | PathSeg::Cubic(_) => {
            let first = segment.to_cubic().deriv();
            let second = first.deriv();
            let side = match parameter {
                1.0.. => -1.0,
                _ => 1.0,
            };
            [first.eval(parameter).to_vec2(), second.eval(parameter).to_vec2() * side, (second.p1 - second.p0)].into_iter().find(|&direction| direction != Vec2::ZERO)?
        }
    };
    let unit = vector.normalize();
    unit.is_finite().then_some(unit)
}

pub(crate) fn polyline(points: impl IntoIterator<Item = Point>) -> BezPath {
    let mut points = points.into_iter();
    iter::chain(points.next().map(PathEl::MoveTo), points.map(PathEl::LineTo)).collect()
}

pub(crate) fn edges(sizes: impl IntoIterator<Item = f64>) -> impl Iterator<Item = f64> {
    iter::once(0.0).chain(sizes.into_iter().scan(0.0, |total: &mut f64, size| {
        *total += size;
        Some(*total)
    }))
}

pub(crate) fn units(length: Length, unit: PositiveLength) -> f64 { (length / *unit).get::<ratio>() }
