use core::num::NonZero;

use proptest::prelude::*;
use proptest::property_test;
use rasm_drafting::notation::{self, Angular, Decimal, Denominator, DenominatorError, Grouping, Inches, Increment, IncrementError, Linear, Separator, Sign, Slope, Subdivision, Unit, Zeros};
use rasm_drawing::Visibility;
use rstest::rstest;
use uom::si::angle::{degree, radian};
use uom::si::f64::{Angle, Length, Ratio};
use uom::si::length::{inch, meter, millimeter};
use uom::si::ratio::ratio;

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn inc(mantissa: i64, scale: u32) -> Result<Increment, Failure> { Ok(Increment::try_new(rust_decimal::Decimal::new(mantissa, scale))?) }

fn denom(value: u16) -> Result<Denominator, Failure> { Ok(Denominator::try_new(NonZero::new(value).ok_or(Failure::Missing(Missing::NonZero))?)?) }

#[rstest]
#[case::midpoint_away_from_zero(2.5, 1, 0, Sign::Negative, "3")]
#[case::negative_midpoint_away(-2.5, 1, 0, Sign::Negative, "-3")]
#[case::negative_zero_drops_sign(-0.0001, 1, 1, Sign::Negative, "0")]
#[case::explicit_zero_drops_sign(0.0, 1, 1, Sign::Explicit, "0")]
#[case::explicit_positive_has_plus(3.25, 1, 2, Sign::Explicit, "+3.25")]
#[case::step_five_tenths(1.76, 5, 1, Sign::Negative, "2.0")]
fn decimal_rounds_midpoint_away_and_handles_zero_signs(#[case] value: f64, #[case] mantissa: i64, #[case] scale: u32, #[case] sign: Sign, #[case] want: &str) -> Result<(), Failure> {
    let fmt = Decimal { increment: inc(mantissa, scale)?, .. };
    assert_eq!(notation::decimal(&fmt, value, sign).to_string(), want);
    Ok(())
}

#[test]
fn decimal_formatting_honors_leading_trailing_separator_and_grouping() -> Result<(), Failure> {
    let grouped = Decimal { increment: inc(1, 2)?, separator: Separator::Comma, grouping: Some(Grouping::Space), .. };
    assert_eq!(notation::decimal(&grouped, 12_345.6, Sign::Negative).to_string(), "12\u{202f}345,60");

    let compact = Decimal { increment: inc(1, 2)?, leading: Visibility::Hidden, trailing: Visibility::Hidden, .. };
    assert_eq!(notation::decimal(&compact, 0.5, Sign::Negative).to_string(), ".5");
    assert_eq!(notation::decimal(&compact, 3.0, Sign::Negative).to_string(), "3");
    Ok(())
}

#[rstest]
#[case::carry_into_next_foot(11.968_75, 16, Some(Zeros { .. }), "1'-0\"")]
#[case::suppress_zero_inches(11.968_75, 16, Some(Zeros { feet: Visibility::Visible, inches: Visibility::Hidden }), "1'")]
#[case::suppress_zero_feet(6.5, 16, Some(Zeros { feet: Visibility::Hidden, inches: Visibility::Visible }), "6 1/2\"")]
#[case::fraction_only_under_one_inch(0.375, 16, Some(Zeros { feet: Visibility::Hidden, inches: Visibility::Visible }), "3/8\"")]
#[case::inches_only_no_feet(25.25, 16, None, "25 1/4\"")]
#[case::negative_imperial(-13.5, 8, Some(Zeros { .. }), "-1'-1 1/2\"")]
fn imperial_fractional_linear_handles_carry_reduction_and_zero_suppression(#[case] inches_val: f64, #[case] parts: u16, #[case] feet: Option<Zeros>, #[case] want: &str) -> Result<(), Failure> {
    let style = Linear::Imperial { inches: Inches::Fractional(denom(parts)?), feet };
    assert_eq!(notation::linear(&style, Length::new::<inch>(inches_val), Sign::Negative).to_string(), want);
    Ok(())
}

#[test]
fn linear_decimal_and_imperial_decimal_format_with_units() -> Result<(), Failure> {
    let metric = Linear::Decimal { unit: Unit::<Length>::new::<meter>(), decimal: Decimal { increment: inc(1, 2)?, .. }, symbol: Visibility::Visible };
    assert_eq!(notation::linear(&metric, Length::new::<millimeter>(1250.0), Sign::Negative).to_string(), "1.25 m");

    let imp_dec = Linear::Imperial { inches: Inches::Decimal(Decimal { increment: inc(1, 1)?, .. }), feet: Some(Zeros { .. }) };
    assert_eq!(notation::linear(&imp_dec, Length::new::<inch>(11.96), Sign::Negative).to_string(), "1'-0\"");
    Ok(())
}

