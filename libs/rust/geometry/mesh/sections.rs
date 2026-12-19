use core::cell::LazyCell;
use core::num::NonZero;
use std::borrow::Cow;
use std::collections::HashSet;

use itertools::Itertools as _;
use manifold_rust::cancel::CancelToken;
use manifold_rust::cross_section::CrossSection;
use manifold_rust::linalg;
use nalgebra::{Isometry3, Point2, Point3, Vector3};
use parry3d_f64::query::{IntersectResult, SplitResult};
use parry3d_f64::shape::TriMesh;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::{MeshError, Operation, Solid};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Contour {
    Section { height: f64 },
    Silhouette,
}

#[derive(Debug, Clone)]
pub struct Trim<'solid> {
    pub solid: Cow<'solid, Solid>,
    pub cap: Option<NonZero<u32>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn trim<'solid>(solid: &'solid Solid, plane: &Isometry3<f64>, token: Option<&CancelToken>) -> Result<Option<Trim<'solid>>, MeshError> {
    fn originals(solid: &Solid) -> impl Iterator<Item = i32> { solid.0.as_impl().mesh_relation.mesh_id_transform.values().map(|relation| relation.original_id) }
    let (normal, bias) = halfspace(plane);
    let epsilon = solid.0.get_epsilon();
    match solid.0.as_impl().vert_pos.iter().map(|&vertex| linalg::dot(normal, vertex) - bias).minmax_by(f64::total_cmp).into_option() {
        Some((nearest, _)) if nearest >= -epsilon => Ok(Some(Trim { solid: Cow::Borrowed(solid), cap: None })),
        Some((_, farthest)) if farthest > epsilon => Ok(Solid::checked(Operation::Trim, solid.0.trim_by_plane(normal, bias), token)?.map(|trimmed| {
            let retained = originals(solid).collect::<HashSet<_>>();
            let cap = originals(&trimmed).find(|cap| !retained.contains(cap)).and_then(crate::solid::original_id);
            Trim { solid: Cow::Owned(trimmed), cap }
        })),
        Some(_) | None => Ok(None),
    }
}

#[must_use]
pub fn contours(solid: &Solid, plane: &Isometry3<f64>, contours: impl IntoIterator<Item = Contour>) -> Vec<Vec<Vec<Vec<Point2<f64>>>>> {
    let local = LazyCell::new(|| solid.0.transform(&crate::solid::columns(&plane.inverse().to_homogeneous())));
    let components = |section: CrossSection| {
        section
            .decompose()
            .into_iter()
            .filter(|polygon| !polygon.is_empty())
            .map(|polygon| polygon.to_polygons().into_iter().map(|ring| ring.into_iter().map(crate::solid::coordinates).collect()).collect())
            .collect::<Vec<_>>()
    };
    let silhouette = LazyCell::new(|| components(local.project()));
    contours
        .into_iter()
        .map(|contour| match contour {
            Contour::Section { height } => components(local.slice(height)),
            Contour::Silhouette => (*silhouette).clone(),
        })
        .collect()
}

#[must_use]
pub fn split(mesh: &TriMesh, plane: &Isometry3<f64>, epsilon: Option<StrictlyPositiveFinite>) -> SplitResult<TriMesh> {
    let (normal, bias) = halfspace(plane);
    mesh.local_split(normal, bias, epsilon.map_or_default(f64::from))
}

#[must_use]
pub fn segments(mesh: &TriMesh, plane: &Isometry3<f64>, epsilon: Option<StrictlyPositiveFinite>) -> Vec<[Point2<f64>; 2]> {
    let (normal, bias) = halfspace(plane);
    match mesh.intersection_with_local_plane(normal, bias, epsilon.map_or_default(f64::from)) {
        IntersectResult::Intersect(polyline) => polyline.segments().map(|segment| [segment.a, segment.b].map(|vertex| plane.inverse_transform_point(&Point3::from(vertex)).xy())).collect(),
        IntersectResult::Negative | IntersectResult::Positive => Vec::new(),
    }
}

fn halfspace<V>(plane: &Isometry3<f64>) -> (V, f64)
where V: From<[f64; 3]> {
    let normal = plane.rotation * Vector3::z();
    (crate::solid::coordinates(normal), normal.dot(&plane.translation.vector))
}
