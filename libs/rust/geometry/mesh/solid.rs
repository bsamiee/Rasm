use core::borrow::Borrow;
use core::cell::LazyCell;
use core::iter;
use core::num::NonZero;
use std::sync::{LazyLock, OnceLock};

use bounded_integer::{BoundedU16, BoundedU32};
use itertools::{Either, Itertools as _};
use manifold_rust::boolean3;
use manifold_rust::cancel::{self, CancelToken};
use manifold_rust::cross_section::CrossSection;
use manifold_rust::linalg::{Mat3x4, Vec3};
use manifold_rust::manifold::Manifold;
use manifold_rust::progress::ProgressReporter;
use manifold_rust::properties::Property;
use manifold_rust::robust::exact::rational::{R3, rat};
use manifold_rust::robust::ray_shoot::{self, WindingIndex};
use manifold_rust::robust::{self, repair, soup};
use manifold_rust::types::{Error, MeshGLP, Polygons, WindingRule};
use nalgebra::{Affine3, Matrix4, Point2, Point3, Scale2};
use parry3d_f64::bounding_volume::Aabb;
use parry3d_f64::math::Vector;
use parry3d_f64::partitioning::{Bvh, BvhBuildStrategy};
use parry3d_f64::shape::{TriMesh, TriMeshBuilderError, TriMeshFlags, Triangle};
use rayon::iter::{IntoParallelIterator as _, IntoParallelRefMutIterator as _, ParallelIterator as _};
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::ConstZero as _;
use uom::si::angle::degree;
use uom::si::f64::Angle;

use crate::{Defect, MeshError, Operation};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Import<'faces> {
    pub tolerance: Option<StrictlyPositiveFinite> = None,
    pub repair: Option<WindingRule> = None,
    pub face_id: Option<&'faces [BoundedU32<0, { i32::MAX.cast_unsigned() }>]> = None,
}

