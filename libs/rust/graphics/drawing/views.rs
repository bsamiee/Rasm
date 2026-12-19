use core::iter;
use std::sync::{Arc, OnceLock};

use itertools::Itertools as _;
use kurbo::{Affine, BezPath, Line, PathSeg, Point, Rect, Shape as _, Triangle};
use linesweeper::{BinaryOp, FillRule};
use manifold_rust::cancel::{self, CancelToken};
use nalgebra::{Isometry3, Matrix3, Matrix4, Orthographic3, Perspective3, Point3, Quaternion, Translation3, UnitQuaternion, Vector2, Vector3, Vector4};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::shape::{SharedShape, TopologyError, TriMesh, TriMeshFlags};
use rasm_mesh::sections::{Trim, trim};
use rasm_mesh::{MeshError, Solid, Source};
use rasm_proximity::{Assembly, ProximityError};
use rayon::iter::{IndexedParallelIterator, IntoParallelIterator, IntoParallelRefIterator as _, ParallelIterator as _};
use spade::InsertionError;
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use self::edges::outline;
use self::faces::visible;
use self::visibility::{Lines, Piece};
use crate::regions::{Region, boolean};
use crate::{Deflection, LineworkError, Path, Visibility, cleanup};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, enum_map::Enum)]
pub enum EdgeKind {
    Crease,
    Boundary,
    Silhouette,
    Cut,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, enum_map::Enum)]
pub struct Class {
    pub kind: EdgeKind,
    pub visibility: Visibility,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Edge {
    pub path: Path,
    pub class: Class,
    pub depth: f64,
}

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
    fn new(eye: Isometry3<f64>, projection: Projection) -> Result<Self, ViewError> {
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
        (ahead && near < far && iter::chain(&clip, &inverse).all(|entry| entry.is_finite()) && picture.inverse().is_finite()).ok_or(ViewError::Volume { near, far })?;
        Ok(Self { clip, inverse, picture, plane: eye.inv_mul(&Isometry3::from_parts(Translation3::new(0.0, 0.0, -near), UnitQuaternion::new_normalize(Quaternion::new(0.0, 1.0, 0.0, 0.0)))) })
    }

    fn clip(&self, point: &Point3<f64>) -> Vector4<f64> { self.clip * point.to_homogeneous() }

    fn picture(&self, clip: Vector4<f64>) -> Option<Point> { (clip.w > 0.0).then(|| clip.xy().unscale(clip.w)).map(|ndc| self.picture * Point::new(ndc.x, ndc.y)).filter(|point| point.is_finite()) }

    fn ray(&self, ndc: Point) -> (Point3<f64>, Vector3<f64>) {
        let [near, far] = [-1.0, 1.0].map(|z| self.inverse.transform_point(&Point3::new(ndc.x, ndc.y, z)));
        (near, far - near)
    }

    fn depth(&self, point: &Point3<f64>) -> f64 { self.plane.inverse_transform_point(point).z }

    fn corners(&self) -> [Point; 4] { [(-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)].map(|(x, y)| self.picture * Point::new(x, y)) }
}

#[derive(Debug, Clone)]
struct Prepared {
    body: usize,
    mesh: Arc<TriMesh>,
    sources: Option<Arc<[Option<Source>]>>,
}

impl Prepared {
    fn solid(body: usize, Trim { solid, cap }: Trim<'_>) -> Result<Self, ViewError> {
        let (mut mesh, sources) = solid.export().map_err(ViewError::mesh(body))?;
        mesh.set_flags(TriMeshFlags::HALF_EDGE_TOPOLOGY).map_err(ViewError::topology(body))?;
        Ok(Self { body, mesh: Arc::new(mesh), sources: Some(sources.into_iter().map(|source| (cap.is_none() || source.original != cap).then_some(source)).collect()) })
    }

    fn source(&self, face: u32) -> Option<Source> { self.sources.as_ref().map_or(Some(Source { original: None, run: 0, face }), |sources| sources[face.strict_cast::<usize>()]) }
}

#[derive(Debug, Clone)]
struct Scene {
    bodies: Vec<Prepared>,
    assembly: Arc<Assembly>,
}

#[derive(Debug, Clone)]
pub struct View {
    frame: Frame,
    scene: Arc<Scene>,
    lines: Arc<Lines>,
    crease: Deflection,
    tolerance: StrictlyPositiveFinite,
}

impl View {
    #[must_use]
    pub fn project(&self, point: &Point3<f64>) -> Option<Point> { self.frame.picture(self.frame.clip(point)) }

    #[must_use]
    pub fn window(&self) -> Rect {
        let [corner, _, opposite, _] = self.frame.corners();
        Rect::from_points(corner, opposite)
    }

