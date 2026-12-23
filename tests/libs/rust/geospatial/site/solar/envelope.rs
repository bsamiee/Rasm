use core::assert_matches;
use core::panic::Location;

use approx::assert_abs_diff_eq;
use nalgebra::{Point3, Unit, Vector3};
use ndarray::aview1;
use nonempty_collections::nev;
use rasm_site::SiteError;
use rasm_site::solar::Input;
use rasm_site::solar::envelope::{Envelope, envelope};
use rstest::rstest;
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::errors::Failure;

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::uncapped_ray_hit(None, 12.0)]
#[case::cap_below_ray_hit(Some(8.0), 8.0)]
#[case::cap_above_ray_hit(Some(20.0), 12.0)]
fn rights_envelope_computes_exact_ray_slope_height_and_cap(#[case] cap_meters: Option<f64>, #[case] expected: f64) -> Result<(), Failure> {
    let edges = [[Point3::new(-5.0, 10.0, 2.0), Point3::new(5.0, 10.0, 2.0)]];
    let sun_45_south = Unit::new_normalize(Vector3::new(0.0, -1.0, 1.0));
    let cap = cap_meters.map(Length::new::<meter>);
    let found = envelope(Envelope::Rights { cap }, &aview1(&[Point3::origin()]), &edges, &[sun_45_south])?;
    let height = found[0].ok_or(Location::caller())?;
    assert_abs_diff_eq!(height, expected, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn rights_envelope_takes_minimum_across_suns_and_ignores_parallel_or_low_suns() -> Result<(), Failure> {
    let edges = [[Point3::new(-5.0, 10.0, 2.0), Point3::new(5.0, 10.0, 2.0)], [Point3::new(0.0, 5.0, 1.0), Point3::new(0.0, 15.0, 1.0)]];
    let steep = Unit::new_normalize(Vector3::new(0.0, -1.0, 2.0));
    let shallow = Unit::new_normalize(Vector3::new(0.0, -2.0, 1.0));
    let below_horizon = Unit::new_normalize(Vector3::new(0.0, -1.0, -1.0));
    let found = envelope(Envelope::Rights { cap: None }, &aview1(&[Point3::origin()]), &edges, &[steep, shallow, below_horizon, Vector3::z_axis()])?;
    let height = found[0].ok_or(Location::caller())?;
    assert_abs_diff_eq!(height, 7.0, epsilon = 1.0e-12);
    Ok(())
}

#[rstest]
#[case::blocking_edge_raises_collection_floor(20.0, 10.0)]
#[case::low_edge_stays_at_cell_elevation(5.0, 0.0)]
fn collection_envelope_computes_exact_shadow_floor(#[case] edge_z: f64, #[case] expected: f64) -> Result<(), Failure> {
    let edges = [[Point3::new(-5.0, -10.0, edge_z), Point3::new(5.0, -10.0, edge_z)]];
    let sun_45_south = Unit::new_normalize(Vector3::new(0.0, -1.0, 1.0));
    let found = envelope(Envelope::Collection, &aview1(&[Point3::origin()]), &edges, &[sun_45_south])?;
    let height = found[0].ok_or(Location::caller())?;
    assert_abs_diff_eq!(height, expected, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn envelope_accumulates_every_non_finite_input_in_one_pass() {
    let cells = [Point3::origin(), Point3::new(f64::NAN, 0.0, 0.0)];
    let edges = [[Point3::origin(), Point3::new(f64::INFINITY, 0.0, 0.0)]];
    let bad_sun = Unit::new_unchecked(Vector3::new(f64::NAN, 0.0, 1.0));
    let outcome = envelope(Envelope::Rights { cap: Some(Length::new::<meter>(f64::INFINITY)) }, &aview1(&cells), &edges, &[bad_sun]);
    assert_matches!(
        outcome,
        Err(SiteError::SolarInputs { inputs }) if inputs == nev![Input::Cell(1), Input::Edge(0), Input::Direction(0), Input::Cap],
        "every non-finite input reported together",
    );
}
