use core::convert::Infallible;

use ecow::eco_format;
use kurbo::{Arc, Point, Rect, SvgArc, Vec2};
use merman_layout_shoal::{EdgeGeometry, EdgeSpec, Endpoint, Graph, LayoutGeometry};
use merman_render_core::route_paint::{Clearance, CurveTerminals, ObstacleOwner, RouteCommand, RoutePaintMode, RoutePaintRequest, RoutePaintScratch, RoutePaintWork, RouteStyle};
use merman_render_core::route_types::{self, BorderStitch};
use rustc_hash::FxHashMap;
use typst::diag::HintedStrResult;
use typst::foundations::{Array, Dict, IntoValue as _, NativeElement as _, Smart, array, dict};
use typst::layout::{Abs, Axes, Length, Rel};
use typst::visualize::{CurveCubic, CurveLine, CurveMove};

// --- [ROUTING] -------------------------------------------------------------------------

pub(super) struct Painter {
    style: RouteStyle,
    clearance: Clearance,
    stitches: FxHashMap<usize, Vec<BorderStitch>>,
    scratch: RoutePaintScratch,
    commands: Vec<RouteCommand>,
}

impl Painter {
    pub(super) fn new(style: RouteStyle, geometry: &LayoutGeometry, graph: &Graph) -> HintedStrResult<Self> {
        let nodes = geometry.nodes.iter().zip(0..).map(|(rect, index)| {
            (Rect::new(rect.x, rect.y, rect.x + rect.width, rect.y + rect.height), ObstacleOwner::Node(index))
        });
        let titles = geometry.groups.iter().zip(&graph.groups).zip(0..).filter_map(|((group, spec), index)| {
            Some((centered(group.title_center?, spec.title?), ObstacleOwner::GroupTitle(index)))
        });
        let labels = geometry.edges.iter().zip(&graph.edges).enumerate().filter_map(|(index, (edge, spec))| {
            Some((centered(edge.label_center?, spec.label?), ObstacleOwner::EdgeLabel(index)))
        });
        let clearance = Clearance::new(nodes.chain(titles).chain(labels).collect()).map_err(|error| eco_format!("{error}"))?;
        let mut stitches = FxHashMap::<_, Vec<_>>::default();
        for stitch in &geometry.border_stitches {
            let edge = stitch.edge.0.strict_cast::<usize>();
            stitches.entry(edge).or_default().push(BorderStitch { edge, point: stitch.point, group: stitch.group.0, side: stitch.side });
        }
        Ok(Self { style, clearance, stitches, scratch: RoutePaintScratch::default(), commands: Vec::new() })
    }

    pub(super) fn paint(&mut self, index: usize, spec: &EdgeSpec, edge: &EdgeGeometry) -> HintedStrResult<Dict> {
        let endpoint = |value| match value {
            Endpoint::Node(id) => route_types::Endpoint::Node(id.0),
            Endpoint::Group(id) => route_types::Endpoint::Group(id.0),
        };
        let contacts = (endpoint(spec.source), endpoint(spec.target));
        let route = RoutePaintRequest {
            points: &edge.points,
            sides: edge.ports,
            style: self.style,
            markers: (route_types::Marker::default(), route_types::Marker::default()),
            curve_terminals: CurveTerminals::Fixed,
            stitches: self.stitches.get(&index).map_or(&[], Vec::as_slice),
            clearance: Some(self.clearance.for_edge(index, contacts, Vec2::ZERO, spec.shaft_width / 2.0)),
        };
        self.commands.clear();
        let bounds = route.paint_commands(&mut self.scratch, RoutePaintMode::Solved, &mut self.commands, |command, output| {
            output.push(command);
            Ok::<_, Infallible>(())
        }, RoutePaintWork::unmetered()).map_err(|error| eco_format!("edge {index}: {error:?}"))?;
        let origin = Point::new(bounds.min_x, bounds.min_y);
        let commands = components(&self.commands, origin);
        let tangent = self.commands.last().and_then(|command| match *command {
            RouteCommand::CubicTo { control2, end, .. } if end != control2 => {
                let unit = (end - control2).normalize();
                Some(array![unit.x, unit.y])
            }
            _ => None,
        });
        Ok(dict! {
            "x" => Abs::pt(origin.x), "y" => Abs::pt(origin.y),
            "width" => Abs::pt(bounds.max_x - origin.x), "height" => Abs::pt(bounds.max_y - origin.y),
            "commands" => commands, "tangent" => tangent,
        })
    }
}

// --- [TYPST CURVES] --------------------------------------------------------------------

fn centered(center: merman_layout_shoal::Point, size: merman_layout_shoal::Size) -> Rect {
    Rect::from_center_size((center.x, center.y), (size.width, size.height))
}

fn components(commands: &[RouteCommand], origin: Point) -> Array {
    let local = |point: Point| Axes::new(point.x - origin.x, point.y - origin.y).map(|v| Rel::from(Length::from(Abs::pt(v))));
    let cubic = |a, b, end| CurveCubic::new(Some(Smart::Custom(local(a))), Some(local(b)), local(end)).pack().into_value();
    let mut parts = Vec::with_capacity(commands.len());
    let mut cursor = origin;
    for &command in commands {
        cursor = match command {
            RouteCommand::MoveTo(start) => {
                parts.push(CurveMove::new(local(start)).pack().into_value());
                start
            }
            RouteCommand::LineTo(end) => {
                parts.push(CurveLine::new(local(end)).pack().into_value());
                end
            }
            RouteCommand::CubicTo { control1, control2, end } => {
                parts.push(cubic(control1, control2, end));
                end
            }
            RouteCommand::QuarterArcTo { radius, clockwise, end } => {
                let arc = SvgArc { from: cursor, to: end, radii: Vec2::new(radius, radius), x_rotation: 0.0, large_arc: false, sweep: clockwise };
                match Arc::from_svg_arc(&arc) {
                    Some(arc) => arc.to_cubic_beziers(0.001, |a, b, end| parts.push(cubic(a, b, end))),
                    None => parts.push(CurveLine::new(local(end)).pack().into_value()),
                }
                end
            }
        };
    }
    parts.into_iter().collect()
}
