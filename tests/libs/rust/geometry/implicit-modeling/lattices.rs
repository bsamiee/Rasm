use core::f64::consts::FRAC_1_SQRT_2;
use core::iter;
use core::num::NonZero;

use approx::assert_abs_diff_eq;
use fidget::context::Tree;
use itertools::iproduct;
use nalgebra::{Matrix3, Point3, Vector3};
use rasm_implicit_modeling::{Evaluation, Field, Form, Lattice, Shape, Truss, UnitCell, lattice, sample, solid, truss};
use rstest::rstest;

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn eval_single() -> Evaluation<'static> { Evaluation { batch: const { NonZero::new(256).unwrap() }, threads: None, .. } }

#[rstest]
#[case::singular(Matrix3::new(1.0, 2.0, 0.0, 2.0, 4.0, 0.0, 0.0, 0.0, 1.0))]
#[case::non_finite(Matrix3::new(f64::NAN, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0))]
#[case::unrepresentable(Matrix3::from_diagonal(&Vector3::new(1e40, 1.0, 1.0)))]
fn unit_cell_refuses_invalid_affine_bases(#[case] edges: Matrix3<f64>) {
    assert_eq!(UnitCell::new(edges), None);
}

#[rstest]
#[case::gyroid(Lattice::Gyroid, [0.0, -1.0, 0.5 + FRAC_1_SQRT_2])]
#[case::primitive(Lattice::Primitive, [3.0, FRAC_1_SQRT_2 - 1.0, 2.0 * FRAC_1_SQRT_2])]
#[case::diamond(Lattice::Diamond, [0.0, -FRAC_1_SQRT_2, 1.0])]
#[case::neovius(Lattice::Neovius, [13.0, 3.0 * (FRAC_1_SQRT_2 - 1.0), 6.0 * FRAC_1_SQRT_2])]
#[case::iwp(Lattice::Iwp, [3.0, -2.0 * FRAC_1_SQRT_2, 2.0])]
#[case::fischer_koch_s(Lattice::FischerKochS, [0.0, 0.0, -0.5])]
#[case::lidinoid(Lattice::Lidinoid, [-1.35, 0.65, 0.5_f64.mul_add(FRAC_1_SQRT_2, 0.15)])]
#[case::split_p(Lattice::SplitP, [-1.8, 0.2, 1.1_f64.mul_add(FRAC_1_SQRT_2, 0.4)])]
#[case::frd(Lattice::Frd, [6.0, 1.0, 0.0])]
fn tpms_lattice_nodal_values_and_sheared_periodicity(#[case] kind: Lattice, #[case] expected: [f64; 3]) -> Result<(), Failure> {
    let edges = Matrix3::new(2.0, 0.5, 0.0, 0.0, 1.5, 0.25, 0.3, 0.0, 1.8);
    let cell = UnitCell::new(edges).ok_or(Failure::Missing(Missing::UnitCell))?;
    let shape = Shape::from(Field { origin: Point3::origin(), tree: lattice(kind, cell) });
    let points = [Vector3::zeros(), Vector3::new(0.125, 0.25, 0.5), Vector3::new(0.125, 0.125, 0.25)].map(|phase| Point3::from(edges * phase));
    let shift = edges * Vector3::new(1.0, -2.0, 1.0);
    let values = sample::<f64>(&shape, &eval_single(), iter::chain(points, points.map(|point| point + shift)))?;
    assert_abs_diff_eq!(&values[..3], expected.as_slice(), epsilon = 1.0e-4);
    assert_abs_diff_eq!(&values[3..], expected.as_slice(), epsilon = 1.0e-4);
    Ok(())
}

#[rstest]
#[case::network_10(Form::Network, 0.1)]
#[case::network_50(Form::Network, 0.5)]
#[case::network_90(Form::Network, 0.9)]
#[case::sheet_10(Form::Sheet, 0.1)]
#[case::sheet_50(Form::Sheet, 0.5)]
#[case::sheet_90(Form::Sheet, 0.9)]
fn solid_volume_fraction_matches_requested_density(#[case] form: Form, #[case] density: f32) -> Result<(), Failure> {
    let cell = UnitCell::new(Matrix3::identity()).ok_or(Failure::Missing(Missing::UnitCell))?;
    let evaluation = eval_single();
    let tree = solid(&evaluation, Lattice::Gyroid, cell, form, density, const { NonZero::new(32).unwrap() })?;
    let shape = Shape::from(Field { origin: Point3::origin(), tree });
    let count = 37_u32;
    let points = iproduct!(0..count, 0..count, 0..count).map(|(ix, iy, iz)| Point3::new(f64::from(ix) + 0.37, f64::from(iy) + 0.19, f64::from(iz) + 0.81) / f64::from(count));
    let inside = sample::<f64>(&shape, &evaluation, points)?.into_iter().filter(|&value| value < 0.0).map(|_| 1.0).sum::<f64>();
    assert_abs_diff_eq!(inside / f64::from(count.pow(3)), f64::from(density), epsilon = 0.02);
    Ok(())
}

#[rstest]
#[case::network(Form::Network, [false, true, false])]
#[case::sheet(Form::Sheet, [false, false, true])]
fn solid_forms_select_different_nodal_regions(#[case] form: Form, #[case] expected_inside: [bool; 3]) -> Result<(), Failure> {
    let cell = UnitCell::new(Matrix3::identity()).ok_or(Failure::Missing(Missing::UnitCell))?;
    let evaluation = eval_single();
    let tree = solid(&evaluation, Lattice::Gyroid, cell, form, 0.3_f32, const { NonZero::new(32).unwrap() })?;
    let shape = Shape::from(Field { origin: Point3::origin(), tree });
    let values = sample::<f64>(&shape, &evaluation, [Point3::new(0.125, 0.125, 0.125), Point3::new(-0.125, -0.125, -0.125), Point3::origin()])?;
    assert_eq!(values.into_iter().map(|value| value < 0.0).collect::<Vec<_>>(), expected_inside);
    Ok(())
}

