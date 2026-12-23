use core::iter;
use core::ops::ControlFlow;

use fidget::mesh::{Mesh, Octree, Settings};
use nalgebra::{Matrix4, Vector3, Vector4};
use parry3d_f64::bounding_volume::Aabb;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;

use crate::domain::{Classification, subdivide};
use crate::projection::newton_displacement;
use crate::sampling::Sampler;
use crate::{Domain, Evaluation, ImplicitError, Shape};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Boundary {
    Open,
    Capped,
}

#[derive(Debug, Clone)]
pub struct Surface {
    pub mesh: TriMesh,
    pub gradients: Vec<Vector3<f64>>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn mesh(shape: &Shape, evaluation: &Evaluation<'_>, size: f64, boundary: Boundary, domain: Domain) -> Result<Option<Surface>, ImplicitError> {
    let depth = domain.depth(size)?;
    evaluation.poll()?;
    let center = domain.center();
    let half = Vector3::<f64>::from(domain.half()).cast::<f32>();
    let (clip, extent) = match boundary {
        Boundary::Open => (None, half),
        Boundary::Capped => (Some(half), Vector3::repeat(half.max())),
    };

    let parameters = evaluation.variables();
    let (shape, framed) = shape.framed(center, clip, parameters);
    let vars = framed.as_ref().unwrap_or(parameters);
    let mut trace = shape.trace(vars, Vector3::zeros());
    subdivide(evaluation, depth, Aabb::from_half_extents(Vector::ZERO, Vector::from(extent.cast::<f64>())), (), &mut |(), cell, remaining| {
        let enclosure = trace(cell)?;
        match Classification::from(enclosure) {
            Classification::Straddling if !(enclosure.lower().is_finite() && enclosure.upper().is_finite()) =>
                remaining.map_or_else(|| Err(ImplicitError::Singular { cell: domain.world(cell) }), |_| Ok(ControlFlow::Continue(()))),
            Classification::Inside | Classification::Outside | Classification::Straddling => Ok(ControlFlow::Break(())),
        }
    })?;

    let settings = Settings { depth, world_to_model: Matrix4::new_nonuniform_scaling(&extent), threads: evaluation.threads, cancel: evaluation.cancel.clone().unwrap_or_default() };
    let Mesh { triangles, mut vertices } = Octree::build(&shape.jit.bind(vars)?, &settings).ok_or(ImplicitError::Cancelled)?.walk_dual();
    match &triangles {
        [] => Ok(None),
        _ => {
            let mut sampler = Sampler::<(f64, Vector3<f64>)>::new(shape, evaluation, vars);
            settle_edge_vertices(&mut sampler, &triangles, &mut vertices)?;
            let indices = triangles
                .into_iter()
                .map(|triangle| <[usize; 3]>::from(triangle).try_map(u32::try_from))
                .collect::<Result<Vec<_>, _>>()
                .map_err(|source| ImplicitError::Capacity { vertices: vertices.len(), source })?;
            let gradients = sampler.evaluate(&vertices, |&vertex| vertex)?.iter().map(|&(_, gradient)| gradient).collect();
            let mesh = TriMesh::new(vertices.into_iter().map(|vertex| Vector::from((center + vertex.cast::<f64>()).coords)).collect(), indices)?;
            Ok(Some(Surface { mesh, gradients }))
        }
    }
}

fn settle_edge_vertices(sampler: &mut Sampler<'_, '_, (f64, Vector3<f64>)>, triangles: &[Vector3<usize>], vertices: &mut [Vector3<f32>]) -> Result<(), ImplicitError> {
    let mut corners = vec![Vector4::<f64>::zeros(); vertices.len()];
    triangles.iter().for_each(|triangle| corners[triangle.z] += vertices[triangle.x].cast::<f64>().push(1.0));
    let centroids = corners.into_iter().enumerate().filter(|(_, sum)| sum.w > 0.0).map(|(index, sum)| (index, (sum.xyz() / sum.w).cast::<f32>())).collect::<Vec<_>>();
    let differential = sampler.evaluate(&centroids, |&(_, centroid)| centroid)?;
    iter::zip(&centroids, differential).for_each(|(&(index, centroid), &(value, gradient))| {
        newton_displacement(value, gradient).into_iter().for_each(|step| vertices[index] = (centroid.cast::<f64>() - step).cast::<f32>());
    });
    Ok(())
}
