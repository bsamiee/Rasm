use std::sync::OnceLock;

use itertools::Itertools as _;
use manifold_rust::impl_mesh::ManifoldImpl;
use manifold_rust::linalg::Vec3;
use manifold_rust::manifold::Manifold;
use manifold_rust::properties::Property;
use manifold_rust::robust::exact::rational::R3;
use manifold_rust::robust::ray_shoot::{self, WindingIndex};
use manifold_rust::robust::soup;
use rayon::iter::{IntoParallelIterator as _, ParallelIterator as _};

use crate::Solid;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn decompose(solid: &Solid) -> Vec<Solid> {
    let winding = |body: &ManifoldImpl, surface: &OnceLock<(WindingIndex, Vec<[Vec3; 3]>)>, probe: &R3| {
        let (index, triangles) = surface.get_or_init(|| {
            let triangles = soup::impl_to_tris(body);
            (WindingIndex::new(&triangles), triangles)
        });
        ray_shoot::winding_number_indexed(probe, triangles, index)
    };
    let (bodies, voids): (Vec<_>, Vec<_>) = solid
        .0
        .decompose()
        .into_iter()
        .map(|shell| (shell.as_impl().get_property(Property::Volume), shell, OnceLock::new()))
        .sorted_by(|(left, _, _), (right, _, _)| left.total_cmp(right))
        .partition(|&(volume, _, _)| volume > 0.0_f64);
    let enclosed = voids
        .into_par_iter()
        .filter_map(|(_, void, _)| {
            let probe = R3::from_vec3(void.as_impl().vert_pos[0]);
            bodies.iter().position(|(_, body, surface)| body.as_impl().bbox.contains_box(&void.as_impl().bbox) && winding(body.as_impl(), surface, &probe) != 0_i32).map(|owner| (owner, void))
        })
        .collect::<Vec<_>>();
    bodies
        .into_iter()
        .map(|(_, shell, _)| shell)
        .enumerate()
        .chain(enclosed)
        .into_group_map()
        .into_iter()
        .sorted_unstable_by_key(|&(body, _)| body)
        .collect::<Vec<_>>()
        .into_par_iter()
        .map(|(_, parts)| match <[Manifold; 1]>::try_from(parts) {
            Ok([shell]) => shell,
            Err(parts) => Manifold::compose(&parts),
        })
        .map(Solid)
        .collect()
}
