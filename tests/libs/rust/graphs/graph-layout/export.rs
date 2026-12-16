use core::{assert_matches, iter};
use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet};

use approx::assert_abs_diff_eq;
use kurbo::{BezPath, PathEl, Point, Rect};
use petgraph::stable_graph::{EdgeIndex, NodeIndex, StableDiGraph};
use rasm_graph_layout::{Drawing, Format, LayoutError, Placed, Routed, Shape, write};
use roxmltree::{Document, Node};
use rstest::rstest;
use uom::si::f64::Length;
use uom::si::length::point_computer;

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn placed(weight: &'static str, frame: Rect, parent: Option<NodeIndex>, label: Option<Rect>) -> Placed<&'static str> { Placed { weight, frame, shape: Shape::Rectangle, parent, label } }

fn routed(weight: &'static str, points: &[(f64, f64)], label: Option<Rect>) -> Result<Routed<&'static str>, Failure> {
    let (&first, rest) = points.split_first().ok_or(Failure::Missing(Missing::RoutePoints))?;
    let path = iter::once(PathEl::MoveTo(first.into())).chain(rest.iter().map(|&point| PathEl::LineTo(point.into()))).collect::<BezPath>();
    Ok(Routed { weight, path, label })
}

fn drawing() -> Result<Drawing<&'static str, &'static str>, Failure> {
    let mut graph = StableDiGraph::new();
    let source = graph.add_node(placed("first", Rect::new(0.0, 10.0, 20.0, 30.0), None, None));
    let target = graph.add_node(placed("second", Rect::new(120.0, 10.0, 140.0, 30.0), None, None));
    graph.add_edge(source, target, routed("edge", &[(20.0, 20.0), (120.0, 20.0)], None)?);
    Ok(Drawing { graph, canvas: Rect::new(0.0, 0.0, 140.0, 40.0) })
}

fn document(
    format: Format,
    node: impl for<'weight> Fn(&'weight &'static str) -> Vec<(Cow<'static, str>, Cow<'weight, str>)>,
    edge: impl for<'weight> Fn(&'weight &'static str) -> Vec<(Cow<'static, str>, Cow<'weight, str>)>,
    drawing: &Drawing<&'static str, &'static str>,
) -> Result<String, Failure> {
    let mut bytes = Vec::new();
    write(format, node, edge, drawing, &mut bytes)?;
    Ok(String::from_utf8(bytes)?)
}

fn dot_unit() -> Format { Format::Dot(Length::new::<point_computer>(1.0)) }

fn spline(text: &str) -> Result<Vec<&str>, Failure> {
    Ok(text
        .split_once(" -> ")
        .and_then(|(_, rest)| rest.split_once("\"pos\"=\""))
        .and_then(|(_, rest)| rest.split_once('"'))
        .ok_or(Failure::Missing(Missing::DotEdgeSpline))?
        .0
        .split_whitespace()
        .collect())
}

fn coordinate(text: &str) -> Result<Point, Failure> {
    let (xx, yy) = text.split_once(',').ok_or(Failure::Missing(Missing::DotPointCoordinatePair))?;
    Ok(Point::new(xx.parse()?, yy.parse()?))
}

#[rstest]
#[case::invalid_text("large", true)]
#[case::not_a_number("NaN", false)]
#[case::infinite("inf", false)]
#[case::negative("-1", false)]
#[case::unrepresentable("1e308", false)]
fn invalid_arrow_size_reports_edge_and_value(#[case] value: &'static str, #[case] parse_failure: bool) -> Result<(), Failure> {
    let result = document(dot_unit(), |_| vec![], |_| vec![("arrowsize".into(), value.into())], &drawing()?);
    assert_matches!(result, Err(Failure::Layout(LayoutError::Arrowsize { edge, value: rejected, source })) if rejected == value && edge == EdgeIndex::new(0) && source.is_some() == parse_failure);
    Ok(())
}

#[rstest]
#[case::zero(0.0)]
#[case::negative(-1.0)]
#[case::nan(f64::NAN)]
#[case::infinite(f64::INFINITY)]
fn invalid_dot_unit_is_an_input_error_before_bytes_are_written(#[case] unit: f64) -> Result<(), Failure> {
    let mut bytes = Vec::new();
    let result = write(Format::Dot(Length::new::<point_computer>(unit)), |_| vec![], |_| vec![], &drawing()?, &mut bytes);
    assert_matches!(result, Err(LayoutError::Unit { .. }));
    assert_eq!(bytes, Vec::<u8>::new(), "invalid scale emits no document");
    Ok(())
}

#[rstest]
#[case::normal("normal", 10.0)]
#[case::diamond("diamond", 12.0)]
#[case::dot("dot", 8.0)]
#[case::tee("tee", 5.0)]
#[case::open_left("olnormal", 10.0)]
#[case::right("rdiamond", 12.0)]
#[case::legacy_empty("empty", 10.0)]
#[case::half("halfopen", 10.0)]
#[case::four_shapes("dotdiamondteenormalvee", 35.0)]
#[case::internal_none("normalnonedot", 23.0)]
#[case::fourth_none("normalnormalnormalnone", 30.0)]
fn graphviz_arrow_shape_length_sets_cubic_end(#[case] shape: &'static str, #[case] trim: f64) -> Result<(), Failure> {
    let rendered = document(dot_unit(), |_| vec![], |_| vec![("arrowhead".into(), shape.into())], &drawing()?)?;
    let tokens = spline(&rendered)?;
    let (tip, controls) = tokens.split_first().ok_or(Failure::Missing(Missing::ArrowTip))?;
    assert_eq!(*tip, "e,120,20", "{shape} retains untrimmed head tip");
    assert_eq!(controls.len(), 4, "{shape} cubic has start and three controls");
    let points = controls.iter().copied().map(coordinate).collect::<Result<Vec<_>, _>>()?;
    let end = 120.0 - trim;
    assert_abs_diff_eq!(points[0].x, 20.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!(points[3].x, end, epsilon = 1.0e-8);
    points.iter().for_each(|actual| assert_abs_diff_eq!(actual.y, 20.0, epsilon = 1.0e-8));
    assert!(points.array_windows().all(|[before, after]| before.x <= after.x), "cubic controls remain in the correct order along clipped line");
    Ok(())
}

#[rstest]
#[case::none_shape(vec![("arrowhead".into(), "none".into())])]
#[case::zero_size(vec![("arrowsize".into(), "0".into())])]
#[case::none_direction(vec![("dir".into(), "none".into())])]
fn unadorned_spline_omits_tip_and_preserves_both_ends(#[case] attributes: Vec<(Cow<'static, str>, Cow<'static, str>)>) -> Result<(), Failure> {
    let rendered = document(dot_unit(), |_| vec![], |_| attributes.clone(), &drawing()?)?;
    let tokens = spline(&rendered)?;
    let points = tokens.into_iter().map(coordinate).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(points.len(), 4, "unadorned path remains a single cubic");
    assert_abs_diff_eq!(points[0].x, 20.0, epsilon = 1.0e-9);
    assert_abs_diff_eq!(points[3].x, 120.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn both_arrows_scale_and_trim_opposite_ends() -> Result<(), Failure> {
    let rendered = document(
        dot_unit(),
        |_| vec![],
        |_| vec![("dir".into(), "both".into()), ("arrowtail".into(), "dot".into()), ("arrowhead".into(), "diamond".into()), ("arrowsize".into(), "2".into())],
        &drawing()?,
    )?;
    let tokens = spline(&rendered)?;
    let (tail, head, start, end) = match tokens.as_slice() {
        &[tail, head, start, _, _, end] => Ok((tail, head, start, end)),
        _ => Err(Failure::Missing(Missing::TwoTipsAndFourControls)),
    }?;
    assert_eq!((tail, head), ("s,20,20", "e,120,20"), "tail and head retain their actual tips");
    assert_abs_diff_eq!(coordinate(start)?.x, 36.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!(coordinate(end)?.x, 96.0, epsilon = 1.0e-8);
    Ok(())
}

#[test]
fn oversized_arrows_meet_inside_short_spline() -> Result<(), Failure> {
    let rendered = document(dot_unit(), |_| vec![], |_| vec![("dir".into(), "both".into()), ("arrowsize".into(), "100".into())], &drawing()?)?;
    let tokens = spline(&rendered)?;
    let (tail, head, controls) = match &tokens {
        [tail, head, controls @ ..] => Ok((*tail, *head, controls)),
        _ => Err(Failure::Missing(Missing::TwoArrowTips)),
    }?;
    assert_eq!((tail, head), ("s,20,20", "e,120,20"), "tips remain on boundary");
    let points = controls.iter().copied().map(coordinate).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(points, vec![Point::new(70.0, 20.0); 4], "overlapping symmetric arrows collapse body at midpoint");
    Ok(())
}

#[rstest]
#[case::quote("a\"b", "a\\\"b")]
#[case::two_trailing_backslashes("a\\\\", "a\\\\")]
#[case::three_trailing_backslashes("a\\\\\\", "a\\\\\\\\")]
#[case::backslash_before_quote("a\\\"b", "a\\\\\\\"b")]
#[case::escaped_newline("line\\\nend", "line\\\\\nend")]
#[case::graphviz_escape("a\\Nb", "a\\Nb")]
fn dot_quotes_preserve_lexical_boundaries(#[case] text: &'static str, #[case] escaped: &'static str) -> Result<(), Failure> {
    let rendered = document(dot_unit(), |_| vec![("label".into(), text.into())], |_| vec![], &drawing()?)?;
    let expected = format!("\"label\"=\"{escaped}\"]\n");
    assert_eq!(rendered.matches(&expected).count(), 2, "both node records end in this complete quoted value: {rendered}");
    Ok(())
}

fn compound() -> Result<Drawing<&'static str, &'static str>, Failure> {
    let mut graph = StableDiGraph::new();
    let removed = graph.add_node(placed("removed", Rect::ZERO, None, None));
    let cluster = graph.add_node(placed("group & <name>", Rect::new(0.0, 0.0, 120.0, 90.0), None, Some(Rect::new(10.0, 5.0, 90.0, 15.0))));
    let child = graph.add_node(placed("child", Rect::new(20.0, 30.0, 40.0, 50.0), Some(cluster), None));
    let other = graph.add_node(placed("outer", Rect::new(160.0, 30.0, 180.0, 50.0), None, None));
    graph.remove_node(removed);
    graph.add_edge(child, other, routed("above", &[(40.0, 36.0), (100.0, 24.0), (160.0, 36.0)], Some(Rect::new(90.0, 12.0, 110.0, 22.0)))?);
    graph.add_edge(child, other, routed("below", &[(40.0, 44.0), (100.0, 56.0), (160.0, 44.0)], None)?);
    graph.add_edge(child, child, routed("loop", &[(20.0, 35.0), (10.0, 30.0), (10.0, 55.0), (20.0, 45.0)], Some(Rect::new(0.0, 50.0, 9.0, 60.0)))?);
    Ok(Drawing { graph, canvas: Rect::new(0.0, 0.0, 180.0, 90.0) })
}

fn label<'weight>(weight: &'weight &'static str) -> Vec<(Cow<'static, str>, Cow<'weight, str>)> { vec![("label".into(), (*weight).into())] }

#[test]
fn graphml_preserves_hole_indexed_ids_parent_and_svg_paths() -> Result<(), Failure> {
    fn data<'doc, 'input>(parsed: &'doc Document<'input>, element: Node<'doc, 'input>) -> Result<BTreeMap<&'doc str, &'doc str>, Failure> {
        let keys = parsed.descendants().filter(|node| node.has_tag_name("key")).filter_map(|key| key.attribute("id").zip(key.attribute("attr.name"))).collect::<BTreeMap<_, _>>();
        element
            .children()
            .filter(|child| child.has_tag_name("data"))
            .map(|child| {
                let key = child.attribute("key").and_then(|id| keys.get(id).copied()).ok_or(Failure::Missing(Missing::GraphMlDataKeyDeclaration))?;
                let value = child.text().ok_or(Failure::Missing(Missing::GraphMlDataValue))?;
                Ok((key, value))
            })
            .collect()
    }
    let compound = compound()?;
    let xml = document(Format::GraphMl, label, label, &compound)?;
    let parsed = Document::parse(&xml)?;
    assert_eq!(parsed.root_element().tag_name().namespace(), Some("http://graphml.graphdrawing.org/xmlns"));
    let graph = parsed.root_element().children().find(|node| node.has_tag_name("graph")).ok_or(Failure::Missing(Missing::GraphMlGraph))?;
    assert_eq!(graph.attribute("edgedefault"), Some("directed"));
    assert_eq!(graph.children().filter(|node| node.has_tag_name("node")).count(), 3);
    assert_eq!(graph.children().filter(|node| node.has_tag_name("edge")).count(), 3);
    let keys = parsed.descendants().filter(|node| node.has_tag_name("key")).map(|key| key.attribute("id").ok_or(Failure::Missing(Missing::KeyId))).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(keys.iter().collect::<BTreeSet<_>>().len(), keys.len(), "GraphML key IDs are document-wide unique");
    let nodes = parsed
        .descendants()
        .filter(|node| node.has_tag_name("node"))
        .map(|element| Ok::<_, Failure>((element.attribute("id").ok_or(Failure::Missing(Missing::NodeId))?, data(&parsed, element)?)))
        .collect::<Result<BTreeMap<_, _>, _>>()?;
    assert_eq!(
        nodes,
        BTreeMap::from([
            (
                "n1",
                BTreeMap::from([
                    ("height", "90"),
                    ("label", "group & <name>"),
                    ("label_height", "10"),
                    ("label_width", "80"),
                    ("label_x", "10"),
                    ("label_y", "5"),
                    ("shape", "box"),
                    ("width", "120"),
                    ("x", "0"),
                    ("y", "0")
                ])
            ),
            ("n2", BTreeMap::from([("height", "20"), ("label", "child"), ("parent", "n1"), ("shape", "box"), ("width", "20"), ("x", "20"), ("y", "30")])),
            ("n3", BTreeMap::from([("height", "20"), ("label", "outer"), ("shape", "box"), ("width", "20"), ("x", "160"), ("y", "30")])),
        ]),
        "node IDs retain holes, parent references and label extents round-trip"
    );
    let edges = parsed
        .descendants()
        .filter(|node| node.has_tag_name("edge"))
        .map(|edge| {
            let values = data(&parsed, edge)?;
            let path = BezPath::from_svg(values.get("path").copied().ok_or(Failure::Missing(Missing::GraphMlEdgePath))?)?;
            let id = edge.attribute("id").ok_or(Failure::Missing(Missing::GraphMlEdgeId))?;
            Ok::<_, Failure>((id, (edge.attribute("source"), edge.attribute("target"), path, values.into_iter().filter(|&(key, _)| key != "path").collect::<BTreeMap<_, _>>())))
        })
        .collect::<Result<BTreeMap<_, _>, _>>()?;
    assert_eq!(
        edges,
        BTreeMap::from([
            (
                "e0",
                (
                    Some("n2"),
                    Some("n3"),
                    BezPath::from_svg("M40,36 L100,24 L160,36")?,
                    BTreeMap::from([("label", "above"), ("label_x", "90"), ("label_y", "12"), ("label_width", "20"), ("label_height", "10")])
                )
            ),
            ("e1", (Some("n2"), Some("n3"), BezPath::from_svg("M40,44 L100,56 L160,44")?, BTreeMap::from([("label", "below")]))),
            (
                "e2",
                (
                    Some("n2"),
                    Some("n2"),
                    BezPath::from_svg("M20,35 L10,30 L10,55 L20,45")?,
                    BTreeMap::from([("label", "loop"), ("label_x", "0"), ("label_y", "50"), ("label_width", "9"), ("label_height", "10")])
                )
            ),
        ]),
        "every edge, including parallel edges and self-loop, retains IDs and parsed geometry"
    );
    Ok(())
}

#[test]
fn compound_dot_preserves_multisegment_splines_and_flips_coordinates() -> Result<(), Failure> {
    let rendered = document(dot_unit(), label, label, &compound()?)?;
    assert_eq!(rendered.lines().next(), Some("digraph {"));
    assert_eq!(rendered.lines().nth(1).map(str::trim), Some("graph [bb=\"0,0,180,90\"]"));
    let edges = rendered.lines().map(str::trim).filter(|line| line.contains(" -> ")).collect::<Vec<_>>();
    assert_eq!(edges.len(), 3, "two parallel edges and a self-loop");
    let expected = [
        ("2 -> 3 ", "above", "e,160,54", &[(40.0, 54.0), (100.0, 66.0)][..], Point::new(160.0, 54.0), Some("100,73")),
        ("2 -> 3 ", "below", "e,160,46", &[(40.0, 46.0), (100.0, 34.0)][..], Point::new(160.0, 46.0), None),
        ("2 -> 2 ", "loop", "e,20,45", &[(20.0, 55.0), (10.0, 60.0), (10.0, 35.0)][..], Point::new(20.0, 45.0), Some("4.5,35")),
    ];
    expected.into_iter().try_for_each(|(prefix, name, tip, joints, end, label_position)| {
        let line = edges.iter().find(|line| line.ends_with(&format!("\"label\"=\"{name}\"]"))).ok_or(Failure::Missing(Missing::LabeledDotEdge))?;
        assert!(line.starts_with(prefix), "edge {name} retains its source and target");
        let tokens = spline(line)?;
        let (arrow, controls) = tokens.split_first().ok_or(Failure::Missing(Missing::DotArrowTip))?;
        assert_eq!(*arrow, tip, "untrimmed tip in flipped coordinates");
        let points = controls.iter().copied().map(coordinate).collect::<Result<Vec<_>, _>>()?;
        assert_eq!(points.len(), 3 * joints.len() + 1, "{name}: one cubic per line segment");
        joints.iter().enumerate().for_each(|(index, &(x, y))| assert_eq!(points[3 * index], Point::new(x, y), "{name}: joint {index}"));
        let last_joint = Point::from(*joints.last().ok_or(Failure::Missing(Missing::DotLastJoint))?);
        let trimmed = end + (last_joint - end).normalize() * 10.0;
        let actual = points.last().ok_or(Failure::Missing(Missing::DotClippedEnd))?;
        assert_abs_diff_eq!(actual.x, trimmed.x, epsilon = 1.0e-8);
        assert_abs_diff_eq!(actual.y, trimmed.y, epsilon = 1.0e-8);
        let lp = line.split_once("\"lp\"=\"").and_then(|(_, rest)| rest.split_once('"')).map(|(position, _)| position);
        assert_eq!(lp, label_position, "{name}: edge label position is flipped");
        Ok::<_, Failure>(())
    })?;
    Ok(())
}
