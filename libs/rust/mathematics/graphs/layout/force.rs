use core::cell::LazyCell;
use core::iter;
use core::num::NonZero;
use std::collections::HashMap;

use itertools::{Either, Itertools as _};
use kurbo::{Axis, Point, Rect, Size};
use manatee::algo::fcose::{
    IndexedAlignmentConstraint, IndexedCompound, IndexedEdge, IndexedFcoseOptions, IndexedGraph, IndexedLayoutResult, IndexedNode, IndexedRelativePlacementConstraint,
    layout_indexed_with_random_policy_and_work_control,
};
use manatee::{Anchor, BoundsExtras, FcoseRandomPolicy, FcoseRandomSource, LayoutRect, WorkControl};
use nonempty_collections::{NEBTreeMap, NonEmptyIterator as _};
use petgraph::EdgeType;
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableGraph};
use typed_floats::as_const;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};

use super::hierarchy::Hierarchy;
use super::routes::{offsets, route};
use super::{CurveStyle, Drawing, DrawingError, Extent, Interpolation, Node, drawn};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub enum Start {
    Spectral { node_separation: Option<PositiveFinite> },
    Centers(NEBTreeMap<NodeIndex, Point>),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Alignment {
    pub axis: Axis,
    pub members: Vec<NodeIndex>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Placement {
    pub axis: Axis,
    pub first: NodeIndex,
    pub second: NodeIndex,
    pub gap: PositiveFinite,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Options {
    pub random_policy: FcoseRandomPolicy = FcoseRandomPolicy::seeded(FcoseRandomSource::XorShift64Star, 0),
    pub start: Start = Start::Spectral { node_separation: None },
    pub num_iter: Option<NonZero<usize>> = None,
    pub default_edge_length: Option<StrictlyPositiveFinite> = None,
    pub compound_padding: Option<PositiveFinite> = None,
    pub control_point_step_size: PositiveFinite = Self::STEP_SIZE,
    pub relocate_center: Option<Point> = None,
    pub alignment_constraint: Vec<Alignment> = Vec::new(),
    pub relative_placement_constraint: Vec<Placement> = Vec::new(),
}

impl Options {
    const STEP_SIZE: PositiveFinite = as_const!(PositiveFinite, 40.0);
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Edge {
    pub label: Option<Extent> = None,
    pub ideal_length: Option<StrictlyPositiveFinite> = None,
    pub elasticity: Option<StrictlyPositiveFinite> = None,
    pub source_anchor: Option<Anchor> = None,
    pub target_anchor: Option<Anchor> = None,
    pub curve_style: CurveStyle = CurveStyle::Straight,
    pub interpolation: Interpolation = Interpolation::Linear,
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
    let constrained = options
        .alignment_constraint
        .iter()
        .flat_map(|Alignment { members, .. }| members.iter().copied())
        .chain(options.relative_placement_constraint.iter().flat_map(|&Placement { first, second, .. }| [first, second]));
    let (centers, node_separation) = match &options.start {
        Start::Spectral { node_separation } => (None, node_separation.map(f64::from)),
        Start::Centers(starts) => (Some(starts), None),
    };
    let named = centers.into_iter().flat_map(|starts| starts.keys().into_iter().copied());
    let (hierarchy, edges) = Hierarchy::build(&graph, node, edge, named, constrained)?;
    let Hierarchy { nodes, titles, .. } = &hierarchy;
    let bounds = |center: Point| Rect::from_points(center, center);
    let start_bounds = centers
        .into_iter()
        .flatten()
        .flat_map(|(&index, &center)| iter::once(index).chain(hierarchy.ancestors(index)).map(move |owner| (owner, bounds(center))))
        .into_grouping_map()
        .reduce(|whole, _, rect| whole.union(rect));
    let global_start_bounds = LazyCell::new(|| centers.map(|starts| starts.values().copied().map(bounds).reduce(|whole, rect| whole.union(rect))));
    let start_center = |index: NodeIndex| {
        let starts = centers?;
        start_bounds
            .get(&index)
            .copied()
            .or_else(|| {
                let parent = nodes[&index].parent;
                graph
                    .neighbors_undirected(index)
                    .filter(|&neighbor| nodes[&neighbor].parent == parent)
                    .filter_map(|neighbor| starts.get(&neighbor).copied().map(bounds))
                    .reduce(|whole, rect| whole.union(rect))
            })
            .or_else(|| hierarchy.ancestors(index).find_map(|cluster| start_bounds.get(&cluster).copied()))
            .or_else(|| *global_start_bounds)
            .map(|rect| rect.center())
    };
    let (leaves, compounds): (Vec<_>, Vec<_>) = nodes.iter().map(|(&index, &record)| (index, record)).partition(|&(index, _)| !hierarchy.is_cluster(index));
    let leaf_positions = leaves.iter().enumerate().map(|(position, &(index, _))| (index, position)).collect::<HashMap<_, _>>();
    let title_positions = iter::zip(titles.keys().copied(), leaves.len()..).collect::<HashMap<_, _>>();
    let compound_positions = compounds.iter().enumerate().map(|(position, &(index, _))| (index, position)).collect::<HashMap<_, _>>();
    let leaf = |index: NodeIndex| leaf_positions.get(&index).copied();
    let compound = |index: NodeIndex| compound_positions.get(&index).copied();
    let springs = edges.iter().filter(|&&(_, source, target, _)| hierarchy.linked(source, target)).collect::<Vec<_>>();
    let non_cluster = hierarchy.endpoints(&graph, springs.iter().flat_map(|&&(_, source, target, _)| [source, target]));
    let indexed = |Size { width, height }: Size, parent: Option<NodeIndex>, start: Option<Point>| {
        let Point { x, y } = start.unwrap_or(Point::ORIGIN);
        IndexedNode { parent: parent.and_then(compound), width, height, x, y, bounds_extras: BoundsExtras::default() }
    };
    let indexed_graph = IndexedGraph {
        nodes: leaves
            .iter()
            .map(|&(index, Node { extent, parent, .. })| indexed(extent.into_inner(), parent, start_center(index)))
            .chain(titles.iter().map(|(&cluster, &extent)| indexed(extent.into_inner(), Some(cluster), start_center(cluster))))
            .collect(),
        edges: springs
            .iter()
            .filter_map(|&&(_, source, target, Edge { label, ideal_length, elasticity, source_anchor, target_anchor, curve_style, .. })| {
                let (label_width, label_height) = label.map(Extent::into_inner).map(|Size { width, height }| (width, height)).unzip();
                Some(IndexedEdge {
                    source: leaf(non_cluster(source))?,
                    target: leaf(non_cluster(target))?,
                    label_width,
                    label_height,
                    source_anchor,
                    target_anchor,
                    curve_style_segments: curve_style.is_segments(),
                    ideal_length: ideal_length.or(options.default_edge_length).map_or_default(f64::from),
                    elasticity: elasticity.map_or_default(f64::from),
                })
            })
            .collect(),
        compounds: compounds.iter().map(|&(_, Node { parent, .. })| IndexedCompound { parent: parent.and_then(compound) }).collect(),
    };
    let (horizontal, vertical): (Vec<_>, Vec<_>) = options.alignment_constraint.iter().partition_map(|Alignment { axis, members }| {
        let aligned = members.iter().copied().filter_map(leaf).collect::<Vec<_>>();
        match axis {
            Axis::Horizontal => Either::Left(aligned),
            Axis::Vertical => Either::Right(aligned),
        }
    });
    let relative_placement_constraint = options
        .relative_placement_constraint
        .iter()
        .filter_map(|&Placement { axis, first, second, gap }| {
            let (preceding, following) = leaf(first).zip(leaf(second))?;
            let ((left, right), (top, bottom)) = match axis {
                Axis::Horizontal => ((Some(preceding), Some(following)), (None, None)),
                Axis::Vertical => ((None, None), (Some(preceding), Some(following))),
            };
            Some(IndexedRelativePlacementConstraint { left, right, top, bottom, gap: gap.get() })
        })
        .chain(hierarchy.titled().filter_map(|((cluster, title), (member, extent))| {
            Some(IndexedRelativePlacementConstraint {
                left: None,
                right: None,
                top: Some(*title_positions.get(&cluster)?),
                bottom: Some(title_positions.get(&member).copied().or_else(|| leaf(member))?),
                gap: f64::midpoint(title.into_inner().height, extent.into_inner().height),
            })
        }))
        .collect();
    let indexed_opts = IndexedFcoseOptions {
        randomize: centers.is_none(),
        node_separation,
        num_iter: options.num_iter.map(NonZero::get),
        default_edge_length: options.default_edge_length.map(f64::from),
        alignment_constraint: Some(IndexedAlignmentConstraint { horizontal, vertical }),
        relative_placement_constraint,
        compound_padding: options.compound_padding.map(f64::from),
        relocate_center: options.relocate_center.map(Into::into),
        ..IndexedFcoseOptions::default()
    };
    let IndexedLayoutResult { node_positions, compound_bounds, .. } = layout_indexed_with_random_policy_and_work_control(&indexed_graph, &indexed_opts, options.random_policy, work)?;
    let title_frame = |cluster| {
        let (&position, &extent) = title_positions.get(&cluster).zip(titles.get(&cluster))?;
        node_positions.get(position).map(|&manatee::Point { x, y }| Rect::from_center_size((x, y), extent.into_inner()))
    };
    let frames = iter::chain(
        iter::zip(&leaves, &node_positions).map(|(&(index, Node { extent, .. }), &manatee::Point { x, y })| (index, (Rect::from_center_size((x, y), extent.into_inner()), None))),
        iter::zip(&compounds, compound_bounds).map(|(&(index, _), LayoutRect { left, top, width, height })| (index, (Rect::from_origin_size((left, top), (width, height)), title_frame(index)))),
    )
    .collect::<HashMap<_, _>>();
    let spread = offsets(options.control_point_step_size.get(), &edges);
    let end = |member: NodeIndex, anchor: Option<Anchor>| frames.get(&member).zip(nodes.get(&member)).map(|(&(frame, _), &Node { shape, .. })| (frame, shape, anchor));
    let routes = edges
        .iter()
        .filter_map(|&(index, source, target, Edge { label, source_anchor, target_anchor, curve_style, interpolation, .. })| {
            Some((index, route(end(source, source_anchor)?, end(target, target_anchor)?, (curve_style, *spread.get(&index)?), hierarchy.nesting(source, target), interpolation, label)))
        })
        .collect::<HashMap<_, _>>();
    drawn(graph, nodes, frames, routes, None)
}
