#[cfg(any(feature = "xlsx", feature = "ods"))]
use core::num::TryFromIntError;
use std::borrow::Cow;

use calamine::{CellErrorType, DataType};
#[cfg(any(feature = "xlsx", feature = "ods"))]
use calamine::{CellType, Range};
use chrono::{NaiveDate, NaiveDateTime, NaiveTime};
use formualizer_common::{DateSystem, validate_excel_serial};
use jiff::fmt::temporal::Pieces;
use jiff::tz::TimeZone;
use jiff::{SignedDuration, Span, SpanRelativeTo, civil};
#[cfg(feature = "xlsx")]
use rust_xlsxwriter::{ExcelDateTime, IntoExcelDateTime, XlsxError};

use crate::WorkbooksError;
#[cfg(feature = "xlsx")]
use crate::schema::exact_number;

// --- [VALUES] --------------------------------------------------------------------------

pub(super) const DAY: SignedDuration = SignedDuration::from_hours(24);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, derive_more::Display)]
pub enum Value<'cell> {
    Integer(i64),
    Number(f64),
    Text(&'cell str),
    Boolean(bool),

    Date(civil::Date),
    Time(civil::Time),
    DateTime(civil::DateTime),
    Duration(SignedDuration),

    #[display("{}", excel_error(_0))]
    Error(&'cell CellErrorType),
    #[display("")]
    Empty,
}

impl<'cell> Value<'cell> {
    pub fn from_cell(at: (u32, u32), cell: &'cell impl DataType) -> Result<Self, WorkbooksError> {
        let utc = |instant| Self::DateTime(TimeZone::UTC.to_datetime(instant));
        let temporal = |text: &str| match Pieces::parse(text) {
            Ok(parts) => match (parts.time(), parts.to_numeric_offset()) {
                (None, _) => Ok(Self::Date(parts.date())),
                (Some(time), None) => Ok(Self::DateTime(parts.date().to_datetime(time))),
                (Some(time), Some(offset)) => offset.to_timestamp(parts.date().to_datetime(time)).map(utc),
            },
            Err(_) => text.parse().map(Self::Time),
        };
        let duration = |text: &str| text.parse::<SignedDuration>().or_else(|_| text.parse::<Span>()?.to_duration(SpanRelativeTo::days_are_24_hours())).map(Self::Duration);
        cell.get_int()
            .map(Self::Integer)
            .or_else(|| cell.get_float().map(Self::Number))
            .or_else(|| cell.get_string().map(Self::Text))
            .or_else(|| cell.get_bool().map(Self::Boolean))
            .or_else(|| cell.get_error().map(Self::Error))
            .map_or_else(
                || match (cell.get_datetime(), cell.get_datetime_iso(), cell.get_duration_iso()) {
                    (Some(serial), ..) if serial.is_duration() => SignedDuration::try_from_secs_f64(serial.as_f64() * DAY.as_secs_f64()).map(Self::Duration),
                    (Some(serial), ..) => serial_date(serial).map(Self::DateTime),
                    (_, Some(text), _) => temporal(text),
                    (_, _, Some(text)) => duration(text),
                    _ => Ok(Self::Empty),
                },
                Ok,
            )
            .map_err(|source| WorkbooksError::Moment { cell: at, source })
    }

    #[cfg(feature = "xlsx")]
    pub(super) fn excel(self) -> Result<Self, XlsxError> {
        const MAX_TEXT: usize = 32_767;
        match self {
            Self::Number(value) if !value.is_finite() => Err(XlsxError::ParameterError(format!("Excel cannot represent the number {value}"))),
            Self::Text(value) if value.len() > MAX_TEXT && value.encode_utf16().nth(MAX_TEXT).is_some() => Err(XlsxError::MaxStringLengthExceeded),
            Self::Number(_) | Self::Text(_) | Self::Integer(_) | Self::Boolean(_) | Self::Date(_) | Self::Time(_) | Self::DateTime(_) | Self::Duration(_) | Self::Error(_) | Self::Empty => Ok(self),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

#[cfg(any(feature = "xlsx", feature = "ods"))]
pub(super) fn coordinates<C>(cell: (u64, u64)) -> Result<(u32, C), WorkbooksError>
where C: TryFrom<u64, Error = TryFromIntError> {
    let invalid = |source| WorkbooksError::Coordinate { cell, source };
    Ok((u32::try_from(cell.0).map_err(invalid)?, C::try_from(cell.1).map_err(invalid)?))
}

#[cfg(any(feature = "xlsx", feature = "ods"))]
pub(super) fn values<C, D>(block: &Range<D>, (row, column): (u32, C)) -> impl Iterator<Item = Result<((u32, C), Value<'_>), WorkbooksError>>
where
    C: Into<u64> + TryFrom<u64, Error = TryFromIntError>,
    D: CellType + DataType,
{
    let (top, left) = (u64::from(row), column.into());
    let (source_row, source_column) = block.start().unwrap_or_default();
    block.used_cells().map(move |(down, across, cell)| -> Result<_, WorkbooksError> {
        let [down, across] = [down, across].map(usize::saturating_cast::<u32>);
        let target = (top + u64::from(down), left + u64::from(across));
        Ok((coordinates(target)?, Value::from_cell((source_row + down, source_column + across), cell)?))
    })
}

pub(super) fn naive_date(value: civil::Date) -> Option<NaiveDate> { NaiveDate::from_ymd_opt(i32::from(value.year()), value.month().cast_unsigned().into(), value.day().cast_unsigned().into()) }

pub(super) fn naive_time(value: civil::Time) -> Option<NaiveTime> {
    NaiveTime::from_hms_nano_opt(value.hour().cast_unsigned().into(), value.minute().cast_unsigned().into(), value.second().cast_unsigned().into(), value.subsec_nanosecond().cast_unsigned())
}

pub(super) fn naive_datetime(value: civil::DateTime) -> Option<NaiveDateTime> { Some(naive_date(value.date())?.and_time(naive_time(value.time())?)) }

fn serial_date(serial: calamine::ExcelDateTime) -> Result<civil::DateTime, jiff::Error> {
    let days = serial.as_f64();
    let kind = calamine::ExcelDateTimeType::DateTime;
    let date1904 = serial == calamine::ExcelDateTime::new(days, kind, true);
    let system = if date1904 { DateSystem::Excel1904 } else { DateSystem::Excel1900 };
    validate_excel_serial(system, days).map_err(|error| jiff::Error::from_args(format_args!("Excel date serial {days} is out of range for {system} ({error})")))?;
    let (year, month, day, ..) = calamine::ExcelDateTime::new(days.floor(), kind, date1904).to_ymd_hms_milli();
    civil::Date::new(year.cast_signed(), month.cast_signed(), day.cast_signed())?.at(0, 0, 0, 0).checked_add(SignedDuration::try_from_secs_f64(days.fract() * DAY.as_secs_f64())?)
}

// --- [ENCODING]

#[cfg(feature = "xlsx")]
pub(super) fn excel_date(datetime: &impl IntoExcelDateTime) -> Result<ExcelDateTime, XlsxError> { ExcelDateTime::from_serial_datetime(datetime.to_excel_serial_date()) }

pub(super) fn excel_error(error: &CellErrorType) -> Cow<'_, str> {
    match error {
        CellErrorType::GettingData => Cow::Borrowed("#GETTING_DATA"),
        CellErrorType::Other(value) => Cow::Borrowed(value),
        _ => Cow::Owned(error.to_string()),
    }
}

#[cfg(feature = "xlsx")]
pub(super) fn excel_integer(value: i64) -> Result<f64, XlsxError> { exact_number(value).ok_or_else(|| XlsxError::ParameterError(format!("integer {value} cannot be represented in an Excel number"))) }
