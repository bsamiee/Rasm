use core::iter;
use std::sync::Arc;

use manifold_rust::cancel::CancelToken;
use manifold_rust::csg_tree::CsgNode;
use manifold_rust::linalg::{self, Mat3x4};
use manifold_rust::manifold::Manifold;
use manifold_rust::progress::ProgressReporter;
use manifold_rust::types::{OpType, WindingRule};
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
pub struct Csg(#[debug(skip)] Arc<CsgNode>);

impl Csg {
    #[must_use]
    pub fn leaf(solid: Solid) -> Self { Self(Arc::new(CsgNode::leaf(solid.0.into_impl()))) }

    #[must_use]
    pub fn op(op: OpType, operands: impl IntoIterator<Item = Self>) -> Self {
        let children = operands.into_iter().map(|operand| match Arc::unwrap_or_clone(operand.0) {
            CsgNode::Op { op: operation, mut children, transform } if transform != Mat3x4::identity() => {
                place_leaves(&mut children, transform);
                CsgNode::op_n(operation, children)
            }
            root => root,
        });
        Self(Arc::new(CsgNode::op_n(op, children.collect())))
    }

    #[must_use]
    pub fn transform(mut self, placement: &Affine3<f64>) -> Self {
        let placement = crate::solid::columns(placement.matrix());
        match Arc::make_mut(&mut self.0) {
            CsgNode::Leaf(leaf) => *leaf = leaf.apply_transform(placement),
            CsgNode::Op { transform, .. } => *transform = placement * linalg::mat3x4_to_mat4(*transform),
        }
        self
    }

    pub fn evaluate(&self, token: Option<&CancelToken>, progress: Option<&ProgressReporter>) -> Result<Option<Solid>, MeshError> {
        Solid::checked(Operation::Boolean, Manifold::from_impl(self.0.evaluate_with_token_and_progress(token, progress)), token)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn place_leaves(branches: &mut [CsgNode], placement: Mat3x4) {
    let mut next = branches.iter_mut().collect::<Vec<_>>();
    iter::from_fn(|| {
        next.pop().map(|node| match node {
            CsgNode::Leaf(leaf) => Some(leaf),
            CsgNode::Op { children, .. } => {
                next.extend(children);
                None
            }
        })
    })
    .flatten()
    .for_each(|leaf| *leaf = leaf.apply_transform(placement));
}

pub fn minkowski(solid: &Solid, tool: &Solid, minkowski: Minkowski, token: Option<&CancelToken>, progress: Option<&ProgressReporter>) -> Result<Option<Solid>, MeshError> {
    let (solid, tool) = (&solid.0, &tool.0);
    match minkowski {
        Minkowski::Sum => Solid::repairing(Operation::Minkowski, solid.minkowski_sum_with_progress(tool, token, progress), WindingRule::Positive, token, progress),
        Minkowski::Difference =>
            Solid::checked(Operation::Minkowski, solid.try_convex_erosion(tool, token, progress).unwrap_or_else(|| solid.minkowski_difference_with_progress(tool, token, progress)), token),
    }
}
