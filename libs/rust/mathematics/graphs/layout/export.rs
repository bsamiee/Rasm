use core::{fmt, iter, mem};
use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet};
use std::io;

use itertools::{Itertools as _, Position};
use kurbo::{Affine, CubicBez, DEFAULT_ACCURACY, ParamCurve as _, ParamCurveArclen as _, PathSeg, Point, Rect, Vec2};
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
use petgraph::EdgeType;
use petgraph::stable_graph::EdgeIndex;
use petgraph::visit::{EdgeRef as _, IntoEdgeReferences as _, IntoNodeReferences as _};
use quick_xml::Writer;
use quick_xml::events::{BytesDecl, BytesText, Event};
use uom::si::f64::Length;
use uom::si::length::{inch, point_computer};

use super::{Drawing, DrawingError, Placed, Routed};

// --- [VALUES] --------------------------------------------------------------------------

const DIRECTEDNESS: [(&str, &str, &str); 2] = [("undirected", "graph", "--"), ("directed", "digraph", "->")];

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Attributes<T> {
    type Values<'value>: IntoIterator<Item = (Cow<'static, str>, Cow<'value, str>)>
    where
        T: 'value,
        Self: 'value;

    fn values<'value>(&'value self, value: &'value T) -> Self::Values<'value>;
}

impl<T, F> Attributes<T> for F
where F: for<'value> Fn(&'value T) -> Vec<(Cow<'static, str>, Cow<'value, str>)>
{
    type Values<'value>
        = Vec<(Cow<'static, str>, Cow<'value, str>)>
    where
        T: 'value,
        Self: 'value;

    fn values<'value>(&'value self, value: &'value T) -> Self::Values<'value> { self(value) }
}

