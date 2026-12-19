use core::panic::Location;

use approx::assert_abs_diff_eq;
use jiff::civil;
use rasm_weather::design::{Edition, computed, profile};
use rasm_weather::{Hour, Hours};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::f64::{Angle, Pressure, Ratio, TemperatureInterval, ThermodynamicTemperature, Velocity};
use uom::si::pressure::pascal;
use uom::si::ratio::ratio;
use uom::si::temperature_interval::kelvin;
use uom::si::thermodynamic_temperature::degree_celsius;
use uom::si::velocity::meter_per_second;

use crate::errors::Failure;
use crate::fixtures::{place, reading};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn celsius(temperature: Option<ThermodynamicTemperature>) -> Option<f64> { temperature.map(|value| value.get::<degree_celsius>()) }

#[test]
fn design_day_profile_matches_ashrae_fundamentals_table_6() {
    let got = profile(ThermodynamicTemperature::new::<degree_celsius>(40.0), TemperatureInterval::new::<kelvin>(20.0)).map(|temperature| temperature.get::<degree_celsius>());
    let expected = [22.4, 21.6, 21.0, 20.4, 20.0, 20.4, 21.8, 25.2, 29.0, 32.4, 35.4, 37.4, 39.0, 40.0, 40.0, 38.8, 37.2, 35.2, 32.2, 30.0, 28.2, 26.4, 25.0, 23.6];
    assert_abs_diff_eq!(got.as_slice(), expected.as_slice(), epsilon = 1.0e-9);
    assert_abs_diff_eq!(got.iter().sum::<f64>(), 702.6, epsilon = 1.0e-9);
}

#[test]
fn design_day_zero_range_is_constant() {
    let got = profile(ThermodynamicTemperature::new::<degree_celsius>(17.0), TemperatureInterval::new::<kelvin>(0.0));
    assert_eq!(got, [ThermodynamicTemperature::new::<degree_celsius>(17.0); 24]);
}

#[test]
fn design_returns_gumbel_levels_of_annual_maxima_and_minima() -> Result<(), Failure> {
    let records = [(2020, -4.0, 30.0), (2021, -8.0, 32.0), (2022, -12.0, 34.0)]
        .into_iter()
        .flat_map(|(year, low, high)| [(year, 1, low), (year, 7, high)])
        .map(|(year, month, temperature)| reading(civil::Date::new(year, month, 1)?, 0, 1, Some(temperature)))
        .collect::<Result<Vec<_>, _>>()?;
    let identified = computed(&Hours::try_new(place(40.0, 0.0, 0.0)?, records)?, "Reference years".to_owned(), Ratio::new::<ratio>(0.01))?;
    let annual = identified.extremes.dry_bulb;
    assert_eq!(annual.mean.map(celsius), [Some(32.0), Some(-8.0)]);
    assert_abs_diff_eq!(annual.deviation.map(|deviation| deviation.map(|value| value.get::<kelvin>())), [Some(2.0), Some(4.0)], epsilon = 1.0e-9);
    let return_levels = [[33.438_890_404_346_37, -10.877_780_808_692_728], [34.609_101_998_321_194, -13.218_203_996_642_384], [35.731_597_054_343_89, -15.463_194_108_687_77], [
        37.184_551_765_313_79,
        -18.369_103_530_627_59,
    ]];
    assert_abs_diff_eq!(annual.returns.map(|pair| pair.map(celsius)), return_levels.map(|pair| pair.map(Some)), epsilon = 1.0e-9);
    assert_eq!((identified.heating.month, identified.cooling.month, identified.source, identified.edition), (Some(1), Some(7), "Reference years".to_owned(), Edition::Ashrae2021 { shielding: None }));
    Ok(())
}

