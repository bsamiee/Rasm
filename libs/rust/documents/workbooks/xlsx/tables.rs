use core::iter;

use calamine::{DataType, Dimensions};
use rust_xlsxwriter::{ColNum, RowNum, Table, TableColumn, Worksheet, XlsxError};

use crate::cells::Value;
use crate::{RowError, WorkbooksError};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn rows<D, E>(worksheet: &mut Worksheet, (top, left): (RowNum, ColNum), source: impl IntoIterator<Item = Result<impl AsRef<[D]>, E>>) -> Result<Option<Dimensions>, RowError<E>>
where D: DataType {
    Ok(place(worksheet, (top, left), 0, source)?.and_then(|(bottom, right)| right.map(|right| Dimensions::new((top, u32::from(left)), (bottom, u32::from(right))))))
}

pub fn table<D, E>(
    mut worksheet: Worksheet,
    origin @ (top, left): (RowNum, ColNum),
    (spec, columns): (Table, &[TableColumn]),
    source: impl IntoIterator<Item = Result<impl AsRef<[D]>, E>>,
) -> Result<(Worksheet, Dimensions), RowError<E>>
where
    D: DataType,
{
    let configured = last_column(origin, columns.len())?;
    let first = top.saturating_add(u32::from(spec.has_header_row()));
    let totals = u32::from(spec.has_total_row());
    let (bottom, right) = place(&mut worksheet, (first, left), totals, source)?
        .and_then(|(bottom, right)| right.max(configured).map(|right| (bottom, right)))
        .ok_or_else(|| super::refused(origin, XlsxError::TableError("a table needs at least one data cell".to_owned())))?;

    let spec = match columns {
        [] => spec,
        _ => spec.set_columns(columns),
    };
    worksheet.add_table(top, left, bottom, right, &spec).map_err(|error| super::refused(origin, error))?;
    Ok((worksheet, Dimensions::new((top, u32::from(left)), (bottom, u32::from(right)))))
}

fn place<D, E>(
    worksheet: &mut Worksheet,
    (top, left): (RowNum, ColNum),
    footer: RowNum,
    rows: impl IntoIterator<Item = Result<impl AsRef<[D]>, E>>,
) -> Result<Option<(RowNum, Option<ColNum>)>, RowError<E>>
where
    D: DataType,
{
    iter::zip(rows, top..=RowNum::MAX).try_fold(None, |placed, (result, row)| {
        let record = result.map_err(|source| RowError::Source { row, source })?;
        let cells = record.as_ref();
        let bottom = row.saturating_add(footer);
        super::position((bottom, left))?;
        let right = last_column((row, left), cells.len())?;
        iter::zip(cells, left..=ColNum::MAX).try_for_each(|(cell, column)| {
            let value = Value::from_cell((row, u32::from(column)), cell)?;
            worksheet.write(row, column, value).map(drop).map_err(|source| super::refused((row, column), source))
        })?;
        Ok(Some((bottom, right.max(placed.and_then(|(_, prior)| prior)))))
    })
}

fn last_column((row, left): (RowNum, ColNum), width: usize) -> Result<Option<ColNum>, WorkbooksError> {
    width
        .checked_sub(1)
        .map(|offset| {
            let right = u64::from(left).saturating_add(offset.saturating_cast());
            let column = ColNum::try_from(right).map_err(|source| WorkbooksError::Coordinate { cell: (u64::from(row), right), source })?;
            super::position((row, column))?;
            Ok(column)
        })
        .transpose()
}
