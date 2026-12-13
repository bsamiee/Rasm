#![feature(cmp_minmax, default_field_values, deref_patterns, integer_casts, iterator_try_collect)]

use core::cmp::Ordering;
use core::iter;
use std::sync::Arc;

use itertools::Itertools as _;
use kurbo::{Affine, Point, Rect};
use manifold_rust::cancel::{self, CancelToken};
use nalgebra::{Isometry3, Matrix3, Matrix4, Orthographic3, Perspective3, Point3, Quaternion, Translation3, UnitQuaternion, Vector2, Vector3, Vector4, distance_squared};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use parry3d_f64::math::Vector;
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::shape::{SharedShape, TopoHalfEdge, TopologyError, TriMesh, TriMeshFlags};
use rasm_drawing::{Class, Deflection, EdgeKind, LineworkError};
use rasm_mesh::{MeshError, Solid, Source, Trim, export, trim};
use rasm_proximity::{Assembly, ProximityError};
use rayon::iter::{IndexedParallelIterator, IntoParallelIterator, IntoParallelRefIterator as _, ParallelIterator as _};
use spade::InsertionError;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::angle::radian;
use validated::Validated;

use crate::visibility::Lines;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Projection {
    Parallel { volume: Orthographic3<f64>, receding: Option<Vector2<f64>> = None },
    Perspective { volume: Perspective3<f64>, shift: Option<Vector2<f64>> = None },
}

#[derive(Debug, Clone)]
pub enum Body {
    Solid(Solid),
    Surface(TriMesh),
}

#[derive(Debug, Clone, Copy)]
struct Frame {
    clip: Matrix4<f64>,
    inverse: Matrix4<f64>,
    picture: Affine,
    plane: Isometry3<f64>,
}

impl Frame {
    fn new(eye: Isometry3<f64>, projection: Projection) -> Result<Self, ViewsError> {
        let (forward, backward, along, [near, far], ahead) = match projection {
            Projection::Parallel { volume, receding } => (volume.to_homogeneous(), volume.inverse(), receding.map_or_else(Vector2::zeros, |receding| -receding), [volume.znear(), volume.zfar()], true),
            Projection::Perspective { volume, shift } => (volume.to_homogeneous(), volume.inverse(), shift.unwrap_or_else(Vector2::zeros), [volume.znear(), volume.zfar()], volume.znear() > 0.0),
        };
        let shear = |slope: Vector2<f64>| Matrix3::new(1.0, 0.0, slope.x, 0.0, 1.0, slope.y, 0.0, 0.0, 1.0).to_homogeneous();
        let clip = forward * shear(along) * eye.to_homogeneous();
        let unprojected = shear(-along) * backward;
        let inverse = eye.inverse().to_homogeneous() * unprojected;
        let [origin, right, up] = [(0.0, 0.0), (1.0, 0.0), (0.0, 1.0)].map(|(x, y)| unprojected.transform_point(&Point3::new(x, y, -1.0)));
        let picture = Affine::new([right.x - origin.x, right.y - origin.y, up.x - origin.x, up.y - origin.y, origin.x, origin.y]);
        (ahead && near < far && iter::chain(&clip, &inverse).all(|entry| entry.is_finite()) && picture.inverse().is_finite()).ok_or(ViewsError::Volume { near, far })?;
        Ok(Self { clip, inverse, picture, plane: eye.inv_mul(&Isometry3::from_parts(Translation3::new(0.0, 0.0, -near), UnitQuaternion::new_normalize(Quaternion::new(0.0, 1.0, 0.0, 0.0)))) })
    }
}

#[derive(Debug, Clone)]
struct Prepared {
    body: usize,
    mesh: Arc<TriMesh>,
    sources: Vec<Option<Source>>,
    surface: bool,
}

#[derive(Debug, Clone)]
struct Scene {
    bodies: Vec<Prepared>,
    assembly: Arc<Assembly>,
}

#[derive(Debug, Clone)]
pub struct View {
    frame: Frame,
    scene: Scene,
    lines: Lines,
    crease: Deflection,
    tolerance: StrictlyPositiveFinite,
}

