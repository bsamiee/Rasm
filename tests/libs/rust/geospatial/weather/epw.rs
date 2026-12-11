use core::assert_matches;
use core::range::{Range, RangeInclusive};

use jiff::{SignedDuration, Timestamp, civil};
use proptest::{prop_assert_eq, property_test};
use rasm_site::Place;
use rasm_weather::epw::{self, Day, Epw, Keyword, Kind, Period, Station, Term};
use rasm_weather::{Annual, Ceiling, Edition, Hour, Hours, Malformed, Record, WeatherError};
use rstest::rstest;
use uom::si::angle::degree;
use uom::si::f64::{
    Angle, Frequency, HeatFluxDensity, Illuminance, Length, Luminance, MassDensity, Pressure, Ratio, SpecificHeatCapacity, TemperatureInterval, ThermalConductivity, ThermodynamicTemperature, Time,
    Velocity,
};
use uom::si::frequency::cycle_per_hour;
use uom::si::heat_flux_density::watt_per_square_meter;
use uom::si::illuminance::lux;
use uom::si::length::{centimeter, kilometer, meter, millimeter};
use uom::si::luminance::candela_per_square_meter;
use uom::si::mass_density::kilogram_per_cubic_meter;
use uom::si::pressure::pascal;
use uom::si::ratio::{percent, ratio};
use uom::si::specific_heat_capacity::joule_per_kilogram_kelvin;
use uom::si::temperature_interval;
use uom::si::thermal_conductivity::watt_per_meter_kelvin;
use uom::si::thermodynamic_temperature::degree_celsius;
use uom::si::time::{day, hour};
use uom::si::velocity::meter_per_second;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PRESENT: &str = "2019,1,1,1,60,A7,24.5,13.2,51,84900,101,902,311,482,610,127,32000,41000,23000,4567,270,3.7,8,5,12.5,1450,0,012345678,21,0.125,7,3,0.23,4.5,2";
const CHICAGO_ASHRAE_2009: &str = concat!(
    "1,Climate Design Data 2009 ASHRAE Handbook,,Heating,1,-20,-16.6,-25.7,0.4,-19.2,-22.1,0.5,-15.7,12.4,-3.5,11.4,-3.2,4.9,270,",
    "Cooling,7,10.5,33.3,23.7,31.6,23,30.1,22.1,25.5,31.2,24.5,29.6,23.5,28.1,5.2,230,23.8,19.2,28.9,22.9,18,27.7,21.9,17,26.5,79.2,31.4,75.1,29.6,70.9,28.2,617,",
    "Extremes,11.1,9.4,8.6,28.5,-23.7,35.9,4.5,1.9,-27,37.3,-29.6,38.4,-32.2,39.5,-35.5,40.9",
);
const MANNHEIM_ASHRAE_2017: &str = concat!(
    "1,2017 ASHRAE Handbook -- Fundamentals - Chapter 14 Climatic Design Information,,Heating,1,-8.8,-6.5,-13,1.2,-6.1,-10.5,1.6,-4.6,12.8,10.3,11.4,9.1,2.3,40,",
    "Cooling,7,10.5,31.4,19.1,29.3,18.7,27.6,18.1,20.8,27.8,20,26.3,19.2,25.2,3.6,210,18.9,13.9,22.3,17.9,13,22,17,12.3,21.3,60.5,27.8,57.7,26.2,54.8,25.1,23.5,",
    "Extremes,10.1,8.8,7.6,-12,34.3,3,1.8,-14.2,35.6,-15.9,36.7,-17.6,37.7,-19.8,39.1,-12.4",
);
const LONG_BEACH_ASHRAE_2021: &str = concat!(
    "1,2021 ASHRAE Handbook -- Fundamentals - Chapter 14 Climatic Design Information,,Heating,12,5.4,6.6,-11.1,1.5,20.7,-7.7,2.0,18.9,9.0,13.8,7.9,15.3,0.8,300,",
    "0.356,",
    "Cooling,8,9.4,33.2,18.9,31.2,18.9,29.5,18.6,22.3,28.3,21.5,27.3,20.8,26.3,3.7,290,20.4,15.1,24.4,19.6,14.3,24.0,18.8,13.6,23.5,65.2,28.3,62.5,27.2,60.1,26.5,",
    "26.4,",
    "Extremes,7.4,6.1,5.4,2.9,38.1,1.1,2.2,2.1,39.7,1.4,40.9,0.8,42.1,-0.1,43.7",
);
const GULKANA_ASHRAE_2025: &str = concat!(
    "1,2025 ASHRAE Handbook -- Fundamentals - Chapter 14 Climatic Design Information,Heating,1,-38.7,-35.9,-36.7,0.1,-33.4,-35.1,0.1,-31.9,11.5,0.0,10.5,-0.8,0.6,0,",
    "0.760,",
    "Cooling,7,11.6,25.6,14.5,23.6,13.8,21.6,12.9,15.7,23.6,14.6,21.8,13.6,20.0,3.0,160,12.4,9.5,17.1,11.4,8.9,16.2,10.5,8.3,15.4,45.3,23.9,42.2,21.8,39.5,20.0,19.5,",
    "Extremes,10.8,9.3,8.0,-40.2,27.9,2.4,2.1,-42.0,29.4,-43.4,30.6,-44.7,31.8,-46.4,33.3,-36.3,16.8,1.6,1.3,-37.4,17.7,-38.3,18.4,-39.2,19.1,-40.3,20.1",
);

