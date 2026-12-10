use core::num::NonZero;

use approx::assert_abs_diff_eq;
use itertools::iproduct;
use nalgebra::{Matrix3, Point3, Vector3};
use rasm_implicit_modeling::{Evaluation, Field, Form, Lattice, Shape, Truss, UnitCell, lattice, sample, solid, truss};
use rstest::rstest;

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn eval_single() -> Evaluation<'static> { Evaluation { batch: const { NonZero::new(256).unwrap() }, threads: None, .. } }

#[test]
fn unit_cell_rejects_singular_and_non_finite_matrices() {
    let singular = Matrix3::new(1.0, 2.0, 0.0, 2.0, 4.0, 0.0, 0.0, 0.0, 1.0);
    assert_eq!(UnitCell::new(singular), None);
    let non_finite = Matrix3::new(f64::NAN, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0);
    assert_eq!(UnitCell::new(non_finite), None);
    assert!(UnitCell::new(Matrix3::new(1.0, 0.3, 0.0, 0.0, 1.2, 0.1, 0.2, 0.0, 0.9)).is_some());
}

#[rstest]
#[case::gyroid(Lattice::Gyroid, 0.0)]
#[case::primitive(Lattice::Primitive, 3.0)]
#[case::diamond(Lattice::Diamond, 0.0)]
#[case::neovius(Lattice::Neovius, 13.0)]
#[case::iwp(Lattice::Iwp, 3.0)]
#[case::fischer_koch_s(Lattice::FischerKochS, 0.0)]
#[case::lidinoid(Lattice::Lidinoid, -1.35)]
#[case::split_p(Lattice::SplitP, -1.8)]
#[case::frd(Lattice::Frd, 6.0)]
fn tpms_lattices_match_analytic_origin_value_and_periodicity_under_sheared_cell(#[case] kind: Lattice, #[case] at_origin: f64) -> Result<(), Failure> {
    let edges = Matrix3::new(2.0, 0.5, 0.0, 0.0, 1.5, 0.25, 0.3, 0.0, 1.8);
    let cell = UnitCell::new(edges).ok_or(Failure::Missing("unit cell"))?;
    let shape = Shape::from(Field { origin: Point3::origin(), tree: lattice(kind, cell) });
    let base = Point3::new(0.37, -0.51, 0.83);
    let shift = edges * Vector3::new(1.0, -2.0, 1.0);
    let values = sample::<f64>(&shape, &eval_single(), [Point3::origin(), base, base + shift])?;
    assert_abs_diff_eq!(values[0], at_origin, epsilon = 1e-4);
    assert_abs_diff_eq!(values[1], values[2], epsilon = 1e-4);
    Ok(())
}

#[rstest]
#[case::gyroid_network_low(Lattice::Gyroid, Form::Network, 0.2)]
#[case::gyroid_network_mid(Lattice::Gyroid, Form::Network, 0.5)]
#[case::gyroid_network_high(Lattice::Gyroid, Form::Network, 0.8)]
#[case::primitive_sheet_mid(Lattice::Primitive, Form::Sheet, 0.4)]
fn solid_volume_fraction_matches_requested_density(#[case] kind: Lattice, #[case] form: Form, #[case] density: f32) -> Result<(), Failure> {
    let cell = UnitCell::new(Matrix3::identity()).ok_or(Failure::Missing("unit cell"))?;
    let evaluation = eval_single();
    let tree = solid(&evaluation, kind, cell, form, density, NonZero::new(16).ok_or(Failure::Missing("resolution"))?)?;
    let shape = Shape::from(Field { origin: Point3::origin(), tree });
    let grid_n = 16_u32;
    let step = 1.0 / f64::from(grid_n);
    let points: Vec<Point3<f64>> = iproduct!(0..grid_n, 0..grid_n, 0..grid_n)
        .map(|(ix, iy, iz)| Point3::new((f64::from(ix) + 0.5) * step, (f64::from(iy) + 0.5) * step, (f64::from(iz) + 0.5) * step))
        .collect();
    let values = sample::<f64>(&shape, &evaluation, &points)?;
    let inside = values.iter().filter(|&&value| value < 0.0).count();
    let fraction = f64::from(u32::try_from(inside).unwrap_or(0)) / f64::from(grid_n * grid_n * grid_n);
    assert_abs_diff_eq!(fraction, f64::from(density), epsilon = 0.03);
    Ok(())
}

#[rstest]
#[case::bcc(Truss::BodyCenteredCubic, Point3::new(0.5, 0.5, 0.5))]
#[case::fcc(Truss::FaceCenteredCubic, Point3::new(0.5, 0.5, 0.0))]
#[case::octet(Truss::Octet, Point3::new(0.5, 0.5, 0.0))]
#[case::kelvin(Truss::Kelvin, Point3::new(0.5, 0.25, 0.0))]
fn periodic_trusses_are_finite_periodic_and_negative_at_nodes(#[case] kind: Truss, #[case] node: Point3<f64>) -> Result<(), Failure> {
    let edges = Matrix3::from_diagonal(&Vector3::new(1.0, 1.0, 1.0));
    let cell = UnitCell::new(edges).ok_or(Failure::Missing("unit cell"))?;
    let shape = Shape::from(Field { origin: Point3::origin(), tree: truss(kind, cell, 0.08_f32, 0.02) });
    let probe = Point3::new(0.23, 0.41, 0.17);
    let values = sample::<f64>(&shape, &eval_single(), [node, probe, probe + Vector3::new(1.0, -1.0, 2.0)])?;
    assert!(values[0] < 0.0, "truss node {node:?} should lie inside solid, got {}", values[0]);
    assert_abs_diff_eq!(values[1], values[2], epsilon = 1e-4);
    Ok(())
}

#[test]
fn truss_with_zero_fillet_remains_finite_without_nan() -> Result<(), Failure> {
    let cell = UnitCell::new(Matrix3::identity()).ok_or(Failure::Missing("unit cell"))?;
    let shape = Shape::from(Field { origin: Point3::origin(), tree: truss(Truss::BodyCenteredCubic, cell, 0.1_f32, 0.0) });
    let values = sample::<f64>(&shape, &eval_single(), [Point3::new(0.5, 0.5, 0.5), Point3::new(0.2, 0.3, 0.4)])?;
    assert!(values[0] < 0.0, "center node lies inside zero-fillet BCC truss");
    assert!(values[1].is_finite(), "off-center point is finite");
    Ok(())
}