impl View {
    pub fn new(
        eye: Isometry3<f64>,
        projection: Projection,
        bodies: impl IntoParallelIterator<Item = Body, Iter: IndexedParallelIterator>,
        crease: Deflection,
        tolerance: StrictlyPositiveFinite,
        token: Option<&CancelToken>,
    ) -> Result<Self, NEVec<ViewsError>> {
        let frame = Frame::new(eye, projection)?;
        let prepare = |index: usize, body: Body| -> Result<Option<Prepared>, ViewsError> {
            (!cancel::is_cancelled(token)).ok_or(ViewsError::Cancelled)?;
            let refused = move |source| ViewsError::Mesh { body: index, source };
            match body {
                Body::Solid(solid) => trim(&solid, &frame.plane, token)
                    .map_err(refused)?
                    .map(|Trim { solid: kept, cap }| {
                        let (mut mesh, sources) = export(&kept).map_err(refused)?;
                        mesh.set_flags(TriMeshFlags::HALF_EDGE_TOPOLOGY).map_err(|source| ViewsError::Topology { body: index, source })?;
                        Ok(Prepared {
                            body: index,
                            mesh: Arc::new(mesh),
                            sources: sources.into_iter().map(|source| cap.is_none_or(|cap| source.original != Some(cap)).then_some(source)).collect(),
                            surface: false,
                        })
                    })
                    .transpose(),
                Body::Surface(mut mesh) => {
                    mesh.set_flags(mesh.flags() | TriMeshFlags::HALF_EDGE_TOPOLOGY | TriMeshFlags::MERGE_DUPLICATE_VERTICES).map_err(|source| ViewsError::Topology { body: index, source })?;
                    let sources = (0..).take(mesh.num_triangles()).map(|face| Some(Source { original: None, run: 0, face })).collect();
                    Ok(Some(Prepared { body: index, mesh: Arc::new(mesh), sources, surface: true }))
                }
            }
        };
        let bodies = bodies.into_par_iter().enumerate().filter(|_| !cancel::is_cancelled(token)).filter_map(|(index, body)| prepare(index, body).transpose()).collect::<Validated<Vec<_>, _>>().ok()?;
        let renumbered = |error: ProximityError| {
            ViewsError::from(match error {
                ProximityError::NonFinite { indices } => ProximityError::NonFinite { indices: indices.into_nonempty_iter().map(|index| bodies[index].body).collect() },
                error @ (ProximityError::Capacity { .. }
                | ProximityError::Pose { .. }
                | ProximityError::Compound { .. }
                | ProximityError::Unsupported { .. }
                | ProximityError::Unfitted { .. }
                | ProximityError::Tree(_)) => error,
            })
        };
        let assembly = Assembly::new(BvhBuildStrategy::Ploc, bodies.iter().map(|prepared| (Isometry3::identity(), SharedShape(Arc::<TriMesh>::clone(&prepared.mesh)))))
            .map_err(|errors| errors.into_nonempty_iter().map(renumbered).collect::<NEVec<_>>())?;
        let scene = Scene { bodies, assembly: Arc::new(assembly) };
        (!cancel::is_cancelled(token)).ok_or(ViewsError::Cancelled)?;
        let lines = outline(&frame, &scene, crease, tolerance)?;
        Ok(Self { frame, scene, lines, crease, tolerance })
    }
}

