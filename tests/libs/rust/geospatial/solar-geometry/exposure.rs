use core::f64::consts::PI;
use core::num::NonZero;
use core::{assert_matches, iter};
use std::collections::HashMap;

use approx::assert_abs_diff_eq;
use nalgebra::{Isometry3, Point3, Unit, Vector3};
use nonempty_collections::nev;
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::shape::SharedShape;
use rasm_proximity::Assembly;
use rasm_solar_geometry::{Input, Occlusion, Sensor, SkyMeasure, SolarError};
use rstest::rstest;
use strict_num::NormalizedF64;
use typed_floats::as_const;
use typed_floats::tf64::PositiveFinite;
use uom::si::f64::Time;
use uom::si::ratio::ratio;
use uom::si::time::second;

use crate::{Failure, Missing};

// --- [CONSTANTS] -----------------------------------------------------------------------

const OFFSET: PositiveFinite = as_const!(PositiveFinite, 1.0e-6);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sensor(normal: Vector3<f64>) -> Sensor { Sensor { point: Point3::origin(), normal: Unit::new_normalize(normal) } }

#[rstest]
#[case::view_factor_of_a_tilted_sensor(SkyMeasure::ViewFactor, Vector3::new(0.6, 0.0, 0.8), 0.9)]
#[case::exposure_of_a_tilted_sensor(SkyMeasure::Exposure, Vector3::new(0.6, 0.0, 0.8), 1.0 - 0.8_f64.acos() / PI)]
#[case::vertical_sky_component_of_a_window(SkyMeasure::VerticalComponent, Vector3::x(), 3.0_f64.mul_add(PI, 8.0) / (14.0 * PI))]
fn unobstructed_sensor_sees_its_closed_form_share_of_the_sky(#[case] measure: SkyMeasure, #[case] normal: Vector3<f64>, #[case] share: f64) -> Result<(), Failure> {
    let open = Assembly::new(BvhBuildStrategy::default(), [])?;
    let seen = Occlusion { assembly: &open, translucent: &HashMap::<usize, NormalizedF64>::new(), offset: OFFSET }.sky_view(&[sensor(normal)], const { NonZero::new(4).unwrap() }, measure)?;
    assert_abs_diff_eq!(seen[0].get::<ratio>(), share, epsilon = 2.0e-3);
    Ok(())
}

