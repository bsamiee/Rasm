use core::{cmp, iter};

use geo::BooleanOps as _;
use geo_types::{Coord, LineString, MultiLineString};
use itertools::Itertools as _;
use kurbo::{Affine, BezPath, ParamCurve as _, ParamCurveArclen as _, PathEl, Point, Shape as _, Vec2, dash, segments};
use linesweeper::Error;
use nonempty_collections::NEVec;
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::angle::radian;
use uom::si::f64::Angle;
use validated::Validated;

use crate::regions::Region;
use crate::strokes::Dashes;
use crate::{LineworkError, Placement, Target};

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn expand<'pattern>(region: &Region, pattern: &'pattern Pattern, placement: Placement, tolerance: StrictlyPositiveFinite) -> Result<BezPath, NEVec<LineworkError>> {
    fn solid(line: &LineString<f64>) -> impl Iterator<Item = PathEl> + '_ {
        let closed = line.0.len() > 2 && line.is_closed();
        let (head, tail) = line.0[..line.0.len() - usize::from(closed)].split_at_checked(1).unwrap_or_default();
        iter::chain(head.iter().map(Coord::x_y).map(Point::from).map(PathEl::MoveTo), tail.iter().map(Coord::x_y).map(Point::from).map(PathEl::LineTo)).chain(closed.then_some(PathEl::ClosePath))
    }
    let accuracy = tolerance.get();
    let (polygons, extent) = (crate::regions::polygons(region, tolerance), region.bounding_box());
    let framed = |(family, descriptor): (usize, &'pattern Family)| {
        let frame = *placement * Affine::rotate(descriptor.angle.get::<radian>()).then_translate(descriptor.origin.to_vec2());
        let [x, y, ..] = frame.as_coeffs();
        let spacing = (frame.determinant() * descriptor.delta.y).abs() / Vec2::new(x, y).hypot();
        (spacing >= accuracy).ok_or(LineworkError::Spacing { family, spacing })?;
        let inverse = frame.inverse();
        let local = inverse.transform_rect_bbox(extent);
        let rows @ [first, last] = cmp::minmax_by((local.y0 / descriptor.delta.y).round(), (local.y1 / descriptor.delta.y).round(), f64::total_cmp);
        let values = [frame.as_coeffs(), inverse.as_coeffs(), [local.x0, local.y0, local.x1, local.y1, first, last]];
        values.as_flattened().iter().all(|value| !value.is_nan()).ok_or(LineworkError::Sweep(Error::NaN))?;
        values.as_flattened().iter().all(|value| value.is_finite()).ok_or(LineworkError::Sweep(Error::Infinity))?;
        Ok((frame, inverse, local, rows, descriptor))
    };
    let lines = |(frame, inverse, local, [first, last], family): (Affine, Affine, kurbo::Rect, [f64; 2], &Family)| {
        let spacing = family.delta.y;
        let rows = iter::successors(Some(first), |row| Some(row.next_up().ceil()))
            .take_while(|&row| row <= last)
            .map(|row| LineString::new(vec![crate::regions::coord(frame * Point::new(local.x0, row * spacing)), crate::regions::coord(frame * Point::new(local.x1, row * spacing))]))
            .collect::<MultiLineString<f64>>();
        let clipped = polygons.clip(&rows, false);
        let spans = |line: LineString<f64>| line.into_iter().map(|world| inverse * Point::from(world.x_y())).minmax_by(|left, right| left.x.total_cmp(&right.x)).into_option();
        match &family.dashes {
            None => clipped.iter().flat_map(solid).collect(),
            Some(dashes) => {
                let dotted = dashes.contains(&0.0_f64);
                let traced = clipped
                    .into_iter()
                    .filter_map(spans)
                    .flat_map(|(left, right)| {
                        let row = (left.y.midpoint(right.y) / spacing).round();
                        let height = row * spacing;
                        let (start, end) = (Point::new(left.x, height), Point::new(right.x, height));
                        iter::zip(
                            segments(dash([PathEl::MoveTo(start), PathEl::LineTo(end)].into_iter(), row.mul_add(-family.delta.x, left.x), dashes.as_ref().as_slice())),
                            iter::repeat([frame * start, frame * end]),
                        )
                    })
                    .filter_map(|(segment, [start, end])| {
                        let piece = frame * segment;
                        let length = piece.arclen(accuracy);
                        (length >= accuracy || (length == 0.0_f64 && dotted) || (piece.start().distance(start) >= accuracy && piece.start().distance(end) >= accuracy)).then_some(piece)
                    });
                BezPath::from_path_segments(traced).into_elements()
            }
        }
    };
    pattern.families.iter().enumerate().map(framed).collect::<Validated<Vec<_>, _>>().ok().map(|families| BezPath::from_vec(families.into_par_iter().flat_map_iter(lines).collect()))
}