#[derive(Debug, Clone, Copy)]
struct Feature {
    ends: [Point3<f64>; 2],
    kind: Option<EdgeKind>,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Operation {
    #[display("region of body {_0}")]
    Region(usize),
    #[display("stroke cleanup")]
    Cleanup,
}

#[derive(Debug, thiserror::Error)]
pub enum ViewsError {
    #[error("view from depth {near} to {far} is singular, not finite or out of order")]
    Volume { near: f64, far: f64 },
    #[error("body {body} yields no mesh")]
    Mesh { body: usize, source: MeshError },
    #[error("body {body} holds no half-edge topology")]
    Topology { body: usize, source: TopologyError },
    #[error(transparent)]
    Proximity(#[from] ProximityError),
    #[error(transparent)]
    Triangulation(#[from] InsertionError),
    #[error("cannot trace edge run")]
    Path { class: Class, source: linesweeper::Error },
    #[error("cannot complete {operation}")]
    Linework { operation: Operation, source: LineworkError },
    #[error("view cancelled before hidden-line classification")]
    Cancelled,
}

impl From<ViewsError> for NEVec<ViewsError> {
    fn from(value: ViewsError) -> Self { Self::new(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn project(view: &View, point: &Point3<f64>) -> Option<Point> { picture(&view.frame, clip(&view.frame, point)) }

#[must_use]
pub fn window(view: &View) -> Rect {
    let [corner, _, opposite, _] = visibility::window(&view.frame);
    Rect::from_points(corner, opposite)
}

fn clip(frame: &Frame, point: &Point3<f64>) -> Vector4<f64> { frame.clip * point.to_homogeneous() }

fn picture(frame: &Frame, clip: Vector4<f64>) -> Option<Point> {
    (clip.w > 0.0).then(|| clip.xy().unscale(clip.w)).map(|ndc| frame.picture * Point::new(ndc.x, ndc.y)).filter(|point| point.is_finite())
}

fn ray(frame: &Frame, ndc: Point) -> (Point3<f64>, Vector3<f64>) {
    let [near, far] = [-1.0, 1.0].map(|z| frame.inverse.transform_point(&Point3::new(ndc.x, ndc.y, z)));
    (near, far - near)
}

fn depth(frame: &Frame, point: &Point3<f64>) -> f64 { frame.plane.inverse_transform_point(point).z }

fn outline(frame: &Frame, scene: &Scene, crease: Deflection, tolerance: StrictlyPositiveFinite) -> Result<Lines, ViewsError> {
    let features = |prepared: &Prepared| -> Vec<Feature> {
        let Prepared { mesh, sources, .. } = prepared;
        let viewpoint = frame.inverse * Vector4::new(0.0, 0.0, -1.0, 0.0);
        let noise = f64::EPSILON.sqrt();
        let point = |vertex: u32| Point3::from(mesh.vertices()[vertex.strict_cast::<usize>()]);
        let facet = |face: u32| {
            let triangle = mesh.triangle(face);
            let scaled = triangle.robust_scaled_normal();
            let [first, second, third] = triangle.edges_scaled_directions().map(Vector::length_squared);
            (sources[face.strict_cast::<usize>()], scaled.try_normalize().filter(|_| scaled.length() > noise * first.max(second).max(third)).map(Vector3::from))
        };
        mesh.topology().map_or_default(|topology| {
            let half_edges = &topology.half_edges;
            let span = |half: &TopoHalfEdge| [point(half.vertex), point(half_edges[half.next.strict_cast::<usize>()].vertex)];
            let side = |half: &TopoHalfEdge| {
                let own = facet(half.face);
                match own {
                    (_, Some(_)) => own,
                    (_, None) => iter::successors(Some(half), |turn| Some(&half_edges[turn.next.strict_cast::<usize>()]))
                        .take(3)
                        .map(|turn| {
                            let [start, end] = span(turn);
                            (turn, distance_squared(&start, &end))
                        })
                        .max_by(|(_, left), (_, right)| left.total_cmp(right))
                        .and_then(|(longest, _)| half_edges.get(longest.twin.strict_cast::<usize>()).map(|partner| facet(partner.face)))
                        .unwrap_or(own),
                }
            };
            half_edges
                .par_iter()
                .enumerate()
                .filter_map(|(index, half)| {
                    let twin = half.twin.strict_cast::<usize>();
                    let ends @ [start, _] = (index < twin).then(|| span(half))?;
                    half_edges.get(twin).map_or(Some(Feature { ends, kind: Some(EdgeKind::Boundary) }), |partner| {
                        let toward = viewpoint.xyz() - start.coords.scale(viewpoint.w);
                        let facing = |normal: &Vector3<f64>| normal.dot(&toward) > noise * toward.norm();
                        let kind = match [side(half), side(partner)] {
                            [(None, _), (None, _)] => None,
                            [(None, _), (Some(_), _)] | [(Some(_), _), (None, _)] => Some(Some(EdgeKind::Cut)),
                            [(Some(_), Some(left)), (Some(_), Some(right))] if facing(&left) != facing(&right) => Some(Some(EdgeKind::Silhouette)),
                            [(Some(_), Some(left)), (Some(_), Some(right))] if left.angle(&right) > crease.into_inner().get::<radian>() => Some(Some(EdgeKind::Crease)),
                            [(Some(left), _), (Some(right), _)] => (left != right).then_some(None),
                        }?;
                        Some(Feature { ends, kind })
                    })
                })
                .collect()
        })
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
                let corners = node.aabb().vertices().map(|corner| depth(frame, &Point3::from(corner)));
                corners.iter().any(|&corner| corner <= reach) && corners.iter().any(|&corner| corner >= -reach)
            })
            .filter_map(|face| {
                let corners = prepared.mesh.triangle(face).vertices().map(|vertex| {
                    let point = Point3::from(vertex);
                    (point, depth(frame, &point))
                });
                corners
                    .iter()
                    .circular_array_windows()
                    .filter_map(|[&(from, before), &(to, after)]| match (side(before), side(after)) {
                        (Ordering::Equal, _) => Some(from),
                        (Ordering::Less, Ordering::Greater) => Some(from.lerp(&to, before / (before - after))),
                        (Ordering::Greater, Ordering::Less) => Some(to.lerp(&from, after / (after - before))),
                        (Ordering::Less | Ordering::Greater, Ordering::Equal) | (Ordering::Less, Ordering::Less) | (Ordering::Greater, Ordering::Greater) => None,
                    })
                    .collect_array::<2>()
                    .filter(|_| corners.iter().any(|&(_, beyond)| side(beyond) == Ordering::Greater))
                    .map(|ends| Feature { ends, kind: Some(EdgeKind::Cut) })
            })
            .collect()
    };
    let features = scene.bodies.par_iter().flat_map_iter(|prepared| iter::chain(features(prepared), prepared.surface.then(|| cuts(prepared)).into_iter().flatten()));
    visibility::lines(frame, scene, features.collect(), tolerance)
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod edges;
mod faces;
mod sections;
mod shadows;
mod visibility;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use edges::{edges, strokes};
pub use faces::{Face, faces};
pub use sections::sections;
pub use shadows::shadows;
