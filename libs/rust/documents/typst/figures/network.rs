use core::hash::Hash;

use indexmap::IndexMap;
use indexmap::map::Entry;
use itertools::{Itertools as _, izip};
use merman_layout_shoal::{
    Axis, Direction, EdgeId, EdgeSpec, Endpoint, Graph, GroupGeometry, GroupId, GroupSpec, LayoutError, LayoutOutput, MarkerMetrics, NodeId, NodeSpec, Options, PortSideHint, ShapeContourHint, Size,
    WorkError,
};
use merman_render_core::route_paint::{RoutePaintError, RouteStyle};
use merman_render_core::route_types;
use rstar::RTree;
use rstar::primitives::{GeomWithData, Rectangle};
use rustc_hash::FxBuildHasher;
use typst::layout::{Abs, Angle, FixedAlignment, Frame, Point, Rect, Transform};
use typst::visualize::{FixedStroke, Geometry, Paint, Shape};

use self::canvas::Canvas;
use self::contours::{contour, fit, oriented};
use self::curves::{Painter, label_centers};
use crate::layout::curve::curve;
use crate::layout::frame::shape_bounds;
use crate::layout::{enclose, occupied_bounds};

// --- [MODULES] -------------------------------------------------------------------------

mod canvas;
mod contours;
mod curves;
pub(crate) mod layout;
mod routing;

// --- [PAINT] ---------------------------------------------------------------------------

#[derive(Debug, Default)]
pub struct Panel {
    pub position: Option<Point>,
    pub body: Option<Frame>,
    pub fill: Option<Paint>,
    pub stroke: Option<FixedStroke>,
}

#[derive(Debug, Default)]
pub struct Edge {
    pub route: Route,
    pub labels: [Option<Frame>; 3],
    pub stroke: Option<FixedStroke>,
    pub markers: [Option<Marker>; 2],
    pub style: RouteStyle = RouteStyle::Curved,
}

#[derive(Debug, Default, Clone)]
pub struct Route {
    pub alternatives: [Vec<PortSideHint>; 2],
    pub via: Vec<Point>,
    pub bounds: Option<Rect>,
    pub labels: [Option<Point>; 3],
}

#[derive(Debug)]
pub struct Marker {
    pub mut(self) shape: Shape,
    pub trim: Abs,
    bounds: Rect,
}

// --- [IDENTITY] ------------------------------------------------------------------------

#[derive(Debug)]
pub struct Network<N, E> {
    pub mut(self) endpoints: IndexMap<N, Endpoint>,
    nodes: Vec<(NodeSpec, Panel)>,
    groups: Vec<(GroupSpec, Panel)>,
    edges: Vec<(E, EdgeSpec, Edge)>,
}

#[derive(Debug)]
pub struct Drawing<N, E> {
    pub mut(self) frame: Frame,
    pub mut(self) layout: LayoutOutput,
    pub mut(self) origin: Point,
    pub mut(self) endpoints: IndexMap<N, Endpoint>,
    pub mut(self) edges: Vec<E>,
    index: RTree<GeomWithData<Rectangle<[f64; 2]>, (usize, Target<usize, usize>)>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Target<N, E> {
    Node(N),
    Group(N),
    Title(N),
    Edge(E),
    Label(E, FixedAlignment),
    StartMarker(E),
    EndMarker(E),
}

#[derive(Debug, thiserror::Error)]
pub enum DrawingError {
    #[error("duplicate key for {0:?}")]
    Duplicate(Endpoint),
    #[error("edge {edge:?} has no {end:?} endpoint")]
    Unknown { edge: EdgeId, end: FixedAlignment },
    #[error(transparent)]
    Layout(#[from] LayoutError),
    #[error("route obstacles: {0}")]
    Clearance(RoutePaintError),
    #[error("edge {edge:?}: {reason}")]
    Edge { edge: EdgeId, reason: RoutePaintError },
}

// --- [COMPOSITION] ---------------------------------------------------------------------

impl<N: Eq + Hash, E> Network<N, E> {
    pub fn new(nodes: impl IntoIterator<Item = (N, ShapeContourHint, Panel)>) -> Result<Self, DrawingError> {
        let mut endpoints = IndexMap::new();
        let nodes = nodes
            .into_iter()
            .enumerate()
            .map(|(index, (key, contour, panel))| {
                let seq = sequence(index)?;
                let endpoint = Endpoint::Node(NodeId(seq));
                match endpoints.entry(key) {
                    Entry::Occupied(entry) => Err(DrawingError::Duplicate(*entry.get())),
                    Entry::Vacant(entry) => {
                        entry.insert(endpoint);
                        let mut spec = NodeSpec::new(Size::default(), seq);
                        spec.contour = contour;
                        Ok((spec, panel))
                    }
                }
            })
            .collect::<Result<_, DrawingError>>()?;
        Ok(Self { endpoints, nodes, groups: Vec::new(), edges: Vec::new() })
    }