#[derive(Debug, Clone, Copy, PartialEq, derive_more::Display)]
pub enum Format {
    #[display("GraphML")]
    GraphMl,
    #[display("DOT")]
    Dot(Length),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn write<N, E, Ty>(format: Format, node: &impl Attributes<N>, edge: &impl Attributes<E>, drawing: &Drawing<N, E, Ty>, writer: &mut dyn io::Write) -> Result<(), DrawingError>
where Ty: EdgeType {
    match format {
        Format::GraphMl => graphml(node, edge, drawing, writer),
        Format::Dot(unit) => write!(writer, "{}", dot(unit, node, edge, drawing)?),
    }
    .map_err(|source| DrawingError::Export { format, source })
}

fn merged<'value>(
    geometry: impl IntoIterator<Item = (&'static str, String)>,
    attributes: impl IntoIterator<Item = (Cow<'static, str>, Cow<'value, str>)>,
) -> Vec<(Cow<'static, str>, Cow<'value, str>)> {
    let mut attributes = attributes.into_iter().collect::<Vec<_>>();
    let provided = attributes.len();
    geometry.into_iter().for_each(|(key, value)| {
        attributes.extend(attributes[..provided].iter().all(|(name, _)| *name != key).then_some((Cow::Borrowed(key), Cow::Owned(value))));
    });
    attributes.rotate_left(provided);
    attributes
}

// --- [DOT]

fn dot<'draw, N, E, Ty>(unit: Length, node: &'draw impl Attributes<N>, edge: &'draw impl Attributes<E>, drawing: &'draw Drawing<N, E, Ty>) -> Result<impl fmt::Display + 'draw, DrawingError>
where Ty: EdgeType {
    const ARROW_GAP: (&str, f64) = ("none", 0.5);
    const ARROW_LENGTH: f64 = 10.0;
    const ARROW_MODIFIERS: [&str; 5] = ["o", "l", "r", "e", "half"];
    const ARROW_NORMAL: (&str, f64) = ("normal", 1.0);
    const ARROW_SHAPES: [(&str, f64); 14] = [
        ("invempty", 1.0),
        ARROW_NORMAL,
        ("crow", 1.0),
        ("tee", 0.5),
        ("box", 1.0),
        ("diamond", 1.2),
        ("dot", 0.8),
        ARROW_GAP,
        ("inv", 1.0),
        ("vee", 1.0),
        ("pen", 1.0),
        ("mpty", 1.0),
        ("curve", 1.0),
        ("icurve", 1.0),
    ];
    const DIRECTIONS: [(&str, [bool; 2]); 4] = [("forward", [false, true]), ("back", [true, false]), ("both", [true, true]), ("none", [false, false])];

    const POS: &str = "pos";

    fn quoted(text: &str) -> impl fmt::Display {
        fmt::from_fn(move |formatter| {
            write!(
                formatter,
                "\"{}\"",
                text.chars()
                    .zip(text.chars().skip(1).map(Some).chain([None]))
                    .scan(false, |odd, (character, next)| {
                        *odd = character == '\\' && !*odd;
                        Some((character, next, *odd))
                    })
                    .format_with("", |escaped, sink| match escaped {
                        ('"', ..) => sink(&"\\\""),
                        ('\\', Some('"' | '\n') | None, true) => sink(&"\\\\"),
                        (character, ..) => sink(&character),
                    })
            )
        })
    }

    fn listed(attributes: &[(Cow<'static, str>, Cow<'_, str>)]) -> impl fmt::Display {
        attributes.iter().format_with(", ", |(key, value), sink| sink(&format_args!("{}={}", quoted(key), quoted(value))))
    }

    let directed = drawing.graph.is_directed();
    let (points, inches) = (unit.get::<point_computer>(), unit.get::<inch>());
    let arrow_unit = ARROW_LENGTH / points;
    (points.is_finite() && points > 0.0 && inches.is_finite() && inches > 0.0 && arrow_unit.is_finite()).ok_or(DrawingError::Unit { unit })?;
    let Rect { y0, y1, .. } = drawing.canvas;
    let placement = Affine::FLIP_Y.then_translate(Vec2::new(0.0, y0 + y1)).then_scale(points);

    let scale = |name: Option<&str>| {
        iter::successors(Some((name.filter(|name| !name.is_empty()).unwrap_or(ARROW_NORMAL.0), false, None)), |&(rest, pending, _)| {
            match (
                ARROW_MODIFIERS.into_iter().find_map(|modifier| rest.strip_prefix(modifier)),
                ARROW_SHAPES.into_iter().find_map(|(shape, factor)| Some((rest.strip_prefix(shape)?, (shape, factor)))),
            ) {
                (Some(unmodified), _) => Some((unmodified, true, None)),
                (None, Some((remaining, arrow))) => Some((remaining, false, Some(arrow))),
                (None, None) => pending.then_some((rest, false, Some(ARROW_NORMAL))),
            }
        })
        .filter_map(|(_, _, arrow)| arrow)
        .take(4)
        .with_position()
        .enumerate()
        .map(|(position, (Position { is_last, .. }, (shape, factor)))| match (shape == ARROW_GAP.0, position, is_last) {
            (true, 3, _) | (true, 0, true) => 0.0,
            _ => factor,
        })
        .sum::<f64>()
    };

    let coordinates = move |point: Point| {
        let Point { x, y } = placement * point;
        format!("{x},{y}")
    };

    let arrows = |index: EdgeIndex, attributes: &[(Cow<'static, str>, Cow<'_, str>)]| -> Result<[Option<f64>; 2], DrawingError> {
        let value = |key: &str| attributes.iter().rev().find(|(name, _)| *name == key).map(|(_, value)| &**value);
        let text = value("arrowsize").unwrap_or("1");
        let refused = |source| DrawingError::Arrowsize { edge: index, value: text.to_owned(), source };
        let size = text.parse::<f64>().map_err(|source| refused(Some(source)))?;
        let length = size * arrow_unit;
        (size >= 0.0 && length.is_finite()).ok_or_else(|| refused(None))?;
        let [tail, head] = value("dir").and_then(|dir| DIRECTIONS.into_iter().find_map(|(name, drawn)| (name == dir).then_some(drawn))).unwrap_or([false, directed]);
        let clips = [(tail, "arrowtail"), (head, "arrowhead")].map(|(drawn, key)| drawn.then(|| length * scale(value(key))).filter(|&clip| clip > 0.0));
        clips.into_iter().flatten().sum::<f64>().is_finite().then_some(clips).ok_or_else(|| refused(None))
    };
    let spline = |segments: &NEVec<PathSeg>, [tail, head]: [Option<f64>; 2]| {
        let lengths = segments.iter().map(|segment| segment.arclen(DEFAULT_ACCURACY)).collect::<Vec<_>>();
        let total = lengths.iter().sum::<f64>();
        let fit = (total / (tail.unwrap_or_default() + head.unwrap_or_default())).min(1.0);
        let from = (tail.unwrap_or_default() * fit).min(total);
        let to = head.unwrap_or_default().mul_add(-fit, total).max(from);
        let parameter = |segment: &PathSeg, along: f64, length: f64| match along {
            ..=0.0 => 0.0,
            along if along >= length => 1.0,
            along => segment.inv_arclen(along, DEFAULT_ACCURACY),
        };
        let cubics = iter::zip(segments.iter(), lengths.iter().scan(0.0, |start: &mut f64, &length| Some((mem::replace(start, *start + length), length)))).filter_map(|(segment, (start, length))| {
            let (low, high) = (from.max(start), to.min(start + length));
            (low <= high).then(|| segment.subsegment(parameter(segment, low - start, length)..parameter(segment, high - start, length)).to_cubic())
        });
        iter::chain(tail.map(|_| format!("s,{}", coordinates(segments.first().start()))), head.map(|_| format!("e,{}", coordinates(segments.last().end()))))
            .chain(cubics.with_position().flat_map(|(Position { is_first, .. }, CubicBez { p0, p1, p2, p3 })| iter::chain(is_first.then_some(p0), [p1, p2, p3])).map(coordinates))
            .join(" ")
    };

    let depth = move |placed: &Placed<N>| iter::successors(placed.parent, |&parent| drawing.graph.node_weight(parent).and_then(|cluster| cluster.parent)).count();
    let bounds = placement.transform_rect_bbox(drawing.canvas);
    let edges = drawing
        .graph
        .edge_references()
        .map(|reference| {
            let Routed { weight, path, label } = reference.weight();
            let given = edge.values(weight).into_iter().collect::<Vec<_>>();
            let [tail, head] = arrows(reference.id(), &given)?;
            let pos = path
                .subpaths()
                .filter_map(|elements| kurbo::segments(elements.iter().copied()).try_into_nonempty_iter().map(NonEmptyIterator::collect::<NEVec<_>>))
                .with_position()
                .map(|(Position { is_first, is_last }, segments)| spline(&segments, [tail.filter(|_| is_first), head.filter(|_| is_last)]))
                .join(";");
            Ok::<_, DrawingError>((reference, merged(iter::chain(Some((POS, pos)).filter(|(_, pos)| !pos.is_empty()), label.map(|rect| ("lp", coordinates(rect.center())))), given)))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let (_, keyword, connector) = DIRECTEDNESS[usize::from(directed)];
    Ok(fmt::from_fn(move |formatter| {
        writeln!(formatter, "{keyword} {{")?;
        writeln!(formatter, "    graph [bb=\"{},{},{},{}\"]", bounds.x0, bounds.y0, bounds.x1, bounds.y1)?;
        drawing.graph.node_references().sorted_by_cached_key(|&(_, placed)| depth(placed)).try_for_each(|(index, Placed { weight, frame, shape, .. })| {
            let attributes = merged(
                [
                    (POS, coordinates(frame.center())),
                    ("width", (frame.width() * inches).to_string()),
                    ("height", (frame.height() * inches).to_string()),
                    ("shape", shape.to_string()),
                    ("fixedsize", "true".to_owned()),
                ],
                node.values(weight),
            );
            writeln!(formatter, "    {} [{}]", index.index(), listed(&attributes))
        })?;
        edges.iter().try_for_each(|(reference, attributes)| writeln!(formatter, "    {} {connector} {} [{}]", reference.source().index(), reference.target().index(), listed(attributes)))?;
        formatter.write_str("}\n")
    }))
}

// --- [GRAPHML]

fn graphml<N, E, Ty>(node: &impl Attributes<N>, edge: &impl Attributes<E>, drawing: &Drawing<N, E, Ty>, writer: &mut dyn io::Write) -> io::Result<()>
where Ty: EdgeType {
    let corner = |keys: [&'static str; 4], rect: Rect| iter::zip(keys, [rect.x0, rect.y0, rect.width(), rect.height()]).map(|(key, value)| (key, value.to_string()));
    let labeled = move |label: Option<Rect>| label.into_iter().flat_map(move |rect| corner(["label_x", "label_y", "label_width", "label_height"], rect));
    let nodes = drawing
        .graph
        .node_references()
        .map(|(index, Placed { weight, frame, shape, parent, label })| {
            (
                index,
                merged(
                    corner(["x", "y", "width", "height"], *frame)
                        .chain(iter::once(("shape", shape.to_string())))
                        .chain(parent.map(|cluster| ("parent", format!("n{}", cluster.index()))))
                        .chain(labeled(*label)),
                    node.values(weight),
                ),
            )
        })
        .collect::<Vec<_>>();
    let edges = drawing
        .graph
        .edge_references()
        .map(|reference| {
            let Routed { weight, path, label } = reference.weight();
            (reference, merged(iter::once(("path", path.to_svg())).chain(labeled(*label)), edge.values(weight)))
        })
        .collect::<Vec<_>>();

    let keys = nodes
        .iter()
        .flat_map(|(_, attributes)| attributes.iter().map(|(name, _)| ("node", name.as_ref())))
        .chain(edges.iter().flat_map(|(_, attributes)| attributes.iter().map(|(name, _)| ("edge", name.as_ref()))))
        .collect::<BTreeSet<_>>()
        .into_iter()
        .enumerate()
        .map(|(index, key)| (key, format!("d{index}")))
        .collect::<BTreeMap<_, _>>();

    let element = |xml: &mut Writer<&mut dyn io::Write>, scope: &'static str, identity: &[(&str, &str)], attributes: &[(Cow<'static, str>, Cow<'_, str>)]| {
        xml.create_element(scope)
            .with_attributes(identity.iter().copied())
            .write_inner_content(|xml| {
                attributes
                    .iter()
                    .try_for_each(|(name, value)| xml.create_element("data").with_attribute(("key", keys[&(scope, name.as_ref())].as_str())).write_text_content(BytesText::new(value)).map(drop))
            })
            .map(drop)
    };
    let mut xml = Writer::new_with_indent(writer, ' ', 2);
    xml.write_event(Event::Decl(BytesDecl::new("1.0", Some("UTF-8"), None)))?;
    xml.create_element("graphml")
        .with_attribute(("xmlns", "http://graphml.graphdrawing.org/xmlns"))
        .write_inner_content(|xml| {
            keys.iter().try_for_each(|(&(scope, name), id)| {
                xml.create_element("key").with_attributes([("id", id.as_str()), ("for", scope), ("attr.name", name), ("attr.type", "string")]).write_empty().map(|_| ())
            })?;
            xml.create_element("graph")
                .with_attribute(("edgedefault", DIRECTEDNESS[usize::from(drawing.graph.is_directed())].0))
                .write_inner_content(|xml| {
                    nodes.iter().try_for_each(|(index, attributes)| element(xml, "node", &[("id", &format!("n{}", index.index()))], attributes))?;
                    edges.iter().try_for_each(|(reference, attributes)| {
                        element(
                            xml,
                            "edge",
                            &[("id", &format!("e{}", reference.id().index())), ("source", &format!("n{}", reference.source().index())), ("target", &format!("n{}", reference.target().index()))],
                            attributes,
                        )
                    })
                })
                .map(|_| ())
        })
        .map(|_| ())
}
