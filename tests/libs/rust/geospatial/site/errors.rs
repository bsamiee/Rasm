use core::panic::Location;

use nonempty_collections::NEVec;
use rasm_proximity::ProximityError;
use rasm_site::{ElevationError, SiteError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Site(SiteError),
    Elevation(ElevationError),
    Positioning(solar_positioning::Error),
    Time(jiff::Error),
    #[display("multiple proximity errors: {_0:?}")]
    Proximity(#[error(not(source))] NEVec<ProximityError>),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
