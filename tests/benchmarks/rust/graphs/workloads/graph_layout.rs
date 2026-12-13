use core::{iter, mem};
use std::collections::BTreeSet;

use itertools::{Either, Itertools as _, iproduct};
use kurbo::Rect;
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use petgraph::visit::{EdgeRef as _, IntoEdgeReferences as _};
use quick_xml::Reader;
use quick_xml::events::{BytesStart, Event};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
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
        let width = count / RANKS;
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

impl Syntax {
    fn format(self) -> Format {
        match self {
            Self::Graphml => Format::GraphMl,
            Self::Dot => Format::Dot(Length::new::<point_computer>(1.0)),
        }
    }

    fn parsed(self, bytes: &[u8]) -> Option<(BTreeSet<usize>, Vec<(usize, usize)>)> {
        match self {
            Self::Graphml => graphml(bytes),
            Self::Dot => dot(bytes),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const RANKS: usize = 10;
const CLUSTER: usize = 10;
const EPSILON: f64 = 1.0e-7;
const FRAME: kurbo::Size = kurbo::Size::new(24.0, 16.0);

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone)]
struct Ranked {
    graph: StableDiGraph<(), ()>,
    extent: Extent,
    nodes: usize,
    edges: Vec<(NodeIndex, NodeIndex)>,
}

impl Ranked {
    fn new(ranking: Ranking, count: usize) -> Self {
        let graph = ranking.graph(count);
        Self { nodes: graph.node_count(), edges: graph.edge_references().map(|edge| (edge.source(), edge.target())).collect(), extent: must(Extent::try_new(FRAME)), graph }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [500, 5_000];
        iproduct!(Ranking::VARIANTS, SIZES).map(|(&ranking, count)| {
            Case::mutating(
                Id::new("layered-layout", ranking.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::new(ranking, count),
                |ranked| {
                    let extent = ranked.extent;
                    layered::layout(&layered::Options { .. }, &mut dugong::NoopWorkControl, |_, ()| Node { extent, .. }, |_, ()| layered::Edge { .. }, mem::take(&mut ranked.graph))
                },
                |ranked, drawn| {
                    let drawing = drawn.as_ref().or_refuse("layered layout refused the graph")?;
                    Refused::equal(drawing.graph.node_count(), ranked.nodes, "layout keeps every node")?;
                    Refused::unless(ranked.edges.iter().all(|&(source, target)| drawing.graph[source].frame.y1 < drawing.graph[target].frame.y0), "every edge points down")?;
                    Refused::unless(disjoint(drawing), "node frames do not overlap")?;
                    Ok(geometry(drawing))
                },
            )
        })
    }
}

#[derive(Clone)]
struct Clustered {
    graph: StableDiGraph<(), ()>,
    extent: Extent,
    nodes: usize,
}

impl Clustered {
    fn new(count: usize) -> Self {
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
        Self { nodes: graph.node_count(), extent: must(Extent::try_new(FRAME)), graph }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [500, 5_000];
        SIZES.into_iter().map(|count| {
            Case::mutating(
                Id::new("force-layout", "clustered", Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::new(count),
                |clustered| {
                    let extent = clustered.extent;
                    force::layout(&force::Options { .. }, &mut manatee::NoopWorkControl, |_, ()| Node { extent, .. }, |_, ()| force::Edge { .. }, mem::take(&mut clustered.graph))
                },
                |clustered, drawn| {
                    let drawing = drawn.as_ref().or_refuse("force layout refused the graph")?;
                    Refused::equal(drawing.graph.node_count(), clustered.nodes, "layout keeps every node")?;
                    Refused::unless(disjoint(drawing), "node frames do not overlap")?;
                    Ok(geometry(drawing))
                },
            )
        })
    }
}

struct Exported {
    drawing: Drawing<(), ()>,
    syntax: Syntax,
    nodes: BTreeSet<usize>,
    edges: Vec<(usize, usize)>,
}

impl Exported {
    fn new(syntax: Syntax, count: usize) -> Self {
        let extent = must(Extent::try_new(FRAME));
        let drawing = must(layered::layout(&layered::Options { .. }, &mut dugong::NoopWorkControl, |_, ()| Node { extent, .. }, |_, ()| layered::Edge { .. }, Ranking::Aligned.graph(count)));
        Self {
            nodes: drawing.graph.node_indices().map(|node| node.index()).collect(),
            edges: drawing.graph.edge_references().map(|edge| (edge.source().index(), edge.target().index())).sorted_unstable().collect(),
            drawing,
            syntax,
        }
    }

