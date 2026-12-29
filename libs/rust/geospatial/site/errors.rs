use core::fmt;

use geo::validation::InvalidMultiPolygon;
use geo_types::Point;
#[cfg(feature = "solar")]
use itertools::Itertools as _;
use nalgebra::Point3;
use nonempty_collections::NEVec;
use proj::{ProjCreateError, ProjError};
use uom::si::angle::degree;
use uom::si::f64::Angle;

use crate::Position;
use crate::crs::{Crs, Operation};
use crate::frame::Scale;
#[cfg(feature = "solar")]
use crate::solar;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, PartialEq, derive_more::Display)]
pub enum GeometryDefect {
    #[display("longitude {} or latitude {} lies outside ±180° or ±90°", _0.x(), _0.y())]
    Geographic(Point<f64>),
    #[display("{_0}")]
    Geometry(InvalidMultiPolygon),
    #[display("holds no exterior coordinate")]
    Empty,
    #[display("polygon {_0} spans over 180° of longitude, split it at the antimeridian")]
    Antimeridian(usize),
    #[display("polygon {_0} encloses no geodesic area")]
    Degenerate(usize),
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum SiteError {
    #[error("invalid geometry{}", fmt::from_fn(|formatter| .defects.iter().try_for_each(|defect| write!(formatter, "\n{defect}"))))]
    Geometry { defects: NEVec<GeometryDefect> },

    #[error("no time zone covers longitude {} and latitude {}", position.0.x(), position.0.y())]
    Uncovered { position: Position },
    #[error("jiff's time zone database lacks {name}, update it")]
    Zone { name: String, source: jiff::Error },

    #[error("PROJ refused {operation}")]
    Create { operation: Operation, source: ProjCreateError },
    #[error("PROJ failed on {operation}")]
    Proj { operation: Operation, source: ProjError },
    #[error("{crs} is no projected coordinate reference system on linear axes, pass one")]
    Unprojected { crs: Crs },
    #[error("grid point {grid} lies outside the domain of {crs}")]
    Domain { crs: Crs, grid: Point3<f64>, source: Option<ProjError> },

    #[error("anchor {anchor} turned {}° at {scale} scale is not finite, or the scale is not positive", rotation.get::<degree>())]
    Anchor { anchor: Point3<f64>, rotation: Angle, scale: Scale },

    #[cfg(feature = "solar")]
    #[error("solar-positioning refused the {operation}")]
    Positioning { operation: solar::Operation, source: solar_positioning::Error },
    #[cfg(feature = "solar")]
    #[error("refused {}", inputs.iter().format(", "))]
    SolarInputs { inputs: NEVec<solar::Input> },
    #[cfg(feature = "solar")]
    #[error(transparent)]
    Time(#[from] jiff::Error),
    #[cfg(feature = "solar-exposure")]
    #[error(transparent)]
    Proximity(#[from] rasm_proximity::ProximityError),
}

impl From<NEVec<GeometryDefect>> for SiteError {
    fn from(value: NEVec<GeometryDefect>) -> Self { Self::Geometry { defects: value } }
}
