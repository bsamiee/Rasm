use ecow::eco_format;
use merman_layout_shoal::{Direction, EdgeSpec, FitWidthOptions, Graph, GroupId, GroupSpec, Insets, NodeId, NodeSpec, Options, PortSideHint, Rect, RoutingStyle, ShapeContourHint, Side, Size, WidthPolicy, layout};
use merman_render_core::route_paint::RouteStyle;
use rustc_hash::FxHashMap;
use typst::comemo::Tracked;
use typst::diag::HintedStrResult;
use typst::foundations::{Array, Context, Dict, Element, FromValue, IntoValue as _, NativeElement as _, Resolve as _, Str, StyleChain, Value, array, dict, func};
use typst::layout::{Abs, Alignment, Dir, Length, Rel, Sides};
use typst::visualize::{CircleElem, EllipseElem, RectElem, SquareElem};

use self::curves::Painter;

// --- [MODULES] -------------------------------------------------------------------------

mod curves;

// --- [LAYOUT] --------------------------------------------------------------------------

#[func(contextual)]
pub(crate) fn shoal(
    context: Tracked<'_, Context<'_>>,
    sizes: Dict,
    edges: Vec<Dict>,
    #[named] #[default(Dir::LTR)] direction: Dir,
    #[named] #[default] width: Option<Length>,
    #[named] #[default] spacing: Dict,
    #[named] #[default] groups: Dict,
    #[named] #[default(Value::Auto)] routing: Value,
) -> HintedStrResult<Dict> {
    let styles = context.styles()?;
    let graph = graph(&sizes, &groups, &edges, direction, styles)?;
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
    for (key, value) in spacing {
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
    }
    let solved = layout(&graph, &options).map_err(|error| eco_format!("{error}"))?;
    let geometry = solved.geometry;
    let mut painter = route.map(|style| Painter::new(style, &geometry, &graph)).transpose()?;
    let boxes = sizes.into_iter().zip(geometry.nodes).map(|((name, _), rect)| (name, frame(rect).into_value())).collect::<Dict>();
    let containers = groups.into_iter().zip(geometry.groups).map(|((name, _), group)| {
        let mut bounds = frame(group.rect);
        bounds.insert("title-position".into(), group.title_center.map(|p| point(p.x, p.y)).into_value());
        (name, bounds.into_value())
    }).collect::<Dict>();
    let routes = geometry.edges.into_iter().zip(&graph.edges).enumerate().map(|(index, (edge, spec))| {
        let path = painter.as_mut().map(|painter| painter.paint(index, spec, &edge)).transpose()?;
        Ok(dict! {
            "points" => edge.points.into_iter().map(|p| point(p.x, p.y)).collect::<Array>(),
            "path" => path,
            "label-position" => edge.label_center.map(|p| point(p.x, p.y)),
            "reversed" => edge.reversed_for_ranking,
        }.into_value())
    }).collect::<HintedStrResult<Array>>()?;
    Ok(dict! {
        "nodes" => boxes,
        "groups" => containers,
        "edges" => routes,
        "width" => Abs::pt(geometry.bounds.width),
        "height" => Abs::pt(geometry.bounds.height),
        "components" => solved.stats.components,
        "crossings" => solved.stats.routed_crossings,
    })
}

// --- [GRAPH] ---------------------------------------------------------------------------

fn graph(sizes: &Dict, groups: &Dict, edges: &[Dict], direction: Dir, styles: StyleChain<'_>) -> HintedStrResult<Graph> {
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
        let side = port(record.get(port_key).unwrap_or(&Value::Auto), size, styles)?;
        HintedStrResult::Ok((id.into(), side))
    };
    graph.edges = edges.iter().map(|record| {
        let (source, from) = endpoint(record, "from", "from-port")?;
        let (target, to) = endpoint(record, "to", "to-port")?;
        let mut edge = EdgeSpec::new(source, target);
        edge.source_port = from;
        edge.target_port = to;
        edge.min_rank_span = optional(record, "min-span")?.unwrap_or(edge.min_rank_span);
        edge.label = optional::<Dict>(record, "label-size")?.map(|size| dimensions(&size, styles)).transpose()?;
        Ok(edge)
    }).collect::<HintedStrResult<_>>()?;
    Ok(graph)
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
        Value::Float(_) | Value::Int(_) => position.clone().cast::<f64>()? * span,
        value => value.clone().cast::<Rel<Length>>()?.resolve(styles).relative_to(Abs::pt(span)).to_pt(),
    };
    Ok(PortSideHint::FixedOffset { side, offset: distance.max(0.0).min(span) - span / 2.0 })
}
