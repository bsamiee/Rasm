use core::{cmp, iter};

use geo::{BooleanOps as _, BoundingRect as _, MapCoords as _};
use geo_types::{LineString, MultiLineString};
use kurbo::{Affine, BezPath, ParamCurve as _, ParamCurveArclen as _, PathEl, Point, Shape as _, Vec2, dash, segments};
use linesweeper::Error;
use nonempty_collections::NEVec;
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::angle::radian;
use validated::Validated;

use crate::{Family, LineworkError, Pattern, Placement, Region};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn expand<'pattern>(region: &Region, pattern: &'pattern Pattern, placement: Placement, tolerance: StrictlyPositiveFinite) -> Result<BezPath, NEVec<LineworkError>> {
    let accuracy = tolerance.get();
    let (polygons, extent) = (crate::polygons(region, tolerance), region.bounding_box());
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
            .map(|row| LineString::new(vec![crate::coord(frame * Point::new(local.x0, row * spacing)), crate::coord(frame * Point::new(local.x1, row * spacing))]))
            .collect::<MultiLineString<f64>>();
        let clipped = polygons.clip(&rows, false);
        match &family.dashes {
            None => clipped
                .into_iter()
                .flat_map(|line| {
                    let closed = line.0.len() > 2 && line.is_closed();
                    let LineString(coords) = line;
                    let kept = coords.len() - usize::from(closed);
                    coords
                        .into_iter()
                        .take(kept)
                        .map(|coord| Point::from(coord.x_y()))
                        .enumerate()
                        .map(|(index, point)| match index {
                            0 => PathEl::MoveTo(point),
                            _ => PathEl::LineTo(point),
                        })
                        .chain(closed.then_some(PathEl::ClosePath))
                })
                .collect(),
            Some(dashes) => {
                let dotted = dashes.contains(&0.0_f64);
                BezPath::from_path_segments(
                    clipped
                        .into_iter()
                        .filter_map(|line| line.map_coords(|world| crate::coord(inverse * Point::from(world.x_y()))).bounding_rect())
                        .flat_map(|span| {
                            let row = (span.center().y / spacing).round();
                            let ends @ [start, end] = [Point::new(span.min().x, row * spacing), Point::new(span.max().x, row * spacing)];
                            segments(dash([PathEl::MoveTo(start), PathEl::LineTo(end)].into_iter(), row.mul_add(-family.delta.x, span.min().x), dashes.as_ref().as_slice()))
                                .map(move |piece| (frame * piece, ends.map(|point| frame * point)))
                        })
                        .filter_map(|(piece, ends)| {
                            let length = piece.arclen(accuracy);
                            (length >= accuracy || (length == 0.0_f64 && dotted) || ends.iter().all(|&end| piece.start().distance(end) >= accuracy)).then_some(piece)
                        }),
                )
                .into_elements()
            }
        }
    };
    pattern.families.iter().enumerate().map(framed).collect::<Validated<Vec<_>, _>>().ok().map(|families| BezPath::from_vec(families.into_par_iter().flat_map_iter(lines).collect()))
}
