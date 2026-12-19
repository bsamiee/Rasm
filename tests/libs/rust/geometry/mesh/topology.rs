use core::f64::consts::{PI, TAU};
use core::iter;
use core::ops::RangeInclusive;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use bounded_integer::BoundedU16;
use itertools::Itertools as _;
use manifold_rust::types::OpType;
use nalgebra::Point2;
use parry3d_f64::math::Vector;
use rasm_mesh::Solid;
use rasm_mesh::csg::Csg;
use rasm_mesh::measures::{curvature, measure};
use rasm_mesh::refinement::{Refinement, Smoothing, refine};
use rstest::rstest;
use strict_num::NormalizedF64;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::f64::Angle;

use crate::errors::Failure;
use crate::fixtures::cuboid;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::sphere(0, (-12..=12, PI / 24.0, 0.0), 4.0 * PI, 2.0, false)]
#[case::torus(1, (0..=23, TAU / 24.0, 3.0), 0.0, 1.0, true)]
fn gauss_bonnet_integrates_discrete_curvature_over_closed_surfaces(
    #[case] genus: i32,
    #[case] circle: (RangeInclusive<i32>, f64, f64),
    #[case] integrated_gaussian: f64,
    #[case] average_mean: f64,
    #[case] has_negative_gaussian: bool,
) -> Result<(), Failure> {
    let (samples, angular_step, radial_offset) = circle;
    let profile = samples.map(|index| {
        let (height, radius) = (f64::from(index) * angular_step).sin_cos();
        let radius = match radius {
            pole if pole.abs() <= f64::EPSILON => 0.0,
            position => position,
        };
        Point2::new(radial_offset + radius, height)
    });
    let solid = Solid::revolve([profile], BoundedU16::const_new::<48>(), Angle::FULL_TURN, None)?.ok_or(Location::caller())?;
    assert_eq!(measure(&solid).genus, genus);
    let (mesh, values) = curvature(&solid)?;
    assert_eq!(mesh.vertices().len(), values.len());
    assert!(values.iter().all(|value| value.gaussian.is_finite() && value.mean.is_finite()), "non-finite curvature");
    let mut weights = vec![0.0; values.len()];
    iter::zip(mesh.indices(), mesh.triangles()).for_each(|(indices, triangle)| {
        let third_area = triangle.area() / 3.0;
        indices.iter().for_each(|index| weights[index.strict_cast::<usize>()] += third_area);
    });
    let integral =
        iter::zip(weights, &values).map(|(weight, value)| (weight > 0.0).then_some(weight * Vector::new(value.gaussian, value.mean, 1.0))).sum::<Option<Vector>>().ok_or(Location::caller())?;
    assert_abs_diff_eq!(integral.x, integrated_gaussian, epsilon = 1.0e-7);
    assert_abs_diff_eq!(integral.y / integral.z, average_mean, epsilon = 0.05);
    assert!(values.iter().any(|value| value.gaussian > 0.0), "convex outer surface must have positive Gaussian curvature");
    assert_eq!(values.iter().any(|value| value.gaussian < -1.0e-7), has_negative_gaussian, "negative Gaussian curvature partition");
    Ok(())
}

#[test]
fn decompose_preserves_cavities_and_separates_matryoshka_shells() -> Result<(), Failure> {
    let [outer, cavity, core] = [6.0, 4.0, 2.0].try_map(|side| cuboid([-side / 2.0; 3], [side; 3]))?;

    let hollow = Csg::op(OpType::Subtract, [Csg::leaf(outer), Csg::leaf(cavity)]).evaluate(None, None)?.ok_or(Location::caller())?;
    let hollow_parts = hollow.decompose();
    assert_eq!(hollow_parts.len(), 1, "hollow box stays a single solid");
    assert_abs_diff_eq!(measure(&hollow_parts[0]).mass_properties.mass(), 216.0 - 64.0, epsilon = 1.0e-8);

    let matryoshka = Csg::op(OpType::Add, [Csg::leaf(hollow), Csg::leaf(core)]).evaluate(None, None)?.ok_or(Location::caller())?;
    let parts = matryoshka.decompose();
    assert_eq!(parts.len(), 2, "nested solid inside cavity decomposes into two solids");
    let volumes = parts.iter().map(|part| measure(part).mass_properties.mass()).sorted_unstable_by(f64::total_cmp);
    assert_abs_diff_eq!(volumes.as_slice(), &[8.0, 152.0][..], epsilon = 1.0e-8);
    Ok(())
}

#[test]
fn division_refinement_splits_every_triangle_into_n_squared_without_changing_volume() -> Result<(), Failure> {
    let cube = cuboid([0.0; 3], [2.0; 3])?;
    let refined = refine(&cube, Refinement::Divisions(BoundedU16::const_new::<3>(), None), None)?.ok_or(Location::caller())?;
    assert_eq!(refined.export()?.0.indices().len(), cube.export()?.0.indices().len() * 9);
    assert_abs_diff_eq!(measure(&refined).mass_properties.mass(), 8.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn length_refinement_shortens_edges_without_changing_flat_volume() -> Result<(), Failure> {
    let cube = cuboid([0.0; 3], [2.0; 3])?;
    let refined = refine(&cube, Refinement::Length(as_const!(StrictlyPositiveFinite, 0.5), None), None)?.ok_or(Location::caller())?;
    let (mesh, _) = refined.export()?;
    assert!(mesh.indices().len() > cube.export()?.0.indices().len(), "must subdivide when the requested length is shorter than original edges");
    let maximum_edge = mesh.triangles().flat_map(|triangle| triangle.edges_scaled_directions().map(Vector::length_squared)).reduce(f64::max).ok_or(Location::caller())?;
    assert!(maximum_edge < 1.0, "edge length after refinement: {}", maximum_edge.sqrt());
    assert_abs_diff_eq!(measure(&refined).mass_properties.mass(), 8.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn tolerance_refinement_of_smooth_cube_converges_geometrically() -> Result<(), Failure> {
    let cube = cuboid([0.0; 3], [2.0; 3])?;
    let smoothing = Smoothing { sharp_angle: Angle::HALF_TURN, min_smoothness: NormalizedF64::ONE };
    let [coarse, fine] =
        [0.3, 0.03].try_map(|tolerance| refine(&cube, Refinement::Tolerance(StrictlyPositiveFinite::try_from(tolerance)?, smoothing), None)?.ok_or(Failure::Missing(Location::caller())))?;
    assert!(fine.export()?.0.indices().len() > coarse.export()?.0.indices().len(), "tighter tolerance must produce more triangles");
    assert_eq!(measure(&fine).genus, 0);
    assert!(measure(&fine).mass_properties.mass() > 8.0, "fully smoothed convex cube should bulge beyond its original planes");
    Ok(())
}