// --- [OPERATIONS] ----------------------------------------------------------------------

fn document(design: &str, per_hour: u8, rows: &[&str]) -> String {
    const LOCATION: &str = "LOCATION,Test City,Region,USA,Test Station,012345,40,-105,-7,1600";
    const PERIODS: &str = "TYPICAL/EXTREME PERIODS,2,Summer,Extreme,7/1,7/7,Winter,Typical,Jan 1,7 January";
    const GROUND: &str = "GROUND TEMPERATURES,2,0.5,1.25,1800,900,0,1,2,3,4,5,6,7,8,9,10,11,2,,,,11,10,9,8,7,6,5,4,3,2,1,0";
    const HOLIDAYS: &str = "HOLIDAYS/DAYLIGHT SAVINGS,No,2nd Sunday in March,Last Sunday in October,2,New Year,1/1,Thanksgiving,4th Thursday in November";
    [
        LOCATION.to_owned(),
        format!("DESIGN CONDITIONS,{design}"),
        PERIODS.to_owned(),
        GROUND.to_owned(),
        HOLIDAYS.to_owned(),
        "COMMENTS 1,First, second".to_owned(),
        "COMMENTS 2,Soil model".to_owned(),
        format!("DATA PERIODS,1,{per_hour},Data,Tuesday,1/1,12/31"),
        rows.join("\n"),
    ]
    .join("\n")
}

fn encoded(epw: &Epw) -> Result<Vec<u8>, WeatherError> {
    let mut bytes = Vec::new();
    epw::write(epw, &mut bytes)?;
    Ok(bytes)
}

#[rstest]
#[case::ordinal("60", Day::Ordinal(60), "2023-03-01")]
#[case::ordinal_in_leap_year("60", Day::Ordinal(60), "2024-03-01")]
#[case::numeric("2/29", Day::Date { month: 2, day: 29 }, "2024-02-29")]
#[case::day_month("15 February", Day::Date { month: 2, day: 15 }, "2024-02-15")]
#[case::month_day("Feb 15", Day::Date { month: 2, day: 15 }, "2024-02-15")]
#[case::numbered("2 Sunday in March", Day::Weekday { nth: 2, weekday: civil::Weekday::Sunday, month: 3 }, "2024-03-10")]
#[case::ordinal_rank("4th Thu of Nov", Day::Weekday { nth: 4, weekday: civil::Weekday::Thursday, month: 11 }, "2024-11-28")]
#[case::last("Last Sunday in October", Day::Weekday { nth: -1, weekday: civil::Weekday::Sunday, month: 10 }, "2024-10-27")]
fn energyplus_header_date_grammar(#[case] text: &str, #[case] expected_day: Day, #[case] date: &str) -> Result<(), Malformed> {
    let expected: civil::Date = date.parse()?;
    let parsed: Day = text.parse()?;
    assert_eq!((parsed, parsed.date(expected.year())?), (expected_day, expected), "{text}");
    Ok(())
}

#[rstest]
#[case::zero_rank("0 Sunday in March", Term::Rank)]
#[case::sixth_rank("6 Sunday in March", Term::Rank)]
#[case::missing_month("Last Sunday in", Term::Day)]
fn invalid_date_grammar_names_the_refused_term(#[case] text: &str, #[case] term: Term) {
    assert_matches!(text.parse::<Day>(), Err(Malformed::Day { term: got, .. }) if got == term);
}