#[rstest]
#[case::dms_second_carry(59.0 / 60.0 + 59.9 / 3600.0, Subdivision::Second, "1°0′0″")]
#[case::dm_minute_carry(59.9 / 60.0, Subdivision::Minute, "1°0′")]
#[case::dms_exact(45.0 + 30.0 / 60.0 + 15.0 / 3600.0, Subdivision::Second, "45°30′15″")]
#[case::negative_dms(-(12.0 + 15.0 / 60.0), Subdivision::Minute, "-12°15′")]
fn angular_sexagesimal_carries_across_sixty_boundaries(#[case] degrees: f64, #[case] subdivision: Subdivision, #[case] want: &str) -> Result<(), Failure> {
    let style = Angular::Sexagesimal { subdivision, decimal: Decimal { increment: inc(1, 0)?, .. } };
    assert_eq!(notation::angular(&style, Angle::new::<degree>(degrees), Sign::Negative).to_string(), want);
    Ok(())
}

#[test]
fn angular_decimal_spaces_radians_but_not_degrees() -> Result<(), Failure> {
    let deg_style = Angular::Decimal { unit: Unit::<Angle>::new::<degree>(), decimal: Decimal { increment: inc(1, 1)?, .. } };
    assert_eq!(notation::angular(&deg_style, Angle::new::<degree>(30.0), Sign::Negative).to_string(), "30.0°");

    let rad_style = Angular::Decimal { unit: Unit::<Angle>::new::<radian>(), decimal: Decimal { increment: inc(1, 2)?, .. } };
    assert_eq!(notation::angular(&rad_style, Angle::new::<radian>(1.5), Sign::Negative).to_string(), "1.50 rad");
    Ok(())
}

#[rstest]
#[case::north_east(45.0, "N 45° E")]
#[case::south_east(135.0, "S 45° E")]
#[case::south_west(225.0, "S 45° W")]
#[case::north_west(315.0, "N 45° W")]
#[case::negative_wrap(-45.0, "N 45° W")]
#[case::over_full_turn(405.0, "N 45° E")]
#[case::due_north(0.0, "N 0° E")]
#[case::due_east(90.0, "S 90° E")]
#[case::due_south(180.0, "S 0° W")]
#[case::due_west(270.0, "N 90° W")]
fn bearing_reduces_all_quadrants_and_wraparound(#[case] azimuth_deg: f64, #[case] want: &str) -> Result<(), Failure> {
    let style = Angular::Decimal { unit: Unit::<Angle>::new::<degree>(), decimal: Decimal { increment: inc(1, 0)?, .. } };
    assert_eq!(notation::bearing(&style, Angle::new::<degree>(azimuth_deg)).to_string(), want);
    Ok(())
}

#[rstest]
#[case::ratio_half(0, 1, 0, 0.5, "1:2")]
#[case::percent_five(1, 1, 1, 0.05, "5.0%")]
#[case::pitch_3_in_12(2, 1, 0, 0.25, "3:12")]
fn slope_formats_ratio_percent_and_pitch(#[case] kind: u8, #[case] mantissa: i64, #[case] scale: u32, #[case] grade: f64, #[case] want: &str) -> Result<(), Failure> {
    let digits = Decimal { increment: inc(mantissa, scale)?, .. };
    let style = match kind {
        0 => Slope::Ratio(digits),
        1 => Slope::Percent(digits),
        _ => Slope::Pitch { run: const { NonZero::new(12).unwrap() }, decimal: digits },
    };
    assert_eq!(notation::slope(&style, Ratio::new::<ratio>(grade)).to_string(), want);
    Ok(())
}

#[test]
fn increment_and_denominator_refuse_invalid_values() {
    assert_eq!(Increment::try_new(rust_decimal::Decimal::ZERO), Err(IncrementError::PredicateViolated));
    assert_eq!(Increment::try_new(rust_decimal::Decimal::new(-1, 1)), Err(IncrementError::PredicateViolated));
    let three = const { NonZero::new(3).unwrap() };
    let six = const { NonZero::new(6).unwrap() };
    assert_eq!(Denominator::try_new(three), Err(DenominatorError::PredicateViolated));
    assert_eq!(Denominator::try_new(six), Err(DenominatorError::PredicateViolated));
}

