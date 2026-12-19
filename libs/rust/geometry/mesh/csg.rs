use manifold_rust::cancel::CancelToken;
use manifold_rust::csg_tree::CsgNode;
use manifold_rust::linalg;
use manifold_rust::manifold::Manifold;
use manifold_rust::progress::ProgressReporter;
use manifold_rust::robust::{self, soup};
use manifold_rust::types::{Error, OpType, WindingRule};
use nalgebra::Affine3;

use crate::{MeshError, Operation, Solid};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Minkowski {
    Sum,
    Difference,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, derive_more::Debug)]
pub struct Csg(#[debug(skip)] CsgNode);

impl Csg {
    #[must_use]
    pub fn leaf(solid: Solid) -> Self { Self(CsgNode::leaf(solid.0.into_impl())) }

    #[must_use]
    pub fn op(op: OpType, children: impl IntoIterator<Item = Self>) -> Self { Self(CsgNode::op_n(op, children.into_iter().map(|child| child.0).collect())) }

    #[must_use]
    pub fn transform(self, placement: &Affine3<f64>) -> Self {
        let placement = crate::solid::columns(placement.matrix());
        Self(match self.0 {
            CsgNode::Leaf(leaf) => CsgNode::Leaf(leaf.apply_transform(placement)),
            CsgNode::Op { op, children, transform } => CsgNode::Op { op, children, transform: placement * linalg::mat3x4_to_mat4(transform) },
        })
    }

    pub fn evaluate(&self, token: Option<&CancelToken>, progress: Option<&ProgressReporter>) -> Result<Option<Solid>, MeshError> {
        Solid::checked(Operation::Boolean, Manifold::from_impl(self.0.evaluate_with_token_and_progress(token, progress)), token)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn minkowski(solid: &Solid, tool: &Solid, minkowski: Minkowski, token: Option<&CancelToken>, progress: Option<&ProgressReporter>) -> Result<Option<Solid>, MeshError> {
    let (solid, tool) = (&solid.0, &tool.0);
    Solid::checked(
        Operation::Minkowski,
        match minkowski {
            Minkowski::Sum => {
                let sum = solid.minkowski_sum_with_progress(tool, token, progress);
                match (sum.status(), sum.as_impl()) {
                    (Error::NoError, surface) if !surface.is_soup && surface.is_finite() && soup::has_self_intersections_with_token(surface, token) =>
                        Manifold::from_impl(robust::rebuild_with_rule(surface, WindingRule::Positive, token, progress)),
                    _ => sum,
                }
            }
            Minkowski::Difference => solid.try_convex_erosion(tool, token, progress).unwrap_or_else(|| solid.minkowski_difference_with_progress(tool, token, progress)),
        },
        token,
    )
}
