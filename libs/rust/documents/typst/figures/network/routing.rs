use core::iter;

use indexmap::IndexMap;
use itertools::{Itertools as _, izip};
use kurbo::{Line, PathSeg, Rect};
use merman_layout_shoal::ortho::{OrthogonalSpan, SpanRouteRequest, route_spans};
use merman_layout_shoal::{
    Axis, EdgeGeometry, EdgeSpec, Endpoint, Graph, LayoutError, LayoutGeometry, LayoutOutput, NoopWorkControl, Options, PORT_INK_GAP, Point, PortSideHint, RoutePoint, ShapeContourHint, Side, Size,
    Spacing, TitlePosition, layout,
};
use merman_render_core::route_paint::{marker_bounds, marker_lead};
use merman_render_core::route_types::Marker;

use super::curves::{centered, endpoints, label_centers};
use super::{Route, contours, group_order, point};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Lead {
    tip: RoutePoint,
    gate: RoutePoint,
    side: Side,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GRAPH_LAYOUT]

pub(super) fn solve<'route>(
    graph: &Graph,
    options: &Options,
    positions: impl Iterator<Item = Option<typst::layout::Point>>,
    routes: impl Iterator<Item = &'route Route>,
) -> Result<(LayoutOutput, typst::layout::Rect), LayoutError> {
    let mut output = layout(graph, options)?;
    let geometry = &mut output.geometry;
    endpoints(graph, &geometry.truncated_routes)
        .zip(&mut geometry.edges)
        .filter_map(|([source, target], edge)| {
            let (start, rest) = edge.points.split_first_mut()?;
            Some([(source, edge.ports.0, start), (target, edge.ports.1, rest.last_mut()?)])
        })
        .flatten()
        .filter_map(|(endpoint, side, point)| match endpoint {
            Endpoint::Group(_) => None,
            Endpoint::Node(id) => Some((id.0.strict_cast::<usize>(), side, point)),
        })
        .for_each(|(index, side, point)| {
            let rect = geometry.nodes[index];
            let (hint, _) = contours::oriented(&graph.nodes[index], &graph.groups, &geometry.groups, geometry.direction);
            match side.axis() {
                Axis::Horizontal => point.x = contours::contact(rect, hint, side, point.y - rect.center().y).x,
                Axis::Vertical => point.y = contours::contact(rect, hint, side, point.x - rect.center().x).y,
            }
        });
    let mut pins = iter::zip(&mut geometry.nodes, positions).filter_map(|(rect, position)| Some((rect, position?))).peekable();
    let pinned = pins.peek().is_some();
    pins.for_each(|(rect, position)| {
        rect.x = position.x.to_pt();
        rect.y = position.y.to_pt();
    });
    _ = pinned.then(|| enclose(graph, geometry));
    let mut edits = routes.enumerate().filter(|(_, route)| pinned || route.constrained() || route.labels.iter().any(Option::is_some)).peekable();
    let stats = &mut output.stats;
    (stats.routed_crossings, stats.truncated_border_ports) = match edits.peek() {
        None => (stats.routed_crossings, stats.truncated_border_ports),
        Some(_) => {
            place(graph, options, geometry, pinned, edits)?;
            (crossings(&geometry.edges), geometry.truncated_routes.len().strict_cast())
        }
    };
    let bounds = extent(graph, geometry);
    geometry.bounds = Size { width: bounds.width(), height: bounds.height() };
    Ok((output, typst::layout::Rect::new(point(bounds.x0, bounds.y0), point(bounds.x1, bounds.y1))))
}

impl Route {
    fn constrained(&self) -> bool { self.bounds.is_some() || !self.via.is_empty() || self.alternatives.iter().any(|ports| !ports.is_empty()) }
}

