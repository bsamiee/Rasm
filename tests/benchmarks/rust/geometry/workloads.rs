use itertools::Itertools as _;
use nalgebra::Point3;
use parry3d_f64::mass_properties::details::trimesh_signed_volume_and_center_of_mass;
use parry3d_f64::shape::TriMesh;
use rasm_bench::{Case, Refused};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

pub(crate) fn closed_euler(mesh: &TriMesh, pinched: &[[u32; 2]]) -> Result<isize, Refused> {
    let edges = mesh.indices().iter().flat_map(|&[first, second, third]| [(first, second), (second, third), (third, first)]).counts();
    Refused::unless(
        edges.iter().all(|(&(first, second), &count)| {
            first != second && edges.get(&(second, first)) == Some(&count) && (count == 1 || count == 2 && pinched.binary_search(&[first.min(second), first.max(second)]).is_ok())
        }),
        "surface holds an unmatched directed edge, or a repeated one its producer did not report",
    )
    .map(|()| mesh.vertices().len().cast_signed() + mesh.indices().len().cast_signed() - (3 * mesh.indices().len() / 2).cast_signed())
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod form_finding;
mod implicit_modeling;
mod mesh;
mod planar_geometry;
mod proximity;

pub(crate) fn cases() -> impl Iterator<Item = Case> { mesh::cases().chain(proximity::cases()).chain(planar_geometry::cases()).chain(implicit_modeling::cases()).chain(form_finding::cases()) }
