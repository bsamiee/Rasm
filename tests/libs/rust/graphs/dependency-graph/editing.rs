use core::assert_matches;
use std::collections::{BTreeMap, BTreeSet};

use itertools::Itertools as _;
use nonempty_collections::NEBTreeSet;
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableDiGraph};
use petgraph::visit::{EdgeRef as _, IntoEdgeReferences as _};
use proptest::prelude::{BoxedStrategy, Just, Strategy as _};
use proptest::prop_oneof;
use proptest_state_machine::{ReferenceStateMachine, StateMachineTest, prop_state_machine};
use rasm_dependency_graph::{DependencyError, Evaluation, Inputs, Refusal, connect, disconnect, evaluation, remove};

use crate::Failure;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
enum Step {
    Connect { edges: Vec<(usize, usize, u32)>, inputs: Inputs },
    Disconnect(usize),
    Remove(usize),
}

#[derive(Debug, Clone)]
struct GraphModel {
    nodes: BTreeSet<usize>,
    edges: BTreeMap<u32, (usize, usize)>,
    next_id: u32,
}

impl GraphModel {
    fn would_cycle(&self, proposed: &[(usize, usize)], inputs: Inputs) -> bool {
        let replaced_targets: BTreeSet<usize> = match inputs {
            Inputs::Extend => BTreeSet::new(),
            Inputs::Replace => proposed.iter().map(|&(_, target)| target).collect(),
        };
        let mut adj: BTreeMap<usize, Vec<usize>> = self.nodes.iter().map(|&node| (node, Vec::new())).collect();
        self.edges.values().filter(|&&(_, target)| !replaced_targets.contains(&target)).for_each(|&(source, target)| adj.entry(source).or_default().push(target));
        if proposed.iter().any(|&(source, target)| source == target) {
            return true;
        }
        for &(source, target) in proposed {
            adj.entry(source).or_default().push(target);
        }
        let mut indegree: BTreeMap<usize, usize> = self.nodes.iter().map(|&node| (node, 0)).collect();
        adj.values().flatten().for_each(|target| {
            indegree.entry(*target).and_modify(|count| *count += 1);
        });
        let decrement_to_zero = |count: &mut usize| {
            *count -= 1;
            *count == 0
        };
        let mut ready: Vec<usize> = indegree.iter().filter(|&(_, &deg)| deg == 0).map(|(&node, _)| node).collect();
        let mut visited = 0_usize;
        while let Some(node) = ready.pop() {
            visited += 1;
            ready.extend(adj.get(&node).into_iter().flatten().copied().filter(|target| indegree.get_mut(target).is_some_and(decrement_to_zero)));
        }
        visited != self.nodes.len()
    }

    fn apply_connect(&mut self, edges: &[(usize, usize, u32)], inputs: Inputs) {
        self.next_id += u32::try_from(edges.len()).unwrap_or(0);
        let all_present = edges.iter().all(|&(source, target, _)| self.nodes.contains(&source) && self.nodes.contains(&target));
        let pairs: Vec<(usize, usize)> = edges.iter().map(|&(source, target, _)| (source, target)).collect();
        if !all_present || self.would_cycle(&pairs, inputs) {
            return;
        }
        if inputs == Inputs::Replace {
            let targets: BTreeSet<usize> = pairs.iter().map(|&(_, target)| target).collect();
            self.edges.retain(|_, (_, target)| !targets.contains(target));
        }
        self.edges.extend(edges.iter().map(|&(source, target, id)| (id, (source, target))));
    }
}

struct ModelRef;

impl ReferenceStateMachine for ModelRef {
    type State = GraphModel;
    type Transition = Step;

    fn init_state() -> BoxedStrategy<Self::State> { Just(GraphModel { nodes: (0..6).collect(), edges: BTreeMap::new(), next_id: 1 }).boxed() }

