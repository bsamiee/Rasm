use petgraph::EdgeType;
use petgraph::graph::{EdgeIndex, Graph, NodeIndex};
use rasm_network_analysis::NetworkError;
use typed_floats::InvalidNumber;
use typed_floats::tf64::PositiveFinite;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    ForwardRoute,
    SegmentTurn,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Network(#[from] NetworkError<NodeIndex, EdgeIndex>),
    #[error(transparent)]
    Number(#[from] InvalidNumber),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn graph<W, Ty>(count: usize, edges: &[(usize, usize, W)]) -> Graph<(), W, Ty>
where
    W: Copy,
    Ty: EdgeType,
{
    let mut network = Graph::default();
    for () in core::iter::repeat_n((), count) {
        network.add_node(());
    }
    for &(left, right, weight) in edges {
        network.add_edge(NodeIndex::new(left), NodeIndex::new(right), weight);
    }
    network
}

fn positive_graph<Ty>(count: usize, edges: &[(usize, usize, f64)]) -> Result<Graph<(), PositiveFinite, Ty>, InvalidNumber>
where Ty: EdgeType {
    let weighted = edges.iter().map(|&(left, right, weight)| Ok((left, right, PositiveFinite::new(weight)?))).collect::<Result<Vec<_>, InvalidNumber>>()?;
    Ok(graph(count, &weighted))
}

fn component_mask(edges: &[(usize, usize, u16)], count: usize, selected: usize, origin: usize, excluded: Option<usize>) -> usize {
    let reachable = |prior: usize| {
        edges
            .iter()
            .enumerate()
            .filter(|&(index, &(left, right, _))| selected & (1 << index) != 0 && excluded != Some(left) && excluded != Some(right))
            .map(|(_, &(left, right, _))| (1 << left) | (1 << right))
            .filter(|&endpoints| endpoints & prior != 0)
            .fold(prior, core::ops::BitOr::bitor)
    };
    (0..count).fold(1 << origin, |prior, _| reachable(prior))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod centrality;
mod connectivity;
mod flows;
mod partition;
mod paths;
mod spanning;
