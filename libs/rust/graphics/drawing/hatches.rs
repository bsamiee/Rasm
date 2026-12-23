use core::ops::RangeInclusive;
use core::{cmp, iter};

use itertools::{Either, Itertools as _};
use kurbo::{Affine, BezPath, ParamCurve as _, ParamCurveArclen as _, PathEl, Point, Rect, Shape as _, Vec2, dash, segments};
use linesweeper::Error;
use nonempty_collections::NEVec;
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::angle::radian;
use uom::si::f64::Angle;
use validated::Validated;

use crate::regions::{LinearRegion, Region};
use crate::strokes::Dashes;
use crate::{LineworkError, Placement, Side, Target};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Descriptor {
    pub angle: Angle,
    pub origin: Point,
    pub delta: Vec2,
    pub dashes: Option<Dashes>,
}

#[nutype::nutype(
    validate(predicate = |descriptor: &Descriptor| descriptor.angle.is_finite() && descriptor.origin.is_finite() && descriptor.delta.is_finite() && descriptor.delta.y != 0.0_f64),
    derive(Debug, Clone, PartialEq, Deref)
)]
pub struct Family(Descriptor);

#[derive(Debug, Clone, PartialEq)]
pub struct Pattern {
    pub families: NEVec<Family>,
    pub target: Target,
}

struct Rows<'family> {
    frame: Affine,
    inverse: Affine,
    extent: Rect,
    indices: RangeInclusive<f64>,
    family: &'family Family,
}

impl<'family> Rows<'family> {
    fn new(family: &'family Family, placement: Placement, extent: Rect, tolerance: StrictlyPositiveFinite, index: usize) -> Result<Self, LineworkError> {
        let frame = *placement * Affine::rotate(family.angle.get::<radian>()).then_translate(family.origin.to_vec2());
        let [x, y, ..] = frame.as_coeffs();
        let spacing = (frame.determinant() * family.delta.y).abs() / Vec2::new(x, y).hypot();
        (spacing >= tolerance.get()).ok_or(LineworkError::Spacing { family: index, spacing })?;

        let inverse = frame.inverse();
        let local = inverse.transform_rect_bbox(extent);
        let [first, last] = cmp::minmax_by((local.y0 / family.delta.y).round(), (local.y1 / family.delta.y).round(), f64::total_cmp);
        let values = [frame.as_coeffs(), inverse.as_coeffs(), [local.x0, local.y0, local.x1, local.y1, first, last]];
        values.as_flattened().iter().all(|value| !value.is_nan()).ok_or(LineworkError::Sweep(Error::NaN))?;
        values.as_flattened().iter().all(|value| value.is_finite()).ok_or(LineworkError::Sweep(Error::Infinity))?;
        Ok(Self { frame, inverse, extent: local, indices: first..=last, family })
    }

    fn elements(self, boundary: &LinearRegion, tolerance: StrictlyPositiveFinite) -> impl Iterator<Item = PathEl> + use<'family> {
        let Self { frame, inverse, extent, indices, family } = self;
        let accuracy = tolerance.get();
        let spacing = family.delta.y;
        let rows = iter::successors(Some(*indices.start()), |row| Some(row.next_up().ceil()))
            .take_while(|row| indices.contains(row))
            .map(|row| {
                [extent.x0, extent.x1].map(|x| {
                    let Point { x, y } = frame * Point::new(x, row * spacing);
                    [x, y]
                })
            })
            .collect::<Vec<_>>();

        let clipped = boundary.clip(&rows.iter().map(<[[f64; 2]; 2]>::as_slice).collect::<Vec<_>>(), Side::Inside);

        match &family.dashes {
            None => Either::Left(clipped.into_iter().flat_map(|mut line| {
                let closed = line.len() > 2 && line.first() == line.last();
                line.truncate(line.len() - usize::from(closed));
                let mut points = line.into_iter().map(|[x, y]| Point::new(x, y));
                iter::chain(points.next().map(PathEl::MoveTo), points.map(PathEl::LineTo)).chain(closed.then_some(PathEl::ClosePath))
            })),
            Some(dashes) => {
                let dotted = dashes.contains(&0.0_f64);
                let traced = clipped
                    .into_iter()
                    .filter_map(move |line| line.into_iter().map(|[x, y]| inverse * Point::new(x, y)).minmax_by(|left, right| left.x.total_cmp(&right.x)).into_option())
                    .flat_map(move |(left, right)| {
                        let row = (left.y.midpoint(right.y) / spacing).round();
                        let height = row * spacing;
                        let (start, end) = (Point::new(left.x, height), Point::new(right.x, height));
                        iter::zip(
                            segments(dash([PathEl::MoveTo(start), PathEl::LineTo(end)].into_iter(), row.mul_add(-family.delta.x, left.x), dashes.as_ref().as_slice())),
                            iter::repeat([frame * start, frame * end]),
                        )
                    })
                    .filter_map(move |(segment, [start, end])| {
                        let piece = frame * segment;
                        let length = piece.arclen(accuracy);
                        (length >= accuracy || (length == 0.0_f64 && dotted) || (piece.start().distance(start) >= accuracy && piece.start().distance(end) >= accuracy)).then_some(piece)
                    });
                Either::Right(BezPath::from_path_segments(traced).into_iter())
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn expand(region: &Region, pattern: &Pattern, placement: Placement, tolerance: StrictlyPositiveFinite) -> Result<BezPath, NEVec<LineworkError>> {
    let extent = region.bounding_box();
    let families = pattern.families.iter().enumerate().map(|(index, family)| Rows::new(family, placement, extent, tolerance, index)).collect::<Validated<Vec<_>, _>>().ok()?;
    let boundary = region.linearized(tolerance);
    Ok(BezPath::from_vec(families.into_par_iter().flat_map_iter(|family| family.elements(&boundary, tolerance)).collect()))
}
