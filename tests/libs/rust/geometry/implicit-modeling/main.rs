#![feature(default_field_values)]

use rasm_implicit_modeling::ImplicitError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    Domain,
    SearchDomain,
    FiniteOffsetDomain,
    SphereMesh,
    CappedHalfSpace,
    OpenHalfSpace,
    UnitCell,
    ExteriorSphereProjection,
    QuadraticRoot,
    SphereBounds,
    ParameterIndex,
    Batch,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Implicit(#[from] ImplicitError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod evaluation;
mod lattices;
mod meshing;
