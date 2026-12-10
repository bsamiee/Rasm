use core::f64::consts::{PI, TAU};
use core::hint::black_box;
use core::iter;

use bounded_integer::BoundedU16;
use itertools::Itertools as _;
use manifold_rust::types::OpType;
use meshopt::SimplifyVertex;
use nalgebra::{Affine3, Isometry3, Point2, Translation3};
use parry3d_f64::mass_properties::details::trimesh_signed_volume_and_center_of_mass;
use parry3d_f64::math::Vector;
use parry3d_f64::shape::TriMesh;
use rasm_bench::{digest_chunks, must};
use rasm_mesh::{Csg, Extrusion, Reduction, Refinement, Solid, boolean, export, reduce, refine, segments, transform};
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::tf64::StrictlyPositiveFinite;

use super::{AllocationGate, Runner, close, closed_euler, surface_area};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn refined_box(divisions: u16) -> Solid {
    let profile = [Point2::new(0.0, 0.0), Point2::new(2.0, 0.0), Point2::new(2.0, 2.0), Point2::new(0.0, 2.0)];
    let solid = must(must(Solid::extrude([profile], 2.0, Extrusion { .. }, None)).ok_or("box extrusion collapsed"));
    let count = must(BoundedU16::new(divisions).ok_or("invalid box subdivisions"));
    let refined = must(must(refine(&solid, Refinement::Divisions(count, None), None)).ok_or("box refinement collapsed"));
    assert_eq!(must(export(&refined)).0.indices().len(), 12 * usize::from(divisions).pow(2), "refined input triangle count");
    refined
}

fn sphere(rings: u32, longitude: u32) -> TriMesh {
    let pole = |height| Vector::new(0.0, 0.0, height);
    let vertices = iter::once(pole(1.0))
        .chain((1..=rings).flat_map(|ring| {
            let polar = PI * f64::from(ring) / f64::from(rings + 1);
            let (sin_polar, cos_polar) = polar.sin_cos();
            (0..longitude).map(move |column| {
                let (sin_azimuth, cos_azimuth) = (TAU * f64::from(column) / f64::from(longitude)).sin_cos();
                Vector::new(sin_polar * cos_azimuth, sin_polar * sin_azimuth, cos_polar)
            })
        }))
        .chain(iter::once(pole(-1.0)))
        .collect();
    let index = |ring, column| 1 + ring * longitude + column % longitude;
    let top = (0..longitude).map(|column| [0, index(0, column), index(0, column + 1)]);
    let sides = (0..rings - 1).flat_map(|ring| {
        (0..longitude).flat_map(move |column| {
            let [upper, next_upper, lower, next_lower] = [index(ring, column), index(ring, column + 1), index(ring + 1, column), index(ring + 1, column + 1)];
            [[upper, lower, next_upper], [next_upper, lower, next_lower]]
        })
    });
    let bottom = (0..longitude).map(|column| [1 + rings * longitude, index(rings - 1, column + 1), index(rings - 1, column)]);
    must(TriMesh::new(vertices, top.chain(sides).chain(bottom).collect()))
}

fn csg_case(runner: &mut impl Runner, divisions: u16, regime: &str, translation: [f64; 3], operation: OpType, volume: f64, area: f64) {
    runner.case(format!("mesh/csg/{regime}/{}-triangles", 12 * u32::from(divisions).pow(2)), AllocationGate::Balanced, move || {
        let base = refined_box(divisions);
        let [x, y, z] = translation;
        let placement = Affine3::from_matrix_unchecked(Translation3::new(x, y, z).to_homogeneous());
        let shifted = must(must(transform(&base, &placement, None)).ok_or("translated solid collapsed"));
        let csg = Csg::op(operation, [Csg::leaf(base), Csg::leaf(shifted)]);
        (
            move || must(must(boolean(black_box(&csg), None, None)).ok_or("CSG result collapsed")),
            move |result: &Solid| {
                let (mesh, _) = must(export(result));
                let (actual_volume, _) = trimesh_signed_volume_and_center_of_mass(mesh.vertices(), mesh.indices());
                let actual_area = surface_area(&mesh);
                let euler = closed_euler(&mesh);
                close(actual_volume, volume, 1.0e-7);
                close(actual_area, area, 1.0e-7);
                assert_eq!(euler, 2, "CSG result is not a watertight genus-zero solid");
                let checksum = |characteristic, size: f64, surface: f64| digest_chunks([characteristic, (size * 1.0e6).round().to_bits(), (surface * 1.0e6).round().to_bits()].map(u64::to_le_bytes));
                let actual = checksum(euler as u64, actual_volume, actual_area);
                must(rasm_bench::assert_digest(checksum(2, volume, area), actual));
                actual
            },
        )
    });
}

