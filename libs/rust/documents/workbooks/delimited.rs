use core::iter;
use std::io::{Read, Write};

use calamine::{Cell, CellType, Data, DataType, Dimensions, Range};
use csv::{ByteRecord, Reader, StringRecord, Writer};

use crate::cells::Value;
use crate::{RowError, WorkbooksError};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DECODING]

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

// --- [ENCODING]

pub fn write(writer: &mut Writer<impl Write>, range: &Range<impl CellType + DataType>) -> Result<(), WorkbooksError> {
    rows(writer, range.start().unwrap_or_default(), range.rows().map(Ok::<_, !>)).map(drop).map_err(WorkbooksError::from)
}

pub fn rows<D, E>(writer: &mut Writer<impl Write>, (top, left): (u32, u32), input: impl IntoIterator<Item = Result<impl AsRef<[D]>, E>>) -> Result<Option<Dimensions>, RowError<E>>
where D: DataType {
    let mut record = ByteRecord::new();
    let mut scratch = Vec::new();
    iter::zip(u64::from(top).., input).try_fold(None::<Dimensions>, |extent, (row, cells)| {
        let row = u32::try_from(row).map_err(|source| WorkbooksError::Coordinate { cell: (row, u64::from(left)), source })?;
        let cells = cells.map_err(|source| RowError::Source { row, source })?;
        let cells = cells.as_ref();
        let right = u64::from(left).saturating_add(cells.len().saturating_sub(1).saturating_cast());
        let right = u32::try_from(right).map_err(|source| WorkbooksError::Coordinate { cell: (u64::from(row), right), source })?;
        record.clear();
        iter::zip(left..=right, cells).try_for_each(|(column, cell)| {
            match Value::from_cell((row, column), cell)? {
                Value::Text(text) => record.push_field(text.as_bytes()),
                Value::Empty => record.push_field(b""),
                value @ (Value::Integer(_) | Value::Number(_) | Value::Boolean(_) | Value::Date(_) | Value::Time(_) | Value::DateTime(_) | Value::Duration(_) | Value::Error(_)) => {
                    scratch.clear();
                    write!(&mut scratch, "{value}").map_err(csv::Error::from)?;
                    record.push_field(&scratch);
                }
            }
            Ok::<_, WorkbooksError>(())
        })?;
        cells.is_empty().then(|| record.push_field(b""));
        writer.write_byte_record(&record).map_err(WorkbooksError::from)?;
        let right = extent.map_or(right, |prior| prior.end.1.max(right));
        Ok(Some(Dimensions::new((top, left), (row, right))))
    })
}
