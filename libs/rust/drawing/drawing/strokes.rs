use core::iter;
use std::borrow::Cow;

use itertools::Itertools as _;
use kurbo::{BezPath, PathEl, PathSeg, Point, Shape as _, Stroke, StrokeOpts, Vec2, segments, stroke};
use smallvec::SmallVec;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{Alignment, Linetype, Pen};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn phases<'path>(path: &'path BezPath, linetype: &Linetype, tolerance: StrictlyPositiveFinite) -> Vec<(Cow<'path, [PathEl]>, f64, kurbo::Dashes)> {
    let pattern: kurbo::Dashes = SmallVec::from_iter(linetype.dashes.iter().copied());
    let first = *linetype.dashes.first();
    let period = linetype.dashes.iter().sum::<f64>();
    let length = |elements: &[PathEl]| elements.perimeter(tolerance.get() / segments(elements.iter().copied()).count() as f64);
    let fitted = |piece: Cow<'path, [PathEl]>| {
        let length = length(&piece);
        let scale = length / ((length / period).round().max(1.0_f64) * period);
        (length > 0.0_f64).then(|| (piece, scale * first / 2.0_f64, pattern.iter().map(|dash| dash * scale).collect()))
    };
    let subpaths = path.subpaths().filter(|elements| segments(elements.iter().copied()).next().is_some());
    match linetype.alignment {
        Alignment::Start { dash_offset } => subpaths.map(|elements| (Cow::Borrowed(elements), dash_offset.get(), pattern.clone())).collect(),
        Alignment::Center => subpaths.map(|elements| (Cow::Borrowed(elements), first.midpoint(-length(elements)), pattern.clone())).collect(),
        Alignment::Corners { angle } => {
            let corner = |[&(_, (_, incoming)), &(_, (outgoing, _))]: [&(PathSeg, (Vec2, Vec2)); 2]| crate::deflection(incoming, outgoing) > angle.into_inner();
            let run = |pieces: &[(PathSeg, (Vec2, Vec2))]| Cow::Owned(BezPath::from_path_segments(pieces.iter().map(|&(segment, _)| segment)).into_elements());
            subpaths
                .map(|elements| (elements, segments(elements.iter().copied()).filter_map(|segment| Some(segment).zip(crate::tangents(&segment))).collect::<Vec<_>>()))
                .flat_map(|(elements, runs)| {
                    let seams = iter::zip(1_usize.., runs.iter().circular_array_windows()).filter_map(|(seam, pair)| corner(pair).then_some(seam));
                    let rotated = if matches!(elements.last(), Some(PathEl::ClosePath)) { seams.min() } else { Some(0) }.map(|seam| [&runs[seam..], &runs[..seam]].concat());
                    iter::chain(rotated.is_none().then_some(Cow::Borrowed(elements)), rotated.as_deref().unwrap_or_default().chunk_by(|left, right| !corner([left, right])).map(run))
                        .collect::<Vec<_>>()
                })
                .filter_map(fitted)
                .collect()
        }
    }
}

#[must_use]
pub fn dash(path: &BezPath, linetype: &Linetype, tolerance: StrictlyPositiveFinite) -> BezPath { joined(&phases(path, linetype, tolerance), tolerance).collect() }

#[must_use]
pub fn outline(path: &BezPath, pen: &Pen, linetype: Option<&Linetype>, tolerance: StrictlyPositiveFinite) -> BezPath {
    let dotted = |pattern: &kurbo::Dashes| {
        let (pairs, _) = pattern.as_chunks::<2>();
        let dot = pairs.iter().filter_map(|&[on, off]| (on <= 0.0_f64 && off > 0.0_f64).then_some(off)).reduce(f64::min).map_or_default(|gap| gap.min(tolerance.get()));
        (
            dot / 2.0_f64,
            pairs
                .iter()
                .flat_map(|&pair| match pair {
                    [on, off] if on <= 0.0_f64 && off > 0.0_f64 => [dot, off - dot],
                    pair => pair,
                })
                .collect::<kurbo::Dashes>(),
        )
    };
    let centerline = linetype.map_or(Cow::Borrowed(path), |linetype| {
        let pieces = phases(path, linetype, tolerance)
            .into_iter()
            .map(|(piece, offset, pattern)| {
                let (shift, pattern) = dotted(&pattern);
                (piece, offset + shift, pattern)
            })
            .collect::<Vec<_>>();
        Cow::Owned(joined(&pieces, tolerance).collect())
    });
    stroke(centerline.iter(), &Stroke::new(pen.width.get()).with_caps(pen.cap).with_join(pen.join).with_miter_limit(pen.miter_limit.into_inner()), &StrokeOpts::default(), tolerance.get())
}

fn joined(pieces: &[(Cow<'_, [PathEl]>, f64, kurbo::Dashes)], tolerance: StrictlyPositiveFinite) -> impl Iterator<Item = PathEl> {
    let touching = move |end: Option<Point>, start: Option<Point>| end.zip(start).is_some_and(|(end, start)| end.distance(start) <= tolerance.get());
    pieces.chunk_by(|(left, ..), (right, ..)| left.last().and_then(PathEl::end_point).is_some_and(|end| right.first() == Some(&PathEl::MoveTo(end)))).flat_map(move |group| {
        let dashed = group.iter().map(|(piece, offset, pattern)| (piece.first(), kurbo::dash(piece.iter().copied(), *offset, pattern).collect::<BezPath>())).collect::<Vec<_>>();
        let parts = dashed
            .iter()
            .flat_map(|(head, dashed)| {
                let start = dashed.subpaths().position(|part| part.first() == *head).unwrap_or_default();
                dashed.subpaths().skip(start).chain(dashed.subpaths().take(start))
            })
            .collect::<Vec<_>>();
        let runs = parts
            .chunk_by(|previous, part| touching(previous.last().and_then(PathEl::end_point), part.first().and_then(PathEl::end_point)))
            .map(|run| {
                let elements = run.iter().enumerate().flat_map(|(index, part)| part.iter().skip(index.min(1))).copied();
                ([elements.clone().next(), elements.clone().last()].map(|element| element.as_ref().and_then(PathEl::end_point)), elements)
            })
            .collect::<Vec<_>>();
        match runs.as_slice() {
            [([Some(start), end], only)] if touching(*end, Some(*start)) && only.clone().filter_map(|element| element.end_point()).any(|point| point.distance(*start) > tolerance.get()) =>
                only.clone().chain([PathEl::ClosePath]).collect::<Vec<_>>(),
            [([start, _], head), middle @ .., ([_, end], tail)] if touching(*end, *start) => middle.iter().flat_map(|(_, run)| run.clone()).chain(tail.clone()).chain(head.clone().skip(1)).collect(),
            runs => runs.iter().flat_map(|(_, run)| run.clone()).collect(),
        }
    })
}
