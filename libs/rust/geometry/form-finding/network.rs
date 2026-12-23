use core::iter;
use core::num::NonZero;
use std::sync::Arc;

use nalgebra::{DVector, Point3, Vector3};
use nonempty_collections::NEVec;
use petgraph::unionfind::UnionFind;
use validated::Validated;

use crate::densities::Laplacian;
use crate::{FormError, Input};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Node {
    Support(Point3<f64>),
    Free { position: Point3<f64>, load: Vector3<f64> },
}

impl Node {
    const fn position(&self) -> Point3<f64> {
        match *self {
            Self::Support(position) | Self::Free { position, .. } => position,
        }
    }

    pub(super) const fn load(&self) -> Option<Vector3<f64>> {
        match *self {
            Self::Support(_) => None,
            Self::Free { load, .. } => Some(load),
        }
    }
}

#[derive(Debug, Clone)]
pub struct Network {
    pub mut(self) nodes: Vec<Node>,
    pub mut(self) edges: Vec<[usize; 2]>,
    pub(super) free: Vec<usize>,
    ranks: Vec<Option<NonZero<usize>>>,
    pub(super) laplacian: Arc<Laplacian>,
}

impl Network {
    pub fn new(nodes: Vec<Node>, edges: Vec<[usize; 2]>) -> Result<Self, NEVec<FormError>> {
        iter::chain(
            nodes.iter().enumerate().filter_map(|(index, node)| {
                let finite = node.position().iter().chain(node.load().iter().flatten()).all(|coordinate| coordinate.is_finite());
                (!finite).then_some(FormError::Entry { input: Input::Nodes, index })
            }),
            edges.iter().enumerate().filter_map(|(index, &[first, second])| (first == second || first.max(second) >= nodes.len()).then_some(FormError::Entry { input: Input::Edges, index })),
        )
        .map(Err)
        .collect::<Validated<(), _>>()
        .ok()?;

        let mut free = Vec::new();
        let ground = nodes.len();
        let mut components = UnionFind::new(ground + 1);
        edges.iter().for_each(|&[first, second]| {
            components.union(first, second);
        });
        let ranks = nodes
            .iter()
            .enumerate()
            .map(|(index, node)| match node {
                Node::Support(_) => {
                    components.union(index, ground);
                    None
                }
                Node::Free { .. } => {
                    free.push(index);
                    NonZero::new(free.len())
                }
            })
            .collect::<Vec<_>>();

        let grounded = components.find_mut(ground);
        free.iter().copied().filter(|&node| components.find_mut(node) != grounded).map(|node| Err(FormError::Floating { node })).collect::<Validated<(), _>>().ok()?;
        let laplacian = Arc::new(Laplacian::new(&ranks, free.len(), &edges)?);
        Ok(Self { nodes, edges, free, ranks, laplacian })
    }

    pub(super) fn positions(&self) -> Vec<Point3<f64>> { self.nodes.iter().map(Node::position).collect() }

    pub(super) fn rank(&self, node: usize) -> Option<usize> { self.ranks.get(node).copied().flatten().map(|rank| rank.get() - 1) }

    pub(super) fn edge_input(&self, input: Input, found: usize, invalid: impl Iterator<Item = usize>) -> Result<(), NEVec<FormError>> {
        let expected = self.edges.len();
        iter::chain((found != expected).then_some(FormError::Shape { input, expected, found }), invalid.map(|index| FormError::Entry { input, index })).map(Err).collect::<Validated<(), _>>().ok()
    }

    pub(super) fn balance(&self, form: &mut Form, mut response: impl FnMut(usize, [usize; 2], Vector3<f64>, f64) -> (f64, Vector3<f64>)) {
        iter::zip(&mut form.reactions, &self.nodes).for_each(|(reaction, node)| {
            *reaction = node.load().map_or_else(Vector3::zeros, core::ops::Neg::neg);
        });
        self.edges.iter().enumerate().for_each(|(edge, &ends @ [first, second])| {
            let span = span(&form.positions, ends);
            let length = norm(span);
            let (force, pull) = response(edge, ends, span, length);
            form.lengths[edge] = length;
            form.forces[edge] = force;
            form.reactions[first] += pull;
            form.reactions[second] -= pull;
        });
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Form {
    pub positions: Vec<Point3<f64>>,
    pub forces: DVector<f64>,
    pub lengths: DVector<f64>,
    pub reactions: Vec<Vector3<f64>>,
}

impl Form {
    pub(super) fn new(positions: Vec<Point3<f64>>, edges: usize) -> Self {
        let reactions = vec![Vector3::zeros(); positions.len()];
        Self { positions, forces: DVector::zeros(edges), lengths: DVector::zeros(edges), reactions }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn norm(vector: Vector3<f64>) -> f64 {
    match vector.norm_squared() {
        square if square >= f64::MIN_POSITIVE && square.is_finite() => square.sqrt(),
        _ => vector.x.hypot(vector.y).hypot(vector.z),
    }
}

pub(super) fn span(positions: &[Point3<f64>], [first, second]: [usize; 2]) -> Vector3<f64> { positions[first] - positions[second] }
