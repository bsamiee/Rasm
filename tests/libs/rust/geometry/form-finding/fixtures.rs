use core::iter;

use itertools::{Either, Itertools as _, interleave};
use nalgebra::{DMatrix, Matrix3xX, Point3, Vector3};
use nonempty_collections::NEVec;
use proptest::array::uniform;
use proptest::collection::vec;
use proptest::strategy::Strategy;
use rasm_form_finding::{Form, FormError, Network, Node};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn nodal_residuals(network: &Network, form: &Form) -> Matrix3xX<f64> {
    let incidence = DMatrix::from_fn(network.nodes.len(), network.edges.len(), |node, edge| {
        let [start, end] = network.edges[edge];
        f64::from(node == start) - f64::from(node == end)
    });
    let pulls = network.edges.iter().zip_eq(form.forces.iter()).flat_map(|(&[start, end], &force)| {
        let direction = (form.positions[start] - form.positions[end]).try_normalize(0.0).unwrap_or_else(Vector3::zeros);
        <[f64; 3]>::from(direction * force)
    });
    let loads = network.nodes.iter().flat_map(|&node| match node {
        Node::Support(_) => [0.0; 3],
        Node::Free { load, .. } => load.into(),
    });
    Matrix3xX::from_iterator(network.edges.len(), pulls) * incidence.transpose() - Matrix3xX::from_iterator(network.nodes.len(), loads)
}

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [NETWORKS]

pub(super) fn chain_network(nodes: impl IntoIterator<Item = Node>) -> Result<Network, NEVec<FormError>> {
    let nodes: Vec<_> = nodes.into_iter().collect();
    let edges = (1..nodes.len()).map(|end| [end - 1, end]).collect();
    Network::new(nodes, edges)
}

pub(super) fn span_network(position: Point3<f64>, load: Vector3<f64>) -> Result<Network, NEVec<FormError>> {
    chain_network([Node::Support(Point3::from(-Vector3::x())), Node::Free { position, load }, Node::Support(Point3::from(Vector3::x()))])
}

pub(super) fn star_network<const N: usize>(supports: [Point3<f64>; N], load: Vector3<f64>) -> Result<Network, NEVec<FormError>> {
    let nodes = iter::chain(supports.map(Node::Support), [Node::Free { position: Point3::origin(), load }]).collect();
    Network::new(nodes, Vec::from_fn(N, |support| [support, N]))
}

// --- [STRATEGIES]

#[derive(Debug)]
pub(super) struct GroundedNet {
    pub(super) nodes: Vec<Node>,
    pub(super) edges: Vec<[usize; 2]>,
    pub(super) densities: Vec<f64>,
}

pub(super) fn grounded_network() -> impl Strategy<Value = GroundedNet> {
    (2_usize..=4, 1_usize..=4)
        .prop_flat_map(|(supports, free)| {
            let total = supports + free;
            let points = uniform::<_, 3>(-4.0_f64..4.0);
            let anchors = vec(points.clone(), supports);
            let moving = vec((points, uniform::<_, 3>(-3.0_f64..3.0)), free);
            (anchors, moving, vec(uniform::<_, 2>(0..total), 0..=4), vec(0.5_f64..8.0, free + 5))
        })
        .prop_map(|(anchors, moving, extra, densities)| {
            let nodes: Vec<_> =
                interleave(anchors.into_iter().map(|position| Node::Support(position.into())), moving.into_iter().map(|(position, load)| Node::Free { position: position.into(), load: load.into() }))
                    .collect();
            let (held, movable): (Vec<_>, Vec<_>) = nodes.iter().enumerate().partition_map(|(index, node)| match node {
                Node::Support(_) => Either::Left(index),
                Node::Free { .. } => Either::Right(index),
            });

            let edges: Vec<_> = iter::once([held[0], movable[0]])
                .chain(movable.array_windows().map(|&[first, second]| [second, first]))
                .chain([[movable[movable.len() - 1], held[1]]])
                .chain(extra.into_iter().filter(|[first, second]| first != second))
                .unique_by(|&[first, second]| [first.min(second), first.max(second)])
                .collect();

            let densities = densities.into_iter().take(edges.len()).collect();
            GroundedNet { nodes, edges, densities }
        })
}
