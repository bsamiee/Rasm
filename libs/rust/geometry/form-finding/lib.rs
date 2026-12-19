#![feature(cmp_minmax, control_flow_into_value, mut_restriction, try_blocks_heterogeneous)]

use core::iter;
use core::num::NonZero;

use faer::sparse::linalg::LuError;
use faer::sparse::linalg::matmul::sparse_dense_matmul;
use faer::sparse::linalg::solvers::SymbolicLu;
use faer::sparse::{Argsort, CreationError, Pair, SparseColMat, SymbolicSparseColMat, Triplet};
use faer::{Accum, ColRef, Mat, MatRef, RowRef, get_global_parallelism};
use itertools::Itertools as _;
use nalgebra::{DVector, Point3, Vector3};
use nonempty_collections::NEVec;
use petgraph::unionfind::UnionFind;
#[cfg(feature = "inverse")]
use rasm_optimization::OptimizeError;
use validated::Validated;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "lowercase")]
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
    index: Vec<Option<usize>>,
    free: SparseColMat<usize, f64>,
    supports: SparseColMat<usize, f64>,
    anchors: Mat<f64>,
    loads: Mat<f64>,
    symbolic: SymbolicSparseColMat<usize>,
    argsort: Argsort<usize>,
    lu: SymbolicLu<usize>,
}

impl Network {
    pub fn new(nodes: Vec<Node>, edges: Vec<[usize; 2]>) -> Result<Self, NEVec<FormError>> {
        iter::chain(
            nodes.iter().enumerate().filter_map(|(index, node)| {
                (!match node {
                    Node::Support(position) => position.iter().all(|coordinate| coordinate.is_finite()),
                    Node::Free { position, load } => iter::chain(position.iter(), load.iter()).all(|coordinate| coordinate.is_finite()),
                })
                .then_some(FormError::Entry { input: Input::Nodes, index })
            }),
            edges.iter().enumerate().filter_map(|(index, &[first, second])| (first == second || first.max(second) >= nodes.len()).then_some(FormError::Entry { input: Input::Edges, index })),
        )
        .map(Err)
        .collect::<Validated<(), _>>()
        .ok()?;
        let side = |project: fn(&Node) -> Option<Vector3<f64>>| {
            let ranks = nodes.iter().scan(0_usize.., |rank, node| Some(project(node).and_then(|_| rank.next()))).collect::<Vec<_>>();
            let rows = nodes.iter().filter_map(project).map(<[f64; 3]>::from).collect::<Vec<_>>();
            (MatRef::from_row_major_slice(rows.as_flattened(), rows.len(), 3).cloned(), ranks)
        };
        let ((loads, index), (positions, supported)) = (
            side(|&node| match node {
                Node::Support(_) => None,
                Node::Free { load, .. } => Some(load),
            }),
            side(|&node| match node {
                Node::Support(position) => Some(position.coords),
                Node::Free { .. } => None,
            }),
        );
        let ground = nodes.len();
        let mut components = UnionFind::<usize>::new(ground + 1);
        iter::chain(edges.iter().copied(), supported.iter().positions(Option::is_some).map(|node| [ground, node])).for_each(|[first, second]| {
            components.union(first, second);
        });
        (0..ground).filter(|&node| !components.equiv(node, ground)).map(|node| Err(FormError::Floating { node })).collect::<Validated<(), _>>().ok()?;
        let incidence = |ranks: &[Option<usize>]| {
            let entries =
                edges.iter().enumerate().flat_map(|(edge, ends)| iter::zip(ends, [1.0, -1.0]).filter_map(move |(&end, sign)| Some(Triplet::new(edge, ranks[end]?, sign)))).collect::<Vec<_>>();
            Validated::from(SparseColMat::<usize, f64>::try_new_from_triplets(edges.len(), ranks.iter().flatten().count(), &entries).map_err(FormError::from))
        };
        let (free, supports) = incidence(&index).map2(incidence(&supported), |free, supports| (free, supports)).ok()?;
        let pattern = grounded(&index, &edges, iter::repeat(1.0)).map(|(pair, _)| pair).collect::<Vec<_>>();
        let (symbolic, argsort) = SymbolicSparseColMat::<usize>::try_new_from_indices(loads.nrows(), loads.nrows(), &pattern).map_err(FormError::from)?;
        let lu = SymbolicLu::try_new(symbolic.as_ref()).map_err(|error| FormError::Factorization(LuError::Generic(error)))?;
        let anchors = supports.as_ref() * positions.as_ref();
        Ok(Self { nodes, edges, index, free, supports, anchors, loads, symbolic, argsort, lu })
    }

