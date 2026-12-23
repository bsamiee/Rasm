use core::f64::consts::{PI, TAU};
use core::num::NonZero;

use nalgebra::{Unit, UnitQuaternion, Vector3};
use proptest::property_test;
use rasm_site::solar::dome::{bin, patches, sector};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::f64::Angle;
use uom::si::solid_angle::steradian;

// --- [FIXTURES] ------------------------------------------------------------------------

const SIX_SECTORS: NonZero<usize> = NonZero::new(6).unwrap();

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::north_center(0.0, SIX_SECTORS, 0)]
#[case::negative_wraps_to_zero(-1.0, SIX_SECTORS, 0)]
#[case::negative_crosses_sector(-31.0, SIX_SECTORS, 5)]
#[case::full_turn_wraps(360.0, SIX_SECTORS, 0)]
#[case::single_sector_always_zero(123.4, NonZero::<usize>::MIN, 0)]
#[case::thirty_sectors_east(90.0, const { NonZero::new(30).unwrap() }, 8)]
fn sector_wraps_azimuths_around_circle(#[case] azimuth: f64, #[case] count: NonZero<usize>, #[case] expected: usize) {
    assert_eq!(sector(Angle::new::<degree>(azimuth), count), expected, "azimuth {azimuth}° across {count} sectors");
}

#[rstest]
#[case::just_below_horizon(Vector3::new(1.0, 0.0, -1.0e-15), 0)]
#[case::positive_zero_horizon(Vector3::new(0.0, 1.0, 0.0), 1)]
#[case::negative_zero_horizon(Vector3::new(0.0, 1.0, -0.0), 1)]
#[case::exact_zenith(Vector3::new(0.0, 0.0, 1.0), 145)]
fn bin_handles_horizon_nadir_and_zenith_boundaries(#[case] vector: Vector3<f64>, #[case] expected: usize) {
    let found = bin(NonZero::<u8>::MIN, UnitQuaternion::identity(), Unit::new_normalize(vector));
    assert_eq!(found, expected, "direction {vector:?} at subdivision 1");
}

#[property_test]
fn sky_patches_follow_reinhart_counts_cover_the_sphere_and_bin_to_themselves(#[strategy = 0_u8..4] extra_subdivisions: u8, #[strategy = proptest::array::uniform3(-PI..PI)] turn: [f64; 3]) {
    let subdivision = NonZero::<u8>::MIN.saturating_add(extra_subdivisions);
    let north = UnitQuaternion::from_scaled_axis(Vector3::from(turn));
    let sky = Vec::from_iter(patches(subdivision, north));
    proptest::prop_assert_eq!(sky.len(), 144 * usize::from(subdivision.get()).pow(2) + 2, "Reinhart sky of {} subdivisions with its ground patch", subdivision);
    let (ground, down) = (sky[0], -(north * Vector3::z()));
    let grounded = (ground.solid_angle.get::<steradian>() - TAU).abs() < 1.0e-12 && (ground.direction.into_inner() - down).norm() < 1.0e-12;
    proptest::prop_assert!(grounded, "first patch is the ground hemisphere below the turned frame: {:?}", ground);
    let covered: f64 = sky.iter().map(|patch| patch.solid_angle.get::<steradian>()).sum();
    proptest::prop_assert!(4.0_f64.mul_add(-PI, covered).abs() < 1.0e-9, "patches cover the sphere once: {}", covered);
    let misbinned = Vec::from_iter(sky.iter().enumerate().filter_map(|(index, patch)| (bin(subdivision, north, patch.direction) != index).then_some(index)));
    proptest::prop_assert!(misbinned.is_empty(), "each patch center bins to its own index: {:?}", misbinned);
}
