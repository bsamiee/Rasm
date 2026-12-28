use ecow::eco_format;
use kurbo::{Affine, ParamCurve, ParamCurveDeriv, Point, Vec2};
use merman_layout_shoal::{Direction, EdgeSpec, FitWidthOptions, Graph, GroupId, GroupSpec, Insets, LayoutError, LayoutOutput, MarkerMetrics, NodeId, NodeSpec, Options, PortSideHint, Rect, RoutingStyle, ShapeContourHint, Side, Size, WidthPolicy, layout};
use merman_render_core::route_paint::RouteStyle;
use rustc_hash::FxHashMap;
use typst::comemo::Tracked;
use typst::diag::HintedStrResult;
use typst::foundations::{Array, Context, Dict, Element, FromValue, IntoValue as _, NativeElement as _, Resolve as _, Smart, Str, StyleChain, Value, array, dict, func};
use typst::layout::{Abs, Alignment, Axes, Dir, Length, Rel, Sides};
use typst::visualize::{CircleElem, CurveClose, CurveCubic, CurveItem, CurveLine, CurveMove, EllipseElem, RectElem, SquareElem};

use crate::layout::curve::curve;
use super::network::{Route, contours};
use self::curves::Painter;

// --- [MODULES] -------------------------------------------------------------------------

pub(super) mod curves;
mod routing;

// --- [LAYOUT] --------------------------------------------------------------------------

pub(super) fn solve<'a>(
    graph: &Graph,
    options: &Options,
    positions: impl Iterator<Item = Option<typst::layout::Point>>,
    routes: impl Iterator<Item = &'a Route>,
) -> Result<(LayoutOutput, typst::layout::Rect), LayoutError> {
    let mut output = layout(graph, options)?;
    let geometry = &mut output.geometry;
    contours::attach(graph, geometry);
    let mut pins = geometry.nodes.iter_mut().zip(positions).filter_map(|(rect, position)| Some((rect, position?)));
    let pinned = match pins.next() {
        None => false,
        Some(first) => {
            core::iter::once(first).chain(pins).for_each(|(rect, position)| {
                rect.x = position.x.to_pt();
                rect.y = position.y.to_pt();
            });
            routing::enclose(graph, geometry);
            true
        }
    };
    let mut edits = routes.enumerate().filter(|(_, route)| pinned || route.constrained() || route.labels.iter().any(Option::is_some)).peekable();
    match edits.peek() {
        None => {}
        Some(_) => {
            routing::place(graph, options, geometry, pinned, edits)?;
            output.stats.routed_crossings = routing::crossings(&geometry.edges);
            output.stats.truncated_border_ports = geometry.truncated_routes.len().strict_cast();
        }
    }
    let bounds = routing::extent(graph, geometry);
    geometry.bounds = Size { width: bounds.width(), height: bounds.height() };
    let point = |p: Point| typst::layout::Point::new(Abs::pt(p.x), Abs::pt(p.y));
    Ok((output, typst::layout::Rect::new(point(bounds.origin()), point((bounds.x1, bounds.y1).into()))))
}

