use core::num::NonZero;

use faer::sparse::CreationError;
use faer::sparse::linalg::LuError;
use nonempty_collections::NEVec;
#[cfg(feature = "inverse")]
use rasm_optimization::OptimizeError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
#[non_exhaustive]
pub enum Input {
    Nodes,
    Edges,
    Densities,
    Members,
    #[cfg(feature = "inverse")]
    Groups,
    #[cfg(feature = "inverse")]
    Goals,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum FormError {
    #[error("{input} holds {found} entries where the network holds {expected}")]
    Shape { input: Input, expected: usize, found: usize },
    #[error("{input} entry {index} lies outside its domain")]
    Entry { input: Input, index: usize },
    #[error("free node {node} reaches no support")]
    Floating { node: usize },
    #[error(transparent)]
    Assembly(#[from] CreationError),
    #[error(transparent)]
    Factorization(#[from] LuError),
    #[error("force densities leave the free-node equilibrium system singular")]
    Singular,
    #[cfg(feature = "inverse")]
    #[error(transparent)]
    Optimize(#[from] OptimizeError),
    #[error("relaxation left an out-of-balance force of {residual} after {steps} steps")]
    Unconverged { steps: NonZero<u32>, residual: f64 },
    #[error("relaxation turned non-finite at step {step}")]
    Diverged { step: u32 },
}

impl From<FormError> for NEVec<FormError> {
    fn from(value: FormError) -> Self { Self::new(value) }
}
