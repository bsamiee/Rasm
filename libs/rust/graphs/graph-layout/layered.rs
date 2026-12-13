use core::fmt::NumBuffer;
use core::iter;
use std::collections::{BTreeMap, HashMap};

use dugong::graphlib::{Graph, GraphOptions};
use dugong::{EdgeLabel, GraphLabel, LabelPos, NodeLabel, RankDir, WorkControl};
use itertools::Itertools as _;
use kurbo::{BezPath, Line, Point, Rect, Shape as _, Size, Vec2};
use petgraph::EdgeType;
use petgraph::graph::GraphIndex;
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableGraph};
use petgraph::visit::NodeIndexable as _;
use typed_floats::tf64::PositiveFinite;

use crate::{CurveStyle, Drawing, Extent, Hierarchy, Interpolation, LayoutError, Node, crossing, drawn, hierarchy, is_cluster, linked, nesting, non_cluster, offsets, outline, path, route, titled};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
#[display(rename_all = "kebab-case")]
pub enum Ranker {
    NetworkSimplex,
    TightTree,
    LongestPath,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Acyclicer {
    #[display("dfs")]
    DepthFirst,
    #[display("greedy")]
    Greedy,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Align {
    #[display("ul")]
    UpLeft,
    #[display("ur")]
    UpRight,
    #[display("dl")]
    DownLeft,
    #[display("dr")]
    DownRight,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Options {
    pub rankdir: Option<RankDir> = None,
    pub nodesep: Option<PositiveFinite> = None,
    pub ranksep: Option<PositiveFinite> = None,
    pub edgesep: Option<PositiveFinite> = None,
    pub marginx: Option<PositiveFinite> = None,
    pub marginy: Option<PositiveFinite> = None,
    pub ranker: Option<Ranker> = None,
    pub acyclicer: Option<Acyclicer> = None,
    pub align: Option<Align> = None,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Label {
    pub extent: Extent,
    pub labelpos: Option<LabelPos> = None,
    pub labeloffset: Option<PositiveFinite> = None,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Edge {
    pub label: Option<Label> = None,
    pub minlen: usize = 1,
    pub weight: u32 = 1,
    pub interpolation: Interpolation = Interpolation::Basis,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn layout<N, E, Ty>(
    options: &Options,
    work: &mut dyn WorkControl,
    node: impl Fn(NodeIndex, &N) -> Node,
    edge: impl Fn(EdgeIndex, &E) -> Edge,
    graph: StableGraph<N, E, Ty>,
) -> Result<Drawing<N, E, Ty>, LayoutError>
where
    Ty: EdgeType,
{
    fn id(index: impl GraphIndex) -> String { index.index().to_string() }
    let Options { rankdir, nodesep, ranksep, edgesep, marginx, marginy, ranker, acyclicer, align } = *options;
    let Hierarchy { nodes, edges, parents, titles } = hierarchy(&graph, node, edge, iter::empty(), iter::empty())?;
    let (ranked, direct): (Vec<_>, Vec<_>) = edges.into_iter().partition(|&(_, source, target, _)| linked(&parents, source, target));
    let non_cluster = non_cluster(&graph, &parents, ranked.iter().flat_map(|&(_, source, target, _)| [source, target]));
    let title_ids = iter::zip(titles.keys(), graph.node_bound()..).map(|(&cluster, title)| (cluster, title.to_string())).collect::<BTreeMap<_, _>>();
    let mut layered = Graph::<NodeLabel, EdgeLabel, GraphLabel>::new(GraphOptions { multigraph: true, compound: true, directed: true });
    let defaults = GraphLabel::default();
    layered.set_graph(GraphLabel {
        rankdir: rankdir.unwrap_or(defaults.rankdir),
        nodesep: nodesep.map_or(defaults.nodesep, f64::from),
        ranksep: ranksep.map_or(defaults.ranksep, f64::from),
        edgesep: edgesep.map_or(defaults.edgesep, f64::from),
        marginx: marginx.map_or(defaults.marginx, f64::from),
        marginy: marginy.map_or(defaults.marginy, f64::from),
        align: align.as_ref().map(ToString::to_string),
        ranker: ranker.as_ref().map(ToString::to_string),
        acyclicer: acyclicer.as_ref().map(ToString::to_string),
        ..defaults
    });
    nodes.iter().for_each(|(&index, &Node { extent, .. })| {
        let Size { width, height } = if is_cluster(&parents, index) { Size::ZERO } else { extent.into_inner() };
        layered.set_node(id(index), NodeLabel { width, height, ..NodeLabel::default() });
    });
    iter::zip(titles.values(), title_ids.values()).for_each(|(extent, title)| {
        let Size { width, height } = extent.into_inner();
        layered.set_node(title.as_str(), NodeLabel { width, height, ..NodeLabel::default() });
    });
    let assignments = parents
        .all_edges()
        .map(|(child, parent, ())| (id(child), id(parent)))
        .chain(title_ids.iter().map(|(&cluster, title)| (title.clone(), id(cluster))))
        .filter_map(|(child, parent)| layered.node_ix(&child).zip(layered.node_ix(&parent)))
        .collect::<Vec<_>>();
    layered.try_set_unparented_parents_ix(&assignments)?;
    titled(&nodes, &parents, &titles).filter_map(|((cluster, _), (member, _))| title_ids.get(&cluster).map(|title| (title, title_ids.get(&member).cloned().unwrap_or_else(|| id(member))))).for_each(
        |(title, member)| {
            layered.set_edge_with_label(title.as_str(), member, EdgeLabel { weight: 1.0, ..EdgeLabel::default() });
        },
    );
    let edge_label = |Label { extent, labelpos, labeloffset }: Label| {
        let (Size { width, height }, edge_defaults) = (extent.into_inner(), EdgeLabel::default());
        EdgeLabel { width, height, labelpos: labelpos.unwrap_or(edge_defaults.labelpos), labeloffset: labeloffset.map_or(edge_defaults.labeloffset, f64::from), ..edge_defaults }
    };
    ranked.iter().for_each(|&(index, source, target, Edge { label, minlen, weight, .. })| {
        layered.set_edge_named(id(non_cluster(source)), id(non_cluster(target)), Some(id(index)), Some(EdgeLabel { minlen, weight: f64::from(weight), ..label.map_or_default(edge_label) }));
    });
    dugong::layout_controlled(&mut layered, work)?;
    let canvas = Size::new(layered.graph().width, layered.graph().height).to_rect();
    let placed = |name: &str| layered.node(name).and_then(|label| label.x.zip(label.y).map(|center| Rect::from_center_size(center, (label.width, label.height))));
    let frames = nodes
        .keys()
        .filter_map(|&index| placed(index.index().format_into(&mut NumBuffer::new())).map(|frame| (index, (frame, title_ids.get(&index).and_then(|title| placed(title))))))
        .collect::<HashMap<_, _>>();
    let shaped = |member: NodeIndex| frames.get(&member).zip(nodes.get(&member)).map(|(&(frame, _), &Node { shape, .. })| (frame, shape));
    let beside = |rect: Rect, label: &EdgeLabel| {
        let shift = match layered.graph().rankdir {
            RankDir::TB | RankDir::BT => Vec2::new(label.labeloffset + rect.width() / 2.0, 0.0),
            RankDir::LR | RankDir::RL => Vec2::new(0.0, label.labeloffset + rect.height() / 2.0),
        };
        rect + match label.labelpos {
            LabelPos::C => Vec2::ZERO,
            LabelPos::L => -shift,
            LabelPos::R => shift,
        }
    };
    let spread = offsets(layered.graph().edgesep, &direct);
    let clipped = |points: &[Point], source: &BezPath, target: &BezPath| {
        let crossed = |outline: &BezPath, outside: usize, inside: Option<usize>| {
            points.get(outside).zip(inside.and_then(|inside| points.get(inside))).and_then(|(&outer, &inner)| crossing(outline, Line::new(outer, inner)))
        };
        match (points.iter().position(|&point| !source.contains(point)), points.iter().rposition(|&point| !target.contains(point))) {
            (Some(exit), Some(entry)) if exit <= entry =>
                iter::chain(crossed(source, exit, exit.checked_sub(1)), points.get(exit..=entry).into_iter().flatten().copied()).chain(crossed(target, entry, entry.checked_add(1))).collect(),
            (Some(_) | None, Some(_) | None) => points.to_vec(),
        }
    };
    let routes = ranked
        .iter()
        .filter_map(|&(index, source, target, Edge { label, interpolation, .. })| {
            let (tail, head) = (non_cluster(source), non_cluster(target));
            let laid = layered.edge(tail.index().format_into(&mut NumBuffer::new()), head.index().format_into(&mut NumBuffer::new()), Some(index.index().format_into(&mut NumBuffer::new())))?;
            let (((source_frame, source_shape), (target_frame, target_shape)), ((tail_frame, _), (head_frame, _))) = shaped(source).zip(shaped(target)).zip(shaped(tail).zip(shaped(head)))?;
            let bends = laid.points.iter().map(|&dugong::Point { x, y }| Point::new(x, y)).dropping(1).dropping_back(1);
            let points = iter::once(tail_frame.center()).chain(bends).chain(iter::once(head_frame.center())).collect::<Vec<_>>();
            Some((
                index,
                (
                    path(interpolation, &clipped(&points, &outline(source_shape, source_frame), &outline(target_shape, target_frame))),
                    label.zip(laid.x.zip(laid.y)).map(|(Label { extent, .. }, center)| Rect::from_center_size(center, extent.into_inner())),
                ),
            ))
        })
        .chain(direct.iter().filter_map(|&(index, source, target, Edge { label, interpolation, .. })| {
            let ((source_frame, source_shape), (target_frame, target_shape)) = shaped(source).zip(shaped(target))?;
            let extent = label.map(|Label { extent, .. }| extent);
            let (path, rect) =
                route((source_frame, source_shape, None), (target_frame, target_shape, None), (CurveStyle::Straight, *spread.get(&index)?), nesting(&parents, source, target), interpolation, extent);
            Some((
                index,
                (
                    path,
                    match (rect, label) {
                        (Some(rect), Some(label)) if source != target => Some(beside(rect, &edge_label(label))),
                        (rect, _) => rect,
                    },
                ),
            ))
        }))
        .collect::<HashMap<_, _>>();
    drawn(graph, &nodes, frames, routes, Some(canvas))
}
