#![feature(default_field_values, integer_casts)]

use itertools::Itertools as _;
use nalgebra::Vector2;
use parry3d_f64::mass_properties::details::trimesh_signed_volume_and_center_of_mass;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use rasm_bench::{Case, Refused};

// --- [MODULES] -------------------------------------------------------------------------

mod form_finding;
mod implicit_modeling;
mod mesh;
mod planar_geometry;
mod proximity;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn surface_area(mesh: &TriMesh) -> f64 { mesh.triangles().map(|triangle| triangle.area()).sum() }
fn volume_and_centroid(mesh: &TriMesh) -> (f64, Vector) { trimesh_signed_volume_and_center_of_mass(mesh.vertices(), mesh.indices()) }

// --- [FIXTURES] ------------------------------------------------------------------------

fn closed_euler(mesh: &TriMesh, pinched: &[[u32; 2]]) -> Result<isize, Refused> {
    let faces = mesh.indices();
    let edges = faces
        .iter()
        .flat_map(|&[first, second, third]| [(first, second), (second, third), (third, first)])
        .map(|(from, to)| ([from.min(to), from.max(to)], Vector2::new(usize::from(from < to), usize::from(from > to))))
        .into_grouping_map()
        .sum();
    Refused::unless(
        edges.iter().all(|(edge, count)| count.x == count.y && (count.x == 1 || count.x == 2 && pinched.binary_search(edge).is_ok())),
        "surface holds an unmatched directed edge, or a repeated one its producer did not report",
    )
    .map(|()| mesh.vertices().len().cast_signed() + faces.len().cast_signed() - (3 * faces.len() / 2).cast_signed())
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub fn cases() -> impl Iterator<Item = Case> { mesh::cases().chain(proximity::cases()).chain(planar_geometry::cases()).chain(implicit_modeling::cases()).chain(form_finding::cases()) }
