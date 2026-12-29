use core::iter;
use std::borrow::Cow;

use itertools::{Either, Itertools as _};
use kurbo::{BezPath, Cap, Join, PathEl, PathSeg, Point, Shape as _, Stroke, StrokeOpts, Vec2, segments, stroke};
use nonempty_collections::{NEVec, NonEmptyIterator as _};
use strict_num::NormalizedF64;
use typed_floats::InvalidNumber;
use typed_floats::tf64::{NonNaNFinite, PositiveFinite, StrictlyPositiveFinite};
use validated::Validated;

use crate::{Color, Deflection, LineworkError, Target};

// --- [VALUES] --------------------------------------------------------------------------

const STROKE: &Stroke = &Stroke::new(1.0);

// --- [TYPES] ---------------------------------------------------------------------------

#[nutype::nutype(const_fn, validate(finite, greater_or_equal = 1.0), derive(Debug, Clone, Copy, PartialEq, PartialOrd))]
pub struct MiterLimit(f64);

impl MiterLimit {
    pub const DEFAULT: Self = Self::try_new(STROKE.miter_limit).ok().unwrap();
}

#[derive(Debug, Clone, PartialEq)]
pub struct Pen {
    pub width: PositiveFinite,
    pub color: Color,
    pub opacity: NormalizedF64 = NormalizedF64::ONE,

    pub cap: Cap = STROKE.start_cap,
    pub join: Join = STROKE.join,
    pub miter_limit: MiterLimit = MiterLimit::DEFAULT,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Dash {
    #[display("dash array")]
    Array,
    #[display("dash offset")]
    Offset,
}

#[nutype::nutype(
    sanitize(with = |pattern: NEVec<f64>| match pattern {
        pattern if pattern.len().get().is_multiple_of(2) => pattern,
        pattern => pattern.nonempty_iter().chain(pattern.iter()).copied().collect(),
    }),
    validate(predicate = |pattern: &NEVec<f64>| {
        let period = pattern.iter().sum::<f64>();
        pattern.iter().all(|&dash| dash >= 0.0_f64) && period.is_finite() && period > 0.0_f64
    }),
    derive(Debug, Clone, PartialEq, Deref)
)]
pub struct Dashes(NEVec<f64>);

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Alignment {
    Start { dash_offset: NonNaNFinite },
    Center,
    Corners { angle: Deflection },
}

#[derive(Debug, Clone, PartialEq)]
pub struct Linetype {
    pub dashes: Dashes,
    pub alignment: Alignment,
    pub target: Target,
}