#[nutype::nutype(validate(predicate = |scale| scale.vector.iter().all(|&factor| factor >= 0.0)), derive(Debug, Clone, Copy, PartialEq))]
pub struct Taper(Scale2<f64>);

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Extrusion {
    pub n_divisions: u16 = 0,
    pub twist: Angle = Angle::ZERO,
    pub scale_top: Option<Taper> = None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Source {
    pub original: Option<NonZero<u32>>,
    pub run: u32,
    pub face: u32,
}

#[derive(Clone, derive_more::Debug)]
pub struct Solid(#[debug(skip)] pub(crate) Manifold);

impl Solid {
    pub fn new(mesh: &TriMesh, import: Import<'_>, token: Option<&CancelToken>, progress: Option<&ProgressReporter>) -> Result<Option<Self>, MeshError> {
        let Import { tolerance, repair, face_id } = import;
        face_id.is_none_or(|ids| ids.len() == mesh.indices().len()).ok_or(MeshError::Kernel { operation: Operation::Import, status: Error::FaceIdWrongLength })?;
        let mut buffers = MeshGLP::<f64, u32> {
            num_prop: 3,
            vert_properties: mesh.vertices().iter().flat_map(Vector::to_array).collect(),
            tri_verts: mesh.flat_indices().to_vec(),
            face_id: face_id.unwrap_or_default().iter().map(|face| face.get()).collect(),
            tolerance: tolerance.map_or_default(f64::from),
            ..MeshGLP::default()
        };
        buffers.merge();
        Self::from_mesh_gl(&buffers, repair, token, progress)
    }

    pub fn from_mesh_gl(buffers: &MeshGLP<f64, u32>, repair: Option<WindingRule>, token: Option<&CancelToken>, progress: Option<&ProgressReporter>) -> Result<Option<Self>, MeshError> {
        match repair {
            None => Self::checked(Operation::Import, Manifold::from_mesh_glp(buffers), token),
            Some(rule) => Self::repairing(Operation::Import, Manifold::from_mesh_glp_robust(buffers), rule, token, progress),
        }
    }

    pub fn extrude(profile: impl IntoIterator<Item: IntoIterator<Item: Borrow<Point2<f64>>>>, height: f64, extrusion: Extrusion, token: Option<&CancelToken>) -> Result<Option<Self>, MeshError> {
        let Extrusion { n_divisions, twist, scale_top } = extrusion;
        let top = scale_top.map_or_else(Scale2::identity, Taper::into_inner);
        Self::checked(
            Operation::Extrude,
            mirrored(Manifold::extrude(&polygons(profile), height.abs(), i32::from(n_divisions), twist.get::<degree>(), coordinates(top.vector)), height, Vec3::new(0.0, 0.0, 1.0)),
            token,
        )
    }

    pub fn revolve(
        profile: impl IntoIterator<Item: IntoIterator<Item: Borrow<Point2<f64>>>>,
        circular_segments: BoundedU16<3, { u16::MAX }>,
        angle: Angle,
        token: Option<&CancelToken>,
    ) -> Result<Option<Self>, MeshError> {
        let degrees = angle.get::<degree>();
        Self::checked(Operation::Revolve, mirrored(Manifold::revolve(&polygons(profile), i32::from(circular_segments.get()), degrees.abs()), degrees, Vec3::new(0.0, 1.0, 0.0)), token)
    }

    pub fn hull(points: impl IntoIterator<Item: Borrow<Point3<f64>>>) -> Result<Option<Self>, MeshError> {
        Self::checked(Operation::Hull, Manifold::hull(&points.into_iter().map(|point| coordinates(*point.borrow())).collect::<Vec<Vec3>>()), None)
    }

    pub fn hull_solids<'solids>(solids: impl IntoIterator<Item = &'solids Self>) -> Result<Option<Self>, MeshError> {
        let mut solids = solids.into_iter().fuse().peekable();
        let hull = match (solids.next(), solids.peek()) {
            (Some(solid), None) => solid.0.convex_hull(),
            (first, _) => Manifold::hull(&iter::chain(first, solids).flat_map(|solid| solid.0.as_impl().vert_pos.iter().copied()).collect::<Vec<_>>()),
        };
        Self::checked(Operation::Hull, hull, None)
    }

    // --- [GEOMETRY]

    pub fn transform(&self, placement: &Affine3<f64>, token: Option<&CancelToken>) -> Result<Option<Self>, MeshError> {
        Self::checked(Operation::Transform, self.0.transform(&columns(placement.matrix())), token)
    }

    pub fn warp<F>(&self, warp: F, token: Option<&CancelToken>) -> Result<Option<Self>, MeshError>
    where F: Fn(Point3<f64>) -> Point3<f64> + Sync {
        Self::checked(Operation::Warp, self.0.warp_batch(|vertices| vertices.par_iter_mut().for_each(|vertex| *vertex = coordinates(warp(coordinates(*vertex))))), token)
    }

    #[must_use]
    pub fn decompose(&self) -> Vec<Self> {
        let bounds = |shell: &Manifold| {
            let bounds = shell.bounding_box();
            Aabb::new(coordinates(bounds.min), coordinates(bounds.max))
        };
        let (mut bodies, cavities): (Vec<_>, Vec<_>) =
            self.0.decompose().into_iter().map(|shell| (shell.as_impl().get_property(Property::Volume), shell)).sorted_by(|(left, _), (right, _)| left.total_cmp(right)).partition_map(
                |part| match part {
                    (volume, shell) if volume > 0.0 => Either::Left((shell, OnceLock::new(), Vec::new())),
                    (_, shell) => Either::Right(shell),
                },
            );

        let enclosed = {
            let hierarchy = LazyLock::new(|| Bvh::from_iter(BvhBuildStrategy::default(), bodies.iter().map(|(shell, ..)| bounds(shell)).enumerate()));
            cavities
                .into_par_iter()
                .filter_map(|cavity| {
                    let bounds = bounds(&cavity);
                    let probe = LazyCell::new(|| {
                        let surface = cavity.as_impl();
                        let [first, second, third] = surface.halfedge.as_chunks::<3>().0[0].map(|edge| R3::from_vec3(surface.vert_pos[edge.start_vert.strict_cast::<usize>()]));
                        first.add(&second).add(&third).scale(&(rat(1.0) / rat(3.0)))
                    });
                    hierarchy
                        .find_best(
                            f64::INFINITY,
                            |node, _| match node {
                                node if node.contains_aabb(&bounds) => 0.0,
                                _ => f64::INFINITY,
                            },
                            |candidate, best| {
                                let rank = f64::from(candidate);
                                let (body, surface, _) = &bodies[candidate.strict_cast::<usize>()];
                                (rank < best).then_some(())?;
                                let (index, triangles) = surface.get_or_init(|| {
                                    let triangles = soup::impl_to_tris(body.as_impl());
                                    (WindingIndex::new(&triangles), triangles)
                                });
                                (ray_shoot::winding_number_indexed(&probe, triangles, index) != 0).then_some(rank)
                            },
                        )
                        .map(|(owner, _)| (owner.strict_cast::<usize>(), cavity.into_impl()))
                })
                .collect::<Vec<_>>()
        };

        enclosed.into_iter().for_each(|(owner, cavity)| bodies[owner].2.push(cavity));
        bodies
            .into_par_iter()
            .map(|(shell, _, voids)| match voids {
                voids if voids.is_empty() => Self(shell),
                mut voids => {
                    voids.insert(0, shell.into_impl());
                    Self(Manifold::from_impl(boolean3::compose_meshes(&voids)))
                }
            })
            .collect()
    }

    // --- [MESH_ACCESS]

    pub fn triangles(&self) -> impl ExactSizeIterator<Item = Triangle> {
        let surface = self.0.as_impl();
        surface.halfedge.as_chunks::<3>().0.iter().map(|edges| {
            let [first, second, third] = edges.map(|edge| coordinates(surface.vert_pos[edge.start_vert.strict_cast::<usize>()]));
            Triangle::new(first, second, third)
        })
    }

    #[must_use]
    pub fn original(&self) -> Option<NonZero<u32>> { original_id(self.0.original_id()) }

    #[must_use]
    pub fn as_original(&self) -> Self { Self(self.0.as_original()) }

    pub fn export(&self) -> Result<(TriMesh, Vec<Source>), MeshError> {
        let buffers = self.mesh_gl();
        let sources = iter::zip(0_u32.., buffers.run_index.array_windows::<2>().zip(&buffers.run_original_id))
            .flat_map(|(run, (&[start, end], &original))| iter::repeat_n((NonZero::new(original), run), ((end - start) / 3).strict_cast::<usize>()))
            .zip(&buffers.face_id)
            .map(|((original, run), &face)| Source { original, run, face })
            .collect();
        let vertices = Vec::from_fn(buffers.num_vert(), |vertex| Vector::from_array(buffers.get_vert_pos(vertex)));
        trimesh(vertices, buffers.tri_verts, TriMeshFlags::empty(), Operation::Export).map(|mesh| (mesh, sources))
    }

    #[must_use]
    pub fn mesh_gl(&self) -> MeshGLP<f64, u32> { self.0.get_mesh_glp(-1) }

    // --- [VALIDITY]

    pub(crate) fn checked(operation: Operation, manifold: Manifold, token: Option<&CancelToken>) -> Result<Option<Self>, MeshError> {
        Self::classify(operation, &manifold, token).map(|accepted| accepted.then_some(Self(manifold)))
    }

    pub(crate) fn repairing(operation: Operation, manifold: Manifold, rule: WindingRule, token: Option<&CancelToken>, progress: Option<&ProgressReporter>) -> Result<Option<Self>, MeshError> {
        match Self::classify(operation, &manifold, token) {
            Err(MeshError::Invalid { .. } | MeshError::Kernel { status: Error::NotManifold, .. }) if manifold.status() == Error::NoError =>
                Self::checked(operation, Manifold::from_impl(robust::rebuild_with_rule(manifold.as_impl(), rule, token, progress)), token),
            Err(error @ (MeshError::Invalid { .. } | MeshError::Kernel { .. } | MeshError::Mesh { .. })) => Err(error),
            Ok(accepted) => Ok(accepted.then_some(Self(manifold))),
        }
    }

    fn classify(operation: Operation, manifold: &Manifold, token: Option<&CancelToken>) -> Result<bool, MeshError> {
        let surface = manifold.as_impl();
        let negligible = LazyCell::new(|| manifold.volume() <= manifold.get_epsilon() * manifold.surface_area());
        let kernel = |status| Err(MeshError::Kernel { operation, status });
        let intersections = || soup::has_self_intersections_with_token(surface, token).then_some(Defect::SelfIntersecting);
        match manifold.status() {
            Error::NoError if cancel::is_cancelled(token) => kernel(Error::Cancelled),
            Error::NoError if surface.is_soup => kernel(Error::NotManifold),
            Error::NoError if !surface.is_finite() => kernel(Error::NonFiniteVertex),
            Error::NoError if manifold.is_empty() => Ok(false),
            Error::NoError => {
                let defect = match operation {
                    Operation::Import | Operation::Warp => intersections().or_else(|| (!repair::shells_well_nested(&soup::impl_to_tris(surface))).then_some(Defect::Inverted)),
                    Operation::Minkowski => intersections(),
                    Operation::Hull | Operation::Export | Operation::Reduce => None,
                    _ if *negligible => None,
                    Operation::Extrude | Operation::Revolve | Operation::Transform | Operation::Boolean | Operation::Trim | Operation::Refine | Operation::Simplify => intersections(),
                };
                match defect {
                    _ if cancel::is_cancelled(token) => kernel(Error::Cancelled),
                    Some(defect) => Err(MeshError::Invalid { operation, defect }),
                    None => Ok(!*negligible),
                }
            }
            status => kernel(status),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn polygons(profile: impl IntoIterator<Item: IntoIterator<Item: Borrow<Point2<f64>>>>) -> Polygons {
    CrossSection::new(profile.into_iter().map(|ring| ring.into_iter().map(|vertex| coordinates(*vertex.borrow())).collect()).collect()).to_polygons()
}

fn mirrored(manifold: Manifold, signed: f64, normal: Vec3) -> Manifold {
    match manifold {
        reflected if signed.is_sign_negative() => reflected.mirror(normal).as_original(),
        kept => kept,
    }
}

pub(crate) fn columns(placement: &Matrix4<f64>) -> Mat3x4 {
    let [x, y, z, w] = <[[f64; 3]; 4]>::from(placement.fixed_view::<3, 4>(0, 0)).map(Vec3::from);
    Mat3x4::from_cols(x, y, z, w)
}

pub(crate) fn coordinates<const N: usize, B>(value: impl Into<[f64; N]>) -> B
where B: From<[f64; N]> {
    B::from(value.into())
}

pub(crate) fn original_id(original_id: i32) -> Option<NonZero<u32>> { NonZero::new(original_id).filter(|id| id.is_positive()).map(NonZero::<i32>::cast_unsigned) }

pub(crate) fn trimesh(vertices: Vec<Vector>, indices: Vec<u32>, flags: TriMeshFlags, operation: Operation) -> Result<TriMesh, MeshError> {
    TriMesh::new(vertices, indices.into_chunks::<3>())
        .and_then(|mut mesh| mesh.set_flags(flags).map_err(TriMeshBuilderError::TopologyError).map(|()| mesh))
        .map_err(|source| MeshError::Mesh { operation, source })
}
