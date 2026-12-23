use core::cmp::Ordering;
use core::iter;
use core::ops::RangeInclusive;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use indexmap::IndexMap;
use itertools::Itertools as _;
use kurbo::Size;
use nonempty_collections::NEBTreeSet;
use petgraph::algo::kosaraju_scc;
use petgraph::graphmap::DiGraphMap;
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableGraph};
use petgraph::visit::{DfsPostOrder, EdgeRef as _, IntoEdgeReferences as _, IntoNodeReferences as _, Reversed, Walker as _};
use petgraph::{Direction, EdgeType};

use super::{DrawingError, Extent, Node, Refusal};

// --- [TYPES] ---------------------------------------------------------------------------

pub(super) struct Hierarchy {
    pub(super) titles: IndexMap<NodeIndex, Extent>,
    pub(super) nodes: BTreeMap<NodeIndex, Node>,
    pub(super) parents: DiGraphMap<NodeIndex, ()>,
    subtrees: IndexMap<NodeIndex, RangeInclusive<usize>>,
}

impl Hierarchy {
    pub(super) fn build<N, E, Ty, S>(
        graph: &StableGraph<N, E, Ty>,
        node: impl Fn(NodeIndex, &N) -> Node,
        edge: impl Fn(EdgeIndex, &E) -> S,
        named: impl IntoIterator<Item = NodeIndex>,
        constrained: impl IntoIterator<Item = NodeIndex>,
    ) -> Result<(Self, Vec<(EdgeIndex, NodeIndex, NodeIndex, S)>), DrawingError>
    where
        Ty: EdgeType,
    {
        let nodes = graph.node_references().map(|(index, weight)| (index, node(index, weight))).collect::<BTreeMap<_, _>>();
        let parents = DiGraphMap::<NodeIndex, ()>::from_edges(nodes.iter().filter_map(|(&child, &Node { parent, .. })| parent.map(|parent| (child, parent))));

        let missing = |member: NodeIndex| (!graph.contains_node(member)).then_some((member, Refusal::Missing));
        let refusals = parents
            .nodes()
            .chain(named)
            .filter_map(missing)
            .chain(
                constrained
                    .into_iter()
                    .flat_map(|member| [missing(member), parents.neighbors_directed(member, Direction::Incoming).next().is_some().then_some((member, Refusal::Constrained))])
                    .flatten(),
            )
            .chain(
                kosaraju_scc(&parents)
                    .into_iter()
                    .filter(|component| match component {
                        [member] => parents.contains_edge(*member, *member),
                        _ => true,
                    })
                    .flatten()
                    .map(|member| (member, Refusal::Nesting)),
            )
            .collect::<BTreeSet<_>>();

        match NEBTreeSet::try_from_set(refusals) {
            Some(refusals) => Err(DrawingError::Refused { refusals }),
            None => {
                let stack = parents.nodes().filter(|&member| parents.neighbors(member).next().is_none()).collect();
                let walk = DfsPostOrder { stack, ..DfsPostOrder::empty(Reversed(&parents)) };
                let mut subtrees = IndexMap::<_, RangeInclusive<usize>>::with_capacity(parents.node_count());
                walk.iter(Reversed(&parents)).enumerate().for_each(|(last, member)| {
                    let first = parents.neighbors_directed(member, Direction::Incoming).map(|child| *subtrees[&child].start()).min().unwrap_or(last);
                    subtrees.insert(member, first..=last);
                });
                let titles = nodes
                    .iter()
                    .filter_map(|(&cluster, &Node { extent, .. })| {
                        let range = subtrees.get(&cluster)?;
                        (range.start() != range.end() && extent.into_inner() != Size::ZERO).then_some((cluster, extent))
                    })
                    .collect();
                let edges = graph.edge_references().map(|reference| (reference.id(), reference.source(), reference.target(), edge(reference.id(), reference.weight()))).collect();
                Ok((Self { titles, nodes, parents, subtrees }, edges))
            }
        }
    }

    // --- [CLUSTERS]

    pub(super) fn ancestors(&self, member: NodeIndex) -> impl Iterator<Item = NodeIndex> {
        let parent = |child| self.nodes.get(&child).and_then(|node| node.parent);
        iter::successors(parent(member), move |&cluster| parent(cluster))
    }

    pub(super) fn is_cluster(&self, member: NodeIndex) -> bool { self.subtrees.get(&member).is_some_and(|range| range.start() != range.end()) }

    pub(super) fn aggregate<V>(&self, values: impl IntoIterator<Item = (NodeIndex, V)>, join: impl Fn(&V, V) -> V) -> HashMap<NodeIndex, V>
    where V: Copy {
        let mut values = HashMap::from_iter(values);
        self.subtrees.keys().for_each(|&member| {
            let inherited = values.get(&member).copied().zip(self.nodes[&member].parent);
            inherited.into_iter().for_each(|(value, parent)| {
                values.entry(parent).and_modify(|total| *total = join(total, value)).or_insert(value);
            });
        });
        values
    }

    pub(super) fn titled(&self) -> impl Iterator<Item = ((NodeIndex, Extent), (NodeIndex, Extent))> {
        (!self.titles.is_empty())
            .then_some(&self.nodes)
            .into_iter()
            .flatten()
            .filter_map(move |(&member, &Node { extent, .. })| self.titles.get(&member).copied().or_else(|| (!self.is_cluster(member)).then_some(extent)).map(|extent| (member, extent)))
            .flat_map(move |(member, extent)| self.ancestors(member).filter_map(move |cluster| self.titles.get(&cluster).map(|&title| ((cluster, title), (member, extent)))))
    }

    // --- [EDGES]

    pub(super) fn linked(&self, source: NodeIndex, target: NodeIndex) -> bool {
        match self.nesting(source, target) {
            None => true,
            Some(Ordering::Equal) => !self.is_cluster(source),
            Some(Ordering::Greater | Ordering::Less) => false,
        }
    }

    pub(super) fn nesting(&self, source: NodeIndex, target: NodeIndex) -> Option<Ordering> {
        match source.cmp(&target) {
            Ordering::Equal => Some(Ordering::Equal),
            _ if self.contains(source, target) => Some(Ordering::Greater),
            _ if self.contains(target, source) => Some(Ordering::Less),
            _ => None,
        }
    }

    pub(super) fn endpoints<N, E, Ty, I>(&self, graph: &StableGraph<N, E, Ty>, ends: I) -> impl Fn(NodeIndex) -> NodeIndex + use<N, E, Ty, I>
    where
        Ty: EdgeType,
        I: IntoIterator<Item = NodeIndex>,
    {
        let children = ends
            .into_iter()
            .filter(|&end| self.is_cluster(end))
            .unique()
            .filter_map(|cluster| {
                let outside = graph.neighbors_undirected(cluster).filter(|&neighbor| !self.contains(cluster, neighbor)).collect::<HashSet<_>>();
                self.subtrees
                    .get_range(self.subtrees[&cluster].clone())?
                    .iter()
                    .filter_map(|(&node, range)| (range.start() == range.end()).then_some(node))
                    .find_or_last(|&leaf| graph.neighbors_undirected(leaf).all(|neighbor| !outside.contains(&neighbor)))
                    .map(|leaf| (cluster, leaf))
            })
            .collect::<HashMap<_, _>>();
        move |member| children.get(&member).copied().unwrap_or(member)
    }

    fn contains(&self, cluster: NodeIndex, member: NodeIndex) -> bool { self.subtrees.get(&cluster).zip(self.subtrees.get(&member)).is_some_and(|(cluster, member)| cluster.contains(member.end())) }
}
