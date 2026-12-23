use jiff::civil::{Time, date};
use jiff::tz::{Offset, TimeZone};
use jiff::{SignedDuration, Timestamp};
use rasm_site::solar::{Refraction, Sun};
use rasm_site::{Elevation, Place, Position};
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::meter;

use crate::errors::Failure;

// --- [MODULES] -------------------------------------------------------------------------

mod dome;
mod envelope;
mod events;
mod exposure;
mod position;

// --- [FIXTURES] ------------------------------------------------------------------------

const NREL_OFFSET: Offset = Offset::constant(-7);

fn nrel_sun(refraction: Option<Refraction>, delta_t: Option<SignedDuration>) -> Result<Sun, Failure> {
    let place = Place {
        position: Position::try_new(Angle::new::<degree>(39.742_476), Angle::new::<degree>(-105.1786))?,
        elevation: Elevation::try_new(Length::new::<meter>(1830.14))?,
        zone: TimeZone::fixed(NREL_OFFSET),
    };
    Ok(Sun::new(place, refraction, delta_t)?)
}

fn nrel_time(time: Time) -> Result<Timestamp, jiff::Error> { NREL_OFFSET.to_timestamp(date(2003, 10, 17).to_datetime(time)) }
