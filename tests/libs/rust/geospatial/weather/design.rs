use core::iter;

use approx::assert_abs_diff_eq;
use jiff::civil;
use rasm_weather::{Edition, Hour, Hours, computed, profile};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::f64::{Angle, Pressure, Ratio, TemperatureInterval, ThermodynamicTemperature, Velocity};
use uom::si::pressure::pascal;
use uom::si::ratio::ratio;
use uom::si::temperature_interval::kelvin;
use uom::si::thermodynamic_temperature::degree_celsius;
use uom::si::velocity::meter_per_second;

use crate::climate::{Failure, Missing, place, reading};

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        .try_collect::<Vec<_>>()?;
    let identified = computed(&Hours::try_new(place(40.0)?, records)?, "Reference years".to_owned(), Ratio::new::<ratio>(0.01))?;
    let annual = identified.extremes.dry_bulb;
    assert_eq!(annual.mean.map(|temperature| temperature.map(|value| value.get::<degree_celsius>())), [Some(32.0), Some(-8.0)]);
    assert_abs_diff_eq!(annual.deviation[0].ok_or(Failure::Missing(Missing::Deviation))?.get::<kelvin>(), 2.0, epsilon = 1.0e-9);
    assert_abs_diff_eq!(annual.deviation[1].ok_or(Failure::Missing(Missing::Deviation))?.get::<kelvin>(), 4.0, epsilon = 1.0e-9);
    let return_levels = [
        [33.438_890_404_346_37, -10.877_780_808_692_728],
        [34.609_101_998_321_194, -13.218_203_996_642_384],
        [35.731_597_054_343_89, -15.463_194_108_687_77],
        [37.184_551_765_313_79, -18.369_103_530_627_59],
    ];
    iter::zip(annual.returns, return_levels).try_for_each(|(got, expected)| -> Result<(), Failure> {
        let [high, low] = got;
        assert_abs_diff_eq!(high.ok_or(Failure::Missing(Missing::ReturnLevel))?.get::<degree_celsius>(), expected[0], epsilon = 1.0e-9);
        assert_abs_diff_eq!(low.ok_or(Failure::Missing(Missing::ReturnLevel))?.get::<degree_celsius>(), expected[1], epsilon = 1.0e-9);
        Ok(())
    })?;
    assert_eq!((identified.heating.month, identified.cooling.month, identified.source, identified.edition), (Some(1), Some(7), "Reference years".to_owned(), Edition::Ashrae2021 { shielding: None }));
    Ok(())
}

#[rstest]
#[case::empty(vec![], [None, None])]
#[case::single_year(vec![(Some(11.0), 0), (Some(21.0), 1)], [Some(21.0), Some(11.0)])]
#[case::missing_dry_bulb(vec![(None, 0)], [None, None])]
fn design_without_multiple_years_returns_no_sample_deviation_or_recurrence(#[case] temperatures: Vec<(Option<f64>, i8)>, #[case] expected: [Option<f64>; 2]) -> Result<(), Failure> {
    let records = temperatures.into_iter().map(|(temperature, start)| reading(civil::Date::new(2024, 1, 1)?, start, 1, temperature)).try_collect::<Vec<_>>()?;
    let design = computed(&Hours::try_new(place(40.0)?, records)?, "Incomplete observations".to_owned(), Ratio::new::<ratio>(0.01))?;
    assert_eq!(design.extremes.dry_bulb.mean.map(|temperature| temperature.map(|value| value.get::<degree_celsius>())), expected);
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
        .try_collect::<Vec<_>>()?;
    let design = computed(&Hours::try_new(place(40.0)?, records)?, "Observations".to_owned(), Ratio::new::<ratio>(1.0))?;
    assert_eq!((design.heating.month, design.cooling.month), (Some(1), Some(7)));
    assert_abs_diff_eq!(design.cooling.range.ok_or(Failure::Missing(Missing::DailyRange))?.get::<kelvin>(), 10.0, epsilon = 1.0e-9);
    assert_eq!(design.heating.dry_bulb, [Some(ThermodynamicTemperature::new::<degree_celsius>(0.0)); 2]);
    assert_eq!(design.cooling.dry_bulb, [(Some(ThermodynamicTemperature::new::<degree_celsius>(32.0)), None); 3]);
    let (speed, direction) = design.cooling.coincident;
    assert_abs_diff_eq!(speed.ok_or(Failure::Missing(Missing::WindSpeed))?.get::<meter_per_second>(), 7.0, epsilon = 1.0e-9);
    let bearing = direction.ok_or(Failure::Missing(Missing::WindBearing))?.get::<degree>();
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
        .try_collect::<Vec<_>>()?;
    let design = computed(&Hours::try_new(place(40.0)?, records)?, "Opposed winds".to_owned(), Ratio::new::<ratio>(1.0))?;
    assert_eq!(design.heating.coincident, (Some(Velocity::new::<meter_per_second>(5.0)), None));
    assert_eq!(design.cooling.coincident, (Some(Velocity::new::<meter_per_second>(5.0)), None));
    Ok(())
}

