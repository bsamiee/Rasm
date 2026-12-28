use core::convert::Infallible;
use core::fmt;
use core::iter;
use std::io::{self, Read, Write};

use calamine::{Cell, CellType, Data, DataType, Dimensions, Range};
use csv::{ByteRecord, Reader, StringRecord, Writer};

use crate::cells::{Value, excel_error};
use crate::{RowError, WorkbooksError};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn read(reader: &mut Reader<impl Read>, (top, left): (u32, u32)) -> Result<Range<Data>, WorkbooksError> {
    let mut record = StringRecord::new();
    let mut cells = Vec::new();
    let left = u64::from(left);
    (u64::from(top)..)
        .map_while(|row| match reader.read_record(&mut record) {
            Ok(true) => Some(append(&mut cells, (row, left), &record)),
            Ok(false) => None,
            Err(source) => Some(Err(source.into())),
        })
        .collect::<Result<(), _>>()?;
    Ok(Range::from_sparse(cells)?)
}

fn append(cells: &mut Vec<Cell<Data>>, (row, left): (u64, u64), record: &StringRecord) -> Result<(), WorkbooksError> {
    let placed_row = u32::try_from(row).map_err(|source| WorkbooksError::Coordinate { cell: (row, left), source })?;
    iter::zip(left.., record).try_for_each(|(column, field)| {
        let placed_column = u32::try_from(column).map_err(|source| WorkbooksError::Coordinate { cell: (row, column), source })?;
        cells.push(Cell::new((placed_row, placed_column), Data::String(field.to_owned())));
        Ok(())
    })
}

pub fn write(writer: &mut Writer<impl Write>, range: &Range<impl CellType + DataType>) -> Result<(), WorkbooksError> {
    rows(writer, range.start().unwrap_or_default(), range.rows().map(Ok::<_, Infallible>)).map(drop).map_err(WorkbooksError::from)
}

pub fn rows<D: DataType, E>(
    writer: &mut Writer<impl Write>, (top, left): (u32, u32), source: impl IntoIterator<Item = Result<impl AsRef<[D]>, E>>,
) -> Result<Option<Dimensions>, RowError<E>> {
    let mut record = ByteRecord::new();
    let mut scratch = Vec::new();
    iter::zip(u64::from(top).., source).try_fold(None::<Dimensions>, |extent, (row, cells)| {
        let row = u32::try_from(row).map_err(|source| WorkbooksError::Coordinate { cell: (row, u64::from(left)), source })?;
        let cells = cells.map_err(|source| RowError::Source { row, source })?;
        let cells = cells.as_ref();
        let right = u64::from(left).saturating_add(cells.len().saturating_sub(1).saturating_cast());
        let right = u32::try_from(right).map_err(|source| WorkbooksError::Coordinate { cell: (u64::from(row), right), source })?;
        record.clear();
        match cells {
            [] => record.push_field(b""),
            cells => iter::zip(left..=right, cells).try_for_each(|(column, cell)| {
                let value = Value::from_cell((row, column), cell)?;
                field(&mut record, &mut scratch, value).map_err(csv::Error::from)?;
                Ok::<_, WorkbooksError>(())
            })?,
        }
        writer.write_byte_record(&record).map_err(WorkbooksError::from)?;
        let right = extent.map_or(right, |prior| prior.end.1.max(right));
        Ok(Some(Dimensions::new((top, left), (row, right))))
    })
}

fn field(record: &mut ByteRecord, scratch: &mut Vec<u8>, value: Value<'_>) -> io::Result<()> {
    let mut render = |value: fmt::Arguments<'_>| {
        scratch.clear();
        scratch.write_fmt(value)?;
        record.push_field(scratch);
        Ok(())
    };
    match value {
        Value::Text(text) => {
            record.push_field(text.as_bytes());
            Ok(())
        }
        Value::Empty => {
            record.push_field(b"");
            Ok(())
        }
        Value::Error(error) => {
            record.push_field(excel_error(error).as_bytes());
            Ok(())
        }
        Value::Integer(value) => render(format_args!("{value}")),
        Value::Number(value) => render(format_args!("{value}")),
        Value::Boolean(value) => render(format_args!("{value}")),
        Value::Date(value) => render(format_args!("{value}")),
        Value::Time(value) => render(format_args!("{value}")),
        Value::DateTime(value) => render(format_args!("{value}")),
        Value::Duration(value) => render(format_args!("{value}")),
    }
}