#[rstest]
#[case::zero_ordinal("0")]
#[case::out_of_range_ordinal("367")]
#[case::impossible_month("13/1")]
#[case::impossible_day("4/31")]
fn impossible_calendar_date_is_rejected(#[case] text: &str) {
    assert_matches!(text.parse::<Day>(), Err(Malformed::Time(_)));
}

#[rstest]
#[case::location("LOCATION", Keyword::Location)]
#[case::design("DESIGN CONDITIONS", Keyword::DesignConditions)]
#[case::periods("TYPICAL/EXTREME PERIODS", Keyword::Periods)]
#[case::ground("GROUND TEMPERATURES", Keyword::GroundTemperatures)]
#[case::holiday("HOLIDAYS/DAYLIGHT SAVINGS", Keyword::Holidays)]
#[case::first_comment("COMMENTS 1", Keyword::FirstComment)]
#[case::second_comment("COMMENTS 2", Keyword::SecondComment)]
#[case::data_periods("DATA PERIODS", Keyword::DataPeriods)]
fn every_required_header_reports_its_own_absence(#[case] prefix: &str, #[case] missing: Keyword) {
    let source = document("0", 1, &[PRESENT]);
    let without = source.lines().filter(|line| !line.starts_with(prefix)).collect::<Vec<_>>().join("\n");
    assert_matches!(
        epw::read(without.as_bytes()),
        Err(WeatherError::Records { records }) if records.len().get() == 1 && matches!(records.first(), (Record::Header(keyword), Malformed::Absent) if *keyword == missing)
    );
}

