use core::cmp::{Ordering, Reverse};
use core::iter;
use std::collections::HashSet;

use enum_map::EnumMap;
use itertools::Itertools as _;
use nalgebra::{Point3, Vector3, distance_squared};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use parry3d_f64::math::Vector;
use parry3d_f64::shape::{TopoHalfEdge, TriMesh};
use rasm_mesh::Source;
use rayon::iter::{IndexedParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::angle::radian;

use super::projection::crossing;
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

pub(super) fn outline(frame: &Frame, scene: &Scene, seams: &HashSet<(usize, Source)>, crease: Deflection, tolerance: StrictlyPositiveFinite) -> Result<Lines, ViewError> {
    let viewpoint = frame.viewpoint();
    let noise = f64::EPSILON.sqrt();
    let crease = crease.into_inner().get::<radian>();
    let features = |element, prepared: &Prepared| -> Vec<Feature> {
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
        let facet = |face: u32| (scene.facet(seams, element, face), normals[face.strict_cast::<usize>()]);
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
    let reach = tolerance.get();
    let features = scene.bodies.par_iter().enumerate().flat_map_iter(|(index, prepared)| {
        let near = move |point: &Point3<f64>| frame.depth(point);
        let far = move |point: &Point3<f64>| frame.span - frame.depth(point);
        let allowance = prepared.sources.as_ref().map_or(0.0, |_| reach);
        let near_cuts = prepared.sources.is_none().then(|| cuts(&prepared.mesh, near, Some(EdgeKind::Cut)));
        features(index, prepared)
            .into_iter()
            .map(move |feature| (feature, allowance, 0.0))
            .chain(near_cuts.into_iter().flatten().map(move |feature| (feature, reach, 0.0)))
            .chain(cuts(&prepared.mesh, far, None).map(move |feature| (feature, 0.0, reach)))
            .filter_map(move |(Feature { ends, kind }, near_slack, far_slack)| frame.segment(ends, near_slack, far_slack).map(|ends| Feature { ends, kind }))
    });
    visibility::lines(frame, scene, features, tolerance)
}

fn cuts(mesh: &TriMesh, distance: impl Fn(&Point3<f64>) -> f64 + Copy, kind: Option<EdgeKind>) -> impl Iterator<Item = Feature> {
    mesh.bvh()
        .leaves(move |node| {
            let offsets = node.aabb().vertices().map(|corner| distance(&Point3::from(corner)));
            offsets.iter().any(|&offset| offset <= 0.0) && offsets.iter().any(|&offset| offset > 0.0)
        })
        .filter_map(move |face| {
            let corners = mesh.triangle(face).vertices().map(|vertex| {
                let point = Point3::from(vertex);
                (point, distance(&point))
            });
            corners.iter().any(|&(_, offset)| offset > 0.0).then_some(())?;
            corners
                .iter()
                .circular_array_windows()
                .filter_map(|[&(from, before), &(to, after)]| match (before.partial_cmp(&0.0), after.partial_cmp(&0.0)) {
                    (Some(Ordering::Equal), _) => Some(from),
                    (Some(Ordering::Less), Some(Ordering::Greater)) => Some(from.lerp(&to, crossing(before, after))),
                    (Some(Ordering::Greater), Some(Ordering::Less)) => Some(to.lerp(&from, crossing(after, before))),
                    _ => None,
                })
                .collect_array::<2>()
                .map(|ends| Feature { ends, kind })
        })
}
