use core::iter;

use parry3d_f64::mass_properties::MassProperties;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::{TriMesh, TriMeshFlags};

use crate::solid::trimesh;
use crate::{MeshError, Operation, Solid};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Measures {
    pub mass_properties: MassProperties,
    pub surface_area: f64,
    pub genus: i32,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Curvature {
    pub gaussian: f64,
    pub mean: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn measure(solid: &Solid) -> Measures {
    let surface = solid.0.as_impl();
    let vertices = surface.vert_pos.iter().map(|&vertex| crate::solid::coordinates(vertex)).collect::<Vec<Vector>>();
    let indices = surface.halfedge.as_chunks::<3>().0.iter().map(|edges| edges.map(|edge| edge.start_vert.cast_unsigned())).collect::<Vec<_>>();
    Measures { mass_properties: MassProperties::from_trimesh(1.0, &vertices, &indices), surface_area: solid.0.surface_area(), genus: solid.0.genus() }
}

pub fn curvature(solid: &Solid) -> Result<(TriMesh, Vec<Curvature>), MeshError> {
    let buffers = solid.0.calculate_curvature(0, 1).get_mesh_glp::<f64, u32>(-1);
    let mut degrees = vec![0_u32; buffers.num_vert()];
    buffers.tri_verts.iter().copied().map(u32::strict_cast::<usize>).for_each(|vertex| degrees[vertex] += 1);
    let seams = iter::zip(buffers.merge_from_vert, buffers.merge_to_vert).map(|(duplicate, canonical)| (duplicate.strict_cast::<usize>(), canonical.strict_cast::<usize>()));
    seams.clone().for_each(|(duplicate, canonical)| degrees[canonical] += degrees[duplicate]);
    seams.for_each(|(duplicate, canonical)| degrees[duplicate] = degrees[canonical]);
    let (vertices, values) = buffers
        .vert_properties
        .chunks_exact(buffers.num_prop.strict_cast::<usize>())
        .zip(degrees)
        .map(|(properties, degree)| {
            let barycentric_scale = 6.0 / f64::from(degree);
            (Vector::new(properties[0], properties[1], properties[2]), Curvature { gaussian: properties[3] * barycentric_scale, mean: properties[4] * barycentric_scale })
        })
        .unzip();
    trimesh(vertices, buffers.tri_verts, TriMeshFlags::empty(), Operation::Export).map(|mesh| (mesh, values))
}