#[test]
fn all_headers_and_populated_columns_follow_epw_data_dictionary() -> Result<(), WeatherError> {
    let parsed = epw::read(document("0", 1, &[PRESENT]).as_bytes())?;
    let place: &Place = parsed.hours.as_ref();
    assert_eq!(parsed.station, Station { city: "Test City".into(), region: "Region".into(), country: "USA".into(), source: "Test Station".into(), wmo: "012345".into() });
    approx::assert_abs_diff_eq!(place.position.latitude().get::<degree>(), 40.0, epsilon = 1.0e-12);
    approx::assert_abs_diff_eq!(place.position.longitude().get::<degree>(), -105.0, epsilon = 1.0e-12);
    assert_eq!(*place.elevation, Length::new::<meter>(1600.0));
    assert_eq!(place.zone.to_fixed_offset()?.seconds(), -25_200);
    assert_eq!(parsed.design, None);
    assert_eq!(
        parsed.periods,
        [
            Period { name: "Summer".into(), kind: Kind::Extreme, days: RangeInclusive { start: Day::Date { month: 7, day: 1 }, last: Day::Date { month: 7, day: 7 } } },
            Period { name: "Winter".into(), kind: Kind::Typical, days: RangeInclusive { start: Day::Date { month: 1, day: 1 }, last: Day::Date { month: 1, day: 7 } } },
        ]
    );
    assert_eq!(
        parsed.ground,
        [
            epw::Ground {
                depth: Length::new::<meter>(0.5),
                conductivity: Some(ThermalConductivity::new::<watt_per_meter_kelvin>(1.25)),
                density: Some(MassDensity::new::<kilogram_per_cubic_meter>(1800.0)),
                specific_heat: Some(SpecificHeatCapacity::new::<joule_per_kilogram_kelvin>(900.0)),
                monthly: [0.0, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0, 11.0].map(ThermodynamicTemperature::new::<degree_celsius>),
            },
            epw::Ground {
                depth: Length::new::<meter>(2.0),
                conductivity: None,
                density: None,
                specific_heat: None,
                monthly: [11.0, 10.0, 9.0, 8.0, 7.0, 6.0, 5.0, 4.0, 3.0, 2.0, 1.0, 0.0].map(ThermodynamicTemperature::new::<degree_celsius>),
            },
        ]
    );
    assert_eq!(
        parsed.daylight_saving,
        Some(RangeInclusive { start: Day::Weekday { nth: 2, weekday: civil::Weekday::Sunday, month: 3 }, last: Day::Weekday { nth: -1, weekday: civil::Weekday::Sunday, month: 10 } })
    );
    assert_eq!(parsed.holidays, [("New Year".into(), Day::Date { month: 1, day: 1 }), ("Thanksgiving".into(), Day::Weekday { nth: 4, weekday: civil::Weekday::Thursday, month: 11 }),]);
    assert_eq!(parsed.comments, ["First, second", "Soil model"]);
    assert_eq!((parsed.weekday, parsed.years), (civil::Weekday::Tuesday, None));
    let hours: &[Hour] = parsed.hours.as_ref();
    assert_eq!(
        hours,
        [Hour {
            interval: Range { start: "2019-01-01T07:00:00Z".parse()?, end: "2019-01-01T08:00:00Z".parse()? },
            flags: Some("A7".to_owned()),
            dry_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(24.5)),
            dew_point: Some(ThermodynamicTemperature::new::<degree_celsius>(13.2)),
            relative_humidity: Some(Ratio::new::<percent>(51.0)),
            pressure: Some(Pressure::new::<pascal>(84_900.0)),
            extraterrestrial_horizontal: Some(HeatFluxDensity::new::<watt_per_square_meter>(101.0)),
            extraterrestrial_normal: Some(HeatFluxDensity::new::<watt_per_square_meter>(902.0)),
            infrared: Some(HeatFluxDensity::new::<watt_per_square_meter>(311.0)),
            global_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(482.0)),
            direct_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(610.0)),
            diffuse_irradiance: Some(HeatFluxDensity::new::<watt_per_square_meter>(127.0)),
            global_illuminance: Some(Illuminance::new::<lux>(32_000.0)),
            direct_illuminance: Some(Illuminance::new::<lux>(41_000.0)),
            diffuse_illuminance: Some(Illuminance::new::<lux>(23_000.0)),
            zenith_luminance: Some(Luminance::new::<candela_per_square_meter>(4567.0)),
            wind_direction: Some(Angle::new::<degree>(270.0)),
            wind_speed: Some(Velocity::new::<meter_per_second>(3.7)),
            total_sky_cover: Some(Ratio::new::<ratio>(0.8)),
            opaque_sky_cover: Some(Ratio::new::<ratio>(0.5)),
            visibility: Some(Length::new::<kilometer>(12.5)),
            ceiling: Some(Ceiling::Height(Length::new::<meter>(1450.0))),
            present_weather: Some([0, 1, 2, 3, 4, 5, 6, 7, 8]),
            precipitable_water: Some(Length::new::<millimeter>(21.0)),
            aerosol_optical_depth: Some(Ratio::new::<ratio>(0.125)),
            snow_depth: Some(Length::new::<centimeter>(7.0)),
            since_snowfall: Some(Time::new::<day>(3.0)),
            albedo: Some(Ratio::new::<ratio>(0.23)),
            precipitation: Some(Length::new::<millimeter>(4.5)),
            precipitation_period: Some(Time::new::<hour>(2.0)),
        }]
    );
    Ok(())
}

#[test]
fn missing_codes_clear_every_optional_observation() -> Result<(), WeatherError> {
    const MISSING: &str = "2019,1,1,1,60,,99.9,99.9,999,999999,9999,9999,9999,9999,9999,9999,999900,999900,999900,9999,999,999,99,99,9999,99999,9,999999999,999,0.999,999,99,999,999,99";
    let parsed = epw::read(document("0", 1, &[MISSING]).as_bytes())?;
    let hours: &[Hour] = parsed.hours.as_ref();
    assert_eq!(hours, [Hour { interval: Range { start: "2019-01-01T07:00:00Z".parse()?, end: "2019-01-01T08:00:00Z".parse()? }, .. }]);
    assert_eq!(epw::read(encoded(&parsed)?.as_slice())?, parsed);
    Ok(())
}

#[rstest]
#[case::unlimited("77777", Some(Ceiling::Unlimited))]
#[case::cirroform("88888", Some(Ceiling::Cirroform))]
fn ceiling_codes_are_distinct(#[case] code: &str, #[case] expected: Option<Ceiling>) -> Result<(), WeatherError> {
    let row = PRESENT.replace(",1450,", &format!(",{code},"));
    let parsed = epw::read(document("0", 1, &[&row]).as_bytes())?;
    let hours: &[Hour] = parsed.hours.as_ref();
    assert_eq!(hours.iter().map(|record| record.ceiling).collect::<Vec<_>>(), [expected]);
    assert_eq!(epw::read(encoded(&parsed)?.as_slice())?, parsed);
    Ok(())
}

