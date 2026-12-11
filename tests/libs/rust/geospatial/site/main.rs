#![feature(deref_patterns)]

use rasm_site::{ElevationError, SiteError};

// --- [TYPES] -----------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    GeometryRefusal,
    GeodesicCourse,
    SingleProjectedRectangle,
}

// --- [ERRORS] ----------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Site(#[from] SiteError),
    #[error(transparent)]
    Elevation(#[from] ElevationError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

// --- [COMPOSITION] -----------------------------------------------------------------------

mod boundary;
mod crs;
mod frame;
