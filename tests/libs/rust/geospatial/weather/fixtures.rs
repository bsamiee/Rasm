use core::range::Range;

use jiff::tz::TimeZone;
use jiff::{SignedDuration, Timestamp, civil};
use rasm_site::{Elevation, Place, Position};
use rasm_weather::{Hour, Hours};
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length, ThermodynamicTemperature};
use uom::si::length::meter;
use uom::si::thermodynamic_temperature::degree_celsius;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

pub(super) fn station<E>(latitude: f64, readings: impl Iterator<Item = Result<Hour, E>>) -> Result<Hours, Failure>
where Failure: From<E> {
    let records = readings.collect::<Result<_, _>>()?;
    Ok(Hours::try_new(place(latitude, 0.0, 0.0)?, records)?)
}

pub(super) fn place(latitude: f64, longitude: f64, elevation: f64) -> Result<Place, Failure> {
    Ok(Place { position: Position::try_new(Angle::new::<degree>(latitude), Angle::new::<degree>(longitude))?, elevation: Elevation::try_new(Length::new::<meter>(elevation))?, zone: TimeZone::UTC })
}

pub(super) fn reading(date: civil::Date, start_hour: i8, duration_hours: i64, temperature: Option<f64>) -> Result<Hour, jiff::Error> {
    let start = TimeZone::UTC.to_timestamp(date.at(start_hour, 0, 0, 0))?;
    Ok(Hour { dry_bulb: temperature.map(ThermodynamicTemperature::new::<degree_celsius>), ..observation(start, SignedDuration::from_hours(duration_hours))? })
}

pub(super) fn observation(start: Timestamp, duration: SignedDuration) -> Result<Hour, jiff::Error> { Ok(Hour { interval: Range { start, end: start.checked_add(duration)? }, .. }) }
