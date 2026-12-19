#![feature(array_try_map, default_field_values, deref_patterns, iter_next_chunk)]

use core::iter;

use errors::Failure;
use petgraph::data::{Element, FromElements};

fn from_parts<G>(nodes: impl IntoIterator<Item = G::NodeWeight>, edges: impl IntoIterator<Item = (usize, usize, G::EdgeWeight)>) -> G
where G: FromElements {
    G::from_elements(iter::chain(nodes.into_iter().map(|weight| Element::Node { weight }), edges.into_iter().map(|(source, target, weight)| Element::Edge { source, target, weight })))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod dependencies;
mod errors;
mod layout;
mod networks;
