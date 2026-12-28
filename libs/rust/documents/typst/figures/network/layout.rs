use core::iter;

use ecow::eco_format;
use indexmap::IndexMap;
use kurbo::{Affine, ParamCurve, ParamCurveDeriv, Point, Vec2};
use merman_layout_shoal::ortho::SpanRouteRequest;
use merman_layout_shoal::{
    Direction, EdgeSpec, FitWidthOptions, Graph, GroupId, GroupSpec, Insets, LayoutError, MarkerMetrics, NodeId, NodeSpec, Options, PortSideHint, Rect, RoutingStyle, ShapeContourHint, Side, Size,
    WidthPolicy,
};
use merman_render_core::route_paint::RouteStyle;
use rustc_hash::FxHashMap;
use typst::comemo::Tracked;
use typst::diag::HintedStrResult;
use typst::foundations::{Array, Context, Dict, Element, FromValue, IntoValue as _, NativeElement as _, Resolve as _, Smart, Str, StyleChain, Value, array, dict, func};
use typst::layout::{Abs, Alignment, Axes, Dir, Length, Rel, Sides};
use typst::visualize::{CircleElem, CurveClose, CurveCubic, CurveItem, CurveLine, CurveMove, EllipseElem, RectElem, SquareElem};

use super::curves::Painter;
use super::{Route, routing};
use crate::layout::curve::curve;

// --- [LAYOUT] --------------------------------------------------------------------------

#[func(contextual)]
pub(crate) fn shoal(
    context: Tracked<'_, Context<'_>>,
    sizes: Dict,
    edges: Vec<Dict>,
    #[named]
    #[default(Dir::LTR)]
    direction: Dir,
    #[named]
    #[default]
    width: Option<Length>,
    #[named]
    #[default]
    spacing: Dict,
    #[named]
    #[default]
    groups: Dict,
    #[named]
    #[default]
    positions: Dict,
    #[named]
    #[default(Value::Auto)]
    routing: Value,
) -> HintedStrResult<Dict> {
    let styles = context.styles()?;
    let (graph, constraints, nodes) = graph(sizes, &groups, edges, direction, styles)?;
    let route = match routing {
        Value::Auto => Ok(None),
        Value::Str(name) if RouteStyle::is_known_interpolate(&name) => Ok(Some(RouteStyle::from_interpolate(&name, 0.0))),
        Value::Length(radius) => Ok(Some(RouteStyle::Rounded(radius.resolve(styles).to_pt()))),
        value => Err(eco_format!("expected auto, a corner radius, or a Mermaid curve name, found {}", value.ty())),
    }?;
    let mut options = Options::default();
    options.routing = route.map_or(RoutingStyle::Orthogonal, RouteStyle::routing_style);
    options.inline_labels = false;
    options.width_policy = width.map_or(WidthPolicy::Natural, |width| WidthPolicy::FitWidth(FitWidthOptions::new(width.resolve(styles).to_pt()).with_rank_folding(true)));
    spacing.into_iter().try_for_each(|(key, value)| -> HintedStrResult<()> {
        let gap = value.cast::<Length>()?.resolve(styles).to_pt();
        let target = match key.as_str() {
            "rank" => Ok(&mut options.spacing.rank),
            "node" => Ok(&mut options.spacing.node),
            "edge" => Ok(&mut options.spacing.edge),
            "component" => Ok(&mut options.spacing.component),
            "port" => Ok(&mut options.spacing.port_sep),
            "corner" => Ok(&mut options.spacing.corner_clearance),
            "loop" => Ok(&mut options.spacing.loop_gap),
            _ => Err(eco_format!("unknown graph spacing `{key}`")),
        }?;
        *target = gap;
        Ok(())
    })?;
    let pins = nodes.keys().map(move |key| Ok(optional::<Axes<Length>>(&positions, key)?.map(|point| point.resolve(styles).to_point()))).collect::<HintedStrResult<Vec<_>>>()?;
    let (solved, bounds) = routing::solve(&graph, &options, pins.into_iter(), constraints.iter()).map_err(|error| eco_format!("{error}"))?;
    let geometry = solved.geometry;
    let mut drawing =
        route.map(|style| Painter::new(&geometry, &graph, graph.edges.iter().map(routing::markers)).map(|painter| (style, painter))).transpose().map_err(|error| eco_format!("{error}"))?;
    let boxes = nodes.into_keys().zip(&geometry.nodes).map(|(name, &rect)| (name, frame(rect).into_value())).collect::<Dict>();
    let containers = iter::zip(groups, &geometry.groups)
        .map(|((name, _), group)| {
            let mut container = frame(group.rect);
            container.insert("title-position".into(), group.title_center.map(|center| point(center.x, center.y)).into_value());
            (name, container.into_value())
        })
        .collect::<Dict>();
    let routes = geometry
        .edges
        .iter()
        .enumerate()
        .map(|(index, edge)| {
            let path = drawing.as_mut().map(|(style, painter)| painted(painter, index, *style, &graph.edges[index])).transpose()?;
            Ok(dict! {
                "points" => edge.points.iter().map(|position| point(position.x, position.y)).collect::<Array>(),
                "path" => path,
                "start-label-position" => edge.start_label_center.map(|position| point(position.x, position.y)),
                "label-position" => edge.label_center.map(|position| point(position.x, position.y)),
                "end-label-position" => edge.end_label_center.map(|position| point(position.x, position.y)),
                "reversed" => edge.reversed_for_ranking,
            }
            .into_value())
        })
        .collect::<HintedStrResult<Array>>()?;
    Ok(dict! {
        "nodes" => boxes,
        "groups" => containers,
        "edges" => routes,
        "x" => bounds.min.x,
        "y" => bounds.min.y,
        "width" => Abs::pt(geometry.bounds.width),
        "height" => Abs::pt(geometry.bounds.height),
        "components" => solved.stats.components,
        "crossings" => solved.stats.routed_crossings,
    })
}