    fn cases() -> impl Iterator<Item = Case> {
        const SIZES: [usize; 2] = [500, 5_000];
        iproduct!(Syntax::VARIANTS, SIZES).map(|(&syntax, count)| {
            Case::new(
                Id::new("layout-export", syntax.into(), Size::new(count.strict_cast::<u64>(), "nodes")),
                Throughput::Elements(count.strict_cast::<u64>()),
                move || Self::new(syntax, count),
                |exported| {
                    let mut bytes = Vec::new();
                    write(exported.syntax.format(), |&()| Vec::new(), |&()| Vec::new(), &exported.drawing, &mut bytes).map(|()| bytes)
                },
                |exported, written| {
                    let bytes = written.as_ref().or_refuse("export refused the drawing")?;
                    let (nodes, edges) = exported.syntax.parsed(bytes).or_refuse("export parses back")?;
                    Refused::unless(nodes == exported.nodes && edges == exported.edges, "the parsed graph equals the drawn graph")?;
                    Ok(digest([bytes]))
                },
            )
        })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn disjoint(drawing: &Drawing<(), ()>) -> bool {
    let frames = drawing.graph.node_weights().map(|placed| placed.frame).sorted_unstable_by(|left, right| left.x0.total_cmp(&right.x0)).collect::<Vec<_>>();
    frames.iter().enumerate().all(|(index, frame)| {
        frames.iter().skip(index + 1).take_while(|other| other.x0 < frame.x1 - EPSILON).all(|other| other.y0 >= frame.y1 - EPSILON || other.y1 <= frame.y0 + EPSILON)
    })
}

fn geometry(drawing: &Drawing<(), ()>) -> u64 {
    digest(iter::once(drawing.canvas).chain(drawing.graph.node_weights().map(|placed| placed.frame)).flat_map(|Rect { x0, y0, x1, y1 }| [x0, y0, x1, y1]).map(|value| value.to_bits().to_le_bytes()))
}

fn graphml(bytes: &[u8]) -> Option<(BTreeSet<usize>, Vec<(usize, usize)>)> {
    let mut reader = Reader::from_reader(bytes);
    let tags = iter::from_fn(|| match reader.read_event() {
        Ok(Event::Start(tag) | Event::Empty(tag)) => Some(Some(tag)),
        Ok(Event::Eof) | Err(_) => None,
        Ok(_) => Some(None),
    })
    .flatten()
    .collect::<Vec<_>>();
    let index = |tag: &BytesStart<'_>, key: &str| tag.try_get_attribute(key).ok().flatten().and_then(|attribute| core::str::from_utf8(&attribute.value).ok()?.strip_prefix('n')?.parse::<usize>().ok());
    let named = |name: &'static [u8]| tags.iter().filter(move |tag| tag.name().as_ref() == name);
    Some((
        named(b"node").map(|tag| index(tag, "id")).collect::<Option<BTreeSet<_>>>()?,
        named(b"edge").map(|tag| index(tag, "source").zip(index(tag, "target"))).collect::<Option<Vec<_>>>()?.into_iter().sorted_unstable().collect(),
    ))
}

fn dot(bytes: &[u8]) -> Option<(BTreeSet<usize>, Vec<(usize, usize)>)> {
    let (edges, nodes): (Vec<_>, Vec<_>) = core::str::from_utf8(bytes)
        .ok()?
        .lines()
        .filter_map(|line| line.trim().split_once(" ["))
        .map(|(head, _)| head)
        .filter(|&head| head != "graph")
        .partition_map(|head| match head.split_once(" -> ") {
            Some(ends) => Either::Left(ends),
            None => Either::Right(head),
        });
    Some((
        nodes.into_iter().map(|head| head.parse::<usize>().ok()).collect::<Option<BTreeSet<_>>>()?,
        edges.into_iter().map(|(source, target)| source.parse::<usize>().ok().zip(target.parse::<usize>().ok())).collect::<Option<Vec<_>>>()?.into_iter().sorted_unstable().collect(),
    ))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> { Ranked::cases().chain(Clustered::cases()).chain(Exported::cases()) }