    pub fn node(&mut self, key: &N) -> Option<&mut NodeSpec> {
        match *self.endpoints.get(key)? {
            Endpoint::Node(id) => Some(&mut self.nodes[id.0.strict_cast::<usize>()].0),
            Endpoint::Group(_) => None,
        }
    }

    pub fn group(&mut self, key: N, panel: Panel) -> Result<(GroupId, &mut GroupSpec), DrawingError> {
        match self.endpoints.entry(key) {
            Entry::Occupied(entry) => Err(DrawingError::Duplicate(*entry.get())),
            Entry::Vacant(entry) => {
                let seq = sequence(self.groups.len())?;
                let id = GroupId(seq);
                entry.insert(Endpoint::Group(id));
                Ok((id, &mut self.groups.push_mut((GroupSpec::new(seq), panel)).0))
            }
        }
    }

    pub fn edge(&mut self, key: E, [from, to]: [&N; 2], edge: Edge) -> Result<&mut EdgeSpec, DrawingError> {
        let edge_id = EdgeId(sequence(self.edges.len())?);
        let [source, target] =
            [(from, FixedAlignment::Start), (to, FixedAlignment::End)].try_map(|(name, end)| self.endpoints.get(name).copied().ok_or(DrawingError::Unknown { edge: edge_id, end }))?;
        Ok(&mut self.edges.push_mut((key, EdgeSpec::new(source, target), edge)).1)
    }
}

fn sequence(index: usize) -> Result<u32, DrawingError> { u32::try_from(index).map_err(|_| DrawingError::Layout(LayoutError::Work(WorkError::ArithmeticOverflow))) }

impl<N, E> Network<N, E> {
    pub fn draw(self, configure: impl FnOnce(&mut Graph), options: &Options) -> Result<Drawing<N, E>, DrawingError> {
        let mut graph = Graph::default();
        configure(&mut graph);
        let (node_specs, nodes) = self
            .nodes
            .into_iter()
            .map(|(mut spec, panel)| {
                let panel = panel.measured();
                spec.size = panel.body.as_ref().map_or(spec.size, |body| fit(panel.contour(spec.contour), dimensions(body), spec.size));
                (spec, panel)
            })
            .collect::<(Vec<_>, Vec<_>)>();
        graph.nodes = node_specs;
        let (group_specs, mut groups) = self
            .groups
            .into_iter()
            .map(|(mut spec, panel)| {
                let panel = panel.measured();
                spec.title = panel.body.as_ref().map(dimensions).or(spec.title);
                (spec, panel)
            })
            .collect::<(Vec<_>, Vec<_>)>();
        graph.groups = group_specs;
        let (edge_specs, edge_keys, edges) = self
            .edges
            .into_iter()
            .map(|(key, mut spec, edge)| {
                let edge = Edge { labels: edge.labels.map(|label| label.map(measured)), ..edge };
                let markers = edge.markers.each_ref().map(|marker| marker.as_ref().map_or_default(Marker::metrics));
                let [first, middle, last] = edge.labels.each_ref().map(|label| label.as_ref().map(dimensions));
                spec.start_label = first.or(spec.start_label);
                spec.label = middle.or(spec.label);
                spec.end_label = last.or(spec.end_label);
                spec.shaft_width = edge.stroke.as_ref().map_or(spec.shaft_width, |stroke| spec.shaft_width.max(stroke.thickness.to_pt()));
                let [start, end] = markers.map(|marker| MarkerMetrics { length: marker.trim + marker.depth, width: marker.width });
                spec.start_marker = edge.markers[0].as_ref().map_or(spec.start_marker, |_| start);
                spec.end_marker = edge.markers[1].as_ref().map_or(spec.end_marker, |_| end);
                (spec, key, (edge, markers))
            })
            .collect::<(Vec<_>, Vec<_>, Vec<_>)>();
        graph.edges = edge_specs;

        let (layout, bounds) = routing::solve(&graph, options, nodes.iter().map(|panel| panel.position), edges.iter().map(|(edge, _)| &edge.route))?;
        let geometry = &layout.geometry;
        let mut canvas = Canvas::new(bounds);

        let turn_lanes = !graph.lane_order.is_empty() && axis(graph.direction) != axis(geometry.direction);
        let titles = group_order(&geometry.groups)
            .filter_map(|id| {
                let index = id.0.strict_cast::<usize>();
                let panel = core::mem::take(&mut groups[index]);
                let solved = &geometry.groups[index];
                let key = geometry.nodes.len() + index;
                let rect = solved.rect;
                let title = canvas.panel(Target::Group(key), point(rect.x, rect.y), || Geometry::Rect(size(rect.width, rect.height)), panel);
                let (center, body) = solved.title_center.zip(title)?;
                let body = orient(body, turn_lanes && solved.parent.is_none());
                graph.groups[index].title = Some(dimensions(&body));
                Some((Target::Title(key), point(center.x, center.y), body))
            })
            .collect::<Vec<_>>();

        let mut painter = Painter::new(geometry, &graph, edges.iter().map(|&(_, markers)| markers)).map_err(DrawingError::Clearance)?;
        let labels = edges
            .into_iter()
            .zip(&geometry.edges)
            .enumerate()
            .map(|(index, ((edge, metrics), solved))| {
                edge.stroke
                    .map(|stroke| {
                        let (_, path) = painter.path(index, edge.style, metrics).map_err(|reason| DrawingError::Edge { edge: EdgeId(index.strict_cast()), reason })?;
                        canvas.shape(Target::Edge(index), Point::zero(), Geometry::Curve(curve(path)).stroked(stroke));
                        Ok::<_, DrawingError>(())
                    })
                    .transpose()?;
                let ends = [Target::StartMarker(index), Target::EndMarker(index)];
                let contacts = [solved.points.first(), solved.points.last()];
                izip!(ends, edge.markers, contacts, painter.sides(index))
                    .filter_map(|(target, marker, contact, side)| Some((target, marker?, contact?, side)))
                    .for_each(|(target, marker, contact, side)| canvas.marker(target, point(contact.x, contact.y), marker, side));
                let positions = [FixedAlignment::Start, FixedAlignment::Center, FixedAlignment::End];
                Ok::<_, DrawingError>(izip!(positions, label_centers(solved), edge.labels).filter_map(move |(position, center, label)| {
                    let center = center?;
                    Some((Target::Label(index, position), point(center.x, center.y), label?))
                }))
            })
            .process_results(|labels| labels.flatten().collect_vec())?;

        izip!(nodes, &graph.nodes, &geometry.nodes).enumerate().for_each(|(index, (panel, spec, solved))| {
            let box_size = size(solved.width, solved.height);
            let (hint, transpose) = oriented(spec, &graph.groups, &geometry.groups, geometry.direction);
            let target = Target::Node(index);
            let offset = match panel.contour(hint) {
                ShapeContourHint::OffsetDiamond { x, y } => point(x, y),
                _ => Point::zero(),
            };
            let position = point(solved.x, solved.y) + offset;
            canvas.panel(target, position, || contour(hint, box_size), panel).into_iter().for_each(|body| {
                canvas.centered(target, position + (box_size / 2.0).to_point(), orient(body, transpose));
            });
        });
        titles.into_iter().chain(labels).for_each(|(target, center, body)| canvas.centered(target, center, body));
        let (frame, origin, index) = canvas.finish();
        Ok(Drawing { frame, layout, origin, endpoints: self.endpoints, edges: edge_keys, index })
    }
}

// --- [MEASUREMENTS] --------------------------------------------------------------------

impl Marker {
    #[must_use]
    pub fn new(shape: Shape, trim: Abs) -> Self {
        let bounds = shape_bounds(&shape);
        Self { shape, trim, bounds }
    }

