use std::collections::HashSet;
use std::sync::{Arc, OnceLock};

use itertools::Itertools as _;
use kurbo::{BezPath, Line, PathSeg, Point, Rect};
use linesweeper::FillRule;
use manifold_rust::cancel::{self, CancelToken};
use nalgebra::{Isometry3, Point3, Vector3};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use parry3d_f64::math::Vector;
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
use self::projection::{Clip, ClipRings, Frame};
use self::visibility::{Lines, Piece};
use crate::regions::Region;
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

#[derive(Debug, Clone)]
pub enum Body {
    Solid(Solid),
    Surface(TriMesh),
}

#[derive(Debug)]
struct Prepared {
    body: usize,
    mesh: Arc<TriMesh>,
    sources: Option<Vec<Option<Source>>>,
    normals: Vec<Option<Vector3<f64>>>,
}

impl Prepared {
    fn new(body: usize, mesh: TriMesh, sources: Option<Vec<Option<Source>>>) -> Self {
        let noise = f64::EPSILON.sqrt();
        let normals = mesh
            .triangles()
            .map(|triangle| {
                let scaled = triangle.robust_scaled_normal();
                let longest = triangle.edges_scaled_directions().map(Vector::length_squared).into_iter().reduce(f64::max).unwrap_or_default();
                scaled.try_normalize().filter(|_| scaled.length() > noise * longest).map(Vector3::from)
            })
            .collect();
        Self { body, mesh: Arc::new(mesh), sources, normals }
    }

    fn solid(body: usize, Trim { solid, cap }: Trim<'_>) -> Result<Self, ViewError> {
        let (mut mesh, sources) = solid.export().map_err(ViewError::mesh(body))?;
        mesh.set_flags(TriMeshFlags::HALF_EDGE_TOPOLOGY).map_err(ViewError::topology(body))?;
        Ok(Self::new(body, mesh, Some(sources.into_iter().map(|source| (cap.is_none() || source.original != cap).then_some(source)).collect())))
    }

    fn source(&self, face: u32) -> Option<Source> { self.sources.as_ref().map_or(Some(Source { original: None, run: 0, face }), |sources| sources[face.strict_cast::<usize>()]) }
}

#[derive(Debug)]
struct Scene {
    bodies: Vec<Prepared>,
    assembly: Assembly,
    seams: OnceLock<HashSet<(usize, Source)>>,
}

impl Scene {
    fn facet(&self, seams: &HashSet<(usize, Source)>, index: usize, face: u32) -> Option<(Source, Option<u32>)> {
        let prepared = &self.bodies[index];
        let source = prepared.source(face)?;
        Some((source, seams.contains(&(index, source)).then_some(face)))
    }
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
    pub fn project(&self, point: &Point3<f64>) -> Option<Point> { self.frame.project(point) }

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
                    let flags = mesh.flags();
                    (!flags.contains(TriMeshFlags::MERGE_DUPLICATE_VERTICES)).then(|| mesh.set_flags(TriMeshFlags::empty())).transpose().map_err(ViewError::topology(index))?;
                    mesh.set_flags(flags | TriMeshFlags::MERGE_DUPLICATE_VERTICES | TriMeshFlags::HALF_EDGE_TOPOLOGY).map_err(ViewError::topology(index))?;
                    Ok(Some(Prepared::new(index, mesh, None)))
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
        let scene = Scene { bodies, assembly, seams: OnceLock::new() };
        let lines = outline(&frame, &scene, &HashSet::new(), crease, tolerance)?;
        (!cancel::is_cancelled(token)).ok_or(ViewError::Cancelled)?;
        Ok(Self { frame, scene: Arc::new(scene), lines: Arc::new(lines), crease, tolerance })
    }

    pub fn edges(&self) -> Result<Vec<Edge>, NEVec<ViewError>> {
        let Lines { vertices, pieces } = self.lines.as_ref();
        pieces
            .iter()
            .filter_map(|&Piece { ends: [start, end], depth, kind, visibility }| Some((Class { kind: kind?, visibility }, (PathSeg::Line(Line::new(vertices[start], vertices[end])), depth))))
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

    pub fn faces(&self) -> Result<Vec<Face>, NEVec<ViewError>> { visible(&self.frame, &self.scene, &self.lines, &HashSet::new(), self.tolerance, |face, _, _| face) }

    pub fn sections(&self) -> Result<Vec<(usize, Region)>, NEVec<ViewError>> {
        let Self { frame, scene, tolerance, .. } = self;
        let projected = |vertex| frame.clip(&Point3::from(vertex));
        scene
            .bodies
            .par_iter()
            .filter_map(|prepared| prepared.sources.as_deref().filter(|sources| sources.contains(&None)).map(|sources| (prepared, sources)))
            .filter_map(|(Prepared { body, mesh, .. }, sources)| {
                let mut clipped = ClipRings::default();
                let mut caps = BezPath::new();
                mesh.triangles()
                    .zip(sources.iter())
                    .filter(|(_, source)| source.is_none())
                    .try_for_each(|(triangle, _)| clipped.append(frame, Clip::Window, &mut caps, |ring| ring.extend(triangle.vertices().map(projected))))
                    .map_err(LineworkError::from)
                    .and_then(|()| Region::new(caps, FillRule::NonZero, *tolerance))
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
mod projection;
mod shadows;
mod visibility;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use edges::strokes;
pub use faces::Face;
pub use projection::Projection;
pub use shadows::shadows;
