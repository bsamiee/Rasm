use core::iter;
use std::borrow::Cow;
use std::io::{Read, Write};

use calamine::{Cell, CellType, Data, DataType, Range};
use csv::{Reader, StringRecord, Writer};

use crate::WorkbooksError;
use crate::cells::Value;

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
    let (top, left) = range.start().unwrap_or_default();
    let mut record = StringRecord::new();
    iter::zip(top..=u32::MAX, range.rows()).try_for_each(|(row, cells)| {
        record.clear();
        iter::zip(left..=u32::MAX, cells).try_for_each(|(column, cell)| {
            let field = match Value::from_cell((row, column), cell)? {
                Value::Text(text) => Cow::Borrowed(text),
                Value::Empty => Cow::Borrowed(""),
                Value::Integer(value) => Cow::Owned(value.to_string()),
                Value::Number(value) => Cow::Owned(value.to_string()),
                Value::Boolean(value) => Cow::Owned(value.to_string()),
                Value::DateTime(value) => Cow::Owned(value.to_string()),
                Value::Duration(value) => Cow::Owned(value.to_string()),
                Value::Error(value) => Cow::Owned(value.to_string()),
            };
            record.push_field(&field);
            Ok::<_, WorkbooksError>(())
        })?;
        Ok(writer.write_byte_record(record.as_byte_record())?)
    })
}
