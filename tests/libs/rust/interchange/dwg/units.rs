use std::assert_matches;

use approx::assert_relative_eq;
use rasm_dwg::linework::{Projection, layers};
use rasm_dwg::{CadError, Unit};
use rstest::rstest;
use uom::si::f64::Length;
use uom::si::length::meter;

use crate::{Failure, mm_doc, tol};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::inches(1, Unit::Inches, 0.0254)]
#[case::feet(2, Unit::Feet, 0.3048)]
#[case::miles(3, Unit::Miles, 1609.344)]
#[case::millimeters(4, Unit::Millimeters, 1e-3)]
#[case::centimeters(5, Unit::Centimeters, 1e-2)]
#[case::meters(6, Unit::Meters, 1.0)]
#[case::kilometers(7, Unit::Kilometers, 1e3)]
#[case::microinches(8, Unit::Microinches, 2.54e-8)]
#[case::mils(9, Unit::Mils, 2.54e-5)]
#[case::yards(10, Unit::Yards, 0.9144)]
#[case::angstroms(11, Unit::Angstroms, 1e-10)]
#[case::nanometers(12, Unit::Nanometers, 1e-9)]
#[case::microns(13, Unit::Microns, 1e-6)]
#[case::decimeters(14, Unit::Decimeters, 0.1)]
#[case::dekameters(15, Unit::Dekameters, 10.0)]
#[case::hectometers(16, Unit::Hectometers, 100.0)]
#[case::gigameters(17, Unit::Gigameters, 1e9)]
#[case::astronomical_units(18, Unit::AstronomicalUnits, 149_597_870_700.0)]
#[case::light_years(19, Unit::LightYears, 9_460_730_472_580_800.0)]
#[case::parsecs(20, Unit::Parsecs, 3.085_677_581_491_367_3e16)]
#[case::us_survey_feet(21, Unit::UsSurveyFeet, 1200.0 / 3937.0)]
#[case::us_survey_inches(22, Unit::UsSurveyInches, 100.0 / 3937.0)]
#[case::us_survey_yards(23, Unit::UsSurveyYards, 3600.0 / 3937.0)]
#[case::us_survey_miles(24, Unit::UsSurveyMiles, 5280.0 * 1200.0 / 3937.0)]
fn all_24_insunits_codes_convert_to_exact_si_meters(#[case] code: i16, #[case] want_unit: Unit, #[case] meters: f64) -> Result<(), Failure> {
    assert_eq!(Unit::from_repr(code), Some(want_unit), "code {code}");
    assert_relative_eq!(Length::from(want_unit).get::<meter>(), meters, max_relative = 1e-12);
    let mut doc = mm_doc();
    doc.header.insertion_units = code;
    let (resolved, _) = layers(&mut doc, &Projection { tolerance: tol(1e-3)?, .. })?;
    assert_relative_eq!(resolved.get::<meter>(), meters, max_relative = 1e-12);
    Ok(())
}

#[rstest]
#[case::unitless_zero(0)]
#[case::negative(-1)]
#[case::above_24(25)]
#[case::min_i16(i16::MIN)]
#[case::max_i16(i16::MAX)]
fn invalid_insunits_codes_are_refused_unless_overridden(#[case] code: i16) -> Result<(), Failure> {
    let mut doc = mm_doc();
    doc.header.insertion_units = code;
    let got = layers(&mut doc, &Projection { tolerance: tol(1e-3)?, .. });
    assert_matches!(got, Err(errors) if matches!(errors.first(), CadError::Unit { code: found } if *found == code), "code {code}");
    let (overridden, _) = layers(&mut doc, &Projection { tolerance: tol(1e-3)?, unit: Some(Unit::Meters), .. })?;
    assert_relative_eq!(overridden.get::<meter>(), 1.0, max_relative = 1e-12);
    Ok(())
}
