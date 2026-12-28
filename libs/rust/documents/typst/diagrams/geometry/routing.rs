use indexmap::IndexMap;
use itertools::{Itertools as _, izip};
use kurbo::{Line, PathSeg, Rect};
use merman_layout_shoal::ortho::{OrthogonalSpan, SpanRouteRequest, route_spans};
use merman_layout_shoal::{Axis, EdgeGeometry, EdgeSpec, Endpoint, Graph, GroupId, LayoutError, LayoutGeometry, NoopWorkControl, Options, Point, PortSideHint, RoutePoint, ShapeContourHint, Side, Size, TitlePosition};
use merman_render_core::route_paint::{marker_bounds, marker_lead};
use merman_render_core::route_types::Marker;

use super::curves::{centered, label_centers};
use super::{Route, contours};

// --- [CONTAINMENT] ---------------------------------------------------------------------

fn rectangle(rect: merman_layout_shoal::Rect) -> Rect {
    Rect::from_origin_size((rect.x, rect.y), (rect.width, rect.height))
}

fn frame(rect: Rect) -> merman_layout_shoal::Rect {
    merman_layout_shoal::Rect { x: rect.x0, y: rect.y0, width: rect.width(), height: rect.height() }
}

pub(super) fn enclose(graph: &Graph, geometry: &mut LayoutGeometry) {
    let mut contents = graph.nodes.iter().zip(&geometry.nodes)
        .filter_map(|(node, &rect)| Some((node.parent?, rectangle(rect)))).into_group_map();
    let mut children = (0..).map(GroupId).zip(&geometry.groups).map(|(id, group)| (group.parent, id)).into_group_map();
    let mut stack = children.remove(&None).unwrap_or_default();
    let order = core::iter::from_fn(|| {
        let id = stack.pop()?;
        stack.extend(children.remove(&Some(id)).into_iter().flatten());
        Some(id)
    }).collect_vec();
    order.into_iter().rev().for_each(|id| {
        let index = id.0.strict_cast::<usize>();
        let group = &mut geometry.groups[index];
        let spec = &graph.groups[index];
        let padding = spec.padding;
        let title = spec.title.unwrap_or_default();
        let reserve = title.height;
        let bottom = matches!(spec.title_position, TitlePosition::BottomLeft | TitlePosition::BottomCenter | TitlePosition::BottomRight);
        let content = contents.remove(&id).into_iter().flatten().reduce(|a, b| a.union(b))
            .unwrap_or_else(|| Rect::from_center_size(rectangle(group.rect).center(), (0.0, 0.0)));
        let size = (
            (content.width().max(title.width) + padding.left + padding.right).max(spec.min_size.width),
            (content.height() + padding.top + padding.bottom + reserve).max(spec.min_size.height),
        );
        let center = content.center() + kurbo::Vec2::new(
            (padding.right - padding.left) / 2.0,
            (padding.bottom - padding.top + match bottom { true => reserve, false => -reserve }) / 2.0,
        );
        let outer = Rect::from_center_size(center, size);
        group.rect = frame(outer);
        group.effective_padding = padding;
        group.title_center = spec.title.map(|title| Point {
            x: match spec.title_position {
                TitlePosition::TopLeft | TitlePosition::BottomLeft => outer.x0 + padding.left + title.width / 2.0,
                TitlePosition::TopRight | TitlePosition::BottomRight => outer.x1 - padding.right - title.width / 2.0,
                _ => content.center().x,
            },
            y: match bottom {
                true => outer.y1 - (padding.bottom + title.height) / 2.0,
                false => outer.y0 + (padding.top + title.height) / 2.0,
            },
        });
        group.title_struck = false;
        group.parent.into_iter().for_each(|parent| contents.entry(parent).or_default().push(outer));
    });
}

// --- [TERMINALS] -----------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Lead {
    tip: RoutePoint,
    gate: RoutePoint,
    side: Side,
}

impl Route {
    pub(super) fn constrained(&self) -> bool {
        self.bounds.is_some() || !self.via.is_empty() || self.alternatives.iter().any(|ports| !ports.is_empty())
    }
}

pub(super) fn markers(spec: &EdgeSpec) -> [Marker; 2] {
    [spec.start_marker, spec.end_marker].map(|metric| Marker { depth: metric.length, width: metric.width, ..Marker::default() })
}

