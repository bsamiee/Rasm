use core::num::TryFromIntError;

use calamine::{CellErrorType, Data, Range};
use jiff::tz::TimeZone;
use jiff::{SignedDuration, Span, SpanRelativeTo, Timestamp, civil};
use rust_xlsxwriter::ExcelDateTime;

use crate::WorkbooksError;

// --- [CONSTANTS] -----------------------------------------------------------------------

pub(crate) const DAY: SignedDuration = SignedDuration::from_hours(24);

// --- [MODELS] --------------------------------------------------------------------------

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
    pub fn from_cell(at: (u32, u32), cell: &'cell Data) -> Result<Self, WorkbooksError> {
        match cell {
            Data::Int(integer) => Ok(Self::Integer(*integer)),
            Data::Float(number) => Ok(Self::Number(*number)),
            Data::String(text) => Ok(Self::Text(text)),
            Data::Bool(boolean) => Ok(Self::Boolean(*boolean)),
            Data::DateTime(serial) if serial.is_duration() => SignedDuration::try_from_secs_f64(serial.as_f64() * DAY.as_secs_f64()).map(Self::Duration),
            Data::DateTime(serial) if !serial.as_f64().is_finite() => Err(jiff::Error::from_args(format_args!("non-finite Excel date serial {}", serial.as_f64()))),
            Data::DateTime(serial) => {
                let (year, month, day, hour, minute, second, milli) = serial.to_ymd_hms_milli();
                civil::DateTime::new(year.cast_signed(), month.cast_signed(), day.cast_signed(), hour.cast_signed(), minute.cast_signed(), second.cast_signed(), i32::from(milli) * 1_000_000)
                    .map(Self::DateTime)
            }
            Data::DateTimeIso(text) => text.parse::<civil::DateTime>().or_else(|_| text.parse::<Timestamp>().map(|instant| TimeZone::UTC.to_datetime(instant))).map(Self::DateTime),
            Data::DurationIso(text) => text.parse::<SignedDuration>().or_else(|_| text.parse::<Span>().and_then(|span| span.to_duration(SpanRelativeTo::days_are_24_hours()))).map(Self::Duration),
            Data::Error(error) => Ok(Self::Error(error)),
            Data::Empty => Ok(Self::Empty),
        }
        .map_err(|source| WorkbooksError::Moment { cell: at, source })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn excel(datetime: civil::DateTime) -> Result<ExcelDateTime, rust_xlsxwriter::XlsxError> {
    ExcelDateTime::from_ymd(datetime.year().cast_unsigned(), datetime.month().cast_unsigned(), datetime.day().cast_unsigned())?.and_hms(
        u16::from(datetime.hour().cast_unsigned()),
        datetime.minute().cast_unsigned(),
        f64::from(datetime.second()) + SignedDuration::from_nanos(i64::from(datetime.subsec_nanosecond())).as_secs_f64(),
    )
}

pub(crate) fn values<R, C>(block: &Range<Data>, (row, column): (R, C)) -> impl Iterator<Item = Result<((R, C), Value<'_>), WorkbooksError>>
where
    R: Into<u64> + TryFrom<u64, Error = TryFromIntError>,
    C: Into<u64> + TryFrom<u64, Error = TryFromIntError>,
{
    let (top, left): (u64, u64) = (row.into(), column.into());
    let (source_row, source_column) = block.start().unwrap_or_default();
    block.used_cells().map(move |(down, across, cell)| -> Result<_, WorkbooksError> {
        let [down, across] = [down, across].map(usize::saturating_cast::<u32>);
        let target = (top + u64::from(down), left + u64::from(across));
        let placed = R::try_from(target.0).and_then(|placed_row| C::try_from(target.1).map(|placed_column| (placed_row, placed_column)));
        Ok((placed.map_err(|source| WorkbooksError::Coordinate { cell: target, source })?, Value::from_cell((source_row + down, source_column + across), cell)?))
    })
}