#[test]
fn design_heating_cooling_and_extreme_wind_percentiles_interpolate_inside_sample() -> Result<(), Failure> {
    let records = (1_i8..=41)
        .flat_map(|day| (0..=23).map(move |start| (day, start)))
        .chain((0_i8..=15).map(|start| (42, start)))
        .enumerate()
        .map(|(index, (day, start))| -> Result<_, Failure> {
            let index = f64::from(u16::try_from(index).map_err(|_| Failure::Missing(Missing::SampleIndex))?);
            let date = civil::Date::new(2024, 1, 1)?.checked_add(jiff::Span::new().days(i64::from(day - 1)))?;
            Ok(Hour { wind_speed: Some(Velocity::new::<meter_per_second>(0.01 * index)), ..reading(date, start, 1, Some(0.05_f64.mul_add(index, -20.0)))? })
        })
        .try_collect::<Vec<_>>()?;
    let design = computed(&Hours::try_new(place(40.0)?, records)?, "Linear sample".to_owned(), Ratio::new::<ratio>(0.0))?;
    iter::zip(design.heating.dry_bulb, [-19.833_266_666_666_667, -19.533_166_666_666_666]).try_for_each(|(actual, expected)| -> Result<(), Failure> {
        assert_abs_diff_eq!(actual.ok_or(Failure::Missing(Missing::Quantile))?.get::<degree_celsius>(), expected, epsilon = 1.0e-9);
        Ok(())
    })?;
    iter::zip(design.cooling.dry_bulb, [29.783_266_666_666_67, 29.483_166_666_666_676, 28.983]).try_for_each(|((actual, _), expected)| -> Result<(), Failure> {
        assert_abs_diff_eq!(actual.ok_or(Failure::Missing(Missing::Quantile))?.get::<degree_celsius>(), expected, epsilon = 1.0e-9);
        Ok(())
    })?;
    iter::zip(design.extremes.wind, [9.896_633_333_333_334, 9.746_583_333_333_334, 9.4965]).try_for_each(|(actual, expected)| -> Result<(), Failure> {
        assert_abs_diff_eq!(actual.ok_or(Failure::Missing(Missing::Quantile))?.get::<meter_per_second>(), expected, epsilon = 1.0e-9);
        Ok(())
    })?;
    Ok(())
}

#[test]
fn design_saturated_observations_have_identical_coincident_dry_wet_and_dew_point() -> Result<(), Failure> {
    let records = (0..3)
        .map(|start| -> Result<_, Failure> {
            Ok(Hour { relative_humidity: Some(Ratio::new::<ratio>(1.0)), pressure: Some(Pressure::new::<pascal>(101_325.0)), ..reading(civil::Date::new(2024, 7, 1)?, start, 1, Some(20.0))? })
        })
        .try_collect::<Vec<_>>()?;
    let design = computed(&Hours::try_new(place(40.0)?, records)?, "Saturated".to_owned(), Ratio::new::<ratio>(0.01))?;
    design.cooling.dry_bulb.into_iter().try_for_each(|(dry, wet)| -> Result<(), Failure> {
        assert_abs_diff_eq!(dry.ok_or(Failure::Missing(Missing::DryBulb))?.get::<degree_celsius>(), 20.0, epsilon = 1.0e-8);
        assert_abs_diff_eq!(wet.ok_or(Failure::Missing(Missing::WetBulb))?.get::<degree_celsius>(), 20.0, epsilon = 1.0e-8);
        Ok(())
    })?;
    design.cooling.wet_bulb.into_iter().try_for_each(|(wet, dry)| -> Result<(), Failure> {
        assert_abs_diff_eq!(wet.ok_or(Failure::Missing(Missing::WetBulb))?.get::<degree_celsius>(), 20.0, epsilon = 1.0e-8);
        assert_abs_diff_eq!(dry.ok_or(Failure::Missing(Missing::DryBulb))?.get::<degree_celsius>(), 20.0, epsilon = 1.0e-8);
        Ok(())
    })?;
    design.cooling.dehumidification.into_iter().try_for_each(|humidity| -> Result<(), Failure> {
        assert_abs_diff_eq!(humidity.dew_point.ok_or(Failure::Missing(Missing::DewPoint))?.get::<degree_celsius>(), 20.0, epsilon = 1.0e-8);
        assert_abs_diff_eq!(humidity.humidity_ratio.ok_or(Failure::Missing(Missing::HumidityRatio))?.get::<ratio>(), 0.014_70, epsilon = 2.0e-5);
        assert_abs_diff_eq!(humidity.dry_bulb.ok_or(Failure::Missing(Missing::DryBulb))?.get::<degree_celsius>(), 20.0, epsilon = 1.0e-8);
        Ok(())
    })?;
    design.cooling.enthalpy.into_iter().try_for_each(|(energy, dry)| -> Result<(), Failure> {
        assert_abs_diff_eq!(energy.ok_or(Failure::Missing(Missing::Enthalpy))?.value, 57_400.0, epsilon = 150.0);
        assert_abs_diff_eq!(dry.ok_or(Failure::Missing(Missing::DryBulb))?.get::<degree_celsius>(), 20.0, epsilon = 1.0e-8);
        Ok(())
    })?;
    Ok(())
}
