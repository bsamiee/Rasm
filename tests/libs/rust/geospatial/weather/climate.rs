use core::assert_matches;
use core::num::NonZero;
use core::range::Range;

use approx::assert_abs_diff_eq;
use jiff::tz::TimeZone;
use jiff::{SignedDuration, civil};
use proptest::{prop_assert, property_test};
use rasm_site::{Elevation, ElevationError, Place, Position, SiteError};
use rasm_weather::epw::{Day, Kind};
use rasm_weather::{Defect, DegreeDayMethod, DegreeDays, Hour, Hours, Profile, Refusal, Statistic, Terrain, WeatherError, degree_days, integral, rose, running_mean, summary, typical, wind};
use rstest::rstest;
use thermalcomfort::environment::{RunningMeanOutdoorTemperatureOptions, ScaleWindSpeedLogError};
use uom::si::angle::degree;
use uom::si::f64::{Angle, HeatFluxDensity, Length, Ratio, ThermodynamicTemperature, Velocity};
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::length::meter;
use uom::si::ratio::ratio;
use uom::si::thermodynamic_temperature::degree_celsius;
use uom::si::time::hour;
use uom::si::velocity::meter_per_second;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(super) enum Missing {
    DailyRange,
    Deviation,
    DewPoint,
    DryBulb,
    Enthalpy,
    HumidityRatio,
    Quantile,
    ReturnLevel,
    SampleIndex,
    WetBulb,
    WindBearing,
    WindSpeed,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(super) enum Failure {
    #[error(transparent)]
    Site(#[from] SiteError),
    #[error(transparent)]
    Elevation(#[from] ElevationError),
    #[error(transparent)]
    Time(#[from] jiff::Error),
    #[error(transparent)]
    Weather(#[from] WeatherError),
    #[error("missing {0:?}")]
    Missing(Missing),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIXTURES]

pub(super) fn place(latitude: f64) -> Result<Place, Failure> {
    Ok(Place { position: Position::try_new(Angle::new::<degree>(latitude), Angle::new::<degree>(0.0))?, elevation: Elevation::try_new(Length::new::<meter>(0.0))?, zone: TimeZone::UTC })
}

pub(super) fn reading(date: civil::Date, start_hour: i8, duration_hours: i64, temperature: Option<f64>) -> Result<Hour, Failure> {
    let start = TimeZone::UTC.to_timestamp(date.at(start_hour, 0, 0, 0))?;
    Ok(Hour { interval: Range { start, end: start.checked_add(SignedDuration::from_hours(duration_hours))? }, dry_bulb: temperature.map(ThermodynamicTemperature::new::<degree_celsius>), .. })
}

fn series(readings: &[(i8, i8, i64, Option<f64>)]) -> Result<Hours, Failure> {
    let records = readings.iter().map(|&(day, start, duration, temperature)| reading(civil::Date::new(2024, 1, day)?, start, duration, temperature)).collect::<Result<Vec<_>, _>>()?;
    Ok(Hours::try_new(place(40.0)?, records)?)
}

// --- [SUMMARIES]

#[rstest]
#[case::weighted_mean(Statistic::Mean, 25.0)]
#[case::unweighted_sum(Statistic::Sum, 40.0 + 273.15)]
#[case::weighted_median(Statistic::Quantile(Ratio::new::<ratio>(0.5)), 30.0)]
#[case::minimum(Statistic::Quantile(Ratio::new::<ratio>(0.0)), 10.0)]
#[case::maximum(Statistic::Quantile(Ratio::new::<ratio>(1.0)), 30.0)]
fn summaries_weight_by_duration_and_skip_missing(#[case] statistic: Statistic, #[case] expected: f64) -> Result<(), Failure> {
    let hours = series(&[(1, 0, 1, Some(10.0)), (1, 1, 3, Some(30.0)), (1, 4, 2, None), (2, 0, 1, None), (3, 0, 1, Some(99.0))])?;
    let got = summary(&hours, |date, _| (date.day() != 3).then_some(date.day()), |record| record.dry_bulb, statistic)?;
    assert_eq!(got.keys().copied().collect::<Vec<_>>(), vec![1]);
    assert_abs_diff_eq!(got[&1].get::<degree_celsius>(), expected, epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::below(-0.01)]
#[case::above(1.01)]
#[case::infinite(f64::INFINITY)]
#[case::nan(f64::NAN)]
fn summary_refuses_quantiles_outside_closed_probability_interval(#[case] probability: f64) -> Result<(), Failure> {
    let hours = series(&[])?;
    let got = summary(&hours, |_, _| Some(()), |record| record.dry_bulb, Statistic::Quantile(Ratio::new::<ratio>(probability)));
    assert_matches!(got, Err(WeatherError::Refused { refusals }) if matches!(refusals.as_ref(), [Refusal::Quantile(value)] if value.value.total_cmp(&probability).is_eq()));
    Ok(())
}

#[test]
fn summary_rejects_nonfinite_values_returned_by_field_selector() -> Result<(), Failure> {
    let hours = series(&[(1, 0, 1, Some(10.0)), (1, 1, 1, Some(20.0))])?;
    let got = summary(&hours, |_, _| Some(()), |_| Some(Ratio::new::<ratio>(f64::INFINITY)), Statistic::Mean);
    let expected = [Refusal::Hour { index: 0, defect: Defect::NonFinite }, Refusal::Hour { index: 1, defect: Defect::NonFinite }];
    assert_matches!(got, Err(WeatherError::Refused { refusals }) if refusals.as_ref() == &expected);
    Ok(())
}

#[test]
fn integral_multiplies_intensity_by_seconds_of_coverage() -> Result<(), Failure> {
    let records = [(1, 0, 1, Some(100.0)), (1, 1, 2, Some(250.0)), (1, 3, 1, None), (2, 0, 1, Some(80.0))]
        .into_iter()
        .map(|(day, start, duration, intensity)| {
            Ok(Hour { global_irradiance: intensity.map(HeatFluxDensity::new::<watt_per_square_meter>), ..reading(civil::Date::new(2024, 1, day)?, start, duration, None)? })
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    let got = integral(&Hours::try_new(place(40.0)?, records)?, |date, _| Some(date.day()), |record| record.global_irradiance)?;
    assert_eq!(got.keys().copied().collect::<Vec<_>>(), vec![1, 2]);
    assert_abs_diff_eq!(got[&1].value, 2_160_000.0, epsilon = 1.0e-8);
    assert_abs_diff_eq!(got[&2].value, 288_000.0, epsilon = 1.0e-8);
    Ok(())
}

// --- [DEGREE_DAYS]

#[rstest]
#[case::heating_mean(DegreeDays::Heating, DegreeDayMethod::MeanTemperature, 0.0)]
#[case::cooling_mean(DegreeDays::Cooling, DegreeDayMethod::MeanTemperature, 5.0)]
#[case::heating_integration(DegreeDays::Heating, DegreeDayMethod::Integration, 10.0)]
#[case::cooling_integration(DegreeDays::Cooling, DegreeDayMethod::Integration, 15.0)]
fn degree_days_distinguish_daily_mean_from_hourly_excess(#[case] kind: DegreeDays, #[case] method: DegreeDayMethod, #[case] degree_hours: f64) -> Result<(), Failure> {
    let hours = series(&[(1, 0, 1, Some(10.0)), (1, 1, 3, Some(25.0)), (2, 0, 4, None)])?;
    let got = degree_days(&hours, |date| (date.day() == 1).then_some(date.day()), ThermodynamicTemperature::new::<degree_celsius>(20.0), kind, method)?;
    assert_eq!(got.keys().copied().collect::<Vec<_>>(), vec![1]);
    assert_abs_diff_eq!(got[&1].value, degree_hours * 3600.0, epsilon = 1.0e-7);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config { cases: 32, ..proptest::test_runner::Config::default() })]
fn signed_difference_of_degree_hours_is_integrated_deviation_from_base(
    #[strategy = -20.0_f64..40.0] first: f64,
    #[strategy = -20.0_f64..40.0] second: f64,
    #[strategy = 0.0_f64..30.0] base: f64,
) -> Result<(), proptest::test_runner::TestCaseError> {
    let hours = series(&[(1, 0, 1, Some(first)), (1, 1, 3, Some(second)), (2, 0, 1, Some(base))])?;
    let base_temperature = ThermodynamicTemperature::new::<degree_celsius>(base);
    let integrated = |kind, method| degree_days(&hours, |_| Some(()), base_temperature, kind, method);
    let expected = base.mul_add(-4.0, second.mul_add(3.0, first)) * 3600.0;
    let mean_difference = integrated(DegreeDays::Cooling, DegreeDayMethod::MeanTemperature)?[&()].value - integrated(DegreeDays::Heating, DegreeDayMethod::MeanTemperature)?[&()].value;
    let hourly_difference = integrated(DegreeDays::Cooling, DegreeDayMethod::Integration)?[&()].value - integrated(DegreeDays::Heating, DegreeDayMethod::Integration)?[&()].value;
    prop_assert!((mean_difference - expected).abs() < 1.0e-7, "daily mean degree-hour difference {} vs {}", mean_difference, expected);
    prop_assert!((hourly_difference - expected).abs() < 1.0e-7, "integrated degree-hour difference {} vs {}", hourly_difference, expected);
    Ok(())
}

#[test]
fn daily_aggregation_refuses_missing_temperature_in_included_days() -> Result<(), Failure> {
    let hours = series(&[(1, 0, 1, Some(10.0)), (1, 1, 3, None), (2, 0, 1, None)])?;
    let expected = [Refusal::Hour { index: 1, defect: Defect::Incomplete }, Refusal::Hour { index: 2, defect: Defect::Incomplete }];
    let degree_days_result = degree_days(&hours, Some, ThermodynamicTemperature::new::<degree_celsius>(20.0), DegreeDays::Heating, DegreeDayMethod::Integration);
    let running_mean_result = running_mean(&hours, NonZero::<usize>::MIN, RunningMeanOutdoorTemperatureOptions::default());
    assert_matches!(degree_days_result, Err(WeatherError::Refused { refusals }) if refusals.as_ref() == &expected);
    assert_matches!(running_mean_result, Err(WeatherError::Refused { refusals }) if refusals.as_ref() == &expected);
    Ok(())
}

#[test]
fn degree_days_refuse_nonfinite_base() -> Result<(), Failure> {
    let hours = series(&[])?;
    let got = degree_days(&hours, Some, ThermodynamicTemperature::new::<degree_celsius>(f64::INFINITY), DegreeDays::Heating, DegreeDayMethod::MeanTemperature);
    assert_matches!(got, Err(WeatherError::Refused { refusals }) if matches!(refusals.as_ref(), [Refusal::Base(base)] if base.value.is_infinite()));
    Ok(())
}

// --- [RUNNING_MEAN]

#[rstest]
#[case::latest_only(0.0, 22.0)]
#[case::geometric(0.5, 18.0)]
#[case::equal_weights(1.0, 16.0)]
fn running_mean_uses_only_prior_consecutive_days_and_bounded_history(#[case] alpha: f64, #[case] third_day: f64) -> Result<(), Failure> {
    let hours = series(&[(1, 0, 1, Some(8.0)), (1, 1, 1, Some(12.0)), (2, 0, 1, Some(22.0)), (3, 0, 1, Some(28.0)), (5, 0, 1, Some(30.0)), (6, 0, 1, Some(18.0))])?;
    let got = running_mean(&hours, const { NonZero::new(2).unwrap() }, RunningMeanOutdoorTemperatureOptions { alpha, ..RunningMeanOutdoorTemperatureOptions::default() })?;
    assert_eq!(got.iter().map(|(date, _)| date.day()).collect::<Vec<_>>(), vec![2, 3, 6]);
    assert_abs_diff_eq!(got[0].1.get::<degree_celsius>(), 10.0, epsilon = 1.0e-9);
    assert_abs_diff_eq!(got[1].1.get::<degree_celsius>(), third_day, epsilon = 1.0e-9);
    assert_abs_diff_eq!(got[2].1.get::<degree_celsius>(), 30.0, epsilon = 1.0e-9);
    Ok(())
}

#[test]
fn running_mean_evicts_days_older_than_window() -> Result<(), Failure> {
    let hours = series(&[(1, 0, 1, Some(0.0)), (2, 0, 1, Some(10.0)), (3, 0, 1, Some(20.0)), (4, 0, 1, Some(30.0))])?;
    let got = running_mean(&hours, const { NonZero::new(2).unwrap() }, RunningMeanOutdoorTemperatureOptions { alpha: 1.0, ..RunningMeanOutdoorTemperatureOptions::default() })?;
    assert_eq!(got.iter().map(|(date, _)| date.day()).collect::<Vec<_>>(), vec![2, 3, 4]);
    assert_abs_diff_eq!(got[2].1.get::<degree_celsius>(), 15.0, epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::negative(-0.01)]
#[case::greater_than_one(1.01)]
#[case::nan(f64::NAN)]
fn running_mean_refuses_invalid_decay(#[case] alpha: f64) -> Result<(), Failure> {
    let hours = series(&[])?;
    let got = running_mean(&hours, NonZero::<usize>::MIN, RunningMeanOutdoorTemperatureOptions { alpha, ..RunningMeanOutdoorTemperatureOptions::default() });
    assert_matches!(got, Err(WeatherError::Refused { refusals }) if matches!(refusals.as_ref(), [Refusal::Alpha(value)] if value.total_cmp(&alpha).is_eq()));
    Ok(())
}

// --- [TYPICAL]

#[test]
fn typical_year_applies_fs_ranking_before_secondary_wind_selection() -> Result<(), Failure> {
    let records = (2020_i16..=2024)
        .zip([6.0, 5.0, 1.0, 9.0, 9.0])
        .flat_map(|(year, speed)| (1..=12).flat_map(move |month| (1..=7).map(move |day| (year, month, day, speed))))
        .map(|(year, month, day, speed)| {
            let value = f64::from((year - 2020) * 10 + i16::from(day));
            Ok(Hour {
                flags: Some(year.to_string()),
                global_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(value * 10.0)),
                relative_humidity: Some(Ratio::new::<ratio>(value / 100.0)),
                wind_speed: Some(Velocity::new::<meter_per_second>(speed)),
                ..reading(civil::Date::new(year, month, day)?, 0, 24, Some(value))?
            })
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    let (selected, _) = typical(&Hours::try_new(place(40.0)?, records)?, 2030)?;
    let rows: &[Hour] = selected.as_ref();
    assert_eq!(
        rows.iter().map(|record| (TimeZone::UTC.to_datetime(record.interval.start).date(), record.flags.as_deref())).collect::<Vec<_>>(),
        (1..=12).flat_map(|month| (1..=7).map(move |day| Ok((civil::Date::new(2030, month, day)?, Some("2021"))))).collect::<Result<Vec<_>, jiff::Error>>()?
    );
    Ok(())
}

#[test]
fn typical_year_breaks_identical_climate_and_wind_ties_by_earliest_candidate() -> Result<(), Failure> {
    let records = (2020..=2022)
        .flat_map(|year| (1..=12).map(move |month| (year, month)))
        .map(|(year, month)| {
            Ok(Hour {
                flags: Some(year.to_string()),
                global_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(170.0)),
                relative_humidity: Some(Ratio::new::<ratio>(0.6)),
                wind_speed: Some(Velocity::new::<meter_per_second>(5.0)),
                ..reading(civil::Date::new(year, month, 1)?, 0, 24, Some(18.0))?
            })
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    let (selected, _) = typical(&Hours::try_new(place(40.0)?, records)?, 2030)?;
    let rows: &[Hour] = selected.as_ref();
    assert_eq!(rows.iter().map(|record| record.flags.as_deref()).collect::<Vec<_>>(), [Some("2020"); 12]);
    Ok(())
}

#[rstest]
#[case::north(40.0, [(Kind::Extreme, 1), (Kind::Typical, 2), (Kind::Typical, 4), (Kind::Extreme, 8), (Kind::Typical, 7), (Kind::Typical, 10)])]
#[case::south(-40.0, [(Kind::Extreme, 6), (Kind::Typical, 7), (Kind::Typical, 10), (Kind::Extreme, 12), (Kind::Typical, 2), (Kind::Typical, 4)])]
fn typical_and_extreme_weeks_follow_hemisphere(#[case] latitude: f64, #[case] expected: [(Kind, i8); 6]) -> Result<(), Failure> {
    let records = (1_i8..=12)
        .zip([0.0, 1.0, 5.0, 6.0, 7.0, 10.0, 11.0, 12.0, 7.0, 6.0, 5.0, 2.0])
        .flat_map(|(month, temperature)| (1..=7).map(move |day| (month, day, temperature)))
        .map(|(month, day, temperature)| reading(civil::Date::new(2024, month, day)?, 0, 24, Some(temperature)))
        .collect::<Result<Vec<_>, _>>()?;
    let (_, periods) = typical(&Hours::try_new(place(latitude)?, records)?, 2030)?;
    assert_eq!(
        periods.iter().map(|period| (period.kind, period.days)).collect::<Vec<_>>(),
        expected.map(|(kind, month)| (kind, core::range::RangeInclusive { start: Day::Date { month, day: 1 }, last: Day::Date { month, day: 7 } }))
    );
    Ok(())
}

#[rstest]
#[case::leap(2028, true)]
#[case::nonleap(2029, false)]
fn typical_year_preserves_february_29_only_when_destination_has_it(#[case] year: i16, #[case] leap: bool) -> Result<(), Failure> {
    let records = (1..=12)
        .flat_map(|month| {
            (1..=match month {
                2 => 29,
                _ => 1,
            })
                .map(move |day| (month, day))
        })
        .map(|(month, day)| reading(civil::Date::new(2024, month, day)?, 0, 24, Some(f64::from(day))))
        .collect::<Result<Vec<_>, _>>()?;
    let (selected, _) = typical(&Hours::try_new(place(40.0)?, records)?, year)?;
    let rows: &[Hour] = selected.as_ref();
    assert_eq!(
        rows.iter().map(|record| TimeZone::UTC.to_datetime(record.interval.start).date()).collect::<Vec<_>>(),
        (1..=12)
            .flat_map(|month| (1..=match month {
                2 => 28 + i8::from(leap),
                _ => 1,
            })
                .map(move |day| civil::Date::new(year, month, day)))
            .collect::<Result<Vec<_>, _>>()?
    );
    Ok(())
}

#[test]
fn typical_year_reports_every_missing_month() -> Result<(), Failure> {
    let hours = series(&[(1, 0, 1, Some(10.0))])?;
    assert_matches!(typical(&hours, 2030), Err(WeatherError::Refused { refusals }) if refusals.as_ref().as_slice() == (2..=12).map(Refusal::Typical).collect::<Vec<_>>().as_slice());
    Ok(())
}

// --- [WIND_ROSE]

#[test]
fn rose_bins_duration_at_speed_and_direction_boundaries() -> Result<(), Failure> {
    let records = [
        (0, 1, Some(0.5), None),
        (1, 2, Some(1.0), Some(359.0)),
        (3, 3, Some(3.0), Some(45.0)),
        (6, 1, Some(12.0), Some(180.0)),
        (7, 2, Some(2.0), Some(270.0)),
        (9, 1, Some(4.0), None),
        (10, 1, None, Some(90.0)),
    ]
    .into_iter()
    .map(|(start, duration, speed, heading)| {
        Ok(Hour { wind_speed: speed.map(Velocity::new::<meter_per_second>), wind_direction: heading.map(Angle::new::<degree>), ..reading(civil::Date::new(2024, 1, 1)?, start, duration, None)? })
    })
    .collect::<Result<Vec<_>, Failure>>()?;
    let got = rose(&Hours::try_new(place(40.0)?, records)?, |_, _| Some(()), const { NonZero::new(4).unwrap() }, &[1.0, 3.0, 5.0].map(Velocity::new::<meter_per_second>))?;
    let wind_rose = &got[&()];
    assert_eq!(wind_rose.frequency.dim(), (4, 3));
    assert_abs_diff_eq!(wind_rose.calm.get::<hour>(), 1.0, epsilon = 1.0e-9);
    assert_eq!(wind_rose.frequency.iter().map(uom::si::f64::Time::get::<hour>).collect::<Vec<_>>(), vec![2.0, 0.0, 0.0, 0.0, 3.0, 0.0, 0.0, 0.0, 1.0, 2.0, 0.0, 0.0]);
    Ok(())
}

#[rstest]
#[case::empty(&[])]
#[case::zero(&[0.0, 1.0])]
#[case::negative(&[-1.0, 2.0])]
#[case::descending(&[2.0, 1.0])]
#[case::equal(&[1.0, 1.0])]
#[case::infinite_upper(&[1.0, f64::INFINITY])]
#[case::nan_upper(&[1.0, f64::NAN])]
fn rose_refuses_invalid_speed_edges(#[case] edges: &[f64]) -> Result<(), Failure> {
    let got = rose(&series(&[])?, |_, _| Some(()), NonZero::<u16>::MIN, &edges.iter().copied().map(Velocity::new::<meter_per_second>).collect::<Vec<_>>());
    assert_matches!(got, Err(WeatherError::Refused { refusals }) if refusals.as_ref() == &[Refusal::Edges]);
    Ok(())
}

// --- [WIND_PROFILE]

#[rstest]
#[case::country(Terrain::Country, 7.285_169_306_370_281)]
#[case::suburbs(Terrain::Suburbs, 5.834_330_083_568_092)]
#[case::city(Terrain::City, 4.251_203_455_263_731)]
#[case::ocean(Terrain::Ocean, 8.063_549_327_562_86)]
#[case::stated(Terrain::Stated { exponent: 0.25, thickness: Length::new::<meter>(400.0) }, 5.352_321_313_722_719)]
fn power_law_matches_ashrae_terrain_coefficients(#[case] site: Terrain, #[case] expected: f64) -> Result<(), Failure> {
    let speed = wind(Velocity::new::<meter_per_second>(6.0), Length::new::<meter>(10.0), Length::new::<meter>(40.0), Profile::Power { site, .. })?;
    assert_abs_diff_eq!(speed.get::<meter_per_second>(), expected, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn wind_power_profile_plateaus_at_boundary_layer_and_zero_exponent() -> Result<(), Failure> {
    let plateau = wind(Velocity::new::<meter_per_second>(6.0), Length::new::<meter>(500.0), Length::new::<meter>(500.0), Profile::Power { site: Terrain::City, station: Terrain::Ocean })?;
    assert_abs_diff_eq!(plateau.get::<meter_per_second>(), 6.0, epsilon = 1.0e-12);
    let speed = wind(
        Velocity::new::<meter_per_second>(6.0),
        Length::new::<meter>(1.0),
        Length::new::<meter>(10.0),
        Profile::Power { site: Terrain::Stated { exponent: 0.0, thickness: Length::new::<meter>(100.0) }, station: Terrain::Stated { exponent: 0.0, thickness: Length::new::<meter>(100.0) } },
    )?;
    assert_abs_diff_eq!(speed.get::<meter_per_second>(), 6.0, epsilon = 1.0e-12);
    Ok(())
}

#[test]
fn wind_power_accumulates_invalid_geometry_and_speed() {
    let speed = Velocity::new::<meter_per_second>(-1.0);
    let height = Length::new::<meter>(0.0);
    let thickness = Length::new::<meter>(-10.0);
    let got = wind(speed, height, height, Profile::Power { site: Terrain::Stated { exponent: 1.1, thickness }, .. });
    let expected = [Refusal::Speed(speed), Refusal::Height(height), Refusal::Height(height), Refusal::Terrain { exponent: 1.1, thickness }];
    assert_matches!(got, Err(WeatherError::Refused { refusals }) if refusals.as_ref() == &expected);
}

#[test]
fn logarithmic_profile_matches_oke_displaced_height_equation() -> Result<(), Failure> {
    let speed = wind(
        Velocity::new::<meter_per_second>(7.0),
        Length::new::<meter>(12.0),
        Length::new::<meter>(32.0),
        Profile::Logarithmic { roughness: Length::new::<meter>(0.5), displacement: Length::new::<meter>(2.0) },
    )?;
    assert_abs_diff_eq!(speed.get::<meter_per_second>(), 9.567_080_539_394_592, epsilon = 1.0e-10);
    Ok(())
}

#[test]
fn log_profile_rejects_target_below_displacement() {
    let got = wind(
        Velocity::new::<meter_per_second>(7.0),
        Length::new::<meter>(12.0),
        Length::new::<meter>(2.0),
        Profile::Logarithmic { roughness: Length::new::<meter>(0.5), displacement: Length::new::<meter>(2.0) },
    );
    assert_matches!(got, Err(WeatherError::Wind(ScaleWindSpeedLogError::TargetMinusDisplacementNotAboveRoughness)));
}
