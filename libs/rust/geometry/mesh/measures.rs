use core::iter;

use parry3d_f64::mass_properties::MassProperties;
use parry3d_f64::mass_properties::details::tetrahedron_unit_inertia_tensor_wrt_point;
use parry3d_f64::math::{Matrix, Vector};
use parry3d_f64::shape::{Tetrahedron, TriMesh, TriMeshFlags};
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::solid::trimesh;
use crate::{MeshError, Operation, Solid};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Curvature {
    pub gaussian: f64,
    pub mean: f64,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Measures {
    pub mass_properties: MassProperties,
    pub surface_area: f64,
    pub genus: i32,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn curvature(solid: &Solid) -> Result<(TriMesh, Vec<Curvature>), MeshError> {
    let gaussian_channel = solid.0.num_prop().strict_cast::<i32>();
    let buffers = solid.0.calculate_curvature(gaussian_channel, gaussian_channel + 1).get_mesh_glp::<f64, u32>(-1);

    let mut degrees = vec![0_u32; buffers.num_vert()];
    buffers.tri_verts.iter().copied().map(u32::strict_cast::<usize>).for_each(|vertex| degrees[vertex] += 1);
    let seams = iter::zip(&buffers.merge_from_vert, &buffers.merge_to_vert).map(|(&duplicate, &canonical)| (duplicate.strict_cast::<usize>(), canonical.strict_cast::<usize>()));
    seams.clone().for_each(|(duplicate, canonical)| degrees[canonical] += degrees[duplicate]);
    seams.for_each(|(duplicate, canonical)| degrees[duplicate] = degrees[canonical]);

    let (vertices, values) = buffers
        .vert_properties
        .chunks_exact(buffers.num_prop.strict_cast::<usize>())
        .zip(degrees)
        .map(|(properties, degree)| {
            let barycentric_scale = 6.0 / f64::from(degree);
            let mean = properties.len() - 1;
            (Vector::new(properties[0], properties[1], properties[2]), Curvature { gaussian: properties[mean - 1] * barycentric_scale, mean: properties[mean] * barycentric_scale })
        })
        .unzip();
    trimesh(vertices, buffers.tri_verts, TriMeshFlags::empty(), Operation::Export).map(|mesh| (mesh, values))
}

#[must_use]
pub fn measure(solid: &Solid, density: StrictlyPositiveFinite) -> Measures {
    let surface = solid.0.as_impl();
    let weight = 1.0 / f64::from(surface.num_vert().strict_cast::<u32>());
    let reference = surface.vert_pos.iter().map(|&vertex| crate::solid::coordinates::<3, Vector>(vertex) * weight).sum();
    let tetrahedra = |origin| solid.triangles().map(move |triangle| Tetrahedron::new(origin, triangle.a, triangle.b, triangle.c));

    let (volume, moment) = tetrahedra(reference).fold((0.0, Vector::ZERO), |(volume, moment), tetrahedron| {
        let signed = tetrahedron.signed_volume();
        (volume + signed, moment + tetrahedron.center() * signed)
    });

    let mass_properties = match volume {
        0.0 => MassProperties::new(Vector::ZERO, 0.0, Vector::ZERO),
        volume => {
            let center = moment / volume;
            let inertia = tetrahedra(center)
                .map(|tetrahedron| tetrahedron_unit_inertia_tensor_wrt_point(center, center, tetrahedron.b, tetrahedron.c, tetrahedron.d) * tetrahedron.signed_volume())
                .sum::<Matrix>();
            MassProperties::with_inertia_matrix(center, volume.abs() * density.get(), inertia * density.get().copysign(volume))
        }
    };
    Measures { mass_properties, surface_area: solid.0.surface_area(), genus: solid.0.genus() }
}