#[property_test]
fn linear_decimal_parses_back_within_half_increment(#[strategy = -10_000.0_f64..10_000.0] value: f64) -> Result<(), TestCaseError> {
    let style = Linear::Decimal {
        unit: Unit::<Length>::new::<millimeter>(),
        decimal: Decimal { increment: inc(5, 2).map_err(|error| TestCaseError::fail(error.to_string()))?, .. },
        symbol: Visibility::Hidden,
    };
    let formatted = notation::linear(&style, Length::new::<millimeter>(value), Sign::Negative).to_string();
    let parsed: f64 = formatted.parse().map_err(|error: core::num::ParseFloatError| TestCaseError::fail(error.to_string()))?;
    prop_assert!((parsed - value).abs() <= 0.025 + 1.0e-9, "{value} rendered {formatted}, > half the 0.05 mm increment");
    Ok(())
}

#[property_test]
fn sexagesimal_seconds_parse_back_within_half_second(#[strategy = -359.0_f64..359.0] degrees: f64) -> Result<(), TestCaseError> {
    let style = Angular::Sexagesimal { subdivision: Subdivision::Second, decimal: Decimal { increment: inc(1, 0).map_err(|error| TestCaseError::fail(error.to_string()))?, .. } };
    let formatted = notation::angular(&style, Angle::new::<degree>(degrees), Sign::Negative).to_string();
    let unsigned = formatted.strip_prefix('-');
    let magnitude = unsigned.unwrap_or(&formatted);
    let values = magnitude.split_terminator(['°', '′', '″']).map(str::parse::<f64>).try_collect::<Vec<_>>().map_err(|error| TestCaseError::fail(error.to_string()))?;
    let [whole, minutes, seconds] = <[_; 3]>::try_from(values).map_err(|_| TestCaseError::fail(formatted.clone()))?;
    prop_assert!((0.0..60.0).contains(&minutes) && (0.0..60.0).contains(&seconds), "uncarried sexagesimal: {formatted}");
    let parsed = whole + minutes / 60.0 + seconds / 3600.0;
    let parsed = if unsigned.is_some() { -parsed } else { parsed };
    prop_assert!((parsed - degrees).abs() <= 0.5 / 3600.0 + 1.0e-10, "{degrees} rendered {formatted} ({parsed})");
    Ok(())
}

#[property_test]
fn imperial_fraction_round_trip_stays_within_half_sixteenth_inch(#[strategy = -1_000.0_f64..1_000.0] inches: f64) -> Result<(), TestCaseError> {
    let style = Linear::Imperial { inches: Inches::Fractional(denom(16).map_err(|error| TestCaseError::fail(error.to_string()))?), feet: Some(Zeros { .. }) };
    let formatted = notation::linear(&style, Length::new::<inch>(inches), Sign::Negative).to_string();
    let unsigned = formatted.strip_prefix('-');
    let (feet, rest) = unsigned.unwrap_or(&formatted).split_once("'-").ok_or_else(|| TestCaseError::fail(format!("invalid imperial feet: {formatted}")))?;
    let rest = rest.strip_suffix('"').ok_or_else(|| TestCaseError::fail(format!("invalid inches: {formatted}")))?;
    let parse = |value: &str| value.parse::<f64>().map_err(|error| TestCaseError::fail(error.to_string()));
    let parts = rest.split_whitespace().collect::<Vec<_>>();
    let magnitude = match &parts {
        [whole] => parse(whole),
        [whole, fraction] => {
            let (numerator, denominator) = fraction.split_once('/').ok_or_else(|| TestCaseError::fail(formatted.clone()))?;
            let denominator = denominator.parse::<u16>().map_err(|error| TestCaseError::fail(error.to_string()))?;
            prop_assert!(denominator.is_power_of_two() && denominator <= 16, "invalid reduced fraction: {formatted}");
            let numerator = numerator.parse::<u16>().map_err(|error| TestCaseError::fail(error.to_string()))?;
            prop_assert!(!numerator.is_multiple_of(2) && numerator < denominator, "invalid reduced numerator: {formatted}");
            Ok(parse(whole)? + f64::from(numerator) / f64::from(denominator))
        }
        _ => Err(TestCaseError::fail(formatted.clone())),
    }?;
    prop_assert!((0.0..12.0).contains(&magnitude), "uncarried inches: {formatted}");
    let total = 12.0_f64.mul_add(parse(feet)?, magnitude);
    let parsed = if unsigned.is_some() { -total } else { total };
    prop_assert!((parsed - inches).abs() <= 1.0 / 32.0 + 1.0e-9, "{inches} inches rendered as {formatted}: {parsed}");
    Ok(())
}
