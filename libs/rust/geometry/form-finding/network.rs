use core::iter;

use nalgebra::{DVector, Point3, Vector3};
use nonempty_collections::NEVec;
use petgraph::unionfind::UnionFind;
use validated::Validated;

use crate::densities::Laplacian;
use crate::{FormError, Input};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Node {
    Support(Point3<f64>),
    Free { position: Point3<f64>, load: Vector3<f64> },
}

#[derive(Debug, Clone)]
pub struct Network {
    pub mut(self) nodes: Vec<Node>,
    pub mut(self) edges: Vec<[usize; 2]>,
    pub(super) ranks: Vec<Option<usize>>,
    pub(super) laplacian: Laplacian,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Form {
    pub positions: Vec<Point3<f64>>,
    pub forces: DVector<f64>,
    pub lengths: DVector<f64>,
    pub reactions: Vec<Vector3<f64>>,
}

impl Network {
    pub fn new(nodes: Vec<Node>, edges: Vec<[usize; 2]>) -> Result<Self, NEVec<FormError>> {
        iter::chain(
            nodes.iter().enumerate().filter_map(|(index, node)| {
                let finite = match node {
                    Node::Support(position) => position.iter().all(|coordinate| coordinate.is_finite()),
                    Node::Free { position, load } => iter::chain(position.iter(), load.iter()).all(|coordinate| coordinate.is_finite()),
                };
                (!finite).then_some(FormError::Entry { input: Input::Nodes, index })
            }),
            edges.iter().enumerate().filter_map(|(index, &[first, second])| (first == second || first.max(second) >= nodes.len()).then_some(FormError::Entry { input: Input::Edges, index })),
        )
        .map(Err)
        .collect::<Validated<(), _>>()
        .ok()?;
        let ranks = nodes
            .iter()
            .scan(0.., |free, node| {
                Some(match node {
                    Node::Support(_) => None,
                    Node::Free { .. } => free.next(),
                })
            })
            .collect::<Vec<_>>();
        let ground = nodes.len();
        let mut components = UnionFind::new(ground + 1);
        edges.iter().copied().chain(ranks.iter().enumerate().filter_map(|(node, rank)| rank.is_none().then_some([ground, node]))).for_each(|[first, second]| {
            components.union(first, second);
        });
        (0..ground).filter(|&node| !components.equiv(node, ground)).map(|node| Err(FormError::Floating { node })).collect::<Validated<(), _>>().ok()?;
        let laplacian = Laplacian::new(&ranks, &edges)?;
        Ok(Self { nodes, edges, ranks, laplacian })
    }

    pub(super) fn edge_input(&self, input: Input, found: usize, invalid: impl Iterator<Item = usize>) -> Result<(), NEVec<FormError>> {
        let expected = self.edges.len();
        iter::chain((found != expected).then_some(FormError::Shape { input, expected, found }), invalid.map(|index| FormError::Entry { input, index })).map(Err).collect::<Validated<(), _>>().ok()
    }

    pub(super) fn positions(&self) -> Vec<Point3<f64>> {
        self.nodes
            .iter()
            .map(|&node| match node {
                Node::Support(position) | Node::Free { position, .. } => position,
            })
            .collect()
    }

    pub(super) fn balance(&self, form: &mut Form, mut response: impl FnMut(usize, Vector3<f64>, f64) -> (f64, Vector3<f64>)) {
        iter::zip(&mut form.reactions, &self.nodes).for_each(|(reaction, &node)| {
            *reaction = match node {
                Node::Support(_) => Vector3::zeros(),
                Node::Free { load, .. } => -load,
            };
        });
        self.edges.iter().enumerate().for_each(|(edge, &ends @ [first, second])| {
            let span = span(&form.positions, ends);
            let length = norm(span);
            let (force, pull) = response(edge, span, length);
            form.lengths[edge] = length;
            form.forces[edge] = force;
            form.reactions[first] += pull;
            form.reactions[second] -= pull;
        });
    }
}

impl Form {
    pub(super) fn new(positions: Vec<Point3<f64>>, edges: usize) -> Self {
        let reactions = vec![Vector3::zeros(); positions.len()];
        Self { positions, forces: DVector::zeros(edges), lengths: DVector::zeros(edges), reactions }
    }
}

pub(super) fn span(positions: &[Point3<f64>], [first, second]: [usize; 2]) -> Vector3<f64> { positions[first] - positions[second] }

pub(super) fn norm(vector: Vector3<f64>) -> f64 {
    match vector.norm_squared() {
        square if square >= f64::MIN_POSITIVE && square.is_finite() => square.sqrt(),
        _ => vector.x.hypot(vector.y).hypot(vector.z),
    }
}
