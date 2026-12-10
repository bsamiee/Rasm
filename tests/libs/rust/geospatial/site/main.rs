use rasm_site::{ElevationError, SiteError};

// --- [ERRORS] ----------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Site(#[from] SiteError),
    #[error(transparent)]
    Elevation(#[from] ElevationError),
    #[error("missing expected {0}")]
    Missing(&'static str),
}

// --- [COMPOSITION] -----------------------------------------------------------------------

mod boundary;
mod crs;
mod frame;