fn enclose(graph: &Graph, geometry: &mut LayoutGeometry) {
    let mut contents = iter::zip(&graph.nodes, &geometry.nodes).filter_map(|(node, &rect)| Some((node.parent?, rectangle(rect)))).into_group_map();
    group_order(&geometry.groups).collect_vec().into_iter().rev().for_each(|id| {
        let index = id.0.strict_cast::<usize>();
        let group = &mut geometry.groups[index];
        let spec = &graph.groups[index];
        let padding = spec.padding;
        let header = spec.title.unwrap_or_default();
        let reserve = header.height;
        let content = contents.remove(&id).into_iter().flatten().reduce(|area, rect| area.union(rect)).unwrap_or_else(|| Rect::from_center_size(rectangle(group.rect).center(), (0.0, 0.0)));
        let size = ((content.width().max(header.width) + padding.left + padding.right).max(spec.min_size.width), (content.height() + padding.top + padding.bottom + reserve).max(spec.min_size.height));
        let enclosure = |shift| {
            let center = content.center() + kurbo::Vec2::new((padding.right - padding.left) / 2.0, (padding.bottom - padding.top).midpoint(shift));
            Rect::from_center_size(center, size)
        };
        let (outer, title_y) = match spec.title_position {
            TitlePosition::BottomLeft | TitlePosition::BottomCenter | TitlePosition::BottomRight => {
                let area = enclosure(reserve);
                (area, area.y1 - padding.bottom.midpoint(reserve))
            }
            _ => {
                let area = enclosure(-reserve);
                (area, area.y0 + padding.top.midpoint(reserve))
            }
        };
        group.rect = frame(outer);
        group.effective_padding = padding;
        group.title_center = spec.title.map(|title| Point {
            x: match spec.title_position {
                TitlePosition::TopLeft | TitlePosition::BottomLeft => outer.x0 + padding.left + title.width / 2.0,
                TitlePosition::TopRight | TitlePosition::BottomRight => outer.x1 - padding.right - title.width / 2.0,
                _ => content.center().x,
            },
            y: title_y,
        });
        group.title_struck = false;
        group.parent.into_iter().for_each(|parent| contents.entry(parent).or_default().push(outer));
    });
}

// --- [EDGE_ROUTING]