#[func(contextual)]
pub(crate) fn shoal(
    context: Tracked<'_, Context<'_>>,
    sizes: Dict,
    edges: Vec<Dict>,
    #[named] #[default(Dir::LTR)] direction: Dir,
    #[named] #[default] width: Option<Length>,
    #[named] #[default] spacing: Dict,
    #[named] #[default] groups: Dict,
    #[named] #[default] positions: Dict,
    #[named] #[default(Value::Auto)] routing: Value,
) -> HintedStrResult<Dict> {
    let styles = context.styles()?;
    let (graph, routes) = graph(&sizes, &groups, &edges, direction, styles)?;
    let route = match routing {
        Value::Auto => None,
        Value::Str(name) if RouteStyle::is_known_interpolate(&name) => Some(RouteStyle::from_interpolate(&name, 0.0)),
        Value::Length(radius) => Some(RouteStyle::Rounded(radius.resolve(styles).to_pt())),
        _ => return Err("expected auto, a corner radius, or a Mermaid curve name".into()),
    };
    let mut options = Options::default();
    options.routing = route.map_or(RoutingStyle::Orthogonal, RouteStyle::routing_style);
    options.inline_labels = false;
    options.width_policy = width.map_or(WidthPolicy::Natural, |width| {
        WidthPolicy::FitWidth(FitWidthOptions::new(width.resolve(styles).to_pt()).with_rank_folding(true))
    });
    spacing.into_iter().try_for_each(|(key, value)| -> HintedStrResult<()> {
        let gap = value.cast::<Length>()?.resolve(styles).to_pt();
        match key.as_str() {
            "rank" => options.spacing.rank = gap,
            "node" => options.spacing.node = gap,
            "edge" => options.spacing.edge = gap,
            "component" => options.spacing.component = gap,
            "port" => options.spacing.port_sep = gap,
            "corner" => options.spacing.corner_clearance = gap,
            "loop" => options.spacing.loop_gap = gap,
            _ => return Err(eco_format!("unknown graph spacing `{key}`").into()),
        }
        Ok(())
    })?;
    let pins = sizes.iter().map(|(key, _)| {
        Ok(optional::<Axes<Length>>(&positions, key)?.map(|point| point.resolve(styles).to_point()))
    }).collect::<HintedStrResult<Vec<_>>>()?;
    let (solved, bounds) = solve(&graph, &options, pins.into_iter(), routes.iter()).map_err(|error| eco_format!("{error}"))?;
    let geometry = solved.geometry;
    let mut painter = route.map(|style| {
        Painter::new(&geometry, &graph, graph.edges.iter().map(routing::markers)).map(|painter| (style, painter))
    }).transpose().map_err(|error| eco_format!("{error}"))?;
    let boxes = sizes.into_iter().zip(&geometry.nodes).map(|((name, _), &rect)| (name, frame(rect).into_value())).collect::<Dict>();
    let containers = groups.into_iter().zip(&geometry.groups).map(|((name, _), group)| {
        let mut bounds = frame(group.rect);
        bounds.insert("title-position".into(), group.title_center.map(|p| point(p.x, p.y)).into_value());
        (name, bounds.into_value())
    }).collect::<Dict>();
    let routes = geometry.edges.iter().enumerate().map(|(index, edge)| {
        let path = painter.as_mut().map(|(style, painter)| -> HintedStrResult<_> {
            let (bounds, path) = painter.path(index, *style, routing::markers(&graph.edges[index]))
                .map_err(|error| eco_format!("edge {index}: {error}"))?;
            let origin = Point::new(bounds.min_x, bounds.min_y);
            let local = |point: typst::layout::Point| Axes::new(point.x, point.y).map(|length| Rel::from(Length::from(length)));
            let tangent = path.segments().filter_map(|segment| {
                let vector = match segment {
                    kurbo::PathSeg::Line(line) => line.p1 - line.p0,
                    kurbo::PathSeg::Quad(quad) => quad.deriv().eval(1.0).to_vec2(),
                    kurbo::PathSeg::Cubic(cubic) => cubic.deriv().eval(1.0).to_vec2(),
                };
                (vector != Vec2::ZERO).then(|| vector.normalize())
            }).last().map(|unit| array![unit.x, unit.y]);
            let local_path = Affine::translate(-origin.to_vec2()) * path;
            let commands = curve(local_path.elements().iter().copied()).0.into_iter().map(|item| match item {
                CurveItem::Move(p) => CurveMove::new(local(p)).pack(),
                CurveItem::Line(p) => CurveLine::new(local(p)).pack(),
                CurveItem::Cubic(a, b, c) => CurveCubic::new(Some(Smart::Custom(local(a))), Some(local(b)), local(c)).pack(),
                CurveItem::Close => CurveClose::new().pack(),
            }.into_value()).collect::<Array>();
            Ok(dict! {
                "x" => Abs::pt(origin.x), "y" => Abs::pt(origin.y),
                "width" => Abs::pt(bounds.max_x - origin.x), "height" => Abs::pt(bounds.max_y - origin.y),
                "commands" => commands, "tangent" => tangent,
            })
        }).transpose()?;
        Ok(dict! {
            "points" => edge.points.iter().map(|p| point(p.x, p.y)).collect::<Array>(),
            "path" => path,
            "start-label-position" => edge.start_label_center.map(|p| point(p.x, p.y)),
            "label-position" => edge.label_center.map(|p| point(p.x, p.y)),
            "end-label-position" => edge.end_label_center.map(|p| point(p.x, p.y)),
            "reversed" => edge.reversed_for_ranking,
        }.into_value())
    }).collect::<HintedStrResult<Array>>()?;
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

// --- [GRAPH] ---------------------------------------------------------------------------

fn graph(sizes: &Dict, groups: &Dict, edges: &[Dict], direction: Dir, styles: StyleChain<'_>) -> HintedStrResult<(Graph, Vec<Route>)> {
    let flow = |direction| match direction {
        Dir::LTR => Direction::Right,
        Dir::RTL => Direction::Left,
        Dir::TTB => Direction::Down,
        Dir::BTT => Direction::Up,
    };
    let mut graph = Graph::default();
    graph.direction = flow(direction);
    let indices = groups.iter().zip(0..).map(|((name, _), index)| (name, GroupId(index))).collect::<FxHashMap<_, _>>();
    let parent = |record: &Dict| -> HintedStrResult<_> {
        optional::<Option<Str>>(record, "parent")?.flatten().map(|name| {
            indices.get(&name).copied().ok_or_else(|| eco_format!("unknown parent group `{name}`").into())
        }).transpose()
    };
    graph.groups = groups.iter().zip(0..).map(|((_, record), index)| {
        let record = record.clone().cast::<Dict>()?;
        let mut group = GroupSpec::new(index);
        group.parent = parent(&record)?;
        group.direction = optional(&record, "direction")?.map(flow);
        group.title = optional::<Dict>(&record, "title-size")?.map(|size| dimensions(&size, styles)).transpose()?;
        let padding = optional::<Sides<Option<Length>>>(&record, "padding")?.unwrap_or_default().unwrap_or_default().resolve(styles).map(Abs::to_pt);
        group.padding = Insets { top: padding.top, left: padding.left, right: padding.right, bottom: padding.bottom };
        Ok(group)
    }).collect::<HintedStrResult<_>>()?;
    let entries = sizes.iter().zip(0..).map(|((name, record), index)| {
        let record = record.clone().cast::<Dict>()?;
        let size = dimensions(&record, styles)?;
        let mut node = NodeSpec::new(size, index);
        node.parent = parent(&record)?;
        node.contour = contour(record.get("contour").ok(), styles)?;
        Ok(((name, (NodeId(index), size)), node))
    });
    let (ids, nodes): (FxHashMap<_, _>, _) = entries.collect::<HintedStrResult<_>>()?;
    graph.nodes = nodes;
    let endpoint = |record: &Dict, key, port_key| {
        let name = record.get(key)?.clone().cast::<Str>()?;
        let &(id, size) = ids.get(&name).ok_or_else(|| eco_format!("unknown {key} node `{name}`"))?;
        let value = record.get(port_key).unwrap_or(&Value::Auto);
        let choices = match value {
            Value::Array(array) if !matches!(array.as_slice(), [_, Value::Length(_) | Value::Relative(_) | Value::Ratio(_) | Value::Decimal(_) | Value::Int(_) | Value::Float(_)]) => array.as_slice(),
            _ => core::slice::from_ref(value),
        };
        let (first, rest) = choices.split_first().ok_or("expected at least one port")?;
        let side = |value| port(value, size, styles);
        HintedStrResult::Ok((id.into(), side(first)?, rest.iter().map(side).collect::<HintedStrResult<_>>()?))
    };
    let position = |value: Axes<Length>| value.resolve(styles).to_point();
    let (specs, routes) = edges.iter().map(|record| {
        let (source, from, starts) = endpoint(record, "from", "from-port")?;
        let (target, to, ends) = endpoint(record, "to", "to-port")?;
        let mut edge = EdgeSpec::new(source, target);
        edge.source_port = from;
        edge.target_port = to;
        edge.min_rank_span = optional(record, "min-span")?.unwrap_or(edge.min_rank_span);
        let size = |key| optional::<Dict>(record, key)?.map(|value| dimensions(&value, styles)).transpose();
        [edge.start_label, edge.label, edge.end_label] = ["start-label-size", "label-size", "end-label-size"].try_map(size)?;
        [edge.start_marker, edge.end_marker] = ["start-marker", "end-marker"].try_map(|key| {
            size(key).map(|size| size.map_or_else(MarkerMetrics::default, |size| MarkerMetrics { length: size.width, width: size.height }))
        })?;
        edge.shaft_width = optional::<Length>(record, "shaft-width")?.unwrap_or_default().resolve(styles).to_pt();
        let labels = ["start-label-position", "label-position", "end-label-position"].try_map(|key| {
            HintedStrResult::Ok(optional::<Smart<Option<Axes<Length>>>>(record, key)?.and_then(Smart::custom).flatten().map(position))
        })?;
        let via = optional::<Vec<Axes<Length>>>(record, "via")?.into_iter().flatten().map(position).collect();
        let bounds = optional::<Smart<Dict>>(record, "bounds")?.and_then(Smart::custom).map(|value| {
            let origin = position(Axes::new(value.get("x")?.clone().cast()?, value.get("y")?.clone().cast()?));
            let size = dimensions(&value, styles)?;
            HintedStrResult::Ok(typst::layout::Rect::from_pos_size(origin, Axes::new(Abs::pt(size.width), Abs::pt(size.height))))
        }).transpose()?;
        Ok((edge, Route { alternatives: [starts, ends], via, bounds, labels }))
    }).collect::<HintedStrResult<(_, Vec<_>)>>()?;
    graph.edges = specs;
    Ok((graph, routes))
}

// --- [MEASUREMENTS] --------------------------------------------------------------------

fn optional<T: FromValue>(record: &Dict, key: &str) -> HintedStrResult<Option<T>> {
    record.get(key).ok().cloned().map(Value::cast).transpose()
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

fn contour(shape: Option<&Value>, styles: StyleChain<'_>) -> HintedStrResult<ShapeContourHint> {
    match shape {
        None | Some(Value::Auto) => Ok(ShapeContourHint::Rectangle),
        Some(Value::Length(radius)) => {
            let radius = radius.resolve(styles).to_pt();
            Ok(ShapeContourHint::Rounded { rx: radius, ry: radius })
        }
        Some(Value::Str(name)) if name.as_str() == "diamond" => Ok(ShapeContourHint::Diamond),
        Some(Value::Str(name)) if name.as_str() == "stadium" => Ok(ShapeContourHint::Stadium),
        Some(value) => match value.clone().cast::<Element>()? {
            elem if elem == EllipseElem::ELEM || elem == CircleElem::ELEM => Ok(ShapeContourHint::Ellipse),
            elem if elem == RectElem::ELEM || elem == SquareElem::ELEM => Ok(ShapeContourHint::Rectangle),
            _ => Err("expected a circle, ellipse, rectangle, square, diamond, stadium or corner radius".into()),
        },
    }
}

fn port(value: &Value, size: Size, styles: StyleChain<'_>) -> HintedStrResult<PortSideHint> {
    let (face, position) = match value {
        Value::Auto => return Ok(PortSideHint::Auto),
        Value::Array(pair) => {
            let [face, position] = pair.as_slice() else { return Err("expected a side and an offset".into()) };
            (face, Some(position))
        }
        face => (face, None),
    };
    let (side, span) = match face.clone().cast::<Alignment>()? {
        Alignment::LEFT => (Side::Left, size.height),
        Alignment::RIGHT => (Side::Right, size.height),
        Alignment::TOP => (Side::Top, size.width),
        Alignment::BOTTOM => (Side::Bottom, size.width),
        _ => return Err("expected left, right, top or bottom".into()),
    };
    let Some(position) = position else { return Ok(PortSideHint::Side(side)) };
    let distance = match position {
        Value::Decimal(value) => f64::try_from(*value).map_err(|error| eco_format!("{error}"))? * span,
        Value::Float(_) | Value::Int(_) => position.clone().cast::<f64>()? * span,
        value => value.clone().cast::<Rel<Length>>()?.resolve(styles).relative_to(Abs::pt(span)).to_pt(),
    };
    Ok(PortSideHint::FixedOffset { side, offset: distance.max(0.0).min(span) - span / 2.0 })
}
