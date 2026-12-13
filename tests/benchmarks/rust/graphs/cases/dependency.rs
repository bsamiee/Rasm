use core::iter;
use std::collections::{BTreeMap, BTreeSet};

use petgraph::Direction;
use petgraph::acyclic::Acyclic;
use petgraph::algo::tarjan_scc;
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use petgraph::visit::{EdgeRef as _, IntoEdgeReferences as _};
use rasm_bench::{assert_digest, digest_chunks, must};
use rasm_dependency_graph::{Outcome, cycles, evaluation, propagate, topological};

use super::{Case, prepared};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Shape {
    Wide,
    Diamond,
}

impl Shape {
    const fn label(self) -> &'static str {
        match self {
            Self::Wide => "wide-depth5",
            Self::Diamond => "deep-diamond",
        }
    }

    fn graph(self, count: usize) -> StableDiGraph<(), ()> {
        StableDiGraph::from_edges(match self {
            Self::Wide => {
                let width = count / 5;
                (0..count - width)
                    .flat_map(|node| {
                        [node + width, (node / width + 1) * width + (node + 1) % width, (node / width + 1) * width + (node + 7) % width].map(|target| (NodeIndex::new(node), NodeIndex::new(target)))
                    })
                    .collect::<Vec<_>>()
            }
            Self::Diamond => (0..count / 10)
                .flat_map(|diamond| {
                    let base = diamond * 10;
                    (base + 1..base + 9)
                        .flat_map(move |branch| [(base, branch), (branch, base + 9)])
                        .chain((base + 10 < count).then_some((base + 9, base + 10)))
                        .map(|(source, target)| (NodeIndex::new(source), NodeIndex::new(target)))
                })
                .collect(),
        })
    }

    fn seed(self, count: usize, wave: Wave) -> Vec<NodeIndex> {
        match (self, wave) {
            (Self::Wide, Wave::Local) => vec![NodeIndex::new(count * 3 / 5)],
            (Self::Wide, Wave::Full) => Vec::from_fn(count / 5, NodeIndex::new),
            (Self::Diamond, Wave::Local) => vec![NodeIndex::new(count - 20)],
            (Self::Diamond, Wave::Full) => vec![NodeIndex::new(0)],
        }
    }

    fn cyclic(self, count: usize) -> StableDiGraph<(), ()> {
        let mut graph = self.graph(count);
        let width = 10;
        graph.extend_with_edges((0..count).step_by(width).flat_map(|base| (base..base + width).map(move |node| (NodeIndex::new(node), NodeIndex::new(base + (node - base + 1) % width)))));
        graph
    }
}

#[derive(Debug, Clone, Copy)]
enum Wave {
    Local,
    Full,
}