pub(super) fn connect(
    spec: &EdgeSpec,
    route: &Route,
    request: &SpanRouteRequest<'_>,
    spacing: &Spacing,
    groups: &[merman_layout_shoal::GroupGeometry],
    contours: &[ShapeContourHint],
) -> Result<((Side, Side), Vec<RoutePoint>), LayoutError> {
    let mut request = *request;
    request.bounds = route.bounds.map(|rect| frame(Rect::new(rect.min.x.to_pt(), rect.min.y.to_pt(), rect.max.x.to_pt(), rect.max.y.to_pt())));
    let sides = [Side::Left, Side::Right, Side::Top, Side::Bottom];
    let gap = request.edge_separation / 2.0;
    let clear = |area: Rect, except: &[Endpoint]| {
        request.bounds.is_none_or(|bounds| rectangle(bounds).contains_rect(area))
            && !request.obstacles.iter().enumerate().any(|(index, &obstacle)| {
                let obstacle = rectangle(obstacle).inflate(gap, gap);
                !except.iter().any(|id| matches!(id, Endpoint::Node(id) if id.0.strict_cast::<usize>() == index))
                    && area.x0 < obstacle.x1
                    && area.x1 > obstacle.x0
                    && area.y0 < obstacle.y1
                    && area.y1 > obstacle.y0
            })
    };
    let ink = spec.start_marker.width.max(spec.shaft_width).midpoint(spec.end_marker.width.max(spec.shaft_width));
    let pitch = spacing.port_sep.max(spacing.min_port_pitch).max(ink + PORT_INK_GAP);
    let port_span = spacing.corner_clearance.mul_add(2.0, pitch);
    let leads = |endpoint, port, marker, shift: f64| {
        let (rect, hint) = match endpoint {
            Endpoint::Node(id) => (request.obstacles[id.0.strict_cast::<usize>()], contours[id.0.strict_cast::<usize>()]),
            Endpoint::Group(id) => (groups[id.0.strict_cast::<usize>()].rect, ShapeContourHint::Rectangle),
        };
        let (faces, fixed) = match &port {
            PortSideHint::Auto => (sides.as_slice(), None),
            PortSideHint::Side(side) => (core::slice::from_ref(side), None),
            PortSideHint::FixedOffset { side, offset } => (core::slice::from_ref(side), Some(*offset)),
        };
        faces
            .iter()
            .map(|&side| {
                let extent = match side.axis() {
                    Axis::Horizontal => rect.height,
                    Axis::Vertical => rect.width,
                };
                let across = fixed.unwrap_or_else(|| shift * (extent / port_span).min(1.0));
                let tip = contours::contact(rect, hint, side, across);
                let border = contours::contact(rect, ShapeContourHint::Rectangle, side, across);
                let (_, lead) = marker_lead(tip, side, marker);
                let delta = offset(side, (gap + segment(tip, border).length()).max((lead.x - tip.x).hypot(lead.y - tip.y)));
                let gate = RoutePoint::new(tip.x + delta.x, tip.y + delta.y, side.axis());
                Lead { tip, gate, side }
            })
            .collect_vec()
    };
    let spread = f64::from(spec.source == spec.target) * pitch / 2.0;
    let [starts, ends] = &route.alternatives;
    let [start_marker, end_marker] = markers(spec);
    let mut start = iter::once(spec.source_port).chain(starts.iter().copied()).flat_map(|port| leads(spec.source, port, start_marker, -spread)).collect_vec();
    let mut end = iter::once(spec.target_port).chain(ends.iter().copied()).flat_map(|port| leads(spec.target, port, end_marker, spread)).collect_vec();
    let via = route.via.iter().dedup().map(|point| kurbo::Point::new(point.x.to_pt(), point.y.to_pt())).collect_vec();
    let direct = start
        .iter()
        .cartesian_product(&end)
        .filter_map(|(&from, &to)| {
            let line = segment(from.tip, to.tip);
            let direction = offset(from.side, 1.0);
            let straight = from.side != to.side
                && from.side.axis() == to.side.axis()
                && (line.p1 - line.p0).dot(direction) > 0.0
                && iter::once(line.p0).chain(via.iter().copied()).chain([line.p1]).tuple_windows().all(|(first, last)| (last - first).cross(direction) == 0.0 && (last - first).dot(direction) >= 0.0);
            (straight && clear(span(from.tip, to.tip), &[spec.source, spec.target])).then(|| (line.length(), from, to))
        })
        .min_by(|short, long| short.0.total_cmp(&long.0));
    match direct {
        Some((_, from, to)) => {
            let points = via.into_iter().map(|point| RoutePoint::new(point.x, point.y, from.side.axis()));
            Ok(((from.side, to.side), iter::once(from.tip).chain(points).chain([to.tip]).dedup().collect()))
        }
        None => {
            start.retain(|lead| clear(span(lead.tip, lead.gate), &[spec.source]));
            end.retain(|lead| clear(span(lead.tip, lead.gate), &[spec.target]));
            detour(start, end, via, sides, request)
        }
    }
}

fn detour(start: Vec<Lead>, end: Vec<Lead>, via: Vec<kurbo::Point>, sides: [Side; 4], request: SpanRouteRequest<'_>) -> Result<((Side, Side), Vec<RoutePoint>), LayoutError> {
    let stops = via
        .into_iter()
        .map(|point| {
            let terminal = iter::chain(&start, &end).find(|lead| span(lead.tip, lead.gate).contains_rect(Rect::from_points(point, point)));
            sides
                .map(|side| {
                    let tip = RoutePoint::new(point.x, point.y, side.axis());
                    Lead { tip, gate: terminal.map_or(tip, |lead| lead.gate), side }
                })
                .to_vec()
        })
        .collect_vec();
    let stops = iter::once(start).chain(stops).chain([end]).collect_vec();
    let length = |&[first, last]: &[RoutePoint; 2]| segment(first, last).length();
    let legs = stops
        .array_windows::<2>()
        .map(|[from, to]| {
            from.iter()
                .cartesian_product(to)
                .map(|(&left, &right)| {
                    let path = match position(&right.tip) - position(&left.tip) {
                        kurbo::Vec2 { x: 0.0, .. } | kurbo::Vec2 { y: 0.0, .. } if position(&left.gate) == position(&right.gate) => Some(Vec::new()),
                        _ => {
                            let leg = OrthogonalSpan { start: (left.gate, left.side), end: (right.gate, right.side) };
                            let mut search = request;
                            search.spans = core::slice::from_ref(&leg);
                            route_spans(&search, &mut NoopWorkControl)?.pop().flatten()
                        }
                    };
                    Ok::<_, LayoutError>(path.map(|path| {
                        let points = iter::once(left.tip).chain(path).chain([right.tip]).dedup_by_key(position).collect_vec();
                        (points.array_windows().map(length).sum::<f64>(), left.side, right.side, points)
                    }))
                })
                .process_results(|paths| paths.flatten().min_by(|first, last| first.0.total_cmp(&last.0).then(first.3.len().cmp(&last.3.len()))))?
                .ok_or(LayoutError::Unroutable("no path through the requested waypoints and bounds"))
        })
        .collect::<Result<Vec<_>, LayoutError>>()?;
    let (first, last) = legs.first().zip(legs.last()).ok_or(LayoutError::Unroutable("missing endpoints"))?;
    let ports = (first.1, last.2);
    let points = legs.into_iter().flat_map(|(_, _, _, points)| points).dedup_by_key(position).collect_vec();
    (points.len() >= 2).then_some((ports, points)).ok_or(LayoutError::Unroutable("coincident ports need a detour"))
}

