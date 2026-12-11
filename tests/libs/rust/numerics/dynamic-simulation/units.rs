use std::assert_matches;

use approx::assert_abs_diff_eq;
use nonempty_collections::NEVec;
use proptest::{prop_assert, property_test};
use rasm_dynamic_simulation::{BaseUnit, DynamicsError, Grid, Kind};
use rstest::rstest;
use uom::si::f64::Time;
use uom::si::time::second;

use crate::{Failure, Missing};

// --- [CONSTANTS] -----------------------------------------------------------------------

const KELVIN: BaseUnit = BaseUnit { exponents: [0, 0, 0, 0, 1, 0, 0, 0], factor: 1.0, offset: 0.0 };
const CELSIUS: BaseUnit = BaseUnit { offset: 273.15, ..KELVIN };
const WATT: BaseUnit = BaseUnit { exponents: [1, 2, -3, 0, 0, 0, 0, 0], factor: 1.0, offset: 0.0 };
const KILOWATT: BaseUnit = BaseUnit { factor: 1000.0, ..WATT };

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::celsius_to_kelvin(Kind::Real(Some(CELSIUS)), Kind::Real(Some(KELVIN)), -40.0, 233.15)]
#[case::kilowatt_to_watt(Kind::Real(Some(KILOWATT)), Kind::Real(Some(WATT)), 1.25, 1250.0)]
#[case::untyped_source(Kind::Real(None), Kind::Real(Some(CELSIUS)), 21.0, 21.0)]
#[case::untyped_target(Kind::Real(Some(WATT)), Kind::Real(None), 21.0, 21.0)]
#[case::integer(Kind::Integer, Kind::Integer, 17.0, 17.0)]
#[case::boolean(Kind::Boolean, Kind::Boolean, 1.0, 1.0)]
fn conversion_respects_dimensions(#[case] source: Kind, #[case] target: Kind, #[case] input: f64, #[case] expected: f64) -> Result<(), Failure> {
    let (scale, shift) = source.conversion(target).ok_or(Failure::Missing(Missing::CompatibleConversion))?;
    assert_abs_diff_eq!(scale.mul_add(input, shift), expected, epsilon = 1.0e-10);
    Ok(())
}

#[rstest]
#[case::dimension(Kind::Real(Some(KELVIN)), Kind::Real(Some(WATT)))]
#[case::source_zero(Kind::Real(Some(BaseUnit { factor: 0.0, ..WATT })), Kind::Real(Some(WATT)))]
#[case::target_zero(Kind::Real(Some(WATT)), Kind::Real(Some(BaseUnit { factor: 0.0, ..WATT })))]
#[case::nan(Kind::Real(Some(BaseUnit { factor: f64::NAN, ..WATT })), Kind::Real(Some(WATT)))]
#[case::offset(Kind::Real(Some(BaseUnit { offset: f64::INFINITY, ..WATT })), Kind::Real(Some(WATT)))]
#[case::integer_real(Kind::Integer, Kind::Real(None))]
#[case::boolean_integer(Kind::Boolean, Kind::Integer)]
fn conversion_rejects_incompatible_or_undefined_affine_maps(#[case] source: Kind, #[case] target: Kind) {
    assert_eq!(source.conversion(target), None);
}

#[property_test]
fn affine_conversions_round_trip(
    #[strategy = 0.01_f64..100.0] from_factor: f64,
    #[strategy = 0.01_f64..100.0] to_factor: f64,
    #[strategy = -300.0_f64..300.0] from_offset: f64,
    #[strategy = -300.0_f64..300.0] to_offset: f64,
    #[strategy = -1000.0_f64..1000.0] value: f64,
) -> Result<(), proptest::test_runner::TestCaseError> {
    let from = Kind::Real(Some(BaseUnit { factor: from_factor, offset: from_offset, ..KELVIN }));
    let to = Kind::Real(Some(BaseUnit { factor: to_factor, offset: to_offset, ..KELVIN }));
    let (scale, shift) = from.conversion(to).ok_or(Failure::Missing(Missing::ForwardAffineConversion))?;
    let (inverse, translation) = to.conversion(from).ok_or(Failure::Missing(Missing::InverseAffineConversion))?;
    let converted = scale.mul_add(value, shift);
    prop_assert!((to_factor.mul_add(converted, to_offset) - from_factor.mul_add(value, from_offset)).abs() < 1.0e-8);
    prop_assert!((inverse.mul_add(converted, translation) - value).abs() < 1.0e-8);
    Ok(())
}

#[rstest]
#[case::decreasing(&[1.0, 0.0], &[1])]
#[case::duplicate(&[0.0, 1.0, 1.0], &[2])]
#[case::nan_first(&[f64::NAN, 1.0], &[0])]
#[case::nan_later(&[0.0, f64::NAN], &[1])]
#[case::infinite_first(&[f64::NEG_INFINITY, 0.0], &[0])]
#[case::infinite_later(&[0.0, f64::INFINITY], &[1])]
#[case::multiple(&[1.0, 0.0, 0.0, 2.0], &[1, 2])]
fn grid_reports_every_invalid_instant(#[case] instants: &[f64], #[case] indices: &[usize]) -> Result<(), Failure> {
    let times = NEVec::try_from_vec(instants.iter().copied().map(Time::new::<second>).collect()).ok_or(Failure::EmptyGrid)?;
    let refused = Grid::try_new(times);
    assert_matches!(refused, Err(DynamicsError::Instants { instants: invalid }) if invalid.iter().map(|(index, _)| *index).eq(indices.iter().copied()));
    Ok(())
}
