use itertools::{Itertools as _, izip};
use kurbo::{Arc, BezPath, PathEl, Rect, SvgArc, Vec2};
use merman_layout_shoal::{EdgeGeometry, EdgeId, Endpoint, Graph, LayoutGeometry, Side, TruncatedRoute};
use merman_render_core::Bounds;
use merman_render_core::route_paint::{Clearance, CurveTerminals, ObstacleOwner, RouteCommand, RouteCommandError, RoutePaintError, RoutePaintMode, RoutePaintRequest, RoutePaintScratch, RoutePaintWork, RouteStyle, group_lead_side, marker_obstacle};
use merman_render_core::route_types::{self, BorderStitch, Marker};
use rustc_hash::{FxBuildHasher, FxHashMap};

// --- [ROUTING] -------------------------------------------------------------------------

pub(in crate::diagrams) struct Painter<'a> {
    geometry: &'a LayoutGeometry,
    graph: &'a Graph,
    clearance: Clearance,
    stitches: FxHashMap<usize, Vec<BorderStitch>>,
    contacts: Vec<[(route_types::Endpoint, Side); 2]>,
    scratch: RoutePaintScratch,
}

impl<'a> Painter<'a> {
    pub(in crate::diagrams) fn new(
        geometry: &'a LayoutGeometry,
        graph: &'a Graph,
        markers: impl Iterator<Item = [Marker; 2]>,
    ) -> Result<Self, RoutePaintError> {
        let nodes = (0..).zip(&geometry.nodes).map(|(index, rect)| {
            (Rect::new(rect.x, rect.y, rect.x + rect.width, rect.y + rect.height), ObstacleOwner::Node(index))
        });
        let titles = (0..).zip(geometry.groups.iter().zip(&graph.groups)).filter_map(|(index, (group, spec))| {
            Some((centered(group.title_center?, spec.title?), ObstacleOwner::GroupTitle(index)))
        });
        let labels = geometry.edges.iter().zip(&graph.edges).enumerate().flat_map(|(index, (edge, spec))| {
            izip!(label_centers(edge), [spec.start_label, spec.label, spec.end_label]).filter_map(move |(center, size)| {
                Some((centered(center?, size?), ObstacleOwner::EdgeLabel(index)))
            })
        });
        let contacts = endpoints(graph, &geometry.truncated_routes).zip(&geometry.edges).map(|([start, end], edge)| {
            let (start_side, end_side) = edge.ports;
            let points = &edge.points;
            let lead = |endpoint, side, contact, neighbor| match (endpoint, contact, neighbor) {
                (Endpoint::Group(_), Some(&contact), Some(&neighbor)) => group_lead_side(side, contact, neighbor),
                _ => side,
            };
            [
                (endpoint(start), lead(start, start_side, points.first(), points.get(1))),
                (endpoint(end), lead(end, end_side, points.last(), points.iter().rev().nth(1))),
            ]
        }).collect::<Vec<_>>();
        let markers = izip!(&geometry.edges, &contacts, markers).enumerate().flat_map(|(index, (edge, &[(from, from_side), (to, to_side)], [start, end]))| {
            let footprint = |marker: Marker| Marker { trim: 0.0, depth: marker.trim + marker.depth, width: marker.width };
            [
                edge.points.first().and_then(|&point| marker_obstacle(index, from, point, from_side, footprint(start))),
                edge.points.last().and_then(|&point| marker_obstacle(index, to, point, to_side, footprint(end))),
            ].into_iter().flatten()
        });
        let clearance = Clearance::new(nodes.chain(titles).chain(labels).chain(markers).collect())?;
        let stitches = geometry.border_stitches.iter().map(|stitch| {
            BorderStitch { edge: stitch.edge.0.strict_cast::<usize>(), point: stitch.point, group: stitch.group.0, side: stitch.side }
        }).into_group_map_by_with_hasher(|stitch| stitch.edge, FxBuildHasher);
        Ok(Self { geometry, graph, clearance, stitches, contacts, scratch: RoutePaintScratch::default() })
    }

