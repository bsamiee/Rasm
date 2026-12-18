use core::cmp::Reverse;
use core::iter;
use std::collections::{BTreeSet, HashMap};

use enum_map::EnumMap;
use itertools::{Itertools as _, iproduct};
use petgraph::Direction;
use petgraph::acyclic::Acyclic;
use petgraph::algo::is_cyclic_directed;
use petgraph::data::{Element, FromElements as _};
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableDiGraph};
use petgraph::visit::{Dfs, EdgeRef as _, IntoEdgeReferences as _, Visitable as _, Walker as _};
use rasm_bench::{Allocation, Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_dependency_graph::cycles::{self, Torn};
use rasm_dependency_graph::{Connected, Event, Float, Inputs, Outcome, Precedence, Schedule, connect, evaluation, propagate, redundant, schedule, topological};
use strum::{IntoStaticStr, VariantArray};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Rewiring {
    Acyclic,
    Replace,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Spread {
    Wave,
    Chain,
}

impl Spread {
    fn graph(self, count: usize) -> StableDiGraph<(), ()> {
        StableDiGraph::from_edges(match self {
            Self::Wave => {
                let width = count / WAVE_LAYERS;
                (0..count - width)
                    .flat_map(|node| {
                        let next = (node / width + 1) * width;
                        [next + node % width, next + (node + 1) % width, next + (node + 7) % width].map(|target| (NodeIndex::new(node), NodeIndex::new(target)))
                    })
                    .collect::<Vec<_>>()
            }
            Self::Chain => (0..count / 10)
                .flat_map(|diamond| {
                    let base = diamond * 10;
                    (base + 1..base + 9).flat_map(move |branch| [(base, branch), (branch, base + 9)]).chain((base + 10 < count).then_some((base + 9, base + 10)))
                })
                .map(|(source, target)| (NodeIndex::new(source), NodeIndex::new(target)))
                .collect(),
        })
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Component {
    Rings,
    Whole,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const WAVE_LAYERS: usize = 5;
const WIDTH: usize = 10;
const RING: usize = 10;
const CLOSING: usize = RING - 1;
const CYCLE: usize = 5;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone)]
struct Wiring {
    evaluation: Acyclic<StableDiGraph<(), ()>>,
    edges: Vec<(NodeIndex, NodeIndex)>,
    inputs: Inputs,
    replaced: usize,
}

struct Invalidation {
    reachable: Vec<NodeIndex>,
    evaluation: Acyclic<StableDiGraph<(), ()>>,
    seeds: Vec<NodeIndex>,
}

struct Ordering {
    evaluation: Acyclic<StableDiGraph<(), ()>>,
    nodes: usize,
}

struct Reduction {
    evaluation: Acyclic<StableDiGraph<(), ()>>,
    shortcuts: Vec<EdgeIndex>,
}

struct Critical {
    evaluation: Acyclic<StableDiGraph<i64, ()>>,
    makespan: i64,
    chain: usize,
}

struct Tearing {
    graph: StableDiGraph<(), u8>,
    nodes: usize,
    rings: usize,
}

struct Condensing {
    graph: StableDiGraph<(), ()>,
    members: usize,
    components: usize,
}

struct Planted {
    graph: StableDiGraph<(), ()>,
    cycles: usize,
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let large = [1_000_usize, 100_000];
    let medium = [100_usize, 10_000];
    Case::mutating(
        iproduct!(Rewiring::VARIANTS, large),
        |(&rewiring, count)| Id::new("connect", rewiring.into(), Size::new(count.strict_cast::<u64>(), "edges")),
        |(&rewiring, count)| {
            let (inputs, offsets, replaced) = match rewiring {
                Rewiring::Acyclic => (Inputs::Extend, [[0, 1], [0, 2]], 0),
                Rewiring::Replace => (Inputs::Replace, [[2, 1], [0, 2]], 1),
            };
            let node = |block: usize, offset: usize| NodeIndex::new(3 * block + offset);
            let blocks = count / 2;
            Wiring {
                evaluation: must(evaluation(StableDiGraph::from_elements(iter::repeat_n(Element::Node { weight: () }, 3 * blocks).chain((0..blocks).map(|block| Element::Edge {
                    source: node(block, 1).index(),
                    target: node(block, 2).index(),
                    weight: (),
                }))))),
                edges: iproduct!(0..blocks, offsets).map(|(block, [source, target])| (node(block, source), node(block, target))).collect(),
                inputs,
                replaced: blocks * replaced,
            }
        },
        |wiring| connect(&mut wiring.evaluation, wiring.edges.iter().map(|&(source, target)| (source, target, ())), wiring.inputs),
        |wiring, connected| {
            let Connected { added, replaced } = connected.as_ref().or_refuse("connect refused the rewiring")?;
            let batch = wiring.edges.iter().copied().collect::<BTreeSet<_>>();
            Refused::unless(added.iter().map(|&edge| wiring.evaluation.edge_endpoints(edge)).eq(wiring.edges.iter().copied().map(Some)), "added edges keep the batch's endpoints")?;
            Refused::equal(replaced.len(), wiring.replaced, "replaced inputs")?;
            Refused::unless(replaced.iter().all(|&(source, target, ())| batch.contains(&(target, source))), "each replaced input closes a cycle with its rewired edge")?;
            Ok(digest([added.len(), replaced.len(), wiring.evaluation.edge_count()].map(usize::to_le_bytes)))
        },
    )
    .chain(
        Case::new(
            iproduct!(Spread::VARIANTS, large),
            |(&spread, count)| (Id::new("invalidation", spread.into(), Size::new(count.strict_cast::<u64>(), "nodes")), Allocation::Bounded { blocks: 32 + 8 * count, bytes: 2048 + 384 * count }),
            |(&spread, count)| {
                let graph = spread.graph(count);
                let seeds = Vec::from_fn(
                    match spread {
                        Spread::Wave => count / WAVE_LAYERS,
                        Spread::Chain => 1,
                    },
                    NodeIndex::new,
                );
                Invalidation { reachable: Dfs::from_parts(seeds.clone(), graph.visit_map()).iter(&graph).sorted_unstable().collect(), evaluation: must(evaluation(graph)), seeds }
            },
            |invalidation| {
                propagate(&invalidation.evaluation, invalidation.seeds.iter().copied(), None, |mut propagation, mut ready| {
                    let released = iter::from_fn(|| {
                        let handle = ready.pop()?;
                        let node = handle.node;
                        ready.extend(propagation.finish(handle, Outcome::Changed));
                        Some(node)
                    })
                    .collect::<Vec<_>>();
                    (released, propagation.dirty().count(), propagation.outstanding().count())
                })
            },
            |invalidation, settled| {
                let (released, dirty, outstanding) = settled.as_ref().or_refuse("propagation refused its seeds")?;
                Refused::unless(released.iter().copied().sorted_unstable().eq(invalidation.reachable.iter().copied()), "released set equals the reachable set")?;
                Refused::equal(dirty + outstanding, 0, "the wave settles every requested node")?;
                Ok(digest(invalidation.reachable.iter().map(|node| node.index().to_le_bytes())))
            },
        )
        .map(Case::concurrent),
    )
    .chain(
        Case::new(
            iproduct!(Spread::VARIANTS, large),
            |(&spread, count)| Id::new("topological-order", spread.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
            |(&spread, count)| Ordering { evaluation: must(evaluation(spread.graph(count))), nodes: count },
            |ordering| topological(&ordering.evaluation, Reverse, Direction::Outgoing),
            |ordering, sorted| {
                let order = sorted.as_ref().or_refuse("topological refused the graph")?;
                let graph = ordering.evaluation.inner();
                let ranks = order.iter().enumerate().map(|(rank, &node)| (node, rank)).collect::<HashMap<_, _>>();
                Refused::unless(order.len() == ordering.nodes && ranks.len() == ordering.nodes, "the order holds each node once")?;
                Refused::unless(graph.edge_references().all(|edge| ranks[&edge.source()] < ranks[&edge.target()]), "every edge points forward")?;
                Refused::unless(order.array_windows().all(|&[earlier, later]| earlier > later || graph.contains_edge(earlier, later)), "ready nodes leave by key")?;
                Ok(digest(order.iter().map(|node| node.index().to_le_bytes())))
            },
        )
        .map(Case::concurrent),
    )
    .chain(
        Case::new(
            medium,
            |count| Id::new("transitive-reduction", "layered", Size::new(count.strict_cast::<u64>(), "nodes")),
            |count| {
                let layers = count / WIDTH;
                let edges = iproduct!(0..count, [(1, 0, false), (1, 1, false), (2, 0, true)])
                    .filter_map(|(node, (depth, step, shortcut))| {
                        (node / WIDTH + depth < layers).then_some((NodeIndex::new(node), NodeIndex::new((node / WIDTH + depth) * WIDTH + (node % WIDTH + step) % WIDTH), shortcut))
                    })
                    .collect::<Vec<_>>();
                Reduction {
                    evaluation: must(evaluation(StableDiGraph::from_edges(edges.iter().map(|&(source, target, _)| (source, target))))),
                    shortcuts: edges.iter().positions(|&(_, _, shortcut)| shortcut).map(EdgeIndex::new).collect(),
                }
            },
            |reduction| redundant(&reduction.evaluation),
            |reduction, found| {
                Refused::unless(found.iter().copied().sorted_unstable().eq(reduction.shortcuts.iter().copied()), "redundant edges are exactly the implied shortcuts")?;
                Ok(digest(reduction.shortcuts.iter().map(|edge| edge.index().to_le_bytes())))
            },
        )
        .map(Case::concurrent),
    )
    .chain(
        Case::new(
            large,
            |count| Id::new("critical-path", "layered", Size::new(count.strict_cast::<u64>(), "nodes")),
            |count| {
                let layers = count / WIDTH;
                let durations = iter::once(2).chain(iter::repeat_n(1, WIDTH - 1)).cycle().take(count).map(|weight| Element::Node { weight });
                let precedences = iproduct!(0..count - WIDTH, [0, 1]).map(|(node, step)| Element::Edge { source: node, target: (node / WIDTH + 1) * WIDTH + (node + step) % WIDTH, weight: () });
                Critical { evaluation: must(evaluation(StableDiGraph::from_elements(durations.chain(precedences)))), makespan: 2 * layers.strict_cast::<i64>(), chain: layers }
            },
            |critical| schedule(&critical.evaluation, |&duration| duration, |_| EnumMap::default(), |&()| Precedence { predecessor: Event::Finish, successor: Event::Start, lag: 0 }, 0, None),
            |critical, scheduled| {
                let Schedule { activities, makespan, .. } = scheduled.as_ref().or_refuse("schedule refused the layered plan")?;
                let zero = activities.iter().filter(|(_, activity)| activity.float[Float::Total] == 0).map(|(node, _)| node.index()).collect::<Vec<_>>();
                Refused::equal(*makespan, critical.makespan, "makespan equals the slot-zero chain")?;
                Refused::unless(zero.len() == critical.chain && zero.iter().all(|index| index % WIDTH == 0), "zero float lies on the slot-zero chain alone")?;
                Ok(digest([makespan.to_le_bytes(), zero.len().to_le_bytes()]))
            },
        )
        .map(Case::concurrent),
    )
    .chain(
        Case::new(
            iproduct!(Component::VARIANTS, large),
            |(&component, count)| Id::new("condensation", component.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
            |(&component, count)| {
                let members = match component {
                    Component::Rings => RING,
                    Component::Whole => count,
                };
                let cyclic = iproduct!(0..count, [1, 3]).map(|(node, step)| (node, node - node % members + (node % members + step) % members));
                let links = (members..count).step_by(members).map(|base| (base - 1, base));
                Condensing { graph: StableDiGraph::from_edges(cyclic.chain(links).map(|(source, target)| (NodeIndex::new(source), NodeIndex::new(target)))), members, components: count / members }
            },
            |condensing| cycles::condensed(&condensing.graph),
            |condensing, condensed| {
                let planted = |node: NodeIndex| node.index() / condensing.members;
                let held = condensed.node_weights().map(|members| members.iter().copied().map(NodeIndex::index).sorted_unstable().collect::<Vec<_>>()).sorted_unstable().collect::<Vec<_>>();
                Refused::equal(held.len(), condensing.components, "one node per planted component")?;
                Refused::unless(held.iter().flatten().copied().eq(0..condensing.graph.node_count()), "components partition the nodes in planted runs")?;
                Refused::unless(held.iter().all(|members| members.len() == condensing.members), "each component holds one planted run")?;
                Refused::equal(condensed.edge_count(), condensing.components - 1, "one edge per link between components")?;
                Refused::unless(
                    condensed.inner().edge_references().all(|edge| {
                        matches!(
                            (condensed.node_weight(edge.source()), condensed.node_weight(edge.target()), condensing.graph.edge_endpoints(*edge.weight())),
                            (Some(source), Some(target), Some((from, to))) if planted(*source.first()) == planted(from) && planted(*target.first()) == planted(to) && planted(from) < planted(to)
                        )
                    }),
                    "each kept edge is the link from one component to the next",
                )?;
                Ok(digest([condensed.node_count(), condensed.edge_count()].map(usize::to_le_bytes)))
            },
        )
        .map(Case::concurrent),
    )
    .chain(Case::per_call(
        medium,
        |count| Id::new("tear", "cyclic", Size::new(count.strict_cast::<u64>(), "nodes")),
        |count| {
            let edges = (0..count)
                .zip(iter::repeat_n(1, CLOSING).chain([0]).cycle())
                .map(|(node, cost)| (node, node - node % RING + (node + 1) % RING, cost))
                .chain((CLOSING..count - 1).step_by(RING).map(|node| (node, node + 1, 2)))
                .map(|(source, target, cost)| (NodeIndex::new(source), NodeIndex::new(target), cost));
            Tearing { graph: StableDiGraph::from_edges(edges), nodes: count, rings: count / RING }
        },
        |tearing| tearing.graph.clone(),
        |_, graph| cycles::tear(graph, |&cost| cost),
        |tearing, torn| {
            let Torn { evaluation, blocks } = torn;
            let cut = blocks.iter().flat_map(|block| &block.torn).collect::<Vec<_>>();
            Refused::equal(evaluation.node_count(), tearing.nodes, "tearing keeps every node")?;
            Refused::unless(!is_cyclic_directed(evaluation.inner()), "the remaining graph is acyclic")?;
            Refused::equal(cut.len(), tearing.rings, "one torn edge per ring")?;
            Refused::unless(cut.iter().all(|&&(source, target, cost)| cost == 0 && source.index() == target.index() + CLOSING), "each torn edge closes its ring")?;
            Ok(digest([cut.len(), evaluation.edge_count()].map(usize::to_le_bytes)))
        },
    ))
    .chain(
        Case::new(
            [20_usize, 2_000],
            |count| Id::new("simple-cycles", "planted", Size::new(count.strict_cast::<u64>(), "nodes")),
            |count| {
                let rings = count / CYCLE;
                let offsets = (0..CYCLE).map(|offset| (offset, (offset + 1) % CYCLE)).chain([(0, 2), (CYCLE - 1, CYCLE)]);
                let edges = iproduct!(0..rings, offsets)
                    .filter(|&(ring, (_, target))| ring + 1 < rings || target < CYCLE)
                    .map(|(ring, (source, target))| (NodeIndex::new(ring * CYCLE + source), NodeIndex::new(ring * CYCLE + target)));
                Planted { graph: StableDiGraph::from_edges(edges), cycles: 2 * rings }
            },
            |planted| cycles::simple(&planted.graph).collect::<Vec<_>>(),
            |planted, found| {
                Refused::equal(found.len(), planted.cycles, "planted cycle count")?;
                Refused::unless(found.iter().flat_map(|cycle| cycle.iter().circular_tuple_windows()).all(|(&from, &to)| planted.graph.contains_edge(from, to)), "each cycle follows graph edges")?;
                Ok(digest(found.iter().map(Vec::len).sorted_unstable().map(usize::to_le_bytes)))
            },
        )
        .map(Case::concurrent),
    )
}
