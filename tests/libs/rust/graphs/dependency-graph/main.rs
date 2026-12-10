use rasm_dependency_graph::DependencyError;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Dependency(#[from] DependencyError),
    #[error("missing expected {0}")]
    Missing(&'static str),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod critical;
mod cycles;
mod editing;
mod invalidation;
mod order;