    fn edge_input(&self, input: Input, found: usize, invalid: impl Iterator<Item = usize>) -> Result<(), NEVec<FormError>> {
        let expected = self.edges.len();
        iter::chain((found != expected).then_some(FormError::Shape { input, expected, found }), invalid.map(|index| FormError::Entry { input, index })).map(Err).collect::<Validated<(), _>>().ok()
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Form {
    pub positions: Vec<Point3<f64>>,
    pub forces: DVector<f64>,
    pub lengths: DVector<f64>,
    pub reactions: Vec<Vector3<f64>>,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ASSEMBLY]

fn grounded<I>(index: &[Option<usize>], edges: &[[usize; 2]], weights: I) -> impl Iterator<Item = (Pair<usize, usize>, f64)>
where I: IntoIterator<Item = f64> {
    iter::zip(edges, weights).flat_map(move |(&[first, second], weight)| {
        let (start, end) = (index[first], index[second]);
        [
            start.map(|start| (Pair::new(start, start), weight)),
            end.map(|end| (Pair::new(end, end), weight)),
            start.zip(end).map(|(start, end)| (Pair::new(start, end), -weight)),
            end.zip(start).map(|(end, start)| (Pair::new(end, start), -weight)),
        ]
        .into_iter()
        .flatten()
    })
}

// --- [EQUILIBRIUM]

fn spans(network: &Network, free: MatRef<'_, f64>) -> Mat<f64> {
    let mut spans = network.anchors.clone();
    sparse_dense_matmul(spans.as_mut(), Accum::Add, network.free.as_ref(), free, 1.0, get_global_parallelism());
    spans
}

fn balance(network: &Network, spans: MatRef<'_, f64>, densities: &[f64]) -> (Mat<f64>, Mat<f64>) {
    let weighted = ColRef::from_slice(densities).as_diagonal() * spans;
    let mut residual = network.loads.clone();
    sparse_dense_matmul(residual.as_mut(), Accum::Add, network.free.as_ref().transpose(), weighted.as_ref(), -1.0, get_global_parallelism());
    (residual, weighted)
}

fn vector(row: RowRef<'_, f64>) -> Vector3<f64> { Vector3::from_iterator(row.iter().copied()) }

fn form(network: &Network, free: MatRef<'_, f64>, spans: MatRef<'_, f64>, densities: &[f64], (residual, weighted): (Mat<f64>, Mat<f64>)) -> Form {
    let supports = network.supports.as_ref().transpose() * weighted;
    let mut moved = iter::zip(free.row_iter(), residual.row_iter()).map(|(position, residual)| (Point3::from(vector(position)), -vector(residual)));
    let mut held = supports.row_iter().map(vector);
    let (positions, reactions) = network
        .nodes
        .iter()
        .filter_map(|&node| match node {
            Node::Support(position) => held.next().map(|reaction| (position, reaction)),
            Node::Free { .. } => moved.next(),
        })
        .unzip();
    let lengths = DVector::from_iterator(spans.nrows(), spans.row_iter().map(|span| span.norm_l2()));
    let forces = DVector::from_iterator(lengths.len(), iter::zip(densities, lengths.iter()).map(|(density, length)| density * length));
    Form { positions, forces, lengths, reactions }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod densities;
#[cfg(feature = "inverse")]
pub mod inverse;
pub mod relaxation;
