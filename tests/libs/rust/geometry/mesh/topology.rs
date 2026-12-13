use core::f64::consts::{PI, TAU};

use approx::assert_abs_diff_eq;
use bounded_integer::BoundedU16;
use itertools::Itertools as _;
use manifold_rust::types::OpType;
use nalgebra::Point2;
use rasm_mesh::{Csg, Refinement, Smoothing, Solid, boolean, curvature, decompose, export, measure, refine};
use rstest::rstest;
use strict_num::NormalizedF64;
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::f64::Angle;

use crate::fixtures::{Failure, Missing, make_box};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::sphere(0, (0..=24).map(|index| {
    let angle = -PI / 2.0 + PI * f64::from(index) / 24.0;
    Point2::new(
        match index {
            0 | 24 => 0.0,
            _ => angle.cos(),
        },
        angle.sin(),
    )
}).collect::<Vec<_>>(), 4.0 * PI, 2.0, false)]
#[case::torus(1, (0..24).map(|index| {
    let angle = TAU * f64::from(index) / 24.0;
    Point2::new(3.0 + angle.cos(), angle.sin())
}).collect::<Vec<_>>(), 0.0, 1.0, true)]
fn gauss_bonnet_integrates_discrete_curvature_over_closed_surfaces(
    #[case] genus: i32,
    #[case] profile: Vec<Point2<f64>>,
    #[case] integrated_gaussian: f64,
    #[case] average_mean: f64,
    #[case] has_negative_gaussian: bool,
) -> Result<(), Failure> {
    let solid = Solid::revolve([profile], BoundedU16::const_new::<48>(), Angle::FULL_TURN, None)?.ok_or(Failure::Missing(Missing::SurfaceOfRevolution))?;
    assert_eq!(measure(&solid).genus, genus);
    let (mesh, values) = curvature(&solid)?;
    let vertices = mesh.vertices();
    assert_eq!(vertices.len(), values.len());
    let weights = mesh
        .indices()
        .iter()
        .flat_map(|triangle| {
            let [first, second, third] = triangle.map(|index| vertices[index.strict_cast::<usize>()]);
            let third_area = (second - first).cross(third - first).length() / 6.0;
            triangle.map(|index| (index.strict_cast::<usize>(), third_area))
        })
        .into_grouping_map()
        .sum();
    assert_eq!(weights.len(), vertices.len());
    assert!(values.iter().all(|value| value.gaussian.is_finite() && value.mean.is_finite()), "non-finite curvature");
    let integrated = values.iter().enumerate().map(|(index, value)| weights[&index] * value.gaussian).sum::<f64>();
    assert_abs_diff_eq!(integrated, integrated_gaussian, epsilon = 1.0e-7);
    let mean_integral = values.iter().enumerate().map(|(index, value)| weights[&index] * value.mean).sum::<f64>();
    assert_abs_diff_eq!(mean_integral / weights.values().sum::<f64>(), average_mean, epsilon = 0.05);
    assert!(values.iter().any(|value| value.gaussian > 0.0), "convex outer surface must have positive Gaussian curvature");
    assert_eq!(values.iter().any(|value| value.gaussian < -1.0e-7), has_negative_gaussian, "negative Gaussian curvature partition");
    Ok(())
}

#[test]
fn decompose_preserves_cavities_and_separates_matryoshka_shells() -> Result<(), Failure> {
    let outer = make_box(-3.0, -3.0, -3.0, 6.0, 6.0, 6.0)?;
    let cavity = make_box(-2.0, -2.0, -2.0, 4.0, 4.0, 4.0)?;
    let core = make_box(-1.0, -1.0, -1.0, 2.0, 2.0, 2.0)?;

    let hollow = boolean(&Csg::op(OpType::Subtract, [Csg::leaf(outer), Csg::leaf(cavity)]), None, None)?.ok_or(Failure::Missing(Missing::HollowBox))?;
    let hollow_parts = decompose(&hollow);
    assert_eq!(hollow_parts.len(), 1, "hollow box stays a single solid");
    assert_abs_diff_eq!(measure(&hollow_parts[0]).mass_properties.mass(), 216.0 - 64.0, epsilon = 1.0e-8);

    let matryoshka = boolean(&Csg::op(OpType::Add, [Csg::leaf(hollow), Csg::leaf(core)]), None, None)?.ok_or(Failure::Missing(Missing::Matryoshka))?;
    let parts = decompose(&matryoshka);
    assert_eq!(parts.len(), 2, "nested solid inside cavity decomposes into two solids");
    let volumes = parts.iter().map(|part| measure(part).mass_properties.mass()).sorted_by(f64::total_cmp).collect_vec();
    assert_abs_diff_eq!(volumes[0], 8.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!(volumes[1], 152.0, epsilon = 1.0e-8);
    Ok(())
}

#[test]
fn division_refinement_splits_every_triangle_into_n_squared_without_changing_volume() -> Result<(), Failure> {
    let cube = make_box(0.0, 0.0, 0.0, 2.0, 2.0, 2.0)?;
    let refined = refine(&cube, Refinement::Divisions(BoundedU16::const_new::<3>(), None), None)?.ok_or(Failure::Missing(Missing::Divisions))?;
    assert_eq!(export(&refined)?.0.indices().len(), export(&cube)?.0.indices().len() * 9);
    assert_abs_diff_eq!(measure(&refined).mass_properties.mass(), 8.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn length_refinement_shortens_edges_without_changing_flat_volume() -> Result<(), Failure> {
    let cube = make_box(0.0, 0.0, 0.0, 2.0, 2.0, 2.0)?;
    let refined = refine(&cube, Refinement::Length(as_const!(StrictlyPositiveFinite, 0.5), None), None)?.ok_or(Failure::Missing(Missing::Length))?;
    let (mesh, _) = export(&refined)?;
    assert!(mesh.indices().len() > export(&cube)?.0.indices().len(), "must subdivide when the requested length is shorter than original edges");
    let maximum_edge = mesh
        .indices()
        .iter()
        .flat_map(|triangle| {
            let [first, second, third] = triangle.map(|index| mesh.vertices()[index.strict_cast::<usize>()]);
            [(second - first).length(), (third - second).length(), (first - third).length()]
        })
        .fold(0.0_f64, f64::max);
    assert!(maximum_edge < 1.0, "edge length after refinement: {maximum_edge}");
    assert_abs_diff_eq!(measure(&refined).mass_properties.mass(), 8.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn tolerance_refinement_of_smooth_cube_converges_geometrically() -> Result<(), Failure> {
    let cube = make_box(0.0, 0.0, 0.0, 2.0, 2.0, 2.0)?;
    let smoothing = Smoothing { sharp_angle: Angle::HALF_TURN, min_smoothness: NormalizedF64::ONE };
    let at = |tolerance| refine(&cube, Refinement::Tolerance(StrictlyPositiveFinite::try_from(tolerance)?, smoothing), None)?.ok_or(Failure::Missing(Missing::SmoothCube));
    let coarse = at(0.3)?;
    let fine = at(0.03)?;
    assert!(export(&fine)?.0.indices().len() > export(&coarse)?.0.indices().len(), "tighter tolerance must produce more triangles");
    assert_eq!(measure(&fine).genus, 0);
    assert!(measure(&fine).mass_properties.mass() > 8.0, "fully smoothed convex cube should bulge beyond its original planes");
    Ok(())
}