impl Wave {
    const fn label(self) -> &'static str {
        match self {
            Self::Local => "local",
            Self::Full => "full",
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn affected(graph: &StableDiGraph<(), ()>, seeds: &[NodeIndex]) -> Vec<NodeIndex> {
    let mut reachable = vec![false; graph.node_count()];
    for &seed in seeds {
        reachable[seed.index()] = true;
    }
    for edge in graph.edge_references() {
        assert!(edge.source() < edge.target(), "DAG oracle requires increasing vertex indices");
    }
    for vertex in graph.node_indices() {
        if reachable[vertex.index()] {
            for target in graph.neighbors(vertex) {
                reachable[target.index()] = true;
            }
        }
    }
    reachable.into_iter().enumerate().filter_map(|(index, changed)| changed.then_some(NodeIndex::new(index))).collect()
}

pub(super) fn cases() -> impl Iterator<Item = Case> {
    fn index_checksum(nodes: impl IntoIterator<Item = NodeIndex>) -> u64 { digest_chunks(nodes.into_iter().map(|node| must(u64::try_from(node.index())).to_le_bytes())) }
    fn component_checksum(groups: impl IntoIterator<Item = BTreeSet<NodeIndex>>) -> u64 {
        let ordered = groups.into_iter().collect::<BTreeSet<_>>();
        digest_chunks(
            ordered.into_iter().flat_map(|members| iter::once(must(u64::try_from(members.len()))).chain(members.into_iter().map(|node| must(u64::try_from(node.index()))))).map(u64::to_le_bytes),
        )
    }
    fn invalidate(graph: &Acyclic<StableDiGraph<(), ()>>, seeds: &[NodeIndex]) -> (Vec<NodeIndex>, usize, usize) {
        must(propagate(graph, seeds.iter().copied(), None, |mut state, mut ready| {
            let completed = iter::from_fn(|| {
                let handle = ready.pop()?;
                let node = handle.node;
                ready.extend(state.finish(handle, Outcome::Changed));
                Some(node)
            })
            .collect::<Vec<_>>();
            (completed, state.dirty().count(), state.outstanding().count())
        }))
    }
    let topo_case = |shape: Shape, count: usize| {
        Case::new(format!("dependency/{}/topological/{count}", shape.label()), move || {
            let graph = must(evaluation(shape.graph(count)));
            let run = move || must(topological(&graph, NodeIndex::index, Direction::Outgoing));
            let expected = index_checksum((0..count).map(NodeIndex::new));
            must(assert_digest(expected, index_checksum(run())));
            prepared(expected, None, run)
        })
    };
    let invalidation_case = |shape: Shape, count: usize, wave: Wave| {
        Case::new(format!("dependency/{}/invalidation-{}/{count}", shape.label(), wave.label()), move || {
            let seeds = shape.seed(count, wave);
            let graph = shape.graph(count);
            let expected = affected(&graph, &seeds);
            let graph = must(evaluation(graph));
            let run = move || invalidate(&graph, &seeds);
            let (mut actual, dirty, outstanding) = run();
            actual.sort_unstable();
            assert_eq!(actual, expected, "invalidation must release every reachable node exactly once");
            assert_eq!((dirty, outstanding), (0, 0), "invalidation must settle the entire requested wave");
            let checksum = index_checksum(expected.iter().copied());
            let limit = (32 + 8 * expected.len(), 2048 + 128 * count + 256 * expected.len());
            prepared(checksum, Some(limit), run)
        })
    };
    let cycle_case = |shape: Shape, count: usize| {
        Case::new(format!("dependency/{}/kosaraju-condensation/{count}", shape.label()), move || {
            let graph = shape.cyclic(count);
            let reference = tarjan_scc(&graph).into_iter().map(|members| members.into_iter().collect::<BTreeSet<_>>()).collect::<Vec<_>>();
            assert_eq!(reference.len(), count / 10, "constructed ten-vertex SCCs must remain isolated in the condensation");
            let members = reference
                .iter()
                .flat_map(|group| {
                    let representative = *must(group.first().ok_or("Tarjan returned an empty component"));
                    group.iter().map(move |&node| (node, representative))
                })
                .collect::<BTreeMap<_, _>>();
            let arcs = graph
                .edge_references()
                .filter_map(|edge| {
                    let ends = (members[&edge.source()], members[&edge.target()]);
                    (ends.0 != ends.1).then_some((edge.id(), ends))
                })
                .collect::<BTreeSet<_>>();
            let expected = component_checksum(reference);
            let arc_digest = digest_chunks(arcs.iter().flat_map(|&(edge, (source, target))| [edge.index(), source.index(), target.index()].map(|index| must(u64::try_from(index)).to_le_bytes())));
            let run = move || cycles::condensed(&graph);
            let actual = run();
            assert_eq!(actual.node_count(), count / 10, "SCC count must match the independent Tarjan oracle");
            must(assert_digest(expected, component_checksum(actual.node_weights().map(|component| component.iter().copied().collect()))));
            let representative = |index: NodeIndex| *must(actual[index].iter().min().ok_or("condensation returned an empty component"));
            let actual_arcs = actual.edge_references().map(|edge| (*edge.weight(), (representative(edge.source()), representative(edge.target())))).collect::<BTreeSet<_>>();
            assert_eq!(actual.edge_count(), arcs.len(), "condensation preserves every original inter-component edge without duplicates");
            assert_eq!(actual_arcs, arcs, "condensation must retain each original edge ID between its Tarjan components");
            prepared(digest_chunks([expected.to_le_bytes(), arc_digest.to_le_bytes()]), None, run)
        })
    };
    [2_000, 10_000].into_iter().flat_map(move |count| {
        [Shape::Wide, Shape::Diamond]
            .into_iter()
            .flat_map(move |shape| [topo_case(shape, count), invalidation_case(shape, count, Wave::Local), invalidation_case(shape, count, Wave::Full), cycle_case(shape, count)])
    })
}
