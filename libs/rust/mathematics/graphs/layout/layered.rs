use core::cell::OnceCell;
use core::fmt::NumBuffer;
use core::iter;
use std::collections::HashMap;

use dugong::graphlib::{Graph, GraphOptions};
use dugong::{EdgeLabel, GraphLabel, LabelPos, NodeLabel, RankDir, WorkControl};
use itertools::Itertools as _;
use kurbo::{BezPath, Line, Point, Rect, Shape as _, Size, Vec2};
use petgraph::EdgeType;
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableGraph};
use petgraph::visit::NodeIndexable as _;
use typed_floats::tf64::PositiveFinite;

use super::hierarchy::Hierarchy;
use super::routes::{crossing, offsets, route};
use super::{CurveStyle, Drawing, DrawingError, Extent, Interpolation, Node, drawn};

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
) -> Result<Drawing<N, E, Ty>, DrawingError>
where
    Ty: EdgeType,
{
    let Options { rankdir, nodesep, ranksep, edgesep, marginx, marginy, ranker, acyclicer, align } = *options;
    let (hierarchy, edges) = Hierarchy::build(&graph, node, edge, iter::empty(), iter::empty())?;
    let Hierarchy { nodes, titles, parents, .. } = &hierarchy;
    let (ranked, direct): (Vec<_>, Vec<_>) = edges.into_iter().partition(|&(_, source, target, _)| hierarchy.linked(source, target));
    let non_cluster = hierarchy.endpoints(&graph, ranked.iter().flat_map(|&(_, source, target, _)| [source, target]));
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
    let mut place = |index: usize, Size { width, height }: Size| layered.set_node_ref_ix(index.format_into(&mut NumBuffer::new()), NodeLabel { width, height, ..NodeLabel::default() });
    let slots = nodes
        .iter()
        .map(|(&index, &Node { extent, .. })| {
            let size = match titles.get(&index) {
                Some(_) => Size::ZERO,
                None => extent.into_inner(),
            };
            (index, place(index.index(), size))
        })
        .collect::<HashMap<_, _>>();
    let title_slots = iter::zip(titles, graph.node_bound()..).map(|((&cluster, &extent), title)| (cluster, place(title, extent.into_inner()))).collect::<HashMap<_, _>>();
    let assignments = parents.all_edges().map(|(child, parent, ())| (slots[&child], slots[&parent])).chain(titles.keys().map(|cluster| (title_slots[cluster], slots[cluster]))).collect::<Vec<_>>();
    layered.try_set_unparented_parents_ix(&assignments)?;
    hierarchy.titled().for_each(|((cluster, _), (member, _))| {
        layered.set_edge_by_ix(title_slots[&cluster], title_slots.get(&member).copied().unwrap_or_else(|| slots[&member]), None, EdgeLabel { weight: 1.0, ..EdgeLabel::default() });
    });
    let edge_label = |Label { extent, labelpos, labeloffset }: Label| {
        let (Size { width, height }, edge_defaults) = (extent.into_inner(), EdgeLabel::default());
        EdgeLabel { width, height, labelpos: labelpos.unwrap_or(edge_defaults.labelpos), labeloffset: labeloffset.map_or(edge_defaults.labeloffset, f64::from), ..edge_defaults }
    };
    let ranked = ranked
        .iter()
        .copied()
        .filter_map(|entry @ (index, source, target, Edge { label, minlen, weight, .. })| {
            let (tail, head) = (non_cluster(source), non_cluster(target));
            let label = EdgeLabel { minlen, weight: f64::from(weight), ..label.map_or_default(edge_label) };
            let name = Some(index.index().format_into(&mut NumBuffer::new()).into());
            layered.set_edge_by_ix(slots[&tail], slots[&head], name, label).map(|slot| (entry, tail, head, slot))
        })
        .collect::<Vec<_>>();
    dugong::layout_controlled(&mut layered, work)?;
    let canvas = Size::new(layered.graph().width, layered.graph().height).to_rect();
    let placed = |slot| layered.node_label_by_ix(slot).and_then(|label| label.x.zip(label.y).map(|center| Rect::from_center_size(center, (label.width, label.height))));
    let frames = slots.into_iter().filter_map(|(index, slot)| placed(slot).map(|frame| (index, (frame, title_slots.get(&index).copied().and_then(placed))))).collect::<HashMap<_, _>>();
    let shaped = |member: NodeIndex| frames.get(&member).zip(nodes.get(&member)).map(|(&(frame, _), &Node { shape, .. })| (frame, shape));
    let outlines = ranked.iter().flat_map(|&((_, source, target, _), ..)| [source, target]).unique().map(|index| (index, OnceCell::new())).collect::<HashMap<_, _>>();
    let outline = |member| {
        let (frame, shape) = shaped(member)?;
        Some(outlines.get(&member)?.get_or_init(|| shape.outline(frame)))
    };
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
        let crossed = |boundary: &BezPath, outside: usize, inside: Option<usize>| {
            points.get(outside).zip(inside.and_then(|inside| points.get(inside))).and_then(|(&outer, &inner)| crossing(boundary, Line::new(outer, inner)))
        };
        match (points.iter().position(|&point| !source.contains(point)), points.iter().rposition(|&point| !target.contains(point))) {
            (Some(exit), Some(entry)) if exit <= entry =>
                iter::chain(crossed(source, exit, exit.checked_sub(1)), points.get(exit..=entry).into_iter().flatten().copied()).chain(crossed(target, entry, entry.checked_add(1))).collect(),
            (Some(_) | None, Some(_) | None) => points.to_vec(),
        }
    };
    let routes = ranked
        .iter()
        .filter_map(|&((index, source, target, Edge { label, interpolation, .. }), tail, head, slot)| {
            let laid = layered.edge_label_by_ix(slot)?;
            let (tail_frame, head_frame) = (frames.get(&tail)?.0, frames.get(&head)?.0);
            let bends = laid.points.iter().map(|&dugong::Point { x, y }| Point::new(x, y)).dropping(1).dropping_back(1);
            let points = iter::once(tail_frame.center()).chain(bends).chain(iter::once(head_frame.center())).collect::<Vec<_>>();
            Some((
                index,
                (
                    interpolation.path(&clipped(&points, outline(source)?, outline(target)?)),
                    label.zip(laid.x.zip(laid.y)).map(|(Label { extent, .. }, center)| Rect::from_center_size(center, extent.into_inner())),
                ),
            ))
        })
        .chain(direct.iter().filter_map(|&(index, source, target, Edge { label, interpolation, .. })| {
            let ((source_frame, source_shape), (target_frame, target_shape)) = shaped(source).zip(shaped(target))?;
            let extent = label.map(|Label { extent, .. }| extent);
            let (path, rect) =
                route((source_frame, source_shape, None), (target_frame, target_shape, None), (CurveStyle::Straight, *spread.get(&index)?), hierarchy.nesting(source, target), interpolation, extent);
            Some((
                index,
                (path, match (rect, label) {
                    (Some(rect), Some(label)) if source != target => Some(beside(rect, &edge_label(label))),
                    (rect, _) => rect,
                }),
            ))
        }))
        .collect::<HashMap<_, _>>();
    drawn(graph, nodes, frames, routes, Some(canvas))
}
