use core::assert_matches;

use calamine::{CellErrorType, Data, ExcelDateTime, ExcelDateTimeType};
use jiff::{SignedDuration, civil};
use rasm_workbooks::WorkbooksError;
use rasm_workbooks::cells::Value;
use rstest::rstest;

use crate::errors::Failure;

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::integer(Data::Int(42), Value::Integer(42))]
#[case::number(Data::Float(3.5), Value::Number(3.5))]
#[case::text(Data::String("beam".to_owned()), Value::Text("beam"))]
#[case::boolean_true(Data::Bool(true), Value::Boolean(true))]
#[case::boolean_false(Data::Bool(false), Value::Boolean(false))]
#[case::empty(Data::Empty, Value::Empty)]
#[case::error_div0(Data::Error(CellErrorType::Div0), Value::Error(&CellErrorType::Div0))]
#[case::error_getting_data(Data::Error(CellErrorType::GettingData), Value::Error(&CellErrorType::GettingData))]
#[case::serial_zero(Data::DateTime(ExcelDateTime::new(0.0, ExcelDateTimeType::DateTime, false)), Value::DateTime(civil::date(1899, 12, 31).at(0, 0, 0, 0)))]
#[case::serial_1904_epoch(Data::DateTime(ExcelDateTime::new(0.0, ExcelDateTimeType::DateTime, true)), Value::DateTime(civil::date(1904, 1, 1).at(0, 0, 0, 0)))]
#[case::serial_1900_jan_01(Data::DateTime(ExcelDateTime::new(1.0, ExcelDateTimeType::DateTime, false)), Value::DateTime(civil::date(1900, 1, 1).at(0, 0, 0, 0)))]
#[case::serial_1900_feb_28(Data::DateTime(ExcelDateTime::new(59.0, ExcelDateTimeType::DateTime, false)), Value::DateTime(civil::date(1900, 2, 28).at(0, 0, 0, 0)))]
#[case::serial_1900_mar_01(Data::DateTime(ExcelDateTime::new(61.0, ExcelDateTimeType::DateTime, false)), Value::DateTime(civil::date(1900, 3, 1).at(0, 0, 0, 0)))]
#[case::serial_2025_noon(Data::DateTime(ExcelDateTime::new(45_678.5, ExcelDateTimeType::DateTime, false)), Value::DateTime(civil::date(2025, 1, 21).at(12, 0, 0, 0)))]
#[case::duration_half_day(Data::DateTime(ExcelDateTime::new(0.5, ExcelDateTimeType::TimeDelta, false)), Value::Duration(SignedDuration::from_hours(12)))]
#[case::iso_datetime(Data::DateTimeIso("2025-06-15T09:30:45".to_owned()), Value::DateTime(civil::date(2025, 6, 15).at(9, 30, 45, 0)))]
#[case::negative_duration(Data::DateTime(ExcelDateTime::new(-0.25, ExcelDateTimeType::TimeDelta, false)), Value::Duration(SignedDuration::from_hours(-6)))]
#[case::iso_date(Data::DateTimeIso("2025-06-15".to_owned()), Value::Date(civil::date(2025, 6, 15)))]
#[case::iso_time(Data::DateTimeIso("09:30:45".to_owned()), Value::Time(civil::time(9, 30, 45, 0)))]
#[case::iso_offset(Data::DateTimeIso("2025-06-15T09:30:45+02:00".to_owned()), Value::DateTime(civil::date(2025, 6, 15).at(7, 30, 45, 0)))]
#[case::iso_utc(Data::DateTimeIso("2025-06-15T09:30:45Z".to_owned()), Value::DateTime(civil::date(2025, 6, 15).at(9, 30, 45, 0)))]
#[case::iso_duration(Data::DurationIso("PT2H30M".to_owned()), Value::Duration(SignedDuration::from_mins(150)))]
#[case::iso_duration_days(Data::DurationIso("P1DT12H".to_owned()), Value::Duration(SignedDuration::from_hours(36)))]
fn value_normalizes_every_valid_cell_kind(#[case] cell: Data, #[case] want: Value<'_>) -> Result<(), Failure> {
    assert_eq!(Value::from_cell((4, 7), &cell)?, want);
    Ok(())
}

#[rstest]
#[case::nan(f64::NAN)]
#[case::infinity(f64::INFINITY)]
#[case::negative_infinity(f64::NEG_INFINITY)]
fn value_preserves_nonfinite_numeric_cell_without_treating_it_as_date(#[case] number: f64) -> Result<(), Failure> {
    assert_matches!(Value::from_cell((2, 6), &Data::Float(number))?, Value::Number(observed) if observed.to_bits() == number.to_bits());
    Ok(())
}

#[rstest]
#[case::excel_1900_leap_bug(Data::DateTime(ExcelDateTime::new(60.0, ExcelDateTimeType::DateTime, false)))]
#[case::datetime_nan(Data::DateTime(ExcelDateTime::new(f64::NAN, ExcelDateTimeType::DateTime, false)))]
#[case::datetime_infinite(Data::DateTime(ExcelDateTime::new(f64::INFINITY, ExcelDateTimeType::DateTime, false)))]
#[case::datetime_negative_infinite(Data::DateTime(ExcelDateTime::new(f64::NEG_INFINITY, ExcelDateTimeType::DateTime, false)))]
#[case::duration_nan(Data::DateTime(ExcelDateTime::new(f64::NAN, ExcelDateTimeType::TimeDelta, false)))]
#[case::duration_infinite(Data::DateTime(ExcelDateTime::new(f64::INFINITY, ExcelDateTimeType::TimeDelta, false)))]
#[case::bad_iso_datetime(Data::DateTimeIso("not-a-date".to_owned()))]
#[case::bad_iso_duration(Data::DurationIso("not-a-duration".to_owned()))]
#[case::calendar_month_duration(Data::DurationIso("P1M".to_owned()))]
fn value_refuses_invalid_moment_cells_with_coordinates(#[case] cell: Data) {
    assert_matches!(Value::from_cell((9, 3), &cell), Err(WorkbooksError::Moment { cell: (9, 3), .. }));
}
