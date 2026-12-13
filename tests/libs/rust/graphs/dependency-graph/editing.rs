use core::{assert_matches, iter};
use std::collections::{BTreeMap, BTreeSet};

use itertools::Itertools as _;
use nonempty_collections::nebts;
use petgraph::acyclic::Acyclic;
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableDiGraph};
use petgraph::visit::{EdgeRef as _, IntoEdgeReferences as _};
use proptest::prelude::{BoxedStrategy, Just, Strategy as _};
use proptest::prop_oneof;
use proptest_state_machine::{ReferenceStateMachine, StateMachineTest, prop_state_machine};
use rasm_dependency_graph::{DependencyError, Inputs, Refusal, connect, disconnect, evaluation, remove};

use crate::Failure;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
enum Step {
    Connect { edges: Vec<(usize, usize, usize)>, inputs: Inputs },
    Disconnect(usize),
    Remove(usize),
}

#[derive(Debug, Clone)]
struct GraphModel {
    nodes: BTreeSet<usize>,
    edges: BTreeMap<usize, (usize, usize)>,
    next_id: usize,
}

impl GraphModel {
    fn connected(&self, edges: &[(usize, usize, usize)], inputs: Inputs) -> Option<Self> {
        let replaced = match inputs {
            Inputs::Extend => BTreeSet::new(),
            Inputs::Replace => edges.iter().map(|&(_, target, _)| target).collect(),
        };
        let proposed = self
            .edges
            .iter()
            .map(|(&id, &arc)| (id, arc))
            .filter(|&(_, (_, target))| !replaced.contains(&target))
            .chain(edges.iter().map(|&(source, target, id)| (id, (source, target))))
            .collect::<BTreeMap<_, _>>();
        let adjacency = proposed.values().copied().into_group_map();
        let decrement_to_zero = |count: &mut usize| {
            *count -= 1;
            *count == 0
        };
        (edges.iter().all(|&(source, target, _)| self.nodes.contains(&source) && self.nodes.contains(&target))
            && gen {
                let mut indegree = self.nodes.iter().map(|&node| (node, proposed.values().filter(|&&(_, target)| target == node).count())).collect::<BTreeMap<_, _>>();
                let mut ready = indegree.iter().filter(|&(_, &deg)| deg == 0).map(|(&node, _)| node).collect::<Vec<_>>();
                while let Some(node) = ready.pop() {
                    yield node;
                    ready.extend(adjacency.get(&node).into_iter().flatten().copied().filter(|target| indegree.get_mut(target).is_some_and(decrement_to_zero)));
                }
            }
            .count()
                == self.nodes.len())
        .then(|| Self { nodes: self.nodes.clone(), edges: proposed, next_id: self.next_id })
    }
}

struct ModelRef;

impl ReferenceStateMachine for ModelRef {
    type State = GraphModel;
    type Transition = Step;

    fn init_state() -> BoxedStrategy<Self::State> { Just(GraphModel { nodes: (0..6).collect(), edges: BTreeMap::new(), next_id: 1 }).boxed() }

    fn transitions(state: &Self::State) -> BoxedStrategy<Self::Transition> {
        let base_id = state.next_id;
        let connect_step = (proptest::collection::vec((0_usize..6, 0_usize..6), 1..=3), proptest::sample::select(vec![Inputs::Extend, Inputs::Replace]))
            .prop_map(move |(pairs, inputs)| Step::Connect { edges: pairs.into_iter().enumerate().map(|(offset, (source, target))| (source, target, base_id + offset)).collect(), inputs });
        let disconnect_step = (0_usize..8).prop_map(Step::Disconnect);
        let remove_step = (0_usize..6).prop_map(Step::Remove);
        prop_oneof![5 => connect_step, 2 => disconnect_step, 1 => remove_step].boxed()
    }

    fn apply(state: Self::State, transition: &Self::Transition) -> Self::State {
        match transition {
            Step::Connect { edges, inputs } => GraphModel { next_id: state.next_id + edges.len(), ..state.connected(edges, *inputs).unwrap_or(state) },
            Step::Disconnect(index) => GraphModel { edges: state.edges.into_iter().enumerate().filter(|&(position, _)| position != *index).map(|(_, entry)| entry).collect(), ..state },
            Step::Remove(node) => GraphModel {
                nodes: &state.nodes - &BTreeSet::from([*node]),
                edges: state.edges.into_iter().filter(|&(_, (source, target))| source != *node && target != *node).collect(),
                ..state
            },
        }
    }
}

struct LiveGraph {
    eval: Acyclic<StableDiGraph<usize, usize>>,
    handles: Vec<NodeIndex>,
    edge_ids: BTreeMap<usize, EdgeIndex>,
}

impl LiveGraph {
    fn snapshot_edges(&self) -> BTreeSet<(usize, usize, usize)> { self.eval.edge_references().map(|edge| (edge.source().index(), edge.target().index(), *edge.weight())).collect() }