#[rstest]
#[case::empty(vec![], [None, None])]
#[case::single_year(vec![(Some(11.0), 0), (Some(21.0), 1)], [Some(21.0), Some(11.0)])]
#[case::missing_dry_bulb(vec![(None, 0)], [None, None])]
fn design_without_multiple_years_returns_no_sample_deviation_or_recurrence(#[case] temperatures: Vec<(Option<f64>, i8)>, #[case] expected: [Option<f64>; 2]) -> Result<(), Failure> {
    let records = temperatures.into_iter().map(|(temperature, start)| reading(civil::Date::new(2024, 1, 1)?, start, 1, temperature)).collect::<Result<Vec<_>, _>>()?;
    let design = computed(&Hours::try_new(place(40.0, 0.0, 0.0)?, records)?, "Incomplete observations".to_owned(), Ratio::new::<ratio>(0.01))?;
    assert_eq!(design.extremes.dry_bulb.mean.map(celsius), expected);
    assert_eq!(design.extremes.dry_bulb.deviation, [None; 2]);
    assert_eq!(design.extremes.dry_bulb.returns, [[None; 2]; 4]);
    assert_eq!(design.heating.humidification.map(|condition| (condition.dew_point, condition.humidity_ratio, condition.dry_bulb)), [(None, None, None); 2]);
    assert_eq!(design.cooling.wet_bulb, [(None, None); 3]);
    assert_eq!(design.cooling.enthalpy, [(None, None); 3]);
    assert_eq!(design.extremes.wind, [None; 3]);
    Ok(())
}

#[test]
fn design_identifies_hot_month_range_and_wraps_coincident_wind_bearing() -> Result<(), Failure> {
    let records = [(1, 1, 0, 0.0, 350.0, 2.0), (1, 1, 1, 4.0, 10.0, 4.0), (7, 1, 0, 20.0, 350.0, 6.0), (7, 1, 1, 32.0, 10.0, 8.0), (7, 2, 0, 22.0, 350.0, 10.0), (7, 2, 1, 30.0, 10.0, 12.0)]
        .into_iter()
        .map(|(month, day, start, temperature, direction, speed)| -> Result<_, Failure> {
            Ok(Hour {
                wind_speed: Some(Velocity::new::<meter_per_second>(speed)),
                wind_direction: Some(Angle::new::<degree>(direction)),
                ..reading(civil::Date::new(2024, month, day)?, start, 1, Some(temperature))?
            })
        })
        .collect::<Result<Vec<_>, _>>()?;
    let design = computed(&Hours::try_new(place(40.0, 0.0, 0.0)?, records)?, "Observations".to_owned(), Ratio::new::<ratio>(1.0))?;
    assert_eq!((design.heating.month, design.cooling.month), (Some(1), Some(7)));
    assert_abs_diff_eq!(design.cooling.range.ok_or(Location::caller())?.get::<kelvin>(), 10.0, epsilon = 1.0e-9);
    assert_eq!(design.heating.dry_bulb, [Some(ThermodynamicTemperature::new::<degree_celsius>(0.0)); 2]);
    assert_eq!(design.cooling.dry_bulb, [(Some(ThermodynamicTemperature::new::<degree_celsius>(32.0)), None); 3]);
    let (speed, direction) = design.cooling.coincident;
    assert_abs_diff_eq!(speed.ok_or(Location::caller())?.get::<meter_per_second>(), 7.0, epsilon = 1.0e-9);
    let bearing = direction.ok_or(Location::caller())?.get::<degree>();
    assert_abs_diff_eq!(bearing.min(360.0 - bearing), 0.0, epsilon = 1.0e-9);
    assert_eq!(design.extremes.wind, [Some(Velocity::new::<meter_per_second>(12.0)); 3]);
    Ok(())
}

#[test]
fn design_rejects_undefined_resultant_of_opposed_coincident_winds() -> Result<(), Failure> {
    let records = [(0, 0.0), (1, 180.0)]
        .into_iter()
        .map(|(start, direction)| -> Result<_, Failure> {
            Ok(Hour {
                wind_direction: Some(Angle::new::<degree>(direction)),
                wind_speed: Some(Velocity::new::<meter_per_second>(5.0)),
                ..reading(civil::Date::new(2024, 7, 1)?, start, 1, Some(25.0))?
            })
        })
        .collect::<Result<Vec<_>, _>>()?;
    let design = computed(&Hours::try_new(place(40.0, 0.0, 0.0)?, records)?, "Opposed winds".to_owned(), Ratio::new::<ratio>(1.0))?;
    assert_eq!(design.heating.coincident, (Some(Velocity::new::<meter_per_second>(5.0)), None));
    assert_eq!(design.cooling.coincident, (Some(Velocity::new::<meter_per_second>(5.0)), None));
    Ok(())
}

