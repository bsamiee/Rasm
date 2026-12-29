use core::iter;

use calamine::{DataType, Dimensions};
use rust_xlsxwriter::{ColNum, RowNum, Table, TableColumn, Worksheet, XlsxError};

use crate::cells::Value;
use crate::{RowError, WorkbooksError};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn rows<D, E>(worksheet: &mut Worksheet, (top, left): (RowNum, ColNum), source: impl IntoIterator<Item = Result<impl AsRef<[D]>, E>>) -> Result<Option<Dimensions>, RowError<E>>
where D: DataType {
    Ok(place(worksheet, (top, left), None, source)?.map(|(bottom, right)| Dimensions::new((top, u32::from(left)), (bottom, u32::from(right)))))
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
    let (bottom, right) =
        place(&mut worksheet, origin, Some((&spec, columns)), source)?.ok_or_else(|| super::refused(origin, XlsxError::TableError("a table needs at least one data cell".to_owned())))?;

    let spec = match columns {
        [] => spec,
        _ => spec.set_columns(columns),
    };
    worksheet.add_table(top, left, bottom, right, &spec).map_err(|error| super::refused(origin, error))?;
    Ok((worksheet, Dimensions::new((top, u32::from(left)), (bottom, u32::from(right)))))
}

fn place<D, E>(
    worksheet: &mut Worksheet,
    origin @ (top, left): (RowNum, ColNum),
    table: Option<(&Table, &[TableColumn])>,
    rows: impl IntoIterator<Item = Result<impl AsRef<[D]>, E>>,
) -> Result<Option<(RowNum, ColNum)>, RowError<E>>
where
    D: DataType,
{
    let (first, configured, footer) = match table {
        Some((spec, columns)) => (top.saturating_add(u32::from(spec.has_header_row())), last_column(origin, columns.len())?, u32::from(spec.has_total_row())),
        None => (top, None, 0),
    };
    iter::zip(rows, first..=RowNum::MAX).try_fold(None, |placed, (result, row)| {
        let record = result.map_err(|source| RowError::Source { row, source })?;
        let cells = record.as_ref();
        let bottom = row.saturating_add(footer);
        super::position((bottom, left))?;
        let right = last_column((row, left), cells.len())?.max(placed.map(|(_, prior)| prior).or(configured));
        iter::zip(cells, left..=ColNum::MAX).try_for_each(|(cell, column)| {
            let value = Value::from_cell((row, u32::from(column)), cell)?;
            worksheet.write(row, column, value).map(drop).map_err(|source| super::refused((row, column), source))
        })?;
        Ok(right.map(|column| (bottom, column)))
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