    fn metrics(&self) -> route_types::Marker {
        let trim = self.trim.to_pt();
        route_types::Marker { trim, depth: (-self.bounds.min.x.to_pt() - trim).max(0.0), width: 2.0 * self.bounds.min.y.abs().max(self.bounds.max.y.abs()).to_pt() }
    }
}

impl Panel {
    const fn contour(&self, hint: ShapeContourHint) -> ShapeContourHint {
        match (&self.fill, &self.stroke) {
            (None, None) => ShapeContourHint::Rectangle,
            _ => hint,
        }
    }

    fn measured(self) -> Self { Self { body: self.body.map(measured), ..self } }
}

fn measured(frame: Frame) -> Frame {
    let bounds = occupied_bounds(&frame);
    enclose(frame, bounds)
}

fn orient(mut body: Frame, transpose: bool) -> Frame {
    transpose.then(|| {
        let extent = body.size();
        let turn = Transform::rotate(Angle::deg(90.0));
        body.transform(Transform::translate(extent.y, Abs::zero()).pre_concat(turn));
        body.set_size(typst::layout::Size::new(extent.y, extent.x));
    });
    body
}

fn group_order(groups: &[GroupGeometry]) -> impl Iterator<Item = GroupId> + use<> {
    let mut children = (0..).map(GroupId).zip(groups).map(|(id, group)| (group.parent, id)).into_group_map_with_hasher(FxBuildHasher);
    let mut stack = children.remove(&None).unwrap_or_default();
    stack.reverse();
    core::iter::from_fn(move || {
        let id = stack.pop()?;
        stack.extend(children.remove(&Some(id)).into_iter().flatten().rev());
        Some(id)
    })
}

const fn axis(direction: Direction) -> Axis {
    match direction {
        Direction::Down | Direction::Up => Axis::Vertical,
        Direction::Left | Direction::Right => Axis::Horizontal,
    }
}

fn size(width: f64, height: f64) -> typst::layout::Size { typst::layout::Size::new(Abs::pt(width), Abs::pt(height)) }

fn point(x: f64, y: f64) -> Point { Point::new(Abs::pt(x), Abs::pt(y)) }

fn dimensions(frame: &Frame) -> Size { Size { width: frame.width().to_pt(), height: frame.height().to_pt() } }
