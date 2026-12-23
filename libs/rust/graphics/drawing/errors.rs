use std::sync::Arc;

use itertools::Itertools as _;
use kurbo::Affine;
use linesweeper::Error;
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use stacksafe::StackSafe;

use crate::strokes::Dash;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum LineworkError {
    #[error(transparent)]
    Sweep(#[from] Error),
    #[error("affine [{}] is singular or not finite", .0.as_coeffs().iter().format(", "))]
    Placement(Affine),
    #[error("{0} leaves its range once scaled")]
    Scaled(Dash),
    #[error("hatch family {family} places its rows {spacing} apart on paper, under the tolerance")]
    Spacing { family: usize, spacing: f64 },

    #[error("element {index}: {}", errors.iter().format("; "))]
    Element { index: usize, errors: NEVec<StackSafe<Self>> },
    #[error("layer {name}: {}", errors.iter().format("; "))]
    Layer { name: Arc<str>, errors: NEVec<StackSafe<Self>> },
}

impl LineworkError {
    pub(crate) fn element(index: usize) -> impl FnOnce(NEVec<Self>) -> Self { move |errors| Self::Element { index, errors: errors.into_nonempty_iter().map(StackSafe::new).collect() } }
}

impl From<LineworkError> for NEVec<LineworkError> {
    fn from(value: LineworkError) -> Self { Self::new(value) }
}
