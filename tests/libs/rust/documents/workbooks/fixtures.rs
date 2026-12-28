use core::panic::Location;
use std::io::{Cursor, Read, Seek};

use calamine::{Cell, CellLimitExceeded, Data, Range, Reader, Xlsx};
use umya_spreadsheet::Workbook;
use umya_spreadsheet::writer::xlsx;

use crate::errors::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn decode<'data, T>(bytes: &'data [u8]) -> Result<T, Failure>
where T: serde::Deserialize<'data> {
    let mut input = serde_json::Deserializer::from_slice(bytes);
    let value = serde_path_to_error::deserialize(&mut input)?;
    input.end()?;
    Ok(value)
}

#[track_caller]
pub(super) fn serialized_sheet(workbook: &Workbook) -> Result<Range<Data>, Failure> {
    let mut bytes = Vec::new();
    xlsx::write_writer(workbook, &mut bytes)?;
    xlsx_sheet(bytes)
}

#[track_caller]
pub(super) fn xlsx_sheet(bytes: Vec<u8>) -> Result<Range<Data>, Failure> { first_sheet(Xlsx::new(Cursor::new(bytes)).map_err(calamine::Error::from)?) }

#[track_caller]
pub(super) fn first_sheet<Input, Source>(mut workbook: Source) -> Result<Range<Data>, Failure>
where
    Input: Read + Seek,
    Source: Reader<Input>,
    calamine::Error: From<Source::Error>,
{
    Ok(workbook.worksheet_range_at(0).ok_or(Location::caller())?.map_err(calamine::Error::from)?)
}

// --- [FIXTURES] ------------------------------------------------------------------------

pub(super) fn grid((top, left): (u32, u32), rows: impl IntoIterator<Item: IntoIterator<Item = Data>>) -> Result<Range<Data>, CellLimitExceeded> {
    Range::from_sparse((top..).zip(rows).flat_map(|(row, values)| (left..).zip(values).map(move |(column, value)| Cell::new((row, column), value))).collect())
}
