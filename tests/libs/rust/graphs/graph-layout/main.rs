#![feature(default_field_values, deref_patterns)]

use kurbo::{BezPath, Rect, Shape as _, Size};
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

fn graph(count: usize) -> Result<StableDiGraph<Node, ()>, Failure> {
    let mut graph = StableDiGraph::new();
    let weight = node(20.0, 10.0)?;
    for _ in 0..count {
        graph.add_node(weight);
    }
    Ok(graph)
}

#[track_caller]
fn encloses(outer: Rect, inner: Rect) {
    const EPSILON: f64 = 1.0e-7;
    assert!(
        outer.is_finite() && inner.is_finite() && outer.x0 <= inner.x0 + EPSILON && outer.y0 <= inner.y0 + EPSILON && outer.x1 >= inner.x1 - EPSILON && outer.y1 >= inner.y1 - EPSILON,
        "{outer:?} must enclose {inner:?}"
    );
}

#[track_caller]
fn canvas_encloses<N, E>(drawing: &Drawing<N, E>) {
    for placed in drawing.graph.node_weights() {
        encloses(drawing.canvas, placed.frame);
        if let Some(label) = placed.label {
            encloses(drawing.canvas, label);
        }
    }
    for routed in drawing.graph.edge_weights() {
        encloses(drawing.canvas, routed.path.bounding_box());
        if let Some(label) = routed.label {
            encloses(drawing.canvas, label);
        }
    }
}

fn endpoints(path: &BezPath) -> Result<(kurbo::Point, kurbo::Point), Failure> {
    use kurbo::ParamCurve as _;
    let mut segments = path.segments();
    let first = segments.next().ok_or(Failure::Missing(Missing::FirstPathSegment))?;
    Ok((first.start(), segments.last().unwrap_or(first).end()))
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod export;
mod force;
mod hierarchy;
mod layered;
mod routing;