#[test]
fn design_heating_cooling_and_extreme_wind_percentiles_interpolate_inside_sample() -> Result<(), Failure> {
    let records = (0_u16..1000)
        .map(|index| -> Result<_, Failure> {
            let date = civil::date(2024, 1, 1).checked_add(jiff::Span::new().days(i64::from(index / 24)))?;
            let start = i8::try_from(index % 24)?;
            let observation = f64::from(index);
            Ok(Hour { wind_speed: Some(Velocity::new::<meter_per_second>(0.01 * observation)), ..reading(date, start, 1, Some(0.05_f64.mul_add(observation, -20.0)))? })
        })
        .collect::<Result<Vec<_>, _>>()?;
    let design = computed(&Hours::try_new(place(40.0, 0.0, 0.0)?, records)?, "Linear sample".to_owned(), Ratio::new::<ratio>(0.0))?;
    let heating = design.heating.dry_bulb.map(celsius);
    let cooling = design.cooling.dry_bulb.map(|(temperature, _)| celsius(temperature));
    let wind = design.extremes.wind.map(|speed| speed.map(|value| value.get::<meter_per_second>()));
    assert_abs_diff_eq!(heating, [-19.833_266_666_666_667, -19.533_166_666_666_666].map(Some), epsilon = 1.0e-9);
    assert_abs_diff_eq!(cooling, [29.783_266_666_666_67, 29.483_166_666_666_676, 28.983].map(Some), epsilon = 1.0e-9);
    assert_abs_diff_eq!(wind, [9.896_633_333_333_334, 9.746_583_333_333_334, 9.4965].map(Some), epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn design_saturated_observations_have_identical_coincident_dry_wet_and_dew_point() -> Result<(), Failure> {
    let records = (0..3)
        .map(|start| -> Result<_, Failure> {
            Ok(Hour { relative_humidity: Some(Ratio::new::<ratio>(1.0)), pressure: Some(Pressure::new::<pascal>(101_325.0)), ..reading(civil::Date::new(2024, 7, 1)?, start, 1, Some(20.0))? })
        })
        .collect::<Result<Vec<_>, _>>()?;
    let design = computed(&Hours::try_new(place(40.0, 0.0, 0.0)?, records)?, "Saturated".to_owned(), Ratio::new::<ratio>(0.01))?;
    let saturated = [[Some(20.0); 2]; 3];
    let coincident = |(first, second)| [celsius(first), celsius(second)];
    let dryness = design.cooling.dry_bulb.map(coincident);
    let wetness = design.cooling.wet_bulb.map(coincident);
    let dew_points = design.cooling.dehumidification.map(|humidity| [celsius(humidity.dew_point), celsius(humidity.dry_bulb)]);
    let humidity_ratios = design.cooling.dehumidification.map(|humidity| humidity.humidity_ratio.map(|value| value.get::<ratio>()));
    let enthalpy = design.cooling.enthalpy.map(|(energy, _)| energy.map(|value| value.value));
    let enthalpy_dry_bulb = design.cooling.enthalpy.map(|(_, dry)| celsius(dry));
    assert_abs_diff_eq!(dryness, saturated, epsilon = 1.0e-8);
    assert_abs_diff_eq!(wetness, saturated, epsilon = 1.0e-8);
    assert_abs_diff_eq!(dew_points, saturated, epsilon = 1.0e-8);
    assert_abs_diff_eq!(humidity_ratios, [Some(0.014_70); 3], epsilon = 2.0e-5);
    assert_abs_diff_eq!(enthalpy, [Some(57_400.0); 3], epsilon = 150.0);
    assert_abs_diff_eq!(enthalpy_dry_bulb, [Some(20.0); 3], epsilon = 1.0e-8);
    Ok(())
}
