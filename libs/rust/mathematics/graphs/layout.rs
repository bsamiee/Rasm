use core::num::ParseFloatError;
use core::{fmt, iter};
use std::collections::{BTreeMap, HashMap};
use std::io;

use dugong_graphlib::GraphError;
use either::Either;
use itertools::Itertools as _;
use kurbo::{BezPath, Rect, Shape as _, Size};
use nonempty_collections::NEBTreeSet;
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableGraph};
use petgraph::{Directed, EdgeType};
use strict_num::NormalizedF64;
use uom::si::f64::Length;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, derive_more::Display)]
pub enum Refusal {
    #[display("outside the graph")]
    Missing,
    #[display("nesting under itself")]
    Nesting,
    #[display("constrained as a cluster")]
    Constrained,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Shape {
    #[display("box")]
    Rectangle,
    #[display("ellipse")]
    Ellipse,
    #[display("diamond")]
    Diamond,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::IsVariant)]
pub enum CurveStyle {
    Straight,
    Segments,
}

// --- [MODELS] --------------------------------------------------------------------------

#[nutype::nutype(validate(predicate = |size| size.is_finite() && size.width >= 0.0 && size.height >= 0.0), derive(Debug, Clone, Copy, PartialEq, Into, AsRef))]
pub struct Extent(Size);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Interpolation {
    Linear,
    Basis,
    Cardinal(NormalizedF64),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Node {
    pub extent: Extent,
    pub parent: Option<NodeIndex> = None,
    pub shape: Shape = Shape::Rectangle,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Placed<N> {
    pub weight: N,
    pub frame: Rect,
    pub shape: Shape,
    pub parent: Option<NodeIndex>,
    pub label: Option<Rect>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Routed<E> {
    pub weight: E,
    pub path: BezPath,
    pub label: Option<Rect>,
}

#[derive(Debug, Clone)]
pub struct Drawing<N, E, Ty = Directed>
where Ty: EdgeType
{
    pub graph: StableGraph<Placed<N>, Routed<E>, Ty>,
    pub canvas: Rect,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum DrawingError {
    #[error("refused nodes: {}", refusals.iter().format_with(", ", |(node, refusal), sink| sink(&format_args!("{} {refusal}", node.index()))))]
    Refused { refusals: NEBTreeSet<(NodeIndex, Refusal)> },
    #[error("{} absent from the layout", fmt::from_fn(|formatter| match element {
        Either::Left(node) => write!(formatter, "node {}", node.index()),
        Either::Right(edge) => write!(formatter, "edge {}", edge.index()),
    }))]
    Absent { element: Either<NodeIndex, EdgeIndex> },
    #[error(transparent)]
    Graph(#[from] GraphError),
    #[error(transparent)]
    Layered(#[from] dugong::LayoutError),
    #[error(transparent)]
    Force(#[from] manatee::Error),
    #[error("arrowsize {value} of edge {}", edge.index())]
    Arrowsize { edge: EdgeIndex, value: String, source: Option<ParseFloatError> },
    #[error("export {format}")]
    Export { format: export::Format, source: io::Error },
    #[error("DOT unit {unit:?} is not positive and finite")]
    Unit { unit: Length },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn drawn<N, E, Ty>(
    graph: StableGraph<N, E, Ty>,
    nodes: &BTreeMap<NodeIndex, Node>,
    mut frames: HashMap<NodeIndex, (Rect, Option<Rect>)>,
    mut routes: HashMap<EdgeIndex, (BezPath, Option<Rect>)>,
    margins: Option<Rect>,
) -> Result<Drawing<N, E, Ty>, DrawingError>
where
    Ty: EdgeType,
{
    let canvas = frames
        .values()
        .flat_map(|&(frame, title)| iter::once(frame).chain(title))
        .chain(routes.values().flat_map(|(path, label)| iter::once(path.bounding_box()).chain(*label)))
        .chain(margins)
        .reduce(|whole, rect| whole.union(rect))
        .unwrap_or_default();
    match (graph.node_indices().find(|index| !frames.contains_key(index)), graph.edge_indices().find(|index| !routes.contains_key(index))) {
        (Some(node), _) => Err(DrawingError::Absent { element: Either::Left(node) }),
        (None, Some(edge)) => Err(DrawingError::Absent { element: Either::Right(edge) }),
        (None, None) => Ok(Drawing {
            graph: graph.filter_map_owned(
                |index, weight| {
                    let ((frame, label), &Node { parent, shape, .. }) = frames.remove(&index).zip(nodes.get(&index))?;
                    Some(Placed { weight, frame, shape, parent, label })
                },
                |index, weight| routes.remove(&index).map(|(path, label)| Routed { weight, path, label }),
            ),
            canvas,
        }),
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod export;
pub mod force;
mod hierarchy;
pub mod layered;
mod routes;
