use core::iter;
use core::panic::Location;

use kurbo::{BezPath, ParamCurve as _, Point, Rect, Shape as _, Size};
use petgraph::stable_graph::StableDiGraph;
use rasm_graphs::layout::{Drawing, Extent, Node};

use crate::Failure;

// --- [MODULES] -------------------------------------------------------------------------

mod export;
mod force;
mod hierarchy;
mod layered;
mod routing;

// --- [OPERATIONS] ----------------------------------------------------------------------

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

#[track_caller]
fn encloses(outer: Rect, inner: impl IntoIterator<Item = Rect>) {
    const EPSILON: f64 = 1.0e-7;
    let inflated = outer.inflate(EPSILON, EPSILON);
    let outside = inner.into_iter().filter(|&inner| !(outer.is_finite() && inner.is_finite() && inflated.contains_rect(inner))).collect::<Vec<_>>();
    assert!(outside.is_empty(), "{outer:?} must enclose {outside:?}");
}

#[track_caller]
fn endpoints(path: &BezPath) -> Result<(Point, Point), Failure> {
    let mut segments = path.segments();
    let first = segments.next().ok_or(Location::caller())?;
    Ok((first.start(), segments.last().unwrap_or(first).end()))
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn graph(count: usize, edges: impl IntoIterator<Item = (usize, usize)>) -> Result<StableDiGraph<Node, ()>, Failure> {
    Ok(crate::from_parts(iter::repeat_n(node(20.0, 10.0)?, count), edges.into_iter().map(|(source, target)| (source, target, ()))))
}

fn node(width: f64, height: f64) -> Result<Node, Failure> { Ok(Node { extent: extent(width, height)?, .. }) }

#[track_caller]
fn extent(width: f64, height: f64) -> Result<Extent, Failure> { Extent::try_new(Size::new(width, height)).or(Err(Failure::Missing(Location::caller()))) }