fn offset(side: Side, distance: f64) -> kurbo::Vec2 {
    match side {
        Side::Left => kurbo::Vec2::new(-distance, 0.0),
        Side::Right => kurbo::Vec2::new(distance, 0.0),
        Side::Top => kurbo::Vec2::new(0.0, -distance),
        Side::Bottom => kurbo::Vec2::new(0.0, distance),
    }
}

fn segment(a: RoutePoint, b: RoutePoint) -> Line { Line::new((a.x, a.y), (b.x, b.y)) }

fn span(a: RoutePoint, b: RoutePoint) -> Rect { Rect::from_points((a.x, a.y), (b.x, b.y)) }

fn connect(
    spec: &EdgeSpec,
    route: &Route,
    request: &SpanRouteRequest<'_>,
    groups: &[merman_layout_shoal::GroupGeometry],
    contours: &[ShapeContourHint],
) -> Result<((Side, Side), Vec<RoutePoint>), LayoutError> {
    let sides = [Side::Left, Side::Right, Side::Top, Side::Bottom];
    let gap = request.edge_separation / 2.0;
    let clear = |area: Rect, except: &[Endpoint]| {
        request.bounds.is_none_or(|bounds| rectangle(bounds).contains_rect(area))
            && !request.obstacles.iter().enumerate().any(|(index, &obstacle)| {
                let obstacle = rectangle(obstacle).inflate(gap, gap);
                !except.iter().any(|id| matches!(id, Endpoint::Node(id) if id.0.strict_cast::<usize>() == index))
                    && area.x0 < obstacle.x1 && area.x1 > obstacle.x0 && area.y0 < obstacle.y1 && area.y1 > obstacle.y0
            })
    };
    let leads = |endpoint, port, marker, fraction| {
        let (rect, hint) = match endpoint {
            Endpoint::Node(id) => (request.obstacles[id.0.strict_cast::<usize>()], contours[id.0.strict_cast::<usize>()]),
            Endpoint::Group(id) => (groups[id.0.strict_cast::<usize>()].rect, ShapeContourHint::Rectangle),
        };
        sides.into_iter().filter_map(|side| {
            let span = match side.axis() { Axis::Horizontal => rect.height, Axis::Vertical => rect.width };
            let across = match port {
                PortSideHint::FixedOffset { side: face, offset } if face == side => offset,
                PortSideHint::Auto => span * fraction,
                PortSideHint::Side(face) if face == side => span * fraction,
                _ => return None,
            };
            let tip = contours::contact(rect, hint, side, across);
            let border = contours::contact(rect, ShapeContourHint::Rectangle, side, across);
            let (_, lead) = marker_lead(tip, side, marker);
            let delta = offset(side, (gap + segment(tip, border).length()).max((lead.x - tip.x).hypot(lead.y - tip.y)));
            let gate = RoutePoint::new(tip.x + delta.x, tip.y + delta.y, side.axis());
            Some(Lead { tip, gate, side })
        }).collect_vec()
    };
    let spread = match spec.source == spec.target { true => 1.0 / 6.0, false => 0.0 };
    let [starts, ends] = &route.alternatives;
    let [start_marker, end_marker] = markers(spec);
    let mut start = core::iter::once(spec.source_port).chain(starts.iter().copied()).flat_map(|port| leads(spec.source, port, start_marker, -spread)).collect_vec();
    let mut end = core::iter::once(spec.target_port).chain(ends.iter().copied()).flat_map(|port| leads(spec.target, port, end_marker, spread)).collect_vec();
    let via = route.via.iter().dedup().map(|p| kurbo::Point::new(p.x.to_pt(), p.y.to_pt())).collect_vec();
    let direct = start.iter().cartesian_product(&end).filter_map(|(a, b)| {
        let line = segment(a.tip, b.tip);
        let direction = offset(a.side, 1.0);
        let straight = a.side != b.side && a.side.axis() == b.side.axis() && (line.p1 - line.p0).dot(direction) > 0.0
            && core::iter::once(line.p0).chain(via.iter().copied()).chain([line.p1]).tuple_windows().all(|(u, v)| {
                (v - u).cross(direction) == 0.0 && (v - u).dot(direction) >= 0.0
            });
        (straight && clear(span(a.tip, b.tip), &[spec.source, spec.target])).then(|| (line.length(), *a, *b))
    }).min_by(|a, b| a.0.total_cmp(&b.0));
    match direct {
        Some((_, a, b)) => return Ok(((a.side, b.side), core::iter::once(a.tip)
            .chain(via.into_iter().map(|p| RoutePoint::new(p.x, p.y, a.side.axis()))).chain([b.tip]).dedup().collect())),
        None => {}
    }
    start.retain(|lead| clear(span(lead.tip, lead.gate), &[spec.source]));
    end.retain(|lead| clear(span(lead.tip, lead.gate), &[spec.target]));
    let stops = via.into_iter().map(|point| {
        let terminal = start.iter().chain(&end).find(|lead| span(lead.tip, lead.gate).contains_rect(Rect::from_points(point, point)));
        sides.map(|side| {
            let tip = RoutePoint::new(point.x, point.y, side.axis());
            Lead { tip, gate: terminal.map_or(tip, |lead| lead.gate), side }
        }).to_vec()
    }).collect_vec();
    let stops = core::iter::once(start).chain(stops).chain([end]).collect_vec();
    let legs = stops.array_windows::<2>().map(|[from, to]| {
        from.iter().cartesian_product(to).map(|(&a, &b)| {
            let span = OrthogonalSpan { start: (a.gate, a.side), end: (b.gate, b.side) };
            let mut search = *request;
            search.spans = core::slice::from_ref(&span);
            let path = match ((a.gate.x, a.gate.y) == (b.gate.x, b.gate.y), a.tip.x == b.tip.x || a.tip.y == b.tip.y) {
                (true, true) => Some(Vec::new()),
                _ => route_spans(&search, &mut NoopWorkControl)?.pop().flatten(),
            };
            Ok::<_, LayoutError>(path.map(|path| {
                let points = core::iter::once(a.tip).chain(path).chain([b.tip]).dedup_by(|u, v| u.x == v.x && u.y == v.y).collect_vec();
                let length = points.array_windows().map(|&[a, b]| segment(a, b).length()).sum::<f64>();
                (length, a.side, b.side, points)
            }))
        }).process_results(|paths| paths.flatten().min_by(|a, b| a.0.total_cmp(&b.0).then(a.3.len().cmp(&b.3.len()))))?
            .ok_or(LayoutError::Unroutable("no path through the requested waypoints and bounds"))
    }).collect::<Result<Vec<_>, LayoutError>>()?;
    let (first, last) = legs.first().zip(legs.last()).ok_or(LayoutError::Unroutable("missing endpoints"))?;
    let ports = (first.1, last.2);
    let points = legs.into_iter().flat_map(|(_, _, _, points)| points).dedup_by(|u, v| u.x == v.x && u.y == v.y).collect_vec();
    (points.len() >= 2).then_some((ports, points)).ok_or(LayoutError::Unroutable("coincident ports need a detour"))
}

