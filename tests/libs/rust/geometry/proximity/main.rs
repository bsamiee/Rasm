#![feature(default_field_values, deref_patterns)]

use nonempty_collections::NEVec;
use rasm_proximity::ProximityError;
use rasm_stats::OpenUnitIntervalError;
use typed_floats::InvalidNumber;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    PlacementRefusal,
    RetainedBall,
    ProperRotation,
    Target,
    Source,
    FirstRegistration,
    Registration,
    Line,
    Points,
    OutsideProjection,
    ProjectionAtBound,
    NearestSeparationOfThirdBall,
    PlaneSlice,
    PlaneNormal,
    SphereCap,
    SphericalNormal,
    CloudPoint,
    ExcludedRayHit,
    IncludedRayHit,
    SurfaceHitAtZero,
    SweepHit,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Proximity(#[from] ProximityError),
    #[error("proximity failed with {0:?}")]
    Many(NEVec<ProximityError>),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error(transparent)]
    Unit(#[from] OpenUnitIntervalError),
    #[error(transparent)]
    Mesh(#[from] parry3d_f64::shape::TriMeshBuilderError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

impl From<NEVec<ProximityError>> for Failure {
    fn from(value: NEVec<ProximityError>) -> Self { Self::Many(value) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod assembly;
mod points;
mod queries;
mod rays;
mod registration;
