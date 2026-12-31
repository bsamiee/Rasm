use core::num::TryFromIntError;
use core::panic::Location;

use nonempty_collections::NEVec;
use rasm_proximity::ProximityError;
use rasm_site::{ElevationError, SiteError};
use rasm_weather::WeatherError;
use rasm_weather::sky::Spectrum;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Weather(WeatherError),
    Site(SiteError),
    Elevation(ElevationError),
    Time(jiff::Error),
    Integer(TryFromIntError),

    #[display("invalid assembly: {_0:?}")]
    Assembly(#[error(not(source))] NEVec<ProximityError>),
    #[display("expected {_0:?} sensor spectrum")]
    Spectrum(#[error(not(source))] Spectrum),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
