use std::collections::BTreeMap;

use indexmap::IndexSet;
use leiden_rs::{GraphDataBuilder, HierarchicalOutput, Leiden, LeidenConfig, LeidenOutput, Partition};
use typed_floats::tf64::PositiveFinite;
use validated::Validated;

use super::{Network, NetworkError, Topology};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub enum Trace<N> {
    Levels(Vec<(BTreeMap<N, usize>, f64)>),
    History(Vec<f64>),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Communities<N> {
    pub membership: BTreeMap<N, usize>,
    pub quality: f64,
    pub trace: Trace<N>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn communities<G>(
    graph: G,
    initial: &BTreeMap<G::NodeId, usize>,
    weight: impl Fn(G::EdgeRef) -> PositiveFinite,
    mass: impl Fn(G::NodeId) -> PositiveFinite,
    config: LeidenConfig,
) -> Result<Communities<G::NodeId>, NetworkError<G::NodeId, G::EdgeId>>
where
    G: Network,
{
    let topology = Topology::new(graph);
    let nodes = &topology.nodes;
    initial.keys().map(|&node| topology.locate(node).map(drop)).collect::<Validated<(), _>>().ok().map_err(NetworkError::Refused)?;
    let builder = GraphDataBuilder::new(nodes.len());
    let mut builder = if graph.is_directed() { builder.directed() } else { builder };
    topology.arcs().try_for_each(|(source, target, edge)| builder.add_edge(source, target, weight(edge).get()).map(drop))?;
    nodes.iter().enumerate().try_for_each(|(position, &node)| builder.set_node_weight(position, mass(node).get()).map(drop))?;
    let data = builder.build()?;

    let leiden = Leiden::new(config);
    let membership = |communities: &[usize]| nodes.iter().copied().zip(communities.iter().copied()).collect();
    Ok(match initial.first_key_value() {
        None => {
            let HierarchicalOutput { levels, partition, quality, .. } = leiden.run_hierarchical(&data)?;
            Communities { membership: membership(partition.as_slice()), quality, trace: Trace::Levels(levels.into_iter().map(|level| (membership(&level.membership), level.quality)).collect()) }
        }
        Some(_) => {
            let mut labels = IndexSet::new();
            let seed = nodes.iter().map(|&node| labels.insert_full(initial.get(&node).copied().ok_or(node)).0).collect();
            let LeidenOutput { partition, quality, quality_history, .. } = leiden.run_with_initial_partition(&data, Partition::from_membership(seed))?;
            Communities { membership: membership(partition.as_slice()), quality, trace: Trace::History(quality_history) }
        }
    })
}
