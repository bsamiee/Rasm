use core::fmt::Display;

use itertools::Itertools as _;
use nalgebra::Point3;
use nonempty_collections::NEVec;
use parry3d_f64::mass_properties::details::trimesh_signed_volume_and_center_of_mass;
use parry3d_f64::shape::TriMesh;
use rasm_bench::{Case, Refuse as _, Refused};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn accepted<T, E>(output: &Result<T, NEVec<E>>, fact: &'static str) -> Result<&T, Refused>
where E: Display {
    output.as_ref().map_err(|errors| errors.iter().join("; ")).or_refuse(fact)
}

pub(crate) fn enclosed_volume(mesh: &TriMesh) -> f64 { trimesh_signed_volume_and_center_of_mass(mesh.vertices(), mesh.indices()).0 }

pub(crate) fn surface_area(mesh: &TriMesh) -> f64 {
    mesh.indices()
        .iter()
        .map(|indices| {
            let [first, second, third] = indices.map(|index| Point3::from(mesh.vertices()[index.strict_cast::<usize>()]));
            (second - first).cross(&(third - first)).norm() * 0.5
        })
        .sum()
}

pub(crate) fn closed_euler(mesh: &TriMesh) -> Result<isize, Refused> {
    let edges = mesh.indices().iter().flat_map(|&[first, second, third]| [(first, second), (second, third), (third, first)]).counts();
    Refused::unless(
        edges.iter().all(|(&(first, second), &count)| first != second && count == 1 && edges.get(&(second, first)) == Some(&1)),
        "surface holds an unmatched or repeated directed edge",
    )
    .map(|()| mesh.vertices().len().cast_signed() + mesh.indices().len().cast_signed() - (edges.len() / 2).cast_signed())
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod form_finding;
mod implicit_modeling;
mod mesh;
mod planar_geometry;
mod proximity;

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    mesh::cases().chain(proximity::cases()).chain(planar_geometry::cases()).chain(implicit_modeling::cases()).chain(form_finding::cases())
}