// --- [PLACEMENT] -----------------------------------------------------------------------

fn labels(spec: &EdgeSpec) -> [Option<Size>; 3] { [spec.start_label, spec.label, spec.end_label] }

fn anchor(points: &[RoutePoint], size: Size, slot: usize, gap: f64, occupied: &[Rect]) -> Option<Point> {
    let mut segments = points.array_windows().map(|&[a, b]| segment(a, b)).filter(|part| part.length() > 0.0);
    let part = match slot {
        0 => segments.next(),
        2 => segments.next_back(),
        _ => segments.max_by(|a, b| a.length().total_cmp(&b.length())),
    }?;
    let unit = (part.p1 - part.p0).normalize();
    let origin = match slot {
        0 => part.p0 + unit * (half_projection(unit, size) + gap),
        2 => part.p1 - unit * (half_projection(unit, size) + gap),
        _ => part.midpoint(),
    };
    let normal = unit.turn_90();
    let shift = normal * (gap + half_projection(normal, size));
    [origin - shift, origin + shift].map(|p| Point { x: p.x, y: p.y }).into_iter()
        .min_by_key(|&point| occupied.iter().filter(|rect| centered(point, size).overlaps(**rect)).count())
}

fn half_projection(unit: kurbo::Vec2, size: Size) -> f64 {
    (size.width * unit.x.abs() + size.height * unit.y.abs()) / 2.0
}

