use geo::{BoundingRect, GeodesicArea as _, LinesIter as _, Validation as _};
use geo_types::{Line, MultiPolygon, Point, Rect};
use geographiclib_rs::{Geodesic, InverseGeodesic as _};
use itertools::{Either, Itertools as _};
use nonempty_collections::NEVec;
use serde::{Deserialize, Serialize};
use serde_core::Serializer;
use uom::si::angle::degree;
use uom::si::area::square_meter;
use uom::si::f64::{Angle, Area, Length};
use uom::si::length::meter;
use validated::Validated;

use crate::errors::GeometryDefect;
use crate::location::half_turn;
use crate::{Position, SiteError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Survey {
    pub mut(self) courses: Vec<(Line<f64>, Angle, Length)>,
    pub mut(self) perimeter: Length,
    pub mut(self) area: Area,
}

#[derive(Debug, Clone, PartialEq, derive_more::Deref, derive_more::Into, Deserialize)]
#[serde(try_from = "MultiPolygon<f64>")]
pub struct Boundary {
    #[deref]
    geometry: MultiPolygon<f64>,
    #[into(skip)]
    extent: [f64; 4],
    #[into(skip)]
    area: Area,
    #[into(skip)]
    seams: [Vec<[f64; 2]>; 2],
}

impl Boundary {
    #[must_use]
    pub fn survey(&self) -> Survey {
        let courses = self.courses().collect_vec();
        let perimeter = courses.iter().map(|&(_, _, length)| length).sum();
        Survey { courses, perimeter, area: self.area }
    }

    pub fn courses(&self) -> impl Iterator<Item = (Line<f64>, Angle, Length)> {
        let geodesic = Geodesic::wgs84();
        self.lines_iter()
            .flat_map(move |line| match line {
                seam if meridian(&seam) => Either::Left(unshared(seam, &self.seams[usize::from(seam.start.x.is_sign_positive())])),
                _ => Either::Right(core::iter::once(line)),
            })
            .map(move |line| {
                let (distance, bearing, ..): (f64, f64, f64, f64) = geodesic.inverse(line.start.y, line.start.x, line.end.y, line.end.x);
                (line, Angle::new::<degree>(bearing.rem_euclid(Angle::FULL_TURN.get::<degree>())), Length::new::<meter>(distance))
            })
    }
}

impl TryFrom<MultiPolygon<f64>> for Boundary {
    type Error = SiteError;

    fn try_from(value: MultiPolygon<f64>) -> Result<Self, SiteError> {
        let area = value
            .iter()
            .enumerate()
            .map(|(index, polygon)| {
                let seam = Validated::from((!polygon.lines_iter().any(|line| (line.end.x - line.start.x).abs() > half_turn())).ok_or(GeometryDefect::Antimeridian(index)));
                let measure = polygon.geodesic_area_signed().abs();
                let nonzero = Validated::from((measure != 0.0).then_some(measure).ok_or(GeometryDefect::Degenerate(index)));
                seam.map2(nonzero, |(), polygon_area| polygon_area)
            })
            .sum::<Validated<f64, _>>();
        let mut defects = value.lines_iter().map(|line| Point(line.start)).filter(|&point| Position::from_point(point).is_none()).map(GeometryDefect::Geographic).collect_vec();
        value
            .visit_validation::<!>(Box::new(|defect| {
                defects.push(GeometryDefect::Geometry(defect));
                Ok(())
            }))
            .unwrap_or_else(|never| match never {});
        let valid = NEVec::try_from_vec(defects).map_or(Validated::Good(()), Validated::Fail);
        Validated::from(value.bounding_rect().ok_or(GeometryDefect::Empty))
            .map3(valid, area, |bounds, (), area| {
                let sides: (Vec<_>, Vec<_>) = value.lines_iter().filter(meridian).partition_map(|line| {
                    let span = [line.start.y.min(line.end.y), line.start.y.max(line.end.y)];
                    match line.start.x {
                        ..0.0 => Either::Right(span),
                        _ => Either::Left(span),
                    }
                });
                let seams = <[_; 2]>::from(sides).map(|side| union(side).collect_vec());
                let extent = wrapped_extent(&value, bounds);
                Self { geometry: value, extent, area: Area::new::<square_meter>(area), seams }
            })
            .ok()
            .map_err(SiteError::from)
    }
}

impl Serialize for Boundary {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where S: Serializer {
        self.geometry.serialize(serializer)
    }
}

impl From<&Boundary> for proj::Area {
    fn from(value: &Boundary) -> Self {
        let [west, south, east, north] = value.extent;
        Self::new(west, south, east, north)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn wrapped_extent(geometry: &MultiPolygon<f64>, bounds: Rect<f64>) -> [f64; 4] {
    let (min, max) = (bounds.min(), bounds.max());
    let (west, east) = match max.x - min.x {
        width if width <= half_turn() => (min.x, max.x),
        width => {
            let seam_gap = Angle::FULL_TURN.get::<degree>() - width;
            let span = geometry.iter().filter_map(BoundingRect::bounding_rect).map(|rect| [rect.min().x, rect.max().x]);
            union(span)
                .tuple_windows()
                .map(|([_, east], [west, _])| (west, east))
                .filter(|&(west, east)| west - east > seam_gap)
                .max_by(|&(left, after), &(right, before)| (left - after).total_cmp(&(right - before)))
                .unwrap_or((min.x, max.x))
        }
    };
    [west, min.y, east, max.y]
}

fn meridian(line: &Line<f64>) -> bool { line.start.x.total_cmp(&line.end.x).is_eq() && line.start.x.abs().total_cmp(&half_turn()).is_eq() }

fn unshared(line: Line<f64>, opposite: &[[f64; 2]]) -> impl Iterator<Item = Line<f64>> {
    let (low, high) = (line.start.y.min(line.end.y), line.start.y.max(line.end.y));
    let first = opposite.partition_point(|span| span[1] <= low);
    let after = opposite.partition_point(|span| span[0] < high);
    let intersecting = &opposite[first..after.max(first)];
    let (sign, overlaps) = match line.start.y {
        start if start < line.end.y => (1.0, Either::Left(intersecting.iter().copied())),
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

fn union(spans: impl IntoIterator<Item = [f64; 2]>) -> impl Iterator<Item = [f64; 2]> {
    spans.into_iter().sorted_by(|left, right| left[0].total_cmp(&right[0])).coalesce(|[start, end], [next, last]| match next {
        next if next <= end => Ok([start, end.max(last)]),
        _ => Err(([start, end], [next, last])),
    })
}
