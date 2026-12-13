use core::cmp::Reverse;
use core::iter;
use std::collections::{BTreeSet, HashMap};

use enum_map::EnumMap;
use itertools::{Itertools as _, iproduct};
use petgraph::Direction;
use petgraph::acyclic::Acyclic;
use petgraph::algo::is_cyclic_directed;
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableDiGraph};
use petgraph::visit::{Dfs, EdgeRef as _, IntoEdgeReferences as _, Visitable as _, Walker as _};
use rasm_bench::{Allocation, Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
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

impl Rewiring {
    const fn rewired(self) -> (Inputs, [[usize; 2]; 2], usize) {
        match self {
            Self::Acyclic => (Inputs::Extend, [[0, 1], [0, 2]], 0),
            Self::Replace => (Inputs::Replace, [[2, 1], [0, 2]], 1),
        }
    }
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
                let width = count / 5;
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

    fn seeds(self, count: usize) -> Vec<NodeIndex> {
        match self {
            Self::Wave => (0..count / 5).map(NodeIndex::new).collect(),
            Self::Chain => vec![NodeIndex::new(0)],
        }
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Component {
    Rings,
    Whole,
}

impl Component {
    const fn members(self, count: usize) -> usize {
        match self {
            Self::Rings => RING,
            Self::Whole => count,
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const WIDTH: usize = 10;
const RING: usize = 10;
const CLOSING: usize = RING - 1;
const CYCLE: usize = 5;
const PRECEDENCE: Precedence<i64> = Precedence { predecessor: Event::Finish, successor: Event::Start, lag: 0 };

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone)]
struct Wiring {
    evaluation: Acyclic<StableDiGraph<(), ()>>,
    edges: Vec<(NodeIndex, NodeIndex)>,
    inputs: Inputs,
    replaced: usize,
}

impl Wiring {
    fn new(rewiring: Rewiring, count: usize) -> Self {
        let (inputs, offsets, replaced) = rewiring.rewired();
        let node = |block: usize, offset: usize| NodeIndex::new(3 * block + offset);
        let blocks = count / 2;
        Self {
            evaluation: must(evaluation(StableDiGraph::from_edges((0..blocks).map(|block| (node(block, 1), node(block, 2)))))),
            edges: (0..blocks).flat_map(|block| offsets.map(|[source, target]| (node(block, source), node(block, target)))).collect(),
            inputs,
            replaced: blocks * replaced,
        }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [1_000, 100_000];
        iproduct!(Rewiring::VARIANTS, SIZES).map(|(&rewiring, count)| {
            Case::mutating(
                Id::new("connect", rewiring.into(), Size::new(count.strict_cast::<u64>(), "edges")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::new(rewiring, count),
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
        })
    }
}

struct Invalidation {
    reachable: Vec<NodeIndex>,
    evaluation: Acyclic<StableDiGraph<(), ()>>,
    seeds: Vec<NodeIndex>,
}

impl Invalidation {
    fn new(spread: Spread, count: usize) -> Self {
        let graph = spread.graph(count);
        let seeds = spread.seeds(count);
        Self { reachable: Dfs::from_parts(seeds.clone(), graph.visit_map()).iter(&graph).sorted_unstable().collect(), evaluation: must(evaluation(graph)), seeds }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [1_000, 100_000];
        iproduct!(Spread::VARIANTS, SIZES).map(|(&spread, count)| {
            Case::new(
                Id::new("invalidation", spread.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::new(spread, count),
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
            .allocating(Allocation::Bounded { blocks: 32 + 8 * count, bytes: 2048 + 384 * count })
            .concurrent()
        })
    }
}

struct Ordering {
    evaluation: Acyclic<StableDiGraph<(), ()>>,
    nodes: usize,
}

impl Ordering {
    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [1_000, 100_000];
        iproduct!(Spread::VARIANTS, SIZES).map(|(&spread, count)| {
            Case::new(
                Id::new("topological-order", spread.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self { evaluation: must(evaluation(spread.graph(count))), nodes: count },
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
            .concurrent()
        })
    }
}

struct Reduction {
    evaluation: Acyclic<StableDiGraph<(), ()>>,
    shortcuts: Vec<EdgeIndex>,
}

impl Reduction {
    fn layered(count: usize) -> Self {
        let layers = count / WIDTH;
        let edges = (0..count)
            .flat_map(|node| {
                let (layer, slot) = (node / WIDTH, node % WIDTH);
                let at = |depth: usize, column: usize| (layer + depth < layers).then_some(NodeIndex::new((layer + depth) * WIDTH + column));
                [(at(1, slot), false), (at(1, (slot + 1) % WIDTH), false), (at(2, slot), true)]
                    .into_iter()
                    .filter_map(move |(reached, shortcut)| reached.map(|target| (NodeIndex::new(node), target, shortcut)))
            })
            .collect::<Vec<_>>();
        Self {
            evaluation: must(evaluation(StableDiGraph::from_edges(edges.iter().map(|&(source, target, _)| (source, target))))),
            shortcuts: edges.iter().positions(|&(_, _, shortcut)| shortcut).map(EdgeIndex::new).collect(),
        }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [100, 10_000];
        SIZES.into_iter().map(|count| {
            Case::new(
                Id::new("transitive-reduction", "layered", Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::layered(count),
                |reduction| redundant(&reduction.evaluation),
                |reduction, found| {
                    Refused::unless(found.iter().copied().sorted_unstable().eq(reduction.shortcuts.iter().copied()), "redundant edges are exactly the implied shortcuts")?;
                    Ok(digest(reduction.shortcuts.iter().map(|edge| edge.index().to_le_bytes())))
                },
            )
            .concurrent()
        })
    }
}

struct Critical {
    evaluation: Acyclic<StableDiGraph<i64, ()>>,
    makespan: i64,
    chain: usize,
}

impl Critical {
    fn layered(count: usize) -> Self {
        let layers = count / WIDTH;
        let graph = StableDiGraph::<(), ()>::from_edges((0..count - WIDTH).flat_map(|node| {
            let next = (node / WIDTH + 1) * WIDTH;
            [next + node % WIDTH, next + (node + 1) % WIDTH].map(|target| (NodeIndex::new(node), NodeIndex::new(target)))
        }));
        Self {
            evaluation: must(evaluation(graph.map(
                |node, ()| match node.index() % WIDTH {
                    0 => 2,
                    _ => 1,
                },
                |_, ()| (),
            ))),
            makespan: 2 * layers.strict_cast::<i64>(),
            chain: layers,
        }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [1_000, 100_000];
        SIZES.into_iter().map(|count| {
            Case::new(
                Id::new("critical-path", "layered", Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::layered(count),
                |critical| schedule(&critical.evaluation, |&duration| duration, |_| EnumMap::default(), |&()| PRECEDENCE, 0, None),
                |critical, scheduled| {
                    let Schedule { activities, makespan, .. } = scheduled.as_ref().or_refuse("schedule refused the layered plan")?;
                    let zero = activities.iter().filter(|(_, activity)| activity.float[Float::Total] == 0).map(|(node, _)| node.index()).collect::<Vec<_>>();
                    Refused::equal(*makespan, critical.makespan, "makespan equals the slot-zero chain")?;
                    Refused::unless(zero.len() == critical.chain && zero.iter().all(|index| index % WIDTH == 0), "zero float lies on the slot-zero chain alone")?;
                    Ok(digest([makespan.to_le_bytes(), zero.len().to_le_bytes()]))
                },
            )
            .concurrent()
        })
    }
}

struct Tearing {
    graph: StableDiGraph<(), u8>,
    nodes: usize,
    rings: usize,
}

impl Tearing {
    fn rings(count: usize) -> Self {
        let edges = (0..count)
            .map(|node| match node % RING {
                CLOSING => (node, node - CLOSING, 0),
                _ => (node, node + 1, 1),
            })
            .chain((CLOSING..count - 1).step_by(RING).map(|node| (node, node + 1, 2)))
            .map(|(source, target, cost)| (NodeIndex::new(source), NodeIndex::new(target), cost));
        Self { graph: StableDiGraph::from_edges(edges), nodes: count, rings: count / RING }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [100, 10_000];
        SIZES.into_iter().map(|count| {
            Case::per_call(
                Id::new("tear", "cyclic", Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::rings(count),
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
            )
        })
    }
}

struct Condensing {
    graph: StableDiGraph<(), ()>,
    members: usize,
    components: usize,
}

impl Condensing {
    fn new(component: Component, count: usize) -> Self {
        let members = component.members(count);
        let cyclic = (0..count).flat_map(|node| {
            let (base, offset) = (node - node % members, node % members);
            [1, 3].map(|step| (node, base + (offset + step) % members))
        });
        let links = (members..count).step_by(members).map(|base| (base - 1, base));
        Self { graph: StableDiGraph::from_edges(cyclic.chain(links).map(|(source, target)| (NodeIndex::new(source), NodeIndex::new(target)))), members, components: count / members }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [1_000, 100_000];
        iproduct!(Component::VARIANTS, SIZES).map(|(&component, count)| {
            Case::new(
                Id::new("condensation", component.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::new(component, count),
                |condensing| cycles::condensed(&condensing.graph),
                |condensing, condensed| {
                    let planted = |node: NodeIndex| node.index() / condensing.members;
                    let held = condensed.node_weights().map(|members| members.iter().map(|node| node.index()).sorted_unstable().collect::<Vec<_>>()).sorted_unstable().collect::<Vec<_>>();
                    Refused::equal(held.len(), condensing.components, "one node per planted component")?;
                    Refused::unless(held.iter().flatten().copied().eq(0..condensing.graph.node_count()), "components partition the nodes in planted runs")?;
                    Refused::unless(held.iter().all(|members| members.len() == condensing.members), "each component holds one planted run")?;
                    Refused::equal(condensed.edge_count(), condensing.components - 1, "one edge per link between components")?;
                    Refused::unless(
                        condensed.inner().edge_references().all(|edge| {
                            let [source, target] = [edge.source(), edge.target()].map(|node| condensed.node_weight(node).map(|members| planted(*members.first())));
                            condensing.graph.edge_endpoints(*edge.weight()).is_some_and(|(from, to)| source == Some(planted(from)) && target == Some(planted(to)) && planted(from) < planted(to))
                        }),
                        "each kept edge is the link from one component to the next",
                    )?;
                    Ok(digest([condensed.node_count(), condensed.edge_count()].map(usize::to_le_bytes)))
                },
            )
            .concurrent()
        })
    }
}

struct Planted {
    graph: StableDiGraph<(), ()>,
    cycles: usize,
}

impl Planted {
    fn rings(count: usize) -> Self {
        let rings = count / CYCLE;
        let edges = (0..rings).flat_map(|ring| {
            let base = ring * CYCLE;
            (0..CYCLE).map(move |offset| (base + offset, base + (offset + 1) % CYCLE)).chain([(base, base + 2)]).chain((ring + 1 < rings).then_some((base + CYCLE - 1, base + CYCLE)))
        });
        Self { graph: StableDiGraph::from_edges(edges.map(|(source, target)| (NodeIndex::new(source), NodeIndex::new(target)))), cycles: 2 * rings }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [20, 2_000];
        SIZES.into_iter().map(|count| {
            Case::new(
                Id::new("simple-cycles", "planted", Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::rings(count),
                |planted| cycles::simple(&planted.graph).collect::<Vec<_>>(),
                |planted, found| {
                    Refused::equal(found.len(), planted.cycles, "planted cycle count")?;
                    Refused::unless(found.iter().all(|cycle| cycle.iter().circular_tuple_windows().all(|(&from, &to)| planted.graph.contains_edge(from, to))), "each cycle follows graph edges")?;
                    Ok(digest(found.iter().map(Vec::len).sorted_unstable().map(usize::to_le_bytes)))
                },
            )
            .concurrent()
        })
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    Wiring::cases().chain(Invalidation::cases()).chain(Ordering::cases()).chain(Reduction::cases()).chain(Critical::cases()).chain(Condensing::cases()).chain(Tearing::cases()).chain(Planted::cases())
}
