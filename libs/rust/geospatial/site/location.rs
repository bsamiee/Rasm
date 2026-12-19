use geo_types::Point;
use jiff::tz::{self, TimeZone};
use nonempty_collections::nev;
use serde::{Deserialize, Serialize};
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};

use crate::SiteError;
use crate::errors::GeometryDefect;

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(try_from = "Degrees", into = "Degrees")]
pub struct Position(pub(super) Point<f64>);

impl Position {
    pub fn try_new(latitude: Angle, longitude: Angle) -> Result<Self, SiteError> { Self::try_from(Degrees { latitude: latitude.get::<degree>(), longitude: longitude.get::<degree>() }) }

    #[must_use]
    pub fn latitude(&self) -> Angle { Angle::new::<degree>(self.0.y()) }

    #[must_use]
    pub fn longitude(&self) -> Angle { Angle::new::<degree>(self.0.x()) }

    pub fn zone<'name>(self, lookup: impl FnOnce(f64, f64) -> &'name str) -> Result<TimeZone, SiteError> {
        let (longitude, latitude) = self.0.x_y();
        let name = lookup(longitude, latitude);
        match name {
            "" => Err(SiteError::Uncovered { position: self }),
            _ => tz::db().get(name).map_err(|source| SiteError::Zone { name: name.to_owned(), source }),
        }
    }

    pub(super) fn from_point(point: Point<f64>) -> Option<Self> { (point.x().abs() <= half_turn() && point.y().abs() <= half_turn() / 2.0).then_some(Self(point)) }
}

#[derive(Serialize, Deserialize)]
struct Degrees {
    latitude: f64,
    longitude: f64,
}

impl From<Position> for Degrees {
    fn from(Position(point): Position) -> Self { Self { latitude: point.y(), longitude: point.x() } }
}

impl TryFrom<Degrees> for Position {
    type Error = SiteError;

    fn try_from(Degrees { latitude, longitude }: Degrees) -> Result<Self, SiteError> {
        let point = Point::new(longitude, latitude);
        Self::from_point(point).ok_or_else(|| nev![GeometryDefect::Geographic(point)].into())
    }
}

#[nutype::nutype(validate(predicate = |length: &Length| length.is_finite()), derive(Debug, Clone, Copy, PartialEq, Deref, Serialize, Deserialize))]
pub struct Elevation(Length);

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Place {
    pub position: Position,
    pub elevation: Elevation,
    #[serde(with = "jiff::fmt::serde::tz::required")]
    pub zone: TimeZone,
}

impl AsRef<Self> for Place {
    fn as_ref(&self) -> &Self { self }
}

pub(super) fn half_turn() -> f64 { Angle::HALF_TURN.get::<degree>() }