#[func(contextual)]
pub(crate) fn route(context: Tracked<'_, Context<'_>>, boxes: Dict, connection: Dict, clearance: Length) -> HintedStrResult<Array> {
    let styles = context.styles()?;
    let (nodes, obstacles, contours) = boxes
        .into_iter()
        .map(|(name, record)| {
            let record = record.cast::<Dict>()?;
            let size = dimensions(&record, styles)?;
            Ok(((name, size), rectangle(&record, size, styles)?, contour(&record, styles)?))
        })
        .collect::<HintedStrResult<(_, Vec<_>, Vec<_>)>>()?;
    let (spec, route) = edge(connection, &nodes, styles)?;
    let request = SpanRouteRequest::new(&obstacles, &[], 2.0 * clearance.resolve(styles).to_pt().max(0.0));
    match routing::connect(&spec, &route, &request, &[], &contours) {
        Ok((_, points)) => Ok(points.into_iter().map(|position| point(position.x, position.y)).collect()),
        Err(LayoutError::Unroutable(_)) => Ok(Array::new()),
        Err(error) => Err(eco_format!("{error}").into()),
    }
}

fn painted(painter: &mut Painter<'_>, index: usize, style: RouteStyle, spec: &EdgeSpec) -> HintedStrResult<Dict> {
    let (bounds, path) = painter.path(index, style, routing::markers(spec)).map_err(|error| eco_format!("edge {index}: {error}"))?;
    let origin = Point::new(bounds.min_x, bounds.min_y);
    let local = |point: typst::layout::Point| Axes::new(point.x, point.y).map(|length| Rel::from(Length::from(length)));
    let tangent = path
        .segments()
        .filter_map(|segment| {
            let vector = match segment {
                kurbo::PathSeg::Line(line) => line.p1 - line.p0,
                kurbo::PathSeg::Quad(quad) => ParamCurve::end(&ParamCurveDeriv::deriv(&quad)).to_vec2(),
                kurbo::PathSeg::Cubic(cubic) => ParamCurve::end(&ParamCurveDeriv::deriv(&cubic)).to_vec2(),
            };
            (vector != Vec2::ZERO).then(|| vector.normalize())
        })
        .last()
        .map(|unit| array![unit.x, unit.y]);
    let local_path = Affine::translate(-origin.to_vec2()) * path;
    let commands = curve(local_path)
        .0
        .into_iter()
        .map(|item| {
            match item {
                CurveItem::Move(to) => CurveMove::new(local(to)).pack(),
                CurveItem::Line(to) => CurveLine::new(local(to)).pack(),
                CurveItem::Cubic(first, second, to) => CurveCubic::new(Some(Smart::Custom(local(first))), Some(local(second)), local(to)).pack(),
                CurveItem::Close => CurveClose::new().pack(),
            }
            .into_value()
        })
        .collect::<Array>();
    Ok(dict! {
        "x" => Abs::pt(origin.x), "y" => Abs::pt(origin.y),
        "width" => Abs::pt(bounds.max_x - origin.x), "height" => Abs::pt(bounds.max_y - origin.y),
        "commands" => commands, "tangent" => tangent,
    })
}

// --- [GRAPH] ---------------------------------------------------------------------------

