use core::cmp::{Ordering, Reverse};
use core::iter;

use enum_map::EnumMap;
use itertools::Itertools as _;
use nalgebra::{Point3, Vector3, Vector4, distance_squared};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TopoHalfEdge;
use rayon::iter::{IndexedParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::angle::radian;

use super::visibility::{self, Lines};
use super::{Class, Edge, EdgeKind, Frame, Prepared, Scene, ViewError};
use crate::strokes::{Linetype, Pen};
use crate::{Deflection, Element, cleanup};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(super) struct Feature {
    pub(super) ends: [Point3<f64>; 2],
    pub(super) kind: Option<EdgeKind>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn strokes(edges: impl IntoIterator<Item = Edge>, styles: &EnumMap<Class, (Pen, Option<Linetype>)>, tolerance: StrictlyPositiveFinite) -> Result<Vec<Element>, NEVec<ViewError>> {
    let ranked = edges
        .into_iter()
        .sorted_by_key(|edge| (edge.class.visibility, Reverse(edge.class.kind)))
        .map(|Edge { path, class, .. }| {
            let (pen, linetype) = &styles[class];
            Element::Stroke { path, pen: pen.clone(), linetype: linetype.clone() }
        })
        .collect();
    cleanup::coincident(ranked, |_| (), tolerance).map(|kept| kept.into_iter().rev().collect()).map_err(|errors| errors.into_nonempty_iter().map(ViewError::Cleanup).collect())
}

pub(super) fn outline(frame: &Frame, scene: &Scene, crease: Deflection, tolerance: StrictlyPositiveFinite) -> Result<Lines, ViewError> {
    let viewpoint = frame.inverse * Vector4::new(0.0, 0.0, -1.0, 0.0);
    let noise = f64::EPSILON.sqrt();
    let crease = crease.into_inner().get::<radian>();
    let features = |prepared: &Prepared| -> Vec<Feature> {
        let mesh = &prepared.mesh;
        let point = |vertex: u32| Point3::from(mesh.vertices()[vertex.strict_cast::<usize>()]);
        let normals = mesh
            .triangles()
            .map(|triangle| {
                let scaled = triangle.robust_scaled_normal();
                let [first, second, third] = triangle.edges_scaled_directions().map(Vector::length_squared);
                scaled.try_normalize().filter(|_| scaled.length() > noise * first.max(second).max(third)).map(Vector3::from)
            })
            .collect::<Vec<_>>();
        let facet = |face: u32| (prepared.source(face), normals[face.strict_cast::<usize>()]);
        let half_edges = mesh.topology().map_or_default(|topology| topology.half_edges.as_slice());
        let span = |half: &TopoHalfEdge| [point(half.vertex), point(half_edges[half.next.strict_cast::<usize>()].vertex)];
        let side = |half: &TopoHalfEdge| {
            let own = facet(half.face);
            iter::successors(own.1.is_none().then_some(half), |turn| Some(&half_edges[turn.next.strict_cast::<usize>()]))
                .take(3)
                .map(|turn| {
                    let [start, end] = span(turn);
                    (turn, distance_squared(&start, &end))
                })
                .max_by(|(_, left), (_, right)| left.total_cmp(right))
                .and_then(|(longest, _)| Some(half_edges.get(longest.twin.strict_cast::<usize>())?.face))
                .map_or(own, facet)
        };
        half_edges
            .par_iter()
            .enumerate()
            .filter_map(|(index, half)| {
                let twin = half.twin.strict_cast::<usize>();
                let ends @ [start, _] = (index < twin).then(|| span(half))?;
                let toward = viewpoint.xyz() - start.coords.scale(viewpoint.w);
                let facing = |normal: &Vector3<f64>| normal.dot(&toward) > noise * toward.norm();
                let kind = match half_edges.get(twin).map(|partner| [side(half), side(partner)]) {
                    None => Some(Some(EdgeKind::Boundary)),
                    Some([(None, _), (None, _)]) => None,
                    Some([(None, _), (Some(_), _)] | [(Some(_), _), (None, _)]) => Some(Some(EdgeKind::Cut)),
                    Some([(Some(_), Some(left)), (Some(_), Some(right))]) if facing(&left) != facing(&right) => Some(Some(EdgeKind::Silhouette)),
                    Some([(Some(_), Some(left)), (Some(_), Some(right))]) if left.angle(&right) > crease => Some(Some(EdgeKind::Crease)),
                    Some([(Some(left), _), (Some(right), _)]) => (left != right).then_some(None),
                }?;
                Some(Feature { ends, kind })
            })
            .collect()
    };
    let cuts = |prepared: &Prepared| -> Vec<Feature> {
        let reach = tolerance.get();
        let side = |offset: f64| match offset {
            offset if offset.abs() <= reach => Ordering::Equal,
            offset => offset.total_cmp(&0.0),
        };
        prepared
            .mesh
            .bvh()
            .leaves(|node| {
                let corners = node.aabb().vertices().map(|corner| frame.depth(&Point3::from(corner)));
                corners.iter().any(|&corner| corner <= reach) && corners.iter().any(|&corner| corner >= -reach)
            })
            .filter_map(|face| {
                let corners = prepared.mesh.triangle(face).vertices().map(|vertex| {
                    let point = Point3::from(vertex);
                    (point, frame.depth(&point))
                });
                let beyond = corners.iter().any(|&(_, offset)| side(offset) == Ordering::Greater);
                corners
                    .iter()
                    .circular_array_windows()
                    .filter_map(|[&(from, before), &(to, after)]| {
                        let sides = (side(before), side(after));
                        (sides.0 == Ordering::Equal)
                            .then_some(from)
                            .or((sides == (Ordering::Less, Ordering::Greater)).then_some(from.lerp(&to, before / (before - after))))
                            .or((sides == (Ordering::Greater, Ordering::Less)).then_some(to.lerp(&from, after / (after - before))))
                    })
                    .collect_array::<2>()
                    .filter(|_| beyond)
                    .map(|ends| Feature { ends, kind: Some(EdgeKind::Cut) })
            })
            .collect()
    };
    let features = scene.bodies.par_iter().flat_map_iter(|prepared| iter::chain(features(prepared), prepared.sources.is_none().then(|| cuts(prepared)).into_iter().flatten()));
    visibility::lines(frame, scene, features.collect(), tolerance)
}