pub(super) fn markers(spec: &EdgeSpec) -> [Marker; 2] { [spec.start_marker, spec.end_marker].map(|metric| Marker { depth: metric.length, width: metric.width, ..Marker::default() }) }

fn offset(side: Side, distance: f64) -> kurbo::Vec2 {
    match side {
        Side::Left => kurbo::Vec2::new(-distance, 0.0),
        Side::Right => kurbo::Vec2::new(distance, 0.0),
        Side::Top => kurbo::Vec2::new(0.0, -distance),
        Side::Bottom => kurbo::Vec2::new(0.0, distance),
    }
}

// --- [LABEL_PLACEMENT]

fn place<'route>(graph: &Graph, options: &Options, geometry: &mut LayoutGeometry, pinned: bool, edits: impl Iterator<Item = (usize, &'route Route)>) -> Result<(), LayoutError> {
    let routes = edits
        .filter_map(|(index, route)| {
            let edge = &mut geometry.edges[index];
            let moved = pinned || route.constrained();
            let positions = label_centers(edge);
            [edge.start_label_center, edge.label_center, edge.end_label_center] =
                core::array::from_fn(|slot| route.labels[slot].map(|point| Point { x: point.x.to_pt(), y: point.y.to_pt() }).or(positions[slot].filter(|_| !moved)));
            moved.then_some((index, route))
        })
        .collect::<IndexMap<_, _>>();
    geometry.border_stitches.retain(|stitch| !routes.contains_key(&stitch.edge.0.strict_cast::<usize>()));
    geometry.truncated_routes.retain(|route| !routes.contains_key(&route.edge.0.strict_cast::<usize>()));
    let titles = iter::zip(&geometry.groups, &graph.groups).filter_map(|(group, spec)| Some(frame(centered(group.title_center?, spec.title?))));
    let obstacles = geometry.nodes.iter().copied().chain(titles).collect_vec();
    let contours = graph.nodes.iter().map(|spec| contours::oriented(spec, &graph.groups, &geometry.groups, geometry.direction).0).collect_vec();
    let reserved = iter::zip(&geometry.edges, &graph.edges).flat_map(|(edge, spec)| captions(edge, spec));
    let mut occupied = obstacles.iter().copied().map(rectangle).chain(reserved).collect_vec();
    routes.into_iter().try_for_each(|(index, route)| {
        let spec = &graph.edges[index];
        let (prior, remaining) = geometry.edges.split_at_mut(index);
        let edge = &mut remaining[0];
        let gap = options.spacing.edge.midpoint(spec.shaft_width);
        let sizes = labels(spec);
        let trails = prior.iter().map(|previous| previous.points.as_slice()).collect_vec();
        let mut request = SpanRouteRequest::new(&obstacles, &[], gap * 2.0);
        request.parallel_spacing = options.spacing.edge;
        request.trails = &trails;
        (edge.ports, edge.points) = connect(spec, route, &request, &options.spacing, &geometry.groups, &contours)?;
        edge.corridor_clearance = 0.0;
        let positions = label_centers(edge);
        [edge.start_label_center, edge.label_center, edge.end_label_center] = core::array::from_fn(|slot| {
            positions[slot].or_else(|| {
                let size = sizes[slot]?;
                let point = anchor(&edge.points, size, slot, gap, &options.spacing, &occupied)?;
                occupied.push(centered(point, size));
                Some(point)
            })
        });
        Ok(())
    })
}