#[rstest]
#[case::midnight("2019,1,1,24,60", 1, "2019-01-02T06:00:00Z", "2019-01-02T07:00:00Z")]
#[case::quarter_hour("2019,1,1,3,15", 4, "2019-01-01T09:00:00Z", "2019-01-01T09:15:00Z")]
#[case::last_quarter("2019,1,1,3,60", 4, "2019-01-01T09:45:00Z", "2019-01-01T10:00:00Z")]
fn intervals_are_hour_ending_local_time(#[case] date: &str, #[case] per_hour: u8, #[case] start: &str, #[case] end: &str) -> Result<(), WeatherError> {
    let row = PRESENT.replacen("2019,1,1,1,60", date, 1);
    let parsed = epw::read(document("0", per_hour, &[&row]).as_bytes())?;
    let hours: &[Hour] = parsed.hours.as_ref();
    assert_eq!(hours.iter().map(|record| record.interval).collect::<Vec<_>>(), [Range { start: start.parse()?, end: end.parse()? }]);
    assert_eq!(epw::read(encoded(&parsed)?.as_slice())?, parsed);
    Ok(())
}

#[rstest]
#[case::zero(0)]
#[case::twenty_five(25)]
fn hour_outside_one_through_twenty_four_is_a_row_time_error(#[case] invalid: i8) {
    let row = PRESENT.replacen("2019,1,1,1,60", &format!("2019,1,1,{invalid},60"), 1);
    assert_matches!(
        epw::read(document("0", 1, &[&row]).as_bytes()),
        Err(WeatherError::Records { records }) if records.len().get() == 1 && matches!(records.first(), (Record::Row(9), Malformed::Time(_)))
    );
}

#[test]
fn mixed_source_years_keep_february_twenty_ninth() -> Result<(), WeatherError> {
    let before_leap = PRESENT.replacen("2019,1,1,1,60", "2019,2,28,24,60", 1);
    let leap_day = PRESENT.replacen("2019,1,1,1,60", "2020,2,29,1,60", 1);
    let after_leap = PRESENT.replacen("2019,1,1,1,60", "2021,3,1,1,60", 1);
    let parsed = epw::read(document("0", 1, &[&before_leap, &leap_day, &after_leap]).replace("SAVINGS,No", "SAVINGS,Yes").as_bytes())?;
    let hours: &[Hour] = parsed.hours.as_ref();
    assert_eq!(parsed.years, Some(vec![2019, 2020, 2021]));
    assert_eq!(hours.iter().map(|record| record.interval.start).collect::<Vec<_>>(), ["2020-02-29T06:00:00Z".parse::<Timestamp>()?, "2020-02-29T07:00:00Z".parse()?, "2020-03-01T07:00:00Z".parse()?]);
    assert_eq!(epw::read(encoded(&parsed)?.as_slice())?, parsed);
    Ok(())
}

#[test]
fn quoted_commas_round_trip_in_station_comments_and_flags() -> Result<(), WeatherError> {
    let parsed = epw::read(document("0", 1, &[PRESENT]).as_bytes())?;
    let records: &[Hour] = parsed.hours.as_ref();
    let place: &Place = parsed.hours.as_ref();
    let expected = Epw {
        station: Station { city: "Newtown, West".to_owned(), ..parsed.station },
        comments: ["First, \"quoted\" remark,".to_owned(), "Soil, rock".to_owned()],
        hours: Hours::try_new(place.clone(), records.iter().map(|record| Hour { flags: Some("A7,B8".to_owned()), ..*record }).collect())?,
        ..parsed
    };
    let bytes = encoded(&expected)?;
    let wire = csv::ReaderBuilder::new().has_headers(false).flexible(true).from_reader(bytes.as_slice()).records().collect::<Result<Vec<_>, _>>()?;
    assert_eq!(wire.len(), 9);
    assert_eq!(wire[0].len(), 10);
    assert_eq!(wire[0].iter().take(6).collect::<Vec<_>>(), ["LOCATION", "Newtown, West", "Region", "USA", "Test Station", "012345"]);
    assert_eq!(wire[5], ["COMMENTS 1", "First, \"quoted\" remark,"][..]);
    assert_eq!(wire[6], ["COMMENTS 2", "Soil, rock"][..]);
    assert_eq!((wire[8].len(), wire[8].get(5)), (35, Some("A7,B8")));
    assert_eq!(epw::read(bytes.as_slice())?, expected);
    Ok(())
}