    fn transitions(state: &Self::State) -> BoxedStrategy<Self::Transition> {
        let base_id = state.next_id;
        let connect_step = (proptest::collection::vec((0_usize..6, 0_usize..6), 1..=3), proptest::bool::ANY).prop_map(move |(pairs, replace)| Step::Connect {
            edges: pairs.into_iter().enumerate().map(|(offset, (source, target))| (source, target, base_id + u32::try_from(offset).unwrap_or(0))).collect(),
            inputs: if replace { Inputs::Replace } else { Inputs::Extend },
        });
        let disconnect_step = (0_usize..8).prop_map(Step::Disconnect);
        let remove_step = (0_usize..6).prop_map(Step::Remove);
        prop_oneof![5 => connect_step, 2 => disconnect_step, 1 => remove_step].boxed()
    }

    fn apply(mut state: Self::State, transition: &Self::Transition) -> Self::State {
        match transition {
            Step::Connect { edges, inputs } => state.apply_connect(edges, *inputs),
            Step::Disconnect(index) => {
                if let Some(&key) = state.edges.keys().nth(*index) {
                    state.edges.remove(&key);
                }
            }
            Step::Remove(node) => {
                if state.nodes.remove(node) {
                    state.edges.retain(|_, &mut (source, target)| source != *node && target != *node);
                }
            }
        }
        state
    }
}

struct LiveGraph {
    eval: Evaluation<usize, u32>,
    handles: Vec<NodeIndex>,
    edge_ids: BTreeMap<u32, EdgeIndex>,
}

impl LiveGraph {
    fn snapshot_edges(&self) -> BTreeSet<(usize, usize, u32)> { self.eval.edge_references().map(|edge| (edge.source().index(), edge.target().index(), *edge.weight())).collect() }

    fn apply_connect(&mut self, edges: Vec<(usize, usize, u32)>, inputs: Inputs) {
        let before_edges = self.snapshot_edges();
        let batch = edges.iter().map(|&(source, target, id)| (self.handles[source], self.handles[target], id));
        if let Ok(connected) = connect(&mut self.eval, batch, inputs) {
            let replaced_ids: BTreeSet<u32> = connected.replaced.into_iter().map(|(_, _, id)| id).collect();
            self.edge_ids.retain(|id, _| !replaced_ids.contains(id));
            self.edge_ids.extend(edges.into_iter().zip(connected.added).map(|((_, _, id), edge_index)| (id, edge_index)));
        } else {
            assert_eq!(self.snapshot_edges(), before_edges, "failed connect rolls back completely");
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
        let handles = (0..6).map(|node| graph.add_node(node)).collect();
        let eval = evaluation(graph).expect("edgeless graph is acyclic");
        LiveGraph { eval, handles, edge_ids: BTreeMap::new() }
    }

    fn apply(mut state: Self::SystemUnderTest, _: &GraphModel, transition: Step) -> Self::SystemUnderTest {
        match transition {
            Step::Connect { edges, inputs } => state.apply_connect(edges, inputs),
            Step::Disconnect(index) => {
                if let Some((&id, &edge_index)) = state.edge_ids.iter().nth(index) {
                    let removed = disconnect(&mut state.eval, [edge_index]);
                    assert_eq!(removed.len(), 1, "existing edge disconnects once");
                    state.edge_ids.remove(&id);
                }
            }
            Step::Remove(node) => {
                if let Some((_, incident)) = remove(&mut state.eval, state.handles[node]) {
                    let removed_ids: BTreeSet<u32> = incident.into_iter().map(|(_, _, id)| id).collect();
                    state.edge_ids.retain(|id, _| !removed_ids.contains(id));
                }
            }
        }
        state
    }

    fn check_invariants(state: &Self::SystemUnderTest, ref_state: &GraphModel) {
        let live_nodes: BTreeSet<usize> = state.eval.node_indices().map(NodeIndex::index).collect();
        assert_eq!(live_nodes, ref_state.nodes, "node set matches reference model");
        let live_edges: BTreeMap<u32, (usize, usize)> = state.eval.edge_references().map(|edge| (*edge.weight(), (edge.source().index(), edge.target().index()))).collect();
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
    let mut expected_missing = NEBTreeSet::new(ghost_a);
    expected_missing.insert(ghost_b);
    assert_eq!(
        connect(&mut network, [(ghost_a, ghost_b, 9)], Inputs::Extend),
        Err(DependencyError::Refused { reason: Refusal::Missing, nodes: expected_missing }),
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