    pub(in crate::diagrams) fn sides(&self, index: usize) -> [Side; 2] {
        self.contacts[index].map(|(_, side)| side)
    }

    pub(in crate::diagrams) fn path(
        &mut self,
        index: usize,
        style: RouteStyle,
        [start, end]: [Marker; 2],
    ) -> Result<(Bounds, BezPath), RoutePaintError> {
        let spec = &self.graph.edges[index];
        let edge = &self.geometry.edges[index];
        let [(from, from_side), (to, to_side)] = self.contacts[index];
        let clearance = self.clearance.for_edge(index, (from, to), Vec2::ZERO, spec.shaft_width / 2.0)
            .with_label_bounds(edge.label_center.zip(spec.label).map(|(center, size)| centered(center, size)))
            .with_terminal_labels(spec.start_label.is_some() || spec.end_label.is_some());
        let clearance = match edge.points.as_slice() {
            [start, .., end] => clearance.with_terminal_contacts((*start, *end)),
            _ => clearance,
        };
        let route = RoutePaintRequest {
            points: &edge.points,
            sides: (from_side, to_side),
            style,
            markers: (start, end),
            curve_terminals: CurveTerminals::Fixed,
            stitches: self.stitches.get(&index).map_or(&[], Vec::as_slice),
            clearance: Some(clearance),
        };
        let mut commands = Vec::new();
        let bounds = route.paint_commands(&mut self.scratch, RoutePaintMode::Solved, &mut commands, |command, output| {
            match command {
                RouteCommand::MoveTo(start) => output.push(PathEl::MoveTo(start)),
                RouteCommand::LineTo(end) => output.push(PathEl::LineTo(end)),
                RouteCommand::CubicTo { control1, control2, end } => output.push(PathEl::CurveTo(control1, control2, end)),
                RouteCommand::QuarterArcTo { radius, clockwise, end } => {
                    let arc = output.last().and_then(|element| element.end_point()).and_then(|cursor| {
                        Arc::from_svg_arc(&SvgArc { from: cursor, to: end, radii: Vec2::new(radius, radius), x_rotation: 0.0, large_arc: false, sweep: clockwise })
                    });
                    match arc {
                        Some(arc) => arc.to_cubic_beziers(0.001, |a, b, end| output.push(PathEl::CurveTo(a, b, end))),
                        None => output.push(PathEl::LineTo(end)),
                    }
                }
            }
            Ok::<_, core::convert::Infallible>(())
        }, RoutePaintWork::unmetered()).map_err(|error| match error {
            RouteCommandError::Geometry(error) => error,
            RouteCommandError::Sink(never) => match never {},
        })?;
        Ok((bounds, BezPath::from_vec(commands)))
    }
}

pub(in crate::diagrams) fn endpoints(graph: &Graph, truncated: &[TruncatedRoute]) -> impl Iterator<Item = [Endpoint; 2]> {
    let mut truncated = truncated.iter().peekable();
    (0..).map(EdgeId).zip(&graph.edges).map(move |(id, spec)| {
        truncated.next_if(|route| route.edge == id).map_or([spec.source, spec.target], |route| [route.source, route.target])
    })
}

pub(in crate::diagrams) fn label_centers(edge: &EdgeGeometry) -> [Option<merman_layout_shoal::Point>; 3] {
    [edge.start_label_center, edge.label_center, edge.end_label_center]
}

fn endpoint(value: Endpoint) -> route_types::Endpoint {
    match value {
        Endpoint::Node(id) => route_types::Endpoint::Node(id.0),
        Endpoint::Group(id) => route_types::Endpoint::Group(id.0),
    }
}

pub(super) fn centered(center: merman_layout_shoal::Point, size: merman_layout_shoal::Size) -> Rect {
    Rect::from_center_size((center.x, center.y), (size.width, size.height))
}