fn qem_case(runner: &mut impl Runner) {
    runner.case("mesh/qem/50000-to-5000-triangles".to_owned(), AllocationGate::Balanced, || {
        let mesh = sphere(125, 200);
        assert_eq!(mesh.indices().len(), 50_000, "QEM fixture size");
        (
            move || must(must(reduce(Reduction { triangles: 5_000, .. }, |_| SimplifyVertex::None, black_box(&mesh))).ok_or("QEM reduction collapsed")),
            |(reduced, error): &(TriMesh, f64)| {
                assert!((4_990..=5_000).contains(&reduced.indices().len()), "QEM target was not reached");
                assert!((0.0..0.02).contains(error), "QEM error {error} exceeds sphere tolerance");
                close(surface_area(reduced), 4.0 * PI, 0.1);
                let euler = closed_euler(reduced);
                assert_eq!(euler, 2, "decimated sphere must retain watertight topology");
                digest_chunks([euler as u64, reduced.indices().len() as u64].map(u64::to_le_bytes))
            },
        )
    });
}

fn section_case(runner: &mut impl Runner, count: u32) {
    runner.case(format!("mesh/sections/{count}-planes"), AllocationGate::Balanced, move || {
        let mesh = sphere(125, 200);
        let offset = move |index| (f64::from(index) + 0.387).mul_add(1.6 / f64::from(count), -0.8);
        let planes = (0..count).map(|index| Isometry3::translation(0.0, 0.0, offset(index))).collect::<Vec<_>>();
        let tolerance = Some(must(StrictlyPositiveFinite::new(1.0e-9)));
        (
            move || planes.par_iter().map(|plane| segments(black_box(&mesh), black_box(plane), tolerance)).collect::<Vec<_>>(),
            move |sections: &Vec<Vec<[Point2<f64>; 2]>>| {
                assert_eq!(sections.len(), count as usize, "every requested plane must produce a section");
                for (index, section) in (0..count).zip(sections) {
                    let radius = offset(index).mul_add(-offset(index), 1.0).sqrt();
                    let perimeter = section.iter().map(|[start, end]| (end - start).norm()).sum::<f64>();
                    close(perimeter, TAU * radius, 0.005);
                    assert!(section.iter().all(|[start, end]| (end - start).norm() > 0.0), "section has collapsed segments");
                    assert!(section.iter().flatten().all(|endpoint| (endpoint.coords.norm() - radius).abs() <= 0.0005), "section endpoints must lie on the analytic circle");
                    let degrees = section.iter().flatten().map(|point| [point.x, point.y].map(|value| ((value * 1.0e7).round() + 0.0).to_bits())).counts();
                    assert!(degrees.values().all(|&degree| degree == 2), "sphere section should join into a closed loop");
                }
                digest_chunks(sections.iter().map(|section| section.len() as u64).map(u64::to_le_bytes))
            },
        )
    });
}

pub(super) fn register(runner: &mut impl Runner) {
    for divisions in [9_u16, 64] {
        for (regime, translation, operation, volume, area) in
            [("overlap", [1.0, 1.0, 1.0], OpType::Add, 15.0, 42.0), ("coplanar", [1.0, 0.0, 0.0], OpType::Add, 12.0, 32.0), ("sliver", [1.9999, 0.0, 0.0], OpType::Intersect, 0.0004, 8.0008)]
        {
            csg_case(runner, divisions, regime, translation, operation, volume, area);
        }
    }
    qem_case(runner);
    for count in [10_u32, 200] {
        section_case(runner, count);
    }
}
