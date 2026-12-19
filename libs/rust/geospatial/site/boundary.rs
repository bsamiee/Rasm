use core::cmp::Ordering;
use core::iter;

use geo::{BoundingRect, GeodesicArea as _, LinesIter as _, Validation as _};
use geo_types::{Line, MultiPolygon, Point, Rect};
use geographiclib_rs::{Geodesic, InverseGeodesic as _};
use itertools::{Either, Itertools as _};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use serde::{Deserialize, Serialize};
use uom::si::angle::degree;
use uom::si::area::square_meter;
use uom::si::f64::{Angle, Area, Length};
use uom::si::length::meter;
use validated::Validated;

use crate::{Defect, SiteError, half_turn, located};

#[derive(Debug, Clone, PartialEq, derive_more::Deref, Deserialize)]
#[serde(try_from = "MultiPolygon<f64>")]
pub struct Boundary {
    #[deref]
    geometry: MultiPolygon<f64>,
    extent: Rect<f64>,
    area: Area,
}

impl TryFrom<MultiPolygon<f64>> for Boundary {
    type Error = SiteError;

    fn try_from(value: MultiPolygon<f64>) -> Result<Self, SiteError> {
        let area = value.iter().enumerate().fold(Validated::Good(0.0), |total, (index, polygon)| {
            let seam = Validated::from((!polygon.lines_iter().any(|line| (line.end.x - line.start.x).abs() > half_turn())).ok_or(Defect::Antimeridian(index)));
            let measure = polygon.geodesic_area_signed().abs();
            let nonzero = Validated::from((measure != 0.0).then_some(measure).ok_or(Defect::Degenerate(index)));
            total.map2(seam.map2(nonzero, |(), polygon_area| polygon_area), |sum, polygon_area| sum + polygon_area)
        });
        let valid = value
            .lines_iter()
            .map(|line| Point(line.start))
            .filter(|&point| located(point).is_none())
            .map(Defect::Geographic)
            .chain(value.validation_errors().into_iter().map(Defect::Geometry))
            .try_into_nonempty_iter()
            .map(NonEmptyIterator::collect::<NEVec<_>>)
            .map_or(Validated::Good(()), Validated::Fail);
        Validated::from(value.bounding_rect().ok_or(Defect::Empty))
            .map2(valid, |extent, ()| extent)
            .map2(area, |extent, area| Self { geometry: value, extent, area: Area::new::<square_meter>(area) })
            .ok()
            .map_err(SiteError::from)
    }
}

impl From<Boundary> for MultiPolygon<f64> {
    fn from(Boundary { geometry, .. }: Boundary) -> Self { geometry }
}

impl Serialize for Boundary {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where S: serde_core::Serializer {
        self.geometry.serialize(serializer)
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Survey {
    pub mut(self) courses: Vec<(Line<f64>, Angle, Length)>,
    pub mut(self) perimeter: Length,
    pub mut(self) area: Area,
}

impl Boundary {
    #[must_use]
    pub fn survey(&self) -> Survey {
        fn unshared(line: Line<f64>, opposite: &[[f64; 2]]) -> impl Iterator<Item = Line<f64>> {
            let (low, high) = (line.start.y.min(line.end.y), line.start.y.max(line.end.y));
            let first = opposite.partition_point(|span| span[1] <= low);
            let after = opposite.partition_point(|span| span[0] < high);
            let intersecting = &opposite[first..after.max(first)];
            let (sign, overlaps) = match line.start.y.partial_cmp(&line.end.y) {
                Some(Ordering::Less) => (1.0, Either::Left(intersecting.iter().copied())),
                _ => (-1.0, Either::Right(intersecting.iter().rev().map(|&[start, end]| [-end, -start]))),
            };
            let last = sign * line.end.y;
            overlaps
                .chain([[last, last]])
                .scan(sign * line.start.y, move |reach, [start, end]| {
                    let gap = (*reach < start).then_some((*reach, start.min(last)));
                    *reach = reach.max(end);
                    Some(gap)
                })
                .flatten()
                .map(move |(start, end)| Line::new((line.start.x, sign * start), (line.start.x, sign * end)))
        }

        let geodesic = Geodesic::wgs84();
        let meridian = |line: &Line<f64>| line.start.x.total_cmp(&line.end.x).is_eq() && line.start.x.abs().total_cmp(&half_turn()).is_eq();
        let seams = [false, true].map(|negative| {
            self.lines_iter()
                .filter(|line| meridian(line) && line.start.x.is_sign_negative() == negative)
                .map(|line| [line.start.y.min(line.end.y), line.start.y.max(line.end.y)])
                .sorted_by(|left, right| left[0].total_cmp(&right[0]))
                .coalesce(|left, right| match left[1].partial_cmp(&right[0]) {
                    Some(Ordering::Greater | Ordering::Equal) => Ok([left[0], left[1].max(right[1])]),
                    _ => Err((left, right)),
                })
                .collect_vec()
        });
        let courses = self
            .lines_iter()
            .flat_map(|line| match meridian(&line).then_some(line) {
                None => Either::Right(iter::once(line)),
                Some(seam) => {
                    let opposite = &seams[usize::from(line.start.x.is_sign_positive())];
                    Either::Left(unshared(seam, opposite))
                }
            })
            .map(|line| {
                let (distance, bearing, ..): (f64, f64, f64, f64) = geodesic.inverse(line.start.y, line.start.x, line.end.y, line.end.x);
                (line, Angle::new::<degree>(bearing.rem_euclid(Angle::FULL_TURN.get::<degree>())), Length::new::<meter>(distance))
            })
            .collect_vec();
        let perimeter = courses.iter().map(|&(_, _, length)| length).sum();
        Survey { courses, perimeter, area: self.area }
    }
}

impl From<&Boundary> for proj::Area {
    fn from(value: &Boundary) -> Self {
        let (min, max) = (value.extent.min(), value.extent.max());
        let across_dateline = Angle::FULL_TURN.get::<degree>() - (max.x - min.x);
        let (west, east) = value
            .iter()
            .filter_map(BoundingRect::bounding_rect)
            .map(|rect| (rect.min().x, rect.max().x))
            .sorted_by(|left, right| left.0.total_cmp(&right.0))
            .coalesce(|(west, east), (next, end)| match next.partial_cmp(&east) {
                Some(Ordering::Less | Ordering::Equal) => Ok((west, east.max(end))),
                _ => Err(((west, east), (next, end))),
            })
            .tuple_windows()
            .map(|((_, east), (west, _))| (west, east))
            .filter(|&(west, east)| west - east > across_dateline)
            .max_by(|&(left_west, left_east), &(right_west, right_east)| (left_west - left_east).total_cmp(&(right_west - right_east)))
            .unwrap_or((min.x, max.x));
        Self { west, south: min.y, east, north: max.y }
    }
}
