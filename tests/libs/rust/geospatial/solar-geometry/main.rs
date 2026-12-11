use nonempty_collections::NEVec;
use rasm_proximity::ProximityError;
use rasm_site::{ElevationError, SiteError};
use rasm_solar_geometry::SolarError;
use typed_floats::InvalidNumber;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    CollectionEnvelopeFloor,
    RightsEnvelopeHeight,
    SingleDaylightWindow,
    Transmittance,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Solar(#[from] SolarError),
    #[error(transparent)]
    Site(#[from] SiteError),
    #[error(transparent)]
    Elevation(#[from] ElevationError),
    #[error(transparent)]
    Positioning(#[from] solar_positioning::Error),
    #[error(transparent)]
    Time(#[from] jiff::Error),
    #[error("multiple proximity errors: {0:?}")]
    Proximity(NEVec<ProximityError>),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

impl From<NEVec<ProximityError>> for Failure {
    fn from(value: NEVec<ProximityError>) -> Self { Self::Proximity(value) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod dome;
mod envelope;
mod events;
mod exposure;
mod position;
