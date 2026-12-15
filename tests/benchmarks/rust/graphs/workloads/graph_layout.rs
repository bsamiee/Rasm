use core::iter;
use std::collections::BTreeSet;

use criterion::Throughput;
use itertools::{Either, Itertools as _, iproduct};
use kurbo::Rect;
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use petgraph::visit::{EdgeRef as _, IntoEdgeReferences as _};
use quick_xml::Reader;
use quick_xml::events::{BytesStart, Event};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_graph_layout::{Drawing, Extent, Format, Node, force, layered, write};
use strum::{IntoStaticStr, VariantArray};
use uom::si::f64::Length;
use uom::si::length::point_computer;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Ranking {
    Aligned,
    Scrambled,
}

impl Ranking {
    fn graph(self, count: usize) -> StableDiGraph<(), ()> {
        let width = count / 10;
        StableDiGraph::from_edges((0..count - width).flat_map(|node| {
            let (next, slot) = ((node / width + 1) * width, node % width);
            let neighbor = (slot + 1 < width).then_some(slot + 1);
            let mirrored = match self {
                Self::Aligned => None,
                Self::Scrambled => Some(width - 1 - slot).filter(|target| *target != slot && Some(*target) != neighbor),
            };
            [Some(slot), neighbor, mirrored].into_iter().flatten().map(move |target| (NodeIndex::new(node), NodeIndex::new(next + target)))
        }))
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Syntax {
    Graphml,
    Dot,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLUSTER: usize = 10;
const EPSILON: f64 = 1.0e-7;
const FRAME: kurbo::Size = kurbo::Size::new(24.0, 16.0);

// --- [MODELS] --------------------------------------------------------------------------

struct Layout {
    graph: StableDiGraph<(), ()>,
    extent: Extent,
}

struct Exported {
    nodes: BTreeSet<usize>,
    edges: Vec<(usize, usize)>,
    drawing: Drawing<(), ()>,
    syntax: Syntax,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn disjoint(drawing: &Drawing<(), ()>) -> bool {
    let frames = drawing.graph.node_weights().map(|placed| placed.frame).sorted_unstable_by(|left, right| left.x0.total_cmp(&right.x0)).collect::<Vec<_>>();
    frames
        .iter()
        .enumerate()
        .all(|(index, frame)| frames.iter().skip(index + 1).take_while(|other| other.x0 < frame.x1 - EPSILON).all(|other| other.y0 >= frame.y1 - EPSILON || other.y1 <= frame.y0 + EPSILON))
}

fn geometry(drawing: &Drawing<(), ()>) -> u64 {
    digest(iter::once(drawing.canvas).chain(drawing.graph.node_weights().map(|placed| placed.frame)).flat_map(|Rect { x0, y0, x1, y1 }| [x0, y0, x1, y1]).map(|value| value.to_bits().to_le_bytes()))
}

fn graphml(bytes: &[u8]) -> Result<(BTreeSet<usize>, Vec<(usize, usize)>), Refused> {
    let mut reader = Reader::from_reader(bytes);
    let tags = iter::from_fn(|| match reader.read_event() {
        Ok(Event::Eof) => None,
        event => Some(event),
    })
    .filter_map(|event| match event {
        Ok(Event::Start(tag) | Event::Empty(tag)) => Some(Ok(tag)),
        Ok(_) => None,
        Err(error) => Some(Err(error)),
    })
    .collect::<Result<Vec<_>, _>>()
    .or_refuse("GraphML document")?;
    let index = |tag: &BytesStart<'_>, key: &str| {
        tag.try_get_attribute(key)
            .or_refuse("GraphML attribute")?
            .or_refuse("GraphML attribute missing")?
            .value
            .strip_prefix('n')
            .or_refuse("GraphML node prefix")?
            .parse::<usize>()
            .or_refuse("GraphML node index")
    };
    let named = |name: &'static str| tags.iter().filter(move |tag| tag.name().as_ref() == name);
    Ok((
        named("node").map(|tag| index(tag, "id")).collect::<Result<BTreeSet<_>, _>>()?,
        named("edge").map(|tag| Ok((index(tag, "source")?, index(tag, "target")?))).collect::<Result<Vec<_>, Refused>>()?.into_iter().sorted_unstable().collect(),
    ))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let sizes = [50_usize, 5_000];
    let ranked = iproduct!(Ranking::VARIANTS, sizes).map(|(&ranking, count)| {
        Case::per_call(
            Id::new("layered-layout", ranking.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
            Throughput::Elements(count.strict_cast::<u64>()),
            move || Layout { graph: ranking.graph(count), extent: must(Extent::try_new(FRAME)) },
            |ranked| ranked.graph.clone(),
            |&Layout { extent, .. }, graph| layered::layout(&layered::Options { .. }, &mut dugong::NoopWorkControl, |_, ()| Node { extent, .. }, |_, ()| layered::Edge { .. }, graph),
            |ranked, drawn| {
                let drawing = drawn.as_ref().or_refuse("layered layout refused the graph")?;
                Refused::equal(drawing.graph.node_count(), ranked.graph.node_count(), "layout keeps every node")?;
                Refused::unless(ranked.graph.edge_references().all(|edge| drawing.graph[edge.source()].frame.y1 < drawing.graph[edge.target()].frame.y0), "every edge points down")?;
                Refused::unless(disjoint(drawing), "node frames do not overlap")?;
                Ok(geometry(drawing))
            },
        )
    });

    let clustered = sizes.into_iter().map(|count| {
        Case::per_call(
            Id::new("force-layout", "clustered", Size::new(count.strict_cast::<u64>(), "nodes")),
            Throughput::Elements(count.strict_cast::<u64>()),
            move || {
                let clusters = count / CLUSTER;
                let graph = StableDiGraph::from_edges(
                    (0..clusters)
                        .flat_map(|cluster| {
                            let base = cluster * CLUSTER;
                            (0..CLUSTER)
                                .flat_map(move |member| [(base + member, base + (member + 1) % CLUSTER), (base + member, base + (member + 2) % CLUSTER)])
                                .chain([(base, ((cluster + 1) % clusters) * CLUSTER)])
                        })
                        .map(|(source, target)| (NodeIndex::new(source), NodeIndex::new(target))),
                );
                Layout { graph, extent: must(Extent::try_new(FRAME)) }
            },
            |clustered| clustered.graph.clone(),
            |&Layout { extent, .. }, graph| force::layout(&force::Options { .. }, &mut manatee::NoopWorkControl, |_, ()| Node { extent, .. }, |_, ()| force::Edge { .. }, graph),
            |clustered, drawn| {
                let drawing = drawn.as_ref().or_refuse("force layout refused the graph")?;
                Refused::equal(drawing.graph.node_count(), clustered.graph.node_count(), "layout keeps every node")?;
                Refused::unless(disjoint(drawing), "node frames do not overlap")?;
                Ok(geometry(drawing))
            },
        )
    });

    let exported = iproduct!(Syntax::VARIANTS, sizes).map(|(&syntax, count)| {
        Case::new(
            Id::new("layout-export", syntax.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
            Throughput::Elements(count.strict_cast::<u64>()),
            move || {
                let extent = must(Extent::try_new(FRAME));
                let drawing = must(layered::layout(&layered::Options { .. }, &mut dugong::NoopWorkControl, |_, ()| Node { extent, .. }, |_, ()| layered::Edge { .. }, Ranking::Aligned.graph(count)));
                Exported {
                    nodes: drawing.graph.node_indices().map(NodeIndex::index).collect(),
                    edges: drawing.graph.edge_references().map(|edge| (edge.source().index(), edge.target().index())).sorted_unstable().collect(),
                    drawing,
                    syntax,
                }
            },
            |exported| {
                let mut bytes = Vec::new();
                write(
                    match exported.syntax {
                        Syntax::Graphml => Format::GraphMl,
                        Syntax::Dot => Format::Dot(Length::new::<point_computer>(1.0)),
                    },
                    |&()| Vec::new(),
                    |&()| Vec::new(),
                    &exported.drawing,
                    &mut bytes,
                )
                .map(|()| bytes)
            },
            |exported, written| {
                let bytes = written.as_ref().or_refuse("export refused the drawing")?;
                let (nodes, edges) = match exported.syntax {
                    Syntax::Graphml => graphml(bytes)?,
                    Syntax::Dot => {
                        let (edges, nodes): (Vec<_>, Vec<_>) = core::str::from_utf8(bytes)
                            .or_refuse("DOT text")?
                            .lines()
                            .filter_map(|line| line.trim().split_once(" ["))
                            .map(|(head, _)| head)
                            .filter(|&head| head != "graph")
                            .partition_map(|head| match head.split_once(" -> ") {
                                Some(ends) => Either::Left(ends),
                                None => Either::Right(head),
                            });
                        (
                            nodes.into_iter().map(|head| head.parse::<usize>().or_refuse("DOT node index")).collect::<Result<BTreeSet<_>, _>>()?,
                            edges
                                .into_iter()
                                .map(|(source, target)| Ok((source.parse::<usize>().or_refuse("DOT source index")?, target.parse::<usize>().or_refuse("DOT target index")?)))
                                .collect::<Result<Vec<_>, Refused>>()?
                                .into_iter()
                                .sorted_unstable()
                                .collect(),
                        )
                    }
                };
                Refused::unless(nodes == exported.nodes && edges == exported.edges, "the parsed graph equals the drawn graph")?;
                Ok(digest([bytes]))
            },
        )
        .concurrent()
    });

    ranked.chain(clustered).chain(exported)
}
