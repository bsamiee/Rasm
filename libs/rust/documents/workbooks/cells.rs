use core::num::TryFromIntError;

use calamine::{CellErrorType, CellType, DataType, Range};
use jiff::tz::TimeZone;
use jiff::{SignedDuration, Span, SpanRelativeTo, Timestamp, civil};
use rust_xlsxwriter::{ExcelDateTime, XlsxError};

use crate::WorkbooksError;

// --- [VALUES] --------------------------------------------------------------------------

pub(super) const DAY: SignedDuration = SignedDuration::from_hours(24);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Value<'cell> {
    Integer(i64),
    Number(f64),
    Text(&'cell str),
    Boolean(bool),

    DateTime(civil::DateTime),
    Duration(SignedDuration),

    Error(&'cell CellErrorType),
    Empty,
}

impl<'cell> Value<'cell> {
    pub fn from_cell(at: (u32, u32), cell: &'cell impl DataType) -> Result<Self, WorkbooksError> {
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
                    (_, Some(text), _) => text.parse::<Timestamp>().map(|instant| TimeZone::UTC.to_datetime(instant)).or_else(|_| text.parse()).map(Self::DateTime),
                    (_, _, Some(text)) => duration(text),
                    _ => Ok(Self::Empty),
                },
                Ok,
            )
            .map_err(|source| WorkbooksError::Moment { cell: at, source })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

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
        let placed = u32::try_from(target.0).and_then(|placed_row| C::try_from(target.1).map(|placed_column| (placed_row, placed_column)));
        Ok((placed.map_err(|source| WorkbooksError::Coordinate { cell: target, source })?, Value::from_cell((source_row + down, source_column + across), cell)?))
    })
}

fn serial_date(serial: calamine::ExcelDateTime) -> Result<civil::DateTime, jiff::Error> {
    let days = serial.as_f64();
    let kind = calamine::ExcelDateTimeType::DateTime;
    let date1904 = serial == calamine::ExcelDateTime::new(days, kind, true);
    let end = if date1904 { 2_957_004.0 } else { 2_958_466.0 };
    (0.0..end).contains(&days).ok_or_else(|| jiff::Error::from_args(format_args!("Excel date serial {days} is out of range")))?;
    let (year, month, day, ..) = calamine::ExcelDateTime::new(days.floor(), kind, date1904).to_ymd_hms_milli();
    civil::Date::new(year.cast_signed(), month.cast_signed(), day.cast_signed())?.at(0, 0, 0, 0).checked_add(SignedDuration::try_from_secs_f64(days.fract() * DAY.as_secs_f64())?)
}

// --- [ENCODING]

pub(super) fn excel_date(datetime: civil::DateTime) -> Result<ExcelDateTime, XlsxError> {
    ExcelDateTime::from_ymd(datetime.year().cast_unsigned(), datetime.month().cast_unsigned(), datetime.day().cast_unsigned())?.and_hms(
        u16::from(datetime.hour().cast_unsigned()),
        datetime.minute().cast_unsigned(),
        f64::from(datetime.second()) + SignedDuration::from_nanos(i64::from(datetime.subsec_nanosecond())).as_secs_f64(),
    )
}

pub(super) fn excel_integer(value: i64) -> Result<f64, XlsxError> {
    let number = value as f64;
    (number.to_int_checked::<i64>() == Some(value)).then_some(number).ok_or_else(|| XlsxError::ParameterError(format!("integer {value} cannot be represented in an Excel number")))
}