#[rstest]
#[case::network(Form::Network)]
#[case::sheet(Form::Sheet)]
fn density_field_grades_neighboring_cells_independently(#[case] form: Form) -> Result<(), Failure> {
    let cell = UnitCell::new(Matrix3::identity()).ok_or(Failure::Missing(Missing::UnitCell))?;
    let evaluation = eval_single();
    let density = Tree::x().floor() * 0.4 + 0.3;
    let tree = solid(&evaluation, Lattice::Gyroid, cell, form, density, const { NonZero::new(32).unwrap() })?;
    let shape = Shape::from(Field { origin: Point3::origin(), tree });
    let count = 37_u32;
    let phase_points = || iproduct!(0..count, 0..count, 0..count).map(|(x, y, z)| Point3::new(f64::from(x) + 0.37, f64::from(y) + 0.19, f64::from(z) + 0.81) / f64::from(count));
    [(0.0, 0.3), (1.0, 0.7)].into_iter().try_for_each(|(offset, expected)| -> Result<(), Failure> {
        let samples = sample::<f64>(&shape, &evaluation, phase_points().map(|point| point + Vector3::new(offset, 0.0, 0.0)))?;
        let occupied = samples.into_iter().filter(|&value| value < 0.0).map(|_| 1.0).sum::<f64>() / f64::from(count.pow(3));
        assert_abs_diff_eq!(occupied, expected, epsilon = 0.02);
        Ok(())
    })
}

#[rstest]
#[case::bcc(Truss::BodyCenteredCubic, Point3::new(0.5, 0.5, 0.5), Point3::new(0.5, 0.0, 0.0), false)]
#[case::fcc(Truss::FaceCenteredCubic, Point3::new(0.5, 0.5, 0.0), Point3::new(0.5, 0.25, 0.25), false)]
#[case::octet(Truss::Octet, Point3::new(0.5, 0.5, 0.0), Point3::new(0.5, 0.25, 0.25), true)]
#[case::kelvin(Truss::Kelvin, Point3::new(0.5, 0.25, 0.0), Point3::new(0.5, 0.5, 0.5), false)]
fn periodic_trusses_contain_nodes_and_repeat(#[case] kind: Truss, #[case] node: Point3<f64>, #[case] probe: Point3<f64>, #[case] occupied: bool) -> Result<(), Failure> {
    let edges = Matrix3::new(1.0, 0.15, 0.0, 0.0, 1.0, 0.1, 0.0, 0.0, 1.0);
    let cell = UnitCell::new(edges).ok_or(Failure::Missing(Missing::UnitCell))?;
    let shape = Shape::from(Field { origin: Point3::origin(), tree: truss(kind, cell, 0.08_f32, 0.02) });
    let probe = Point3::from(edges * probe.coords);
    let values = sample::<f64>(&shape, &eval_single(), [Point3::from(edges * node.coords), probe, probe + edges * Vector3::new(1.0, -1.0, 2.0)])?;
    assert!(values[0] <= -0.07999, "truss node {node} must contain its strut radius, got {}", values[0]);
    assert_eq!(values[1] < 0.0, occupied, "{kind:?} occupancy at {probe}");
    assert_abs_diff_eq!(values[1], values[2], epsilon = 1.0e-4);
    Ok(())
}

#[rstest]
#[case::center(Point3::new(0.5, 0.5, 0.5), -0.1)]
#[case::strut_midpoint(Point3::new(0.25, 0.25, 0.25), -0.1)]
#[case::perpendicular_offset(Point3::new(0.30, 0.20, 0.25), 0.005_f64.sqrt() - 0.1)]
#[case::cell_edge_midpoint(Point3::new(0.5, 0.0, 0.0), (1.0_f64 / 6.0).sqrt() - 0.1)]
fn zero_fillet_bcc_is_exact_distance_to_unblended_struts(#[case] point: Point3<f64>, #[case] expected: f64) -> Result<(), Failure> {
    let cell = UnitCell::new(Matrix3::identity()).ok_or(Failure::Missing(Missing::UnitCell))?;
    let shape = Shape::from(Field { origin: Point3::origin(), tree: truss(Truss::BodyCenteredCubic, cell, 0.1_f32, 0.0) });
    let values = sample::<f64>(&shape, &eval_single(), [point])?;
    assert_abs_diff_eq!(values[0], expected, epsilon = 1.0e-5);
    Ok(())
}

#[test]
fn positive_fillet_widens_bcc_joint_without_changing_isolated_strut() -> Result<(), Failure> {
    let cell = UnitCell::new(Matrix3::identity()).ok_or(Failure::Missing(Missing::UnitCell))?;
    let shape = Shape::from(Field { origin: Point3::origin(), tree: truss(Truss::BodyCenteredCubic, cell, 0.1_f32, 0.04) });
    let values = sample::<f64>(&shape, &eval_single(), [Point3::new(0.5, 0.5, 0.5), Point3::new(0.25, 0.25, 0.25)])?;
    assert!(values[0] < -0.11, "joint blending must lower the field below the unblended radius: {}", values[0]);
    assert_abs_diff_eq!(values[1], -0.1, epsilon = 1.0e-5);
    Ok(())
}
