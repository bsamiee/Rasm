#![feature(default_field_values, deref_patterns, iterator_try_collect)]

use core::iter;

use kurbo::{BezPath, ParamCurve as _, Point, Rect, Shape as _, Size};
use petgraph::data::{Element, FromElements as _};
use petgraph::stable_graph::StableDiGraph;
use rasm_graph_layout::{Drawing, Extent, LayoutError, Node};
use typed_floats::InvalidNumber;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    ValidExtent,
    FirstPathSegment,
    ClusterTitle,
    RequestedForceEdgeLabel,
    NonemptyTitleExtent,
    RoutePoints,
    DotEdgeSpline,
    DotPointCoordinatePair,
    ArrowTip,
    TwoTipsAndFourControls,
    TwoArrowTips,
    GraphMlDataKeyDeclaration,
    GraphMlDataValue,
    GraphMlGraph,
    KeyId,
    NodeId,
    GraphMlEdgePath,
    GraphMlEdgeId,
    LabeledDotEdge,
    DotArrowTip,
    DotLastJoint,
    DotClippedEnd,
    SegmentedParallelEdge,
    LinearRoutePoint,
    LoopPoints,
    TerminalLine,
    LastPoint,
    NormalizedTension,
    DagArc,
    RequestedLayeredEdgeLabel,
    OneDimensionalTitle,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Layout(#[from] LayoutError),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error(transparent)]
    Utf8(#[from] std::string::FromUtf8Error),
    #[error(transparent)]
    Xml(#[from] roxmltree::Error),
    #[error(transparent)]
    Parse(#[from] core::num::ParseFloatError),
    #[error(transparent)]
    Svg(#[from] kurbo::SvgParseError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn extent(width: f64, height: f64) -> Result<Extent, Failure> { Extent::try_new(Size::new(width, height)).map_err(|_| Failure::Missing(Missing::ValidExtent)) }

fn node(width: f64, height: f64) -> Result<Node, Failure> { Ok(Node { extent: extent(width, height)?, .. }) }

fn graph(count: usize) -> Result<StableDiGraph<Node, ()>, Failure> { Ok(StableDiGraph::from_elements(iter::repeat_n(Element::Node { weight: node(20.0, 10.0)? }, count))) }

#[track_caller]
fn encloses(outer: Rect, inner: impl IntoIterator<Item = Rect>) {
    const EPSILON: f64 = 1.0e-7;
    let outside = inner.into_iter().filter(|&inner| !(outer.is_finite() && inner.is_finite() && outer.inflate(EPSILON, EPSILON).contains_rect(inner))).collect::<Vec<_>>();
    assert!(outside.is_empty(), "{outer:?} must enclose {outside:?}");
}

#[track_caller]
fn canvas_encloses<N, E>(drawing: &Drawing<N, E>) {
    encloses(
        drawing.canvas,
        drawing
            .graph
            .node_weights()
            .flat_map(|placed| iter::once(placed.frame).chain(placed.label))
            .chain(drawing.graph.edge_weights().flat_map(|routed| iter::once(routed.path.bounding_box()).chain(routed.label))),
    );
}

fn endpoints(path: &BezPath) -> Result<(Point, Point), Failure> {
    path.segments().map(|segment| (segment.start(), segment.end())).reduce(|(start, _), (_, end)| (start, end)).ok_or(Failure::Missing(Missing::FirstPathSegment))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod export;
mod force;
mod hierarchy;
mod layered;
mod routing;