fn graph(sizes: Dict, groups: &Dict, edges: Vec<Dict>, direction: Dir, styles: StyleChain<'_>) -> HintedStrResult<(Graph, Vec<Route>, IndexMap<Str, Size>)> {
    let flow = |orientation| match orientation {
        Dir::LTR => Direction::Right,
        Dir::RTL => Direction::Left,
        Dir::TTB => Direction::Down,
        Dir::BTT => Direction::Up,
    };
    let mut graph = Graph::default();
    graph.direction = flow(direction);
    let indices = iter::zip(groups, 0..).map(|((name, _), index)| (name, GroupId(index))).collect::<FxHashMap<_, _>>();
    let parent = |record: &Dict| -> HintedStrResult<_> {
        optional::<Option<Str>>(record, "parent")?.flatten().map(|name| indices.get(&name).copied().ok_or_else(|| eco_format!("unknown parent group `{name}`").into())).transpose()
    };
    graph.groups = iter::zip(groups, 0..)
        .map(|((_, record), index)| {
            let record = record.clone().cast::<Dict>()?;
            let mut group = GroupSpec::new(index);
            group.parent = parent(&record)?;
            group.direction = optional(&record, "direction")?.map(flow);
            group.title = optional::<Dict>(&record, "title-size")?.map(|size| dimensions(&size, styles)).transpose()?;
            let padding = optional::<Sides<Option<Length>>>(&record, "padding")?.unwrap_or_default().unwrap_or_default().resolve(styles).map(Abs::to_pt);
            group.padding = Insets { top: padding.top, left: padding.left, right: padding.right, bottom: padding.bottom };
            Ok(group)
        })
        .collect::<HintedStrResult<_>>()?;
    let entries = iter::zip(sizes, 0..).map(|((name, record), index)| {
        let record = record.cast::<Dict>()?;
        let size = dimensions(&record, styles)?;
        let mut node = NodeSpec::new(size, index);
        node.parent = parent(&record)?;
        node.contour = contour(&record, styles)?;
        Ok(((name, size), node))
    });
    let (ids, nodes) = entries.collect::<HintedStrResult<_>>()?;
    graph.nodes = nodes;
    let (specs, routes) = edges.into_iter().map(|record| edge(record, &ids, styles)).collect::<HintedStrResult<_>>()?;
    graph.edges = specs;
    Ok((graph, routes, ids))
}

fn edge(mut record: Dict, nodes: &IndexMap<Str, Size>, styles: StyleChain<'_>) -> HintedStrResult<(EdgeSpec, Route)> {
    let mut endpoint = |key, port_key: &str| {
        let name = record.take(key)?.cast::<Str>()?;
        let (index, _, &size) = nodes.get_full(&name).ok_or_else(|| eco_format!("unknown {key} node `{name}`"))?;
        let ports = record.remove(port_key.into(), Some(Value::Auto))?;
        let choices = match &ports {
            Value::Array(array) if !matches!(array.as_slice(), [_, Value::Length(_) | Value::Relative(_) | Value::Ratio(_) | Value::Decimal(_) | Value::Int(_) | Value::Float(_)]) => array.as_slice(),
            _ => core::slice::from_ref(&ports),
        };
        let (first, rest) = choices.split_first().ok_or("expected at least one port")?;
        let decode = |choice| port(choice, size, styles);
        HintedStrResult::Ok((NodeId(index.strict_cast()).into(), decode(first)?, rest.iter().map(decode).collect::<HintedStrResult<_>>()?))
    };
    let position = |value: Axes<Length>| value.resolve(styles).to_point();
    let (source, from, starts) = endpoint("from", "from-port")?;
    let (target, to, ends) = endpoint("to", "to-port")?;
    let mut edge = EdgeSpec::new(source, target);
    edge.source_port = from;
    edge.target_port = to;
    edge.min_rank_span = optional(&record, "min-span")?.unwrap_or(edge.min_rank_span);
    let size = |key| optional::<Dict>(&record, key)?.map(|value| dimensions(&value, styles)).transpose();
    [edge.start_label, edge.label, edge.end_label] = ["start-label-size", "label-size", "end-label-size"].try_map(size)?;
    [edge.start_marker, edge.end_marker] = ["start-marker", "end-marker"].try_map(size)?.map(Option::unwrap_or_default).map(|marker| MarkerMetrics { length: marker.width, width: marker.height });
    edge.shaft_width = optional::<Length>(&record, "shaft-width")?.unwrap_or_default().resolve(styles).to_pt();
    let labels = ["start-label-position", "label-position", "end-label-position"]
        .try_map(|key| HintedStrResult::Ok(optional::<Smart<Option<Axes<Length>>>>(&record, key)?.and_then(Smart::custom).flatten().map(position)))?;
    let via = optional::<Vec<Axes<Length>>>(&record, "via")?.into_iter().flatten().map(position).collect();
    let bounds = optional::<Smart<Dict>>(&record, "bounds")?
        .and_then(Smart::custom)
        .map(|value| {
            let rect = rectangle(&value, dimensions(&value, styles)?, styles)?;
            HintedStrResult::Ok(typst::layout::Rect::from_pos_size(super::point(rect.x, rect.y), super::size(rect.width, rect.height)))
        })
        .transpose()?;
    Ok((edge, Route { alternatives: [starts, ends], via, bounds, labels }))
}

