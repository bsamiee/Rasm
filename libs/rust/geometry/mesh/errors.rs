use manifold_rust::types::Error;
use parry3d_f64::shape::TriMeshBuilderError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "kebab-case")]
pub enum Defect {
    SelfIntersecting,
    Inverted,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Operation {
    Import,
    Extrude,
    Revolve,

    Transform,
    Warp,
    Boolean,
    Hull,
    Minkowski,
    Trim,

    Refine,
    Simplify,

    Export,
    Reduce,
}

#[derive(Debug, thiserror::Error)]
pub enum MeshError {
    #[error("cannot complete {operation}: {status}")]
    Kernel { operation: Operation, status: Error },
    #[error("{operation} produced a surface that is {defect}")]
    Invalid { operation: Operation, defect: Defect },
    #[error("{operation} built no triangle mesh")]
    Mesh { operation: Operation, source: TriMeshBuilderError },
}