    pub fn new(
        eye: Isometry3<f64>,
        projection: Projection,
        inputs: impl IntoParallelIterator<Item = Body, Iter: IndexedParallelIterator>,
        crease: Deflection,
        tolerance: StrictlyPositiveFinite,
        token: Option<&CancelToken>,
    ) -> Result<Self, NEVec<ViewError>> {
        let frame = Frame::new(eye, projection)?;
        let prepare = |index: usize, body: Body| -> Result<Option<Prepared>, ViewError> {
            match body {
                Body::Solid(solid) => trim(&solid, &frame.plane, token).map_err(ViewError::mesh(index))?.map(|trimmed| Prepared::solid(index, trimmed)).transpose(),
                Body::Surface(mut mesh) => {
                    mesh.set_flags(mesh.flags() | TriMeshFlags::HALF_EDGE_TOPOLOGY | TriMeshFlags::MERGE_DUPLICATE_VERTICES).map_err(ViewError::topology(index))?;
                    Ok(Some(Prepared { body: index, mesh: Arc::new(mesh), sources: None }))
                }
            }
        };
        let read = inputs.into_par_iter().enumerate().take_any_while(|_| !cancel::is_cancelled(token)).filter_map(|(index, body)| prepare(index, body).transpose()).collect::<Validated<Vec<_>, _>>();
        (!cancel::is_cancelled(token)).ok_or(ViewError::Cancelled)?;
        let bodies = read.ok()?;
        let renumbered = |error: ProximityError| {
            ViewError::from(match error {
                ProximityError::NonFinite { indices } => ProximityError::NonFinite { indices: indices.into_nonempty_iter().map(|index| bodies[index].body).collect() },
                error @ (ProximityError::Capacity { .. }
                | ProximityError::Pose { .. }
                | ProximityError::Compound { .. }
                | ProximityError::Unsupported { .. }
                | ProximityError::Unfitted { .. }
                | ProximityError::Tree(_)) => error,
            })
        };
        let assembly = Assembly::new(BvhBuildStrategy::Ploc, bodies.iter().map(|prepared| (Isometry3::identity(), SharedShape(prepared.mesh.clone()))))
            .map_err(|errors| errors.into_nonempty_iter().map(renumbered).collect::<NEVec<_>>())?;
        let scene = Scene { bodies, assembly: Arc::new(assembly) };
        let lines = outline(&frame, &scene, crease, tolerance)?;
        (!cancel::is_cancelled(token)).ok_or(ViewError::Cancelled)?;
        Ok(Self { frame, scene: Arc::new(scene), lines: Arc::new(lines), crease, tolerance })
    }

    pub fn edges(&self) -> Result<Vec<Edge>, NEVec<ViewError>> {
        let Lines { vertices, pieces } = self.lines.as_ref();
        pieces
            .iter()
            .filter_map(|&Piece { ends: [start, end], depths: [head, tail], kind, visibility }| {
                Some((Class { kind: kind?, visibility }, (PathSeg::Line(Line::new(vertices[start], vertices[end])), head.min(tail))))
            })
            .into_group_map()
            .into_iter()
            .sorted_unstable_by_key(|&(class, _)| class)
            .collect::<Vec<_>>()
            .into_par_iter()
            .flat_map_iter(|(class, segments)| {
                cleanup::chains(segments, self.tolerance, f64::min)
                    .into_iter()
                    .map(move |(path, depth)| Path::try_new(path).map(|path| Edge { path, class, depth }).map_err(|source| ViewError::Path { class, source }))
            })
            .collect::<Validated<Vec<_>, _>>()
            .ok()
    }

    pub fn faces(&self) -> Result<Vec<Face>, NEVec<ViewError>> { visible(&self.frame, &self.scene, &self.lines, self.tolerance).map(|faces| faces.into_iter().map(|(face, _)| face).collect()) }

    pub fn sections(&self) -> Result<Vec<(usize, Region)>, NEVec<ViewError>> {
        let Self { frame, scene, tolerance, .. } = self;
        let border = OnceLock::new();
        let pictured = |vertex| frame.picture(frame.clip(&Point3::from(vertex))).ok_or(linesweeper::Error::Infinity);
        scene
            .bodies
            .par_iter()
            .filter_map(|prepared| prepared.sources.as_deref().filter(|sources| sources.contains(&None)).map(|sources| (prepared, sources)))
            .filter_map(|(Prepared { body, mesh, .. }, sources)| {
                mesh.triangles()
                    .zip(sources.iter())
                    .filter(|&(_, source)| source.is_none())
                    .map(|(triangle, _)| {
                        let [start, middle, end] = triangle.vertices().map(pictured);
                        Ok::<_, linesweeper::Error>(Triangle::new(start?, middle?, end?).path_elements(tolerance.get()))
                    })
                    .flatten_ok()
                    .collect::<Result<BezPath, _>>()
                    .map_err(LineworkError::from)
                    .and_then(|caps| Region::new(caps, FillRule::NonZero, *tolerance))
                    .and_then(|capped| boolean(&capped, [border.get_or_try_init(|| Region::new(self.window(), FillRule::NonZero, *tolerance))?], BinaryOp::Intersection, *tolerance))
                    .map(|region| (!region.contours.is_empty()).then_some((*body, region)))
                    .map_err(|source| ViewError::Region { body: *body, source })
                    .transpose()
            })
            .collect::<Validated<Vec<_>, _>>()
            .ok()
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum ViewError {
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
    #[error("cannot construct region of body {body}")]
    Region { body: usize, source: LineworkError },
    #[error("cannot clean up strokes")]
    Cleanup(#[source] LineworkError),
    #[error("view cancelled before hidden-line classification")]
    Cancelled,
}

impl ViewError {
    fn mesh(body: usize) -> impl FnOnce(MeshError) -> Self { move |source| Self::Mesh { body, source } }

    fn topology(body: usize) -> impl FnOnce(TopologyError) -> Self { move |source| Self::Topology { body, source } }
}

impl From<ViewError> for NEVec<ViewError> {
    fn from(value: ViewError) -> Self { Self::new(value) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod edges;
mod faces;
mod shadows;
mod visibility;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use edges::strokes;
pub use faces::Face;
pub use shadows::shadows;