// --- [MEASUREMENTS] --------------------------------------------------------------------

fn optional<T>(record: &Dict, key: &str) -> HintedStrResult<Option<T>>
where T: FromValue {
    record.contains(key).then(|| record.get(key)?.clone().cast::<T>()).transpose()
}

fn frame(rect: Rect) -> Dict {
    dict! {
        "x" => Abs::pt(rect.x), "y" => Abs::pt(rect.y), "width" => Abs::pt(rect.width), "height" => Abs::pt(rect.height),
    }
}

fn point(x: f64, y: f64) -> Value { array![Abs::pt(x), Abs::pt(y)].into_value() }

fn dimensions(size: &Dict, styles: StyleChain<'_>) -> HintedStrResult<Size> {
    let extent = |name| size.get(name)?.clone().cast::<Length>().map(|length| length.resolve(styles).to_pt());
    Ok(Size { width: extent("width")?, height: extent("height")? })
}

fn rectangle(record: &Dict, size: Size, styles: StyleChain<'_>) -> HintedStrResult<Rect> {
    let [x, y] = ["x", "y"].try_map(|key| record.get(key)?.clone().cast::<Length>().map(|length| length.resolve(styles).to_pt()))?;
    Ok(Rect { x, y, width: size.width, height: size.height })
}

fn contour(record: &Dict, styles: StyleChain<'_>) -> HintedStrResult<ShapeContourHint> {
    match record.at("contour".into(), Some(Value::Auto))? {
        Value::Auto => Ok(ShapeContourHint::Rectangle),
        Value::Length(radius) => {
            let radius = radius.resolve(styles).to_pt();
            Ok(ShapeContourHint::Rounded { rx: radius, ry: radius })
        }
        Value::Str(name) if name.as_str() == "diamond" => Ok(ShapeContourHint::Diamond),
        Value::Str(name) if name.as_str() == "stadium" => Ok(ShapeContourHint::Stadium),
        value => match value.cast::<Element>()? {
            elem if elem == EllipseElem::ELEM || elem == CircleElem::ELEM => Ok(ShapeContourHint::Ellipse),
            elem if elem == RectElem::ELEM || elem == SquareElem::ELEM => Ok(ShapeContourHint::Rectangle),
            _ => Err("expected a circle, ellipse, rectangle, square, diamond, stadium or corner radius".into()),
        },
    }
}

fn port(choice: &Value, dimensions: Size, styles: StyleChain<'_>) -> HintedStrResult<PortSideHint> {
    let face = |alignment: &Value| match alignment.clone().cast::<Alignment>()? {
        Alignment::LEFT => HintedStrResult::Ok((Side::Left, dimensions.height)),
        Alignment::RIGHT => Ok((Side::Right, dimensions.height)),
        Alignment::TOP => Ok((Side::Top, dimensions.width)),
        Alignment::BOTTOM => Ok((Side::Bottom, dimensions.width)),
        _ => Err("expected left, right, top or bottom".into()),
    };
    match choice {
        Value::Auto => Ok(PortSideHint::Auto),
        Value::Array(pair) => {
            let [alignment, position] = pair.as_slice().as_array::<2>().ok_or("expected a side and an offset")?;
            let (side, span) = face(alignment)?;
            let distance = match position {
                Value::Decimal(value) => f64::try_from(*value).map_err(|error| eco_format!("{error}"))? * span,
                Value::Float(_) | Value::Int(_) => position.clone().cast::<f64>()? * span,
                value => value.clone().cast::<Rel<Length>>()?.resolve(styles).relative_to(Abs::pt(span)).to_pt(),
            };
            Ok(PortSideHint::FixedOffset { side, offset: distance.max(0.0).min(span) - span / 2.0 })
        }
        alignment => Ok(PortSideHint::Side(face(alignment)?.0)),
    }
}
