use core::ops::RangeInclusive;
use std::sync::Arc;

use calamine::{CellType, DataType, DeError, Range};
use formualizer_common::{DateSystem, date_to_serial_for, try_serial_to_date_for, validate_excel_serial};
use formualizer_workbook::{IoError, Workbook, XlsxCellContent, XlsxCellEdit, XlsxRecalculateOptions, XlsxRecalculateResult, recalculate_xlsx_bytes, with_cell_context};
use xlsx_intact::{CellValue, WorksheetMut};

use crate::WorkbooksError;
use crate::cells::{DAY, Value, excel_date, excel_error, excel_integer};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TABLE_ROWS]

pub fn append<D>(sheet: &mut WorksheetMut<'_>, table: &str, source: &Range<D>) -> Result<Option<RangeInclusive<u32>>, WorkbooksError>
where D: CellType + DataType {
    let (top, left) = source.start().unwrap_or_default();
    let mut rows = (top..=u32::MAX).zip(source.rows());
    rows.next().map_or(Ok(None), |(header_row, header)| {
        let columns = (left..=u32::MAX)
            .zip(header)
            .map(|(column, data)| {
                data.get_string()
                    .filter(|name| !name.trim().is_empty())
                    .ok_or_else(|| WorkbooksError::Header { row: header_row, source: DeError::Custom(format!("column {column} needs a nonempty text header")) })
            })
            .collect::<Result<Vec<_>, _>>()?;
        let values = rows.flat_map(|(row, values)| (left..=u32::MAX).zip(values).map(move |(column, data)| encode((row, column), data))).collect::<Result<Vec<_>, _>>()?;

        match source.height() {
            0 | 1 => Ok(None),
            2 => {
                let fields = core::iter::zip(columns, values).collect::<Vec<_>>();
                let row = sheet.append_table_row(table, &fields)?.row;
                Ok(Some(row..=row))
            }
            _ => {
                let (first, last) = sheet.append_table_rows(table, &columns, &values.chunks_exact(source.width()).collect::<Vec<_>>())?;
                Ok(Some(first..=last))
            }
        }
    })
}

fn encode(at @ (row, column): (u32, u32), data: &impl DataType) -> Result<CellValue, WorkbooksError> {
    let write = |source| WorkbooksError::Write { cell: at, source };
    Ok(match Value::from_cell(at, data)?.excel().map_err(write)? {
        Value::Integer(value) => CellValue::Number(excel_integer(value).map_err(write)?),
        Value::Number(value) => CellValue::Number(value),
        Value::Text(value) => CellValue::Text(value.to_owned()),
        Value::Boolean(value) => CellValue::Bool(value),
        Value::Date(value) => CellValue::DateTime(excel_date(&value).map_err(write)?.to_excel()),
        Value::Time(value) => CellValue::Number(excel_date(&value).map_err(write)?.to_excel()),
        Value::DateTime(value) => CellValue::DateTime(excel_date(&value).map_err(write)?.to_excel()),
        Value::Duration(value) => CellValue::Number(value.div_duration_f64(DAY)),
        Value::Error(value) => CellValue::Error(excel_error(value).parse().map_err(|source: xlsx_intact::Error| source.context(format!("source row {row}, column {column}")))?),
        Value::Empty => CellValue::Empty,
    })
}

// --- [RANGES]

pub fn revise<'source, D>(
    source: Arc<[u8]>,
    options: XlsxRecalculateOptions,
    ranges: impl IntoIterator<Item = (&'source str, (u32, u32), &'source Range<D>)>,
) -> Result<XlsxRecalculateResult, WorkbooksError>
where
    D: 'source + CellType + DataType,
{
    let mut ranges = ranges.into_iter().filter(|&(_, _, range)| !range.is_empty()).peekable();
    match ranges.peek() {
        None => recalculate_xlsx_bytes(&source, options).map_err(WorkbooksError::from),
        Some(_) => {
            let mut book = Workbook::open_preserving(source, options)?;
            replace_ranges(&mut book, ranges)?;
            book.evaluate_all()?;
            book.to_preserved_xlsx_bytes().map_err(WorkbooksError::from)
        }
    }
}

pub fn replace_ranges<'source, D>(book: &mut Workbook, ranges: impl IntoIterator<Item = (&'source str, (u32, u32), &'source Range<D>)>) -> Result<(), WorkbooksError>
where D: 'source + CellType + DataType {
    let system = book.engine().config.date_system;
    let epoch = date_to_serial_for(DateSystem::Excel1900, &try_serial_to_date_for(system, 0.0).map_err(IoError::from)?);
    let edits = ranges.into_iter().flat_map(|(sheet, origin, source)| replacements((system, epoch), sheet, origin, source)).collect::<Result<Vec<_>, _>>()?;
    book.apply_preserving_edits(&edits).map_err(WorkbooksError::from)
}

fn replacements<'range, D>((system, epoch): (DateSystem, f64), sheet: &'range str, (top, left): (u32, u32), data: &'range Range<D>) -> impl Iterator<Item = Result<XlsxCellEdit, WorkbooksError>>
where D: CellType + DataType {
    let (source_row, source_column) = data.start().unwrap_or_default();
    data.cells().map(move |(down, across, data)| {
        let [down, across] = [down, across].map(usize::saturating_cast::<u32>);
        let target = (u64::from(top) + u64::from(down) + 1, u64::from(left) + u64::from(across) + 1);
        let (row, col) = u32::try_from(target.0).and_then(|row| u32::try_from(target.1).map(|col| (row, col))).map_err(|source| WorkbooksError::Coordinate { cell: target, source })?;
        let write = |error| with_cell_context(error, sheet, row, col);
        let value = Value::from_cell((source_row + down, source_column + across), data)?.excel().map_err(write)?;
        let serial_date = |serial: f64| {
            let serial = serial - epoch;
            validate_excel_serial(system, serial).map(|()| XlsxCellContent::Number(serial)).map_err(|error| with_cell_context(error, sheet, row, col))
        };
        let content = match value {
            Value::Integer(value) => excel_integer(value).map(XlsxCellContent::Number).map_err(write),
            Value::Number(value) => Ok(XlsxCellContent::Number(value)),
            Value::Text(value) => Ok(XlsxCellContent::Text(value.to_owned())),
            Value::Boolean(value) => Ok(XlsxCellContent::Boolean(value)),
            Value::DateTime(value) => serial_date(excel_date(&value).map_err(write)?.to_excel()),
            Value::Date(value) => serial_date(excel_date(&value).map_err(write)?.to_excel()),
            Value::Time(value) => Ok(XlsxCellContent::Number(excel_date(&value).map_err(write)?.to_excel())),
            Value::Duration(value) => Ok(XlsxCellContent::Number(value.div_duration_f64(DAY))),
            Value::Error(error) => Err(IoError::Unsupported { feature: "literal error edit".to_owned(), context: format!("{sheet} row {row}, column {col}, {error}") }),
            Value::Empty => Ok(XlsxCellContent::Clear),
        }?;
        Ok(XlsxCellEdit { sheet: sheet.to_owned(), row, col, content })
    })
}
