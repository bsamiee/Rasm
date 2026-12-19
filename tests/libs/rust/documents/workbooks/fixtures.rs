use core::panic::Location;
use std::io::{Read, Seek};

use calamine::{Cell, CellLimitExceeded, Data, Range, Reader};
use rasm_workbooks::reading::open;
use umya_spreadsheet::Workbook;
use umya_spreadsheet::writer::xlsx;

use crate::errors::Failure;

pub(super) fn grid<const WIDTH: usize>((top, left): (u32, u32), rows: impl IntoIterator<Item = [Data; WIDTH]>) -> Result<Range<Data>, CellLimitExceeded> {
    Range::from_sparse((top..).zip(rows).flat_map(|(row, values)| (left..).zip(values).map(move |(column, value)| Cell::new((row, column), value))).collect())
}

#[track_caller]
pub(super) fn first_sheet<Input>(mut workbook: impl Reader<Input, Error = calamine::Error>) -> Result<Range<Data>, Failure>
where Input: Read + Seek {
    Ok(workbook.worksheet_range_at(0).ok_or(Location::caller())??)
}

#[track_caller]
pub(super) fn serialized_sheet(workbook: &Workbook) -> Result<Range<Data>, Failure> {
    let mut bytes = Vec::new();
    xlsx::write_writer(workbook, &mut bytes)?;
    first_sheet(open(bytes, None)?)
}