#[rstest]
#[case::ashrae_2009(CHICAGO_ASHRAE_2009, Edition::Ashrae2009 { hours: Some(Time::new::<hour>(617.0)) }, -20.0, 33.3, 28.5, -35.5)]
#[case::ashrae_2017(MANNHEIM_ASHRAE_2017, Edition::Ashrae2017 { minimum_wet_bulb: Some(ThermodynamicTemperature::new::<degree_celsius>(-12.4)) }, -8.8, 31.4, 23.5, -19.8)]
#[case::ashrae_2021(LONG_BEACH_ASHRAE_2021, Edition::Ashrae2021 { shielding: Some(Frequency::new::<cycle_per_hour>(0.356)) }, 5.4, 33.2, 26.4, -0.1)]
#[case::ashrae_2025(GULKANA_ASHRAE_2025, Edition::Ashrae2025 {
    shielding: Some(Frequency::new::<cycle_per_hour>(0.760)),
    wet_bulb: Annual {
        mean: [-36.3, 16.8].map(|value| Some(ThermodynamicTemperature::new::<degree_celsius>(value))),
        deviation: [1.6, 1.3].map(|value| Some(TemperatureInterval::new::<temperature_interval::degree_celsius>(value))),
        returns: [[-37.4,17.7],[-38.3,18.4],[-39.2,19.1],[-40.3,20.1]].map(|pair| pair.map(|value| Some(ThermodynamicTemperature::new::<degree_celsius>(value)))),
    }
}, -38.7, 25.6, 19.5, -46.4)]
fn published_ashrae_design_headers_select_edition_and_conditions(
    #[case] header: &str,
    #[case] edition: Edition,
    #[case] heating: f64,
    #[case] cooling: f64,
    #[case] wet_bulb: f64,
    #[case] extreme: f64,
) -> Result<(), WeatherError> {
    let parsed = epw::read(document(header, 1, &[PRESENT]).as_bytes())?;
    assert_matches!(&parsed.design, Some(design)
        if design.edition == edition
        && design.heating.dry_bulb[0] == Some(ThermodynamicTemperature::new::<degree_celsius>(heating))
        && design.cooling.dry_bulb[0].0 == Some(ThermodynamicTemperature::new::<degree_celsius>(cooling))
        && design.extremes.wet_bulb == Some(ThermodynamicTemperature::new::<degree_celsius>(wet_bulb))
        && design.extremes.dry_bulb.returns[3][0] == Some(ThermodynamicTemperature::new::<degree_celsius>(extreme))
    );
    assert_eq!(epw::read(encoded(&parsed)?.as_slice())?, parsed);
    Ok(())
}

#[property_test]
fn representable_hourly_observations_survive_round_trip(
    #[strategy = -600_i16..=600] dry_tenths: i16,
    #[strategy = 0_u8..=100] humidity: u8,
    #[strategy = 0_u16..=360] direction: u16,
    #[strategy = 0_u16..=200] rain_tenths: u16,
    #[strategy = proptest::array::uniform4(proptest::bool::ANY)] missing: [bool; 4],
    #[strategy = 0_i8..24] local_hour: i8,
) {
    let fixture = epw::read(document("0", 1, &[PRESENT]).as_bytes())?;
    let place: &Place = fixture.hours.as_ref();
    let midnight: Timestamp = "2019-01-01T07:00:00Z".parse()?;
    let start = midnight.checked_add(SignedDuration::from_hours(i64::from(local_hour)))?;
    let records = vec![Hour {
        interval: Range { start, end: start.checked_add(SignedDuration::from_hours(1))? },
        dry_bulb: (!missing[0]).then(|| ThermodynamicTemperature::new::<degree_celsius>(f64::from(dry_tenths) / 10.0)),
        relative_humidity: (!missing[1]).then(|| Ratio::new::<percent>(f64::from(humidity))),
        wind_direction: (!missing[2]).then(|| Angle::new::<degree>(f64::from(direction))),
        precipitation: (!missing[3]).then(|| Length::new::<millimeter>(f64::from(rain_tenths) / 10.0)),
        ..
    }];
    let expected = Epw { hours: Hours::try_new(place.clone(), records)?, ..fixture };
    prop_assert_eq!(epw::read(encoded(&expected)?.as_slice())?, expected);
}