#[rstest]
#[case::both_translucent(Some(0.25), 0.15)]
#[case::upper_sheet_opaque(None, 0.0)]
fn sky_through_stacked_sheets_is_the_product_of_their_transmittances(#[case] upper: Option<f64>, #[case] share: f64) -> Result<(), Failure> {
    let sheet = |height: f64| (Isometry3::translation(0.0, 0.0, height), SharedShape::cuboid(1.0e4, 1.0e4, 0.01));
    let covered = Assembly::new(BvhBuildStrategy::default(), [sheet(1.0), sheet(2.0)])?;
    let translucent = iter::once((0, 0.6))
        .chain(upper.map(|passed| (1, passed)))
        .map(|(element, passed)| NormalizedF64::new(passed).ok_or(Failure::Missing(Missing::Transmittance)).map(|value| (element, value)))
        .collect::<Result<HashMap<_, _>, _>>()?;
    let seen = Occlusion { assembly: &covered, translucent: &translucent, offset: OFFSET }.sky_view(&[sensor(Vector3::z())], NonZero::<u8>::MIN, SkyMeasure::ViewFactor)?;
    assert_abs_diff_eq!(seen[0].get::<ratio>(), share, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn incidence_follows_cosine_law_backface_zero_and_sheet_attenuation() -> Result<(), Failure> {
    let roof = (Isometry3::translation(0.0, 0.0, 2.0), SharedShape::cuboid(10.0, 10.0, 0.01));
    let covered = Assembly::new(BvhBuildStrategy::default(), [roof])?;
    let sensors = [sensor(Vector3::z()), sensor(Vector3::new(0.6, 0.0, 0.8)), sensor(-Vector3::z())];
    let directions = [Unit::new_normalize(Vector3::new(0.6, 0.0, 0.8)), Unit::new_normalize(Vector3::z())];
    let translucent = HashMap::from([(0, NormalizedF64::new(0.5).ok_or(Failure::Missing(Missing::Transmittance))?)]);
    let attenuated = Occlusion { assembly: &covered, translucent: &translucent, offset: OFFSET };
    let found = attenuated.incidence(&sensors, &directions)?;
    assert_abs_diff_eq!(found[(0, 0)], 0.5 * 0.8, epsilon = 1.0e-12);
    assert_abs_diff_eq!(found[(1, 0)], 0.5 * 1.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(found[(2, 0)], 0.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(found[(0, 1)], 0.5 * 1.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(found[(1, 1)], 0.5 * 0.8, epsilon = 1.0e-12);
    let opaque = Occlusion { assembly: &covered, translucent: &HashMap::<usize, NormalizedF64>::new(), offset: OFFSET }.incidence(&sensors, &directions)?;
    assert_abs_diff_eq!(opaque[(0, 1)], 0.0, epsilon = 1.0e-12);
    let bad = Unit::new_unchecked(Vector3::new(f64::NAN, 0.0, 1.0));
    assert_matches!(
        attenuated.incidence(&sensors, &[directions[0], bad]),
        Err(SolarError::Refused { inputs }) if inputs == nev![Input::Direction(1)],
        "non-finite direction refused with index",
    );
    Ok(())
}

#[test]
fn sun_hours_sums_exposed_above_horizon_durations_and_refuses_bad_inputs() -> Result<(), Failure> {
    let wall = (Isometry3::translation(5.0, 0.0, 2.0), SharedShape::cuboid(0.1, 10.0, 10.0));
    let scene = Assembly::new(BvhBuildStrategy::default(), [wall])?;
    let open = HashMap::<usize, NormalizedF64>::new();
    let occlusion = Occlusion { assembly: &scene, translucent: &open, offset: OFFSET };
    let sensors = [sensor(Vector3::z()), sensor(-Vector3::z())];
    let suns = [
        (Unit::new_normalize(Vector3::new(-1.0, 0.0, 1.0)), Time::new::<second>(3600.0)),
        (Unit::new_normalize(Vector3::new(1.0, 0.0, 0.2)), Time::new::<second>(1800.0)),
        (Unit::new_normalize(Vector3::new(0.0, 0.0, -1.0)), Time::new::<second>(7200.0)),
    ];
    let hours = occlusion.sun_hours(&sensors, suns)?;
    assert_abs_diff_eq!(hours[0].get::<second>(), 3600.0, epsilon = 1.0e-12);
    assert_abs_diff_eq!(hours[1].get::<second>(), 0.0, epsilon = 1.0e-12);
    let bad_duration = [(Unit::new_normalize(Vector3::z()), Time::new::<second>(-10.0))];
    assert_matches!(
        occlusion.sun_hours(&sensors, bad_duration),
        Err(SolarError::Refused { inputs }) if inputs == nev![Input::Duration(0)],
        "negative duration refused",
    );
    let nan_duration = [(Unit::new_normalize(Vector3::z()), Time::new::<second>(f64::NAN))];
    assert_matches!(
        occlusion.sun_hours(&sensors, nan_duration),
        Err(SolarError::Refused { inputs }) if inputs == nev![Input::Duration(0)],
        "NaN duration refused",
    );
    let bad_dir = [(Unit::new_unchecked(Vector3::new(f64::INFINITY, 0.0, 1.0)), Time::new::<second>(60.0))];
    assert_matches!(
        occlusion.sun_hours(&sensors, bad_dir),
        Err(SolarError::Refused { inputs }) if inputs == nev![Input::Direction(0)],
        "non-finite direction refused",
    );
    Ok(())
}
