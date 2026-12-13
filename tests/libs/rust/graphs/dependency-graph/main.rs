#![feature(gen_blocks, iterator_try_collect)]

use rasm_dependency_graph::DependencyError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    CyclePath,
    CycleRefusal,
    DiamondEdge,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Dependency(#[from] DependencyError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod critical;
mod cycles;
mod editing;
mod invalidation;
mod order;