const fn labels(spec: &EdgeSpec) -> [Option<Size>; 3] { [spec.start_label, spec.label, spec.end_label] }

pub(super) fn captions(edge: &EdgeGeometry, spec: &EdgeSpec) -> impl Iterator<Item = Rect> + use<> {
    iter::zip(label_centers(edge), labels(spec)).filter_map(|(center, size)| Some(centered(center?, size?)))
}

fn anchor(points: &[RoutePoint], size: Size, slot: usize, gap: f64, spacing: &Spacing, occupied: &[Rect]) -> Option<Point> {
    let mut segments = points.array_windows().map(|&[first, last]| segment(first, last)).filter(|part| part.length() > 0.0);
    let part = match slot {
        0 => segments.next(),
        2 => segments.next_back(),
        _ => segments.max_by(|first, last| first.length().total_cmp(&last.length())),
    }?;
    let unit = (part.p1 - part.p0).normalize();
    let along = unit * (half_projection(unit, size) + gap.max(spacing.end_label_along));
    let (origin, clearance) = match slot {
        0 => (part.p0 + along, gap.max(spacing.end_label_across)),
        2 => (part.p1 - along, gap.max(spacing.end_label_across)),
        _ => (part.midpoint(), gap),
    };
    let normal = unit.turn_90();
    let shift = normal * (clearance + half_projection(normal, size));
    [origin - shift, origin + shift].map(|center| Point { x: center.x, y: center.y }).into_iter().min_by_key(|&point| {
        let bounds = centered(point, size);
        occupied.iter().filter(|&&rect| bounds.overlaps(rect)).count()
    })
}

fn half_projection(unit: kurbo::Vec2, size: Size) -> f64 { (size.width * unit.x.abs()).midpoint(size.height * unit.y.abs()) }

// --- [DRAWING_METRICS]

fn extent(graph: &Graph, geometry: &LayoutGeometry) -> Rect {
    let nodes = geometry.nodes.iter().copied().chain(geometry.groups.iter().map(|group| group.rect)).map(rectangle);
    let edges = iter::zip(&graph.edges, &geometry.edges).flat_map(|(spec, edge)| {
        let stroke = spec.shaft_width / 2.0;
        let knots = edge.points.iter().map(move |knot| Rect::new(knot.x, knot.y, knot.x, knot.y).inflate(stroke, stroke));
        let markers = izip!([edge.points.first(), edge.points.last()], <[Side; 2]>::from(edge.ports), markers(spec)).filter_map(|(point, side, marker)| marker_bounds(*point?, side, marker));
        knots.chain(markers).chain(captions(edge, spec))
    });
    nodes.chain(edges).reduce(|area, rect| area.union(rect)).unwrap_or_default()
}

fn crossings(edges: &[EdgeGeometry]) -> u64 {
    edges
        .iter()
        .array_combinations()
        .map(|[first, second]| {
            first
                .points
                .array_windows()
                .cartesian_product(second.points.array_windows())
                .filter(|&(&[from, to], &[start, end])| {
                    PathSeg::Line(segment(from, to)).intersect_line(segment(start, end)).iter().any(|hit| hit.line_t > 0.0 && hit.line_t < 1.0 && hit.segment_t > 0.0 && hit.segment_t < 1.0)
                })
                .count()
                .strict_cast::<u64>()
        })
        .sum()
}

// --- [GEOMETRY]

pub(super) fn rectangle(rect: merman_layout_shoal::Rect) -> Rect { Rect::from_origin_size((rect.x, rect.y), (rect.width, rect.height)) }

const fn frame(rect: Rect) -> merman_layout_shoal::Rect { merman_layout_shoal::Rect { x: rect.x0, y: rect.y0, width: rect.width(), height: rect.height() } }

const fn position(knot: &RoutePoint) -> kurbo::Point { kurbo::Point::new(knot.x, knot.y) }

fn segment(from: RoutePoint, to: RoutePoint) -> Line { Line::new(position(&from), position(&to)) }

fn span(from: RoutePoint, to: RoutePoint) -> Rect { Rect::from_points(position(&from), position(&to)) }
