use core::iter;
use core::num::NonZero;
use std::collections::BTreeMap;

use kurbo::{PathEl, Point, Rect, Shape as _, Size};
use nonempty_collections::NEBTreeMap;
use petgraph::stable_graph::{NodeIndex, StableDiGraph};
use petgraph::visit::{EdgeRef as _, IntoEdgeReferences as _};
use rasm_bench::{assert_digest, digest_chunks, must};
use rasm_graph_layout::{Drawing, Extent, Interpolation, Node, force, layered};

use super::{Case, prepared};

// --- [TYPES] ---------------------------------------------------------------------------

type Graph = StableDiGraph<(), ()>;

#[derive(Debug, Clone, Copy)]
enum Shape {
    Aligned,
    Scrambled,
}

impl Shape {
    const fn label(self) -> &'static str {
        match self {
            Self::Aligned => "aligned",
            Self::Scrambled => "scrambled",
        }
    }

    fn graph(self, count: usize) -> Graph {
        let width = count / 10;
        let edges = (0..count - width).flat_map(|node| {
            let (layer, slot) = (node / width, node % width);
            let next = (layer + 1) * width;
            let neighbor = (slot + 1 < width).then_some(slot + 1);
            let mirrored = match self {
                Self::Aligned => None,
                Self::Scrambled => Some(width - 1 - slot).filter(|target| *target != slot && Some(*target) != neighbor),
            };
            [Some(slot), neighbor, mirrored].into_iter().flatten().map(move |target| (NodeIndex::new(node), NodeIndex::new(next + target)))
        });
        Graph::from_edges(edges)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    const NODE_SIZE: Size = Size::new(24.0, 16.0);
    fn encloses(outer: Rect, inner: Rect) -> bool {
        let epsilon = 1.0e-7;
        outer.is_finite() && inner.is_finite() && outer.x0 <= inner.x0 + epsilon && outer.y0 <= inner.y0 + epsilon && outer.x1 + epsilon >= inner.x1 && outer.y1 + epsilon >= inner.y1
    }
    fn geometry(drawing: &Drawing<(), ()>, count: usize, edges: usize) -> impl Iterator<Item = u64> {
        assert_eq!(drawing.graph.node_count(), count, "layout must preserve every node");
        assert_eq!(drawing.graph.edge_count(), edges, "layout must preserve every edge");
        let canvas = drawing.canvas;
        assert!(canvas.is_finite() && canvas.width() > 0.0 && canvas.height() > 0.0, "layout requires a positive finite canvas");
        for node in drawing.graph.node_weights() {
            assert!(encloses(canvas, node.frame), "canvas must enclose the node frame");
            assert!((node.frame.width() - NODE_SIZE.width).abs() < 1.0e-7 && (node.frame.height() - NODE_SIZE.height).abs() < 1.0e-7, "layout must retain requested node dimensions");
        }
        for edge in drawing.graph.edge_weights() {
            assert!(!edge.path.is_empty() && encloses(canvas, edge.path.bounding_box()), "every edge must have a finite routed path within the canvas");
        }
        let rect = |Rect { x0, y0, x1, y1 }: Rect| [x0, y0, x1, y1].map(f64::to_bits);
        let routes = drawing.graph.edge_weights().flat_map(|edge| {
            iter::once(must(u64::try_from(edge.path.elements().len()))).chain(edge.path.elements().iter().flat_map(|element| {
                let (tag, points) = match *element {
                    PathEl::MoveTo(point) => (0, [Some(point), None, None]),
                    PathEl::LineTo(point) => (1, [Some(point), None, None]),
                    PathEl::QuadTo(control, point) => (2, [Some(control), Some(point), None]),
                    PathEl::CurveTo(first, second, point) => (3, [Some(first), Some(second), Some(point)]),
                    PathEl::ClosePath => (4, [None, None, None]),
                };
                iter::once(tag).chain(points.into_iter().flatten().flat_map(|Point { x, y }| [x.to_bits(), y.to_bits()]))
            }))
        });
        iter::chain(rect(canvas), drawing.graph.node_weights().flat_map(move |node| rect(node.frame))).chain(routes)
    }
    fn crossings(graph: &Graph, width: usize, position: impl Fn(NodeIndex) -> f64) -> u64 {
        let layers = (0..9).map(|rank| {
            let range = rank * width..(rank + 1) * width;
            graph.edge_references().filter(|edge| range.contains(&edge.source().index())).map(|edge| (edge.source(), edge.target())).collect::<Vec<_>>()
        });
        layers
            .map(|edges| {
                edges
                    .iter()
                    .enumerate()
                    .map(|(index, &(left, right))| {
                        edges
                            .iter()
                            .skip(index + 1)
                            .filter(|&&(other_left, other_right)| left != other_left && right != other_right && (position(left) < position(other_left)) != (position(right) < position(other_right)))
                            .count()
                    })
                    .sum::<usize>()
            })
            .map(|count| must(u64::try_from(count)))
            .sum()
    }
    let layered_case = |shape: Shape, count: usize| {
        Case::new(format!("layout/{}/sugiyama-crossings/{count}", shape.label()), move || {
            let graph = shape.graph(count);
            let width = count / 10;
            let initial = crossings(&graph, width, |node| f64::from(must(u32::try_from(node.index() % width))));
            let node_extent = must(Extent::try_new(NODE_SIZE));
            let layout = move |input: &Graph| {
                must(layered::layout(
                    &layered::Options { rankdir: Some(dugong::RankDir::TB), .. },
                    &mut dugong::NoopWorkControl,
                    |_, ()| Node { extent: node_extent, .. },
                    |_, ()| layered::Edge { interpolation: Interpolation::Linear, .. },
                    input.clone(),
                ))
            };
            let drawing = layout(&graph);
            let canvas = geometry(&drawing, count, graph.edge_count());
            assert!(
                graph
                    .edge_references()
                    .all(|edge| drawing.graph[edge.source()].frame.y1 < drawing.graph[edge.target()].frame.y0 && drawing.graph.edge_endpoints(edge.id()) == Some((edge.source(), edge.target()))),
                "layered layout must preserve topology and respect every DAG edge rank"
            );
            let actual = crossings(&graph, width, |node| drawing.graph[node].frame.center().x);
            match shape {
                Shape::Aligned => assert_eq!(actual, 0, "planar aligned bands admit a zero-crossing order"),
                Shape::Scrambled => assert!(initial > 0 && actual < initial, "layered crossing minimization must improve initial order ({actual} >= {initial})"),
            }
            let checksum = digest_chunks(iter::once(actual).chain(canvas).map(u64::to_le_bytes));
            let second = layout(&graph);
            must(assert_digest(
                checksum,
                digest_chunks(iter::once(crossings(&graph, width, |node| second.graph[node].frame.center().x)).chain(geometry(&second, count, graph.edge_count())).map(u64::to_le_bytes)),
            ));
            prepared(checksum, None, move || layout(&graph))
        })
    };
    let force_case = |shape: Shape, count: usize| {
        Case::new(format!("layout/{}/fcose-configured50/{count}", shape.label()), move || {
            let graph = shape.graph(count);
            let width = count / 10;
            let initial = |node: NodeIndex| Point::new(f64::from(must(u32::try_from(node.index() % width))) * 36.0, f64::from(must(u32::try_from(node.index() / width))) * 40.0);
            let centers = graph.node_indices().map(|node| (node, initial(node))).collect::<BTreeMap<_, _>>();
            let config = force::Options { start: force::Start::Centers(must(NEBTreeMap::try_from_map(centers).ok_or("force layout needs source centers"))), num_iter: NonZero::new(50), .. };
            let topology = graph.edge_references().map(|edge| (edge.id(), (edge.source(), edge.target()))).collect::<Vec<_>>();
            let edge_count = topology.len();
            let node_extent = must(Extent::try_new(NODE_SIZE));
            let run = move || must(force::layout(&config, &mut manatee::NoopWorkControl, |_, ()| Node { extent: node_extent, .. }, |_, ()| force::Edge { .. }, graph.clone()));
            let drawing = run();
            assert!(topology.iter().all(|&(edge, ends)| drawing.graph.edge_endpoints(edge) == Some(ends)), "force layout must preserve edge topology");
            let envelope = must(
                drawing
                    .graph
                    .node_weights()
                    .map(|node| node.frame)
                    .chain(drawing.graph.edge_weights().map(|edge| edge.path.bounding_box()))
                    .reduce(|left, right| Rect::new(left.x0.min(right.x0), left.y0.min(right.y0), left.x1.max(right.x1), left.y1.max(right.y1)))
                    .ok_or("force layout must have nonempty geometry"),
            );
            assert!(encloses(envelope, drawing.canvas) && encloses(drawing.canvas, envelope), "force canvas must equal the independent frame and route envelope");
            assert!(drawing.graph.node_indices().any(|node| (drawing.graph[node].frame.center() - initial(node)).hypot() > 1.0e-6), "force layout must update at least one supplied initial position");
            assert!(
                topology.iter().any(|&(_, (source, target))| {
                    let initial_length = initial(source).distance(initial(target));
                    let final_length = drawing.graph[source].frame.center().distance(drawing.graph[target].frame.center());
                    (final_length - initial_length).abs() > 1.0e-6
                }),
                "force layout must change edge lengths rather than merely translate its starting geometry"
            );
            let checksum = digest_chunks(geometry(&drawing, count, edge_count).map(u64::to_le_bytes));
            must(assert_digest(checksum, digest_chunks(geometry(&run(), count, edge_count).map(u64::to_le_bytes))));
            prepared(checksum, None, run)
        })
    };
    [500, 5_000].into_iter().flat_map(move |count| [Shape::Aligned, Shape::Scrambled].into_iter().flat_map(move |shape| [layered_case(shape, count), force_case(shape, count)]))
}
