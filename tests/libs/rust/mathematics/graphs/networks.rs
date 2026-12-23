use core::iter;

use itertools::Itertools as _;
use petgraph::EdgeType;
use petgraph::graph::Graph;
use typed_floats::InvalidNumber;
use typed_floats::tf64::PositiveFinite;

// --- [MODULES] -------------------------------------------------------------------------

mod centrality;
mod connectivity;
mod flows;
mod partition;
mod paths;
mod spanning;

// --- [FIXTURES] ------------------------------------------------------------------------

fn graph<W, Ty>(count: usize, edges: impl IntoIterator<Item = (usize, usize, W)>) -> Graph<(), W, Ty>
where Ty: EdgeType {
    crate::from_parts(iter::repeat_n((), count), edges)
}

fn positive_graph<Ty>(count: usize, edges: impl IntoIterator<Item = (usize, usize, f64)>) -> Result<Graph<(), PositiveFinite, Ty>, InvalidNumber>
where Ty: EdgeType {
    edges.into_iter().map(|(source, target, weight)| PositiveFinite::new(weight).map(|weight| (source, target, weight))).process_results(|edges| graph(count, edges))
}