    fn apply_connect(&mut self, edges: Vec<(usize, usize, usize)>, inputs: Inputs) {
        let before_edges = self.snapshot_edges();
        let batch = edges.iter().map(|&(source, target, id)| (self.handles[source], self.handles[target], id));
        match connect(&mut self.eval, batch, inputs) {
            Ok(connected) => {
                let replaced_ids: BTreeSet<usize> = connected.replaced.into_iter().map(|(_, _, id)| id).collect();
                self.edge_ids.retain(|id, _| !replaced_ids.contains(id));
                self.edge_ids.extend(iter::zip(edges, connected.added).map(|((_, _, id), edge_index)| (id, edge_index)));
            }
            Err(_) => assert_eq!(self.snapshot_edges(), before_edges, "failed connect rolls back completely"),
        }
    }
}

struct GraphHarness;

impl StateMachineTest for GraphHarness {
    type SystemUnderTest = LiveGraph;
    type Reference = ModelRef;

    #[expect(clippy::expect_used, reason = "StateMachineTest::init_test is infallible and constructs an edgeless acyclic graph")]
    fn init_test(_: &GraphModel) -> Self::SystemUnderTest {
        let mut graph = StableDiGraph::new();
        let handles = Vec::from_fn(6, |node| graph.add_node(node));
        let eval = evaluation(graph).expect("edgeless graph is acyclic");
        LiveGraph { eval, handles, edge_ids: BTreeMap::new() }
    }

    fn apply(mut state: Self::SystemUnderTest, _: &GraphModel, transition: Step) -> Self::SystemUnderTest {
        match transition {
            Step::Connect { edges, inputs } => state.apply_connect(edges, inputs),
            Step::Disconnect(index) =>
                if let Some((&id, &edge_index)) = state.edge_ids.iter().nth(index) {
                    let removed = disconnect(&mut state.eval, [edge_index]);
                    assert_eq!(removed.len(), 1, "existing edge disconnects once");
                    state.edge_ids.remove(&id);
                },
            Step::Remove(node) =>
                if let Some((_, incident)) = remove(&mut state.eval, state.handles[node]) {
                    let removed_ids: BTreeSet<usize> = incident.into_iter().map(|(_, _, id)| id).collect();
                    state.edge_ids.retain(|id, _| !removed_ids.contains(id));
                },
        }
        state
    }

    fn check_invariants(state: &Self::SystemUnderTest, ref_state: &GraphModel) {
        let live_nodes: BTreeSet<usize> = state.eval.node_indices().map(NodeIndex::index).collect();
        assert_eq!(live_nodes, ref_state.nodes, "node set matches reference model");
        let live_edges: BTreeMap<usize, (usize, usize)> = state.eval.edge_references().map(|edge| (*edge.weight(), (edge.source().index(), edge.target().index()))).collect();
        assert_eq!(live_edges, ref_state.edges, "edge set matches reference model");
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn connect_rolls_back_partial_batch_on_cycle_and_refuses_missing_nodes() -> Result<(), Failure> {
    let mut graph = StableDiGraph::<(), u32>::new();
    let [first, second, third] = [(); 3].map(|()| graph.add_node(()));
    let mut network = evaluation(graph)?;
    let initial = connect(&mut network, [(first, second, 1), (second, third, 2)], Inputs::Extend)?;
    assert_eq!(initial.added.len(), 2, "two edges added");
    assert!(initial.replaced.is_empty(), "extend replaces no edges");
    let cyclic = connect(&mut network, [(first, third, 3), (third, first, 4)], Inputs::Extend);
    assert_matches!(cyclic, Err(DependencyError::Cycle { .. }), "batch introducing cycle is refused");
    assert_eq!(network.edge_count(), 2, "valid edge in failed batch is rolled back");
    let replaced = connect(&mut network, [(first, third, 5)], Inputs::Replace)?;
    assert_eq!(replaced.replaced, vec![(second, third, 2)], "replace returns prior incoming edges of target");
    assert_eq!(network.edge_references().map(|edge| *edge.weight()).sorted().collect_vec(), vec![1, 5], "live edges reflect replacement");
    let ghost_a = NodeIndex::new(99);
    let ghost_b = NodeIndex::new(100);
    assert_eq!(
        connect(&mut network, [(ghost_a, ghost_b, 9)], Inputs::Extend),
        Err(DependencyError::Refused { reason: Refusal::Missing, nodes: nebts![ghost_a, ghost_b] }),
        "all missing endpoints are reported together",
    );
    assert_eq!(remove(&mut network, ghost_a), None, "removing absent node returns None");
    assert!(disconnect(&mut network, [EdgeIndex::new(999)]).is_empty(), "disconnecting absent edge returns empty");
    Ok(())
}

prop_state_machine! {
    #[test]
    fn editing_operations_match_acyclic_reference_model(sequential 1..30 => GraphHarness);
}
