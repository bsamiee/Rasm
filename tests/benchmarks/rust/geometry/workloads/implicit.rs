use core::f64::consts::PI;
use core::hint::black_box;
use core::iter;
use core::num::NonZero;
use core::range::RangeInclusive;

use fidget::context::Tree;
use itertools::iproduct;
use nalgebra::{Point3, Vector3};
use parry3d_f64::mass_properties::details::trimesh_signed_volume_and_center_of_mass;
use rasm_bench::{digest_chunks, must};
use rasm_implicit_modeling::{Boundary, Domain, Evaluation, Field, Shape, Surface, mesh, sample};

use super::{AllocationGate, close, closed_euler, surface_area};
use crate::Runner;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn shape() -> Shape {
    let (x, y, z) = Tree::axes();
    Shape::from(Field { origin: Point3::origin(), tree: (x.square() + y.square() + z.square()).sqrt() - 1.0_f32 })
}

fn evaluation() -> Evaluation<'static> { Evaluation { batch: must(NonZero::new(4096).ok_or("zero evaluator batch")), .. } }

fn sample_case(runner: &mut Runner, resolution: u32) {
    runner.case(&format!("implicit/sample/{resolution}-cubed"), AllocationGate::Balanced, move || {
        let field = shape();
        let options = evaluation();
        let spacing = 3.0 / f64::from(resolution);
        let points = iproduct!(0..resolution, 0..resolution, 0..resolution).map(|(x, y, z)| Point3::new(x, y, z).map(|index| (f64::from(index) + 0.5).mul_add(spacing, -1.5))).collect::<Vec<_>>();
        let independent = points.iter().map(|point| point.coords.norm() - 1.0).collect::<Vec<_>>();
        (
            move || must(sample::<f64>(black_box(&field), &options, black_box(&points))),
            move |values: &Vec<f64>| {
                assert_eq!(values.len(), independent.len(), "sample grid cardinality");
                for (&value, &expected) in iter::zip(values, &independent) {
                    close(value, expected, 1.0e-6);
                }
                let classifications = |samples: &[f64]| digest_chunks(samples.iter().map(|value| u64::from(*value < 0.0)).map(u64::to_le_bytes));
                let actual = classifications(values);
                must(rasm_bench::assert_digest(classifications(&independent), actual));
                actual
            },
        )
    });
}

fn contour_case(runner: &mut Runner, resolution: u32) {
    runner.case(&format!("implicit/dual-contouring/{resolution}-cubed"), AllocationGate::Balanced, move || {
        let field = shape();
        let options = evaluation();
        let domain = must(Domain::new(RangeInclusive { start: Point3::new(-1.5, -1.5, -1.5), last: Point3::new(1.5, 1.5, 1.5) }).ok_or("invalid octree domain"));
        let spacing = 3.0 / f64::from(resolution);
        (
            move || must(must(mesh(black_box(&field), &options, spacing, Boundary::Open, domain)).ok_or("sphere has no surface")),
            move |surface: &Surface| {
                let euler = closed_euler(&surface.mesh);
                assert_eq!(euler, 2, "sphere must remain watertight and genus zero");
                assert_eq!(surface.gradients.len(), surface.mesh.vertices().len(), "every vertex has a gradient");
                let (volume, centroid) = trimesh_signed_volume_and_center_of_mass(surface.mesh.vertices(), surface.mesh.indices());
                close(volume, 4.0 / 3.0 * PI, spacing);
                close(centroid.length(), 0.0, spacing);
                close(surface_area(&surface.mesh), 4.0 * PI, spacing * 4.0);
                for (point, gradient) in iter::zip(surface.mesh.vertices(), &surface.gradients) {
                    let position = Vector3::new(point.x, point.y, point.z);
                    close(position.norm(), 1.0, spacing);
                    close((position.normalize() - gradient).norm(), 0.0, 1.0e-4);
                }
                digest_chunks([euler as u64, surface.mesh.vertices().len() as u64, surface.mesh.indices().len() as u64].map(u64::to_le_bytes))
            },
        )
    });
}

pub(super) fn register(runner: &mut Runner) {
    for resolution in [32_u32, 128] {
        sample_case(runner, resolution);
        contour_case(runner, resolution);
    }
}