impl Linetype {
    pub(crate) fn scaled(self, scale: f64) -> Validated<Self, LineworkError> {
        let mut pattern = self.dashes.into_inner();
        pattern.iter_mut().for_each(|dash| *dash *= scale);
        let dashes = Dashes::try_new(pattern).map_err(|DashesError::PredicateViolated| LineworkError::Scaled(Dash::Array));
        let alignment = match self.alignment {
            Alignment::Start { dash_offset } => NonNaNFinite::new(dash_offset.get() * scale).map(|dash_offset| Alignment::Start { dash_offset }),
            alignment @ (Alignment::Center | Alignment::Corners { .. }) => Ok(alignment),
        }
        .map_err(|(InvalidNumber::NaN | InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::Infinite)| LineworkError::Scaled(Dash::Offset));
        Validated::from(dashes).map2(alignment.into(), |dashes, alignment| Self { dashes, alignment, target: Target::Model })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DASHING]

#[must_use]
pub fn dash(path: &BezPath, linetype: &Linetype, tolerance: StrictlyPositiveFinite) -> BezPath { joined(phases(path, linetype, tolerance), tolerance).collect() }

pub fn phases<'path>(path: &'path BezPath, linetype: &Linetype, tolerance: StrictlyPositiveFinite) -> impl Iterator<Item = (Cow<'path, [PathEl]>, f64, kurbo::Dashes)> + use<'path> {
    let pattern = kurbo::Dashes::from_slice(linetype.dashes.as_ref().as_slice());
    let first = *linetype.dashes.first();
    let period = linetype.dashes.iter().sum::<f64>();
    let length = move |elements: &[PathEl]| elements.perimeter(tolerance.get() / elements.len().saturating_sub(1).max(1) as f64);
    let subpaths = path.subpaths().filter(|elements| segments(elements.iter().copied()).next().is_some());

    let aligned = |pieces, dashes: kurbo::Dashes, cursor: Option<f64>| {
        Iterator::map(pieces, move |elements: &'path [PathEl]| (Cow::Borrowed(elements), cursor.unwrap_or_else(|| first.midpoint(-length(elements))), dashes.clone()))
    };
    let fitted = move |piece: Cow<'path, [PathEl]>, dashes: &kurbo::Dashes| {
        let length = length(&piece);
        let cycles = length / period;
        let scale = match cycles {
            cycles if cycles.is_finite() => cycles / cycles.round().max(1.0_f64),
            _ => 1.0,
        };
        (length > 0.0_f64).then(|| (piece, scale * (first / 2.0_f64), dashes.iter().map(|dash| dash * scale).collect()))
    };
    match linetype.alignment {
        Alignment::Start { dash_offset } => Either::Left(aligned(subpaths, pattern, Some(dash_offset.get()))),
        Alignment::Center => Either::Left(aligned(subpaths, pattern, None)),
        Alignment::Corners { angle } => {
            let corner = move |[&(_, (_, incoming)), &(_, (outgoing, _))]: [&(PathSeg, (Vec2, Vec2)); 2]| crate::paths::deflection(incoming, outgoing) > angle.into_inner();
            let closed_seam = move |runs: &[(PathSeg, (Vec2, Vec2))]| runs.iter().circular_array_windows().position(corner).map(|seam| (seam + 1) % runs.len());
            let continuous = move |left: &(PathSeg, (Vec2, Vec2)), right: &(PathSeg, (Vec2, Vec2))| !corner([left, right]);
            let run = |pieces: &[(PathSeg, (Vec2, Vec2))]| Cow::Owned(BezPath::from_path_segments(pieces.iter().map(|&(segment, _)| segment)).into_elements());

            Either::Right(
                subpaths
                    .flat_map(move |elements| {
                        let mut runs = segments(elements.iter().copied()).filter_map(|segment| Some(segment).zip(crate::paths::tangents(&segment))).collect::<Vec<_>>();
                        let seam = match elements.last() {
                            Some(PathEl::ClosePath) => closed_seam(&runs),
                            Some(PathEl::MoveTo(_) | PathEl::LineTo(_) | PathEl::QuadTo(..) | PathEl::CurveTo(..)) | None => Some(0),
                        };
                        match seam {
                            Some(seam) => {
                                runs.rotate_left(seam);
                                Either::Left(runs.chunk_by(continuous).map(run).collect::<Vec<_>>().into_iter())
                            }
                            None => Either::Right(iter::once(Cow::Borrowed(elements))),
                        }
                    })
                    .filter_map(move |piece| fitted(piece, &pattern)),
            )
        }
    }
}

fn joined<'path>(pieces: impl Iterator<Item = (Cow<'path, [PathEl]>, f64, kurbo::Dashes)>, tolerance: StrictlyPositiveFinite) -> impl Iterator<Item = PathEl> {
    fn elements<'run>(run: &'run [&'run [PathEl]]) -> impl Iterator<Item = PathEl> + 'run { run.iter().enumerate().flat_map(|(index, part)| part.iter().skip(index.min(1))).copied() }
    let touching = move |end: Option<Point>, start: Option<Point>| end.zip(start).is_some_and(|(end, start)| end.distance(start) <= tolerance.get());
    let cyclic = move |start: Option<Point>, end, run: &[&[PathEl]]| {
        let spans = |at| elements(run).filter_map(|element| element.end_point()).any(|point| point.distance(at) > tolerance.get());
        touching(end, start) && start.is_some_and(spans)
    };

    let mut pieces = pieces.peekable();
    iter::from_fn(move || {
        let seed = pieces.next()?;
        let group = iter::successors(Some(seed), |(previous, ..)| {
            let after = previous.last().and_then(PathEl::end_point).map(PathEl::MoveTo)?;
            pieces.next_if(|(piece, ..)| piece.first() == Some(&after))
        });
        let dashed = group.map(|(piece, offset, pattern)| (piece.first().copied(), kurbo::dash(piece.iter().copied(), offset, &pattern).collect::<BezPath>())).collect::<Vec<_>>();
        let parts = dashed
            .iter()
            .flat_map(|(head, dashed)| {
                let start = dashed.subpaths().position(|part| part.first().copied() == *head).unwrap_or_default();
                dashed.subpaths().skip(start).chain(dashed.subpaths().take(start))
            })
            .collect::<Vec<_>>();
        let runs = parts.chunk_by(|previous, part| touching(previous.last().and_then(PathEl::end_point), part.first().and_then(PathEl::end_point))).collect::<Vec<_>>();

        Some(match runs.as_slice() {
            [only] => {
                let start = only.first().and_then(|part| part.first()).and_then(PathEl::end_point);
                let end = only.last().and_then(|part| part.last()).and_then(PathEl::end_point);
                let closed = cyclic(start, end, only);
                elements(only).chain(closed.then_some(PathEl::ClosePath)).collect::<Vec<_>>()
            }
            [head, middle @ .., tail] if touching(tail.last().and_then(|part| part.last()).and_then(PathEl::end_point), head.first().and_then(|part| part.first()).and_then(PathEl::end_point)) =>
                middle.iter().flat_map(|run| elements(run)).chain(elements(tail)).chain(elements(head).skip(1)).collect(),
            runs => runs.iter().flat_map(|run| elements(run)).collect(),
        })
    })
    .flatten()
}

// --- [OUTLINING]

#[must_use]
pub fn outline(path: &BezPath, pen: &Pen, linetype: Option<&Linetype>, tolerance: StrictlyPositiveFinite) -> BezPath {
    let style = || Stroke::new(pen.width.get()).with_caps(pen.cap).with_join(pen.join).with_miter_limit(pen.miter_limit.into_inner());
    let options = StrokeOpts::default();
    match linetype {
        None => stroke(path.iter(), &style(), &options, tolerance.get()),
        Some(linetype) => {
            let pairs = linetype.dashes.as_ref().as_chunks::<2>().0;
            let separate = pairs.iter().all(|&[on, off]| on == 0.0 || off > 0.0);
            let dashed = |offset| style().with_dashes(offset, pairs.iter().filter(|&&[on, off]| on > 0.0 || off > 0.0).flatten());
            match linetype.alignment {
                Alignment::Start { dash_offset } if separate => stroke(path.iter(), &dashed(dash_offset.get()), &options, tolerance.get()),
                Alignment::Center if separate => phases(path, linetype, tolerance).flat_map(|(piece, offset, _)| stroke(piece.iter().copied(), &dashed(offset), &options, tolerance.get())).collect(),
                Alignment::Start { .. } | Alignment::Center | Alignment::Corners { .. } => stroke(joined(phases(path, linetype, tolerance), tolerance), &style(), &options, tolerance.get()),
            }
        }
    }
}