pub(super) fn place<'a>(
    graph: &Graph,
    options: &Options,
    geometry: &mut LayoutGeometry,
    pinned: bool,
    routes: impl Iterator<Item = (usize, &'a Route)>,
) -> Result<(), LayoutError> {
    let routes = routes.collect::<IndexMap<_, _>>();
    let reroute = |index: usize| pinned || routes.get(&index).is_some_and(|route| route.constrained());
    geometry.border_stitches.retain(|stitch| !reroute(stitch.edge.0.strict_cast()));
    geometry.truncated_routes.retain(|route| !reroute(route.edge.0.strict_cast()));
    let titles = geometry.groups.iter().zip(&graph.groups).filter_map(|(group, spec)| Some(frame(centered(group.title_center?, spec.title?))));
    let obstacles = geometry.nodes.iter().copied().chain(titles).collect_vec();
    let contours = graph.nodes.iter().map(|spec| contours::oriented(spec, &graph.groups, &geometry.groups, geometry.direction).0).collect_vec();
    let mut occupied = obstacles.iter().copied().map(rectangle).collect_vec();
    routes.iter().try_for_each(|(&index, &route)| {
        let spec = &graph.edges[index];
        let (prior, remaining) = geometry.edges.split_at_mut(index);
        let edge = &mut remaining[0];
        let gap = (options.spacing.edge + spec.shaft_width) / 2.0;
        let sizes = labels(spec);
        let auto = match reroute(index) {
            false => label_centers(edge),
            true => {
                let trails = prior.iter().map(|edge| edge.points.as_slice()).collect_vec();
                let mut request = SpanRouteRequest::new(&obstacles, &[], gap * 2.0);
                request.parallel_spacing = options.spacing.edge;
                request.trails = &trails;
                request.bounds = route.bounds.map(|rect| frame(Rect::new(rect.min.x.to_pt(), rect.min.y.to_pt(), rect.max.x.to_pt(), rect.max.y.to_pt())));
                (edge.ports, edge.points) = connect(spec, route, &request, &geometry.groups, &contours)?;
                edge.corridor_clearance = 0.0;
                [0, 1, 2].map(|slot| anchor(&edge.points, sizes[slot]?, slot, gap, &occupied))
            }
        };
        [edge.start_label_center, edge.label_center, edge.end_label_center] = [0, 1, 2].map(|slot| {
            route.labels[slot].map(|point| Point { x: point.x.to_pt(), y: point.y.to_pt() })
                .or(auto[slot])
        });
        occupied.extend(izip!(label_centers(edge), sizes).filter_map(|(point, size)| Some(centered(point?, size?))));
        Ok(())
    })
}

// --- [DRAWING] -------------------------------------------------------------------------

pub(super) fn extent(graph: &Graph, geometry: &LayoutGeometry) -> Rect {
    let nodes = geometry.nodes.iter().copied().chain(geometry.groups.iter().map(|group| group.rect)).map(rectangle);
    let edges = graph.edges.iter().zip(&geometry.edges).flat_map(|(spec, edge)| {
        let stroke = spec.shaft_width / 2.0;
        let knots = edge.points.iter().map(move |p| Rect::new(p.x, p.y, p.x, p.y).inflate(stroke, stroke));
        let markers = izip!([edge.points.first(), edge.points.last()], [edge.ports.0, edge.ports.1], markers(spec))
            .filter_map(|(point, side, marker)| marker_bounds(*point?, side, marker));
        let captions = izip!(label_centers(edge), labels(spec)).filter_map(|(center, size)| Some(centered(center?, size?)));
        knots.chain(markers).chain(captions)
    });
    nodes.chain(edges).reduce(|a, b| a.union(b)).unwrap_or_default()
}

pub(super) fn crossings(edges: &[EdgeGeometry]) -> u64 {
    edges.iter().array_combinations().map(|[a, b]| {
        a.points.array_windows().cartesian_product(b.points.array_windows()).filter(|&(&[a, b], &[c, d])| {
            let (a, b) = (segment(a, b), segment(c, d));
            PathSeg::Line(a).intersect_line(b).iter().any(|hit| {
                hit.line_t > 0.0 && hit.line_t < 1.0 && hit.segment_t > 0.0 && hit.segment_t < 1.0
            })
        }).count().strict_cast::<u64>()
    }).sum()
}
