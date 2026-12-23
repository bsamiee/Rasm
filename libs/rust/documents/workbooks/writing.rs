use core::cell::LazyCell;

use calamine::{CellErrorType, CellType, DataType, Range};
use ironcalc_base::expressions::utils::{is_valid_column_number, is_valid_row};
use rust_xlsxwriter::{ColNum, ExcelDateTime, Format, Formula, RowNum, Worksheet, XlsxError};

use crate::WorkbooksError;
use crate::cells::{DAY, Value, excel_date, excel_integer, values};

// --- [TYPES] ---------------------------------------------------------------------------

enum Cell<'source> {
    Number(f64, Option<&'source Format>),
    DateTime(ExcelDateTime, &'source Format),
    Text(&'source str),
    Boolean(bool),
    Formula(Formula),
    Empty,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn block<D>(worksheet: &mut Worksheet, origin: (RowNum, ColNum), block: &Range<D>) -> Result<(), WorkbooksError>
where D: CellType + DataType {
    const MAX_STRING_LEN: usize = 32_767;

    let refused = |(row, column), source| WorkbooksError::Write { cell: (row, u32::from(column)), source };
    let cells = values(block, origin).collect::<Result<Vec<_>, _>>()?;
    let datetime = LazyCell::new(|| Format::new().set_num_format("yyyy-mm-dd hh:mm:ss"));
    let duration = LazyCell::new(|| Format::new().set_num_format_index(46));
    let encoded = cells
        .into_iter()
        .map(|(at @ (row, column), value)| {
            let cell = match value {
                _ if !is_valid_row(row.cast_signed().saturating_add(1)) || !is_valid_column_number(i32::from(column) + 1) => Err(XlsxError::RowColumnLimitError),
                Value::Text(text) if text.len() > MAX_STRING_LEN && text.encode_utf16().nth(MAX_STRING_LEN).is_some() => Err(XlsxError::MaxStringLengthExceeded),
                Value::Number(number) if !number.is_finite() => Err(XlsxError::ParameterError(format!("Excel cannot represent the number {number}"))),
                Value::Text(text) => Ok(Cell::Text(text)),
                Value::Number(number) => Ok(Cell::Number(number, None)),
                Value::Integer(value) => excel_integer(value).map(|number| Cell::Number(number, None)),
                Value::DateTime(value) => excel_date(value).map(|value| Cell::DateTime(value, &datetime)),
                Value::Duration(value) => Ok(Cell::Number(value.div_duration_f64(DAY), Some(&duration))),
                Value::Boolean(value) => Ok(Cell::Boolean(value)),
                Value::Error(error) => error_formula(error).map(Cell::Formula),
                Value::Empty => Ok(Cell::Empty),
            };
            cell.map(|cell| (at, cell)).map_err(|source| refused(at, source))
        })
        .collect::<Result<Vec<_>, _>>()?;

    encoded.into_iter().try_for_each(|(at @ (row, column), cell)| {
        match cell {
            Cell::Number(value, None) => worksheet.write_number(row, column, value),
            Cell::Number(value, Some(format)) => worksheet.write_number_with_format(row, column, value, format),
            Cell::DateTime(value, format) => worksheet.write_datetime_with_format(row, column, value, format),
            Cell::Text(value) => worksheet.write_string(row, column, value),
            Cell::Boolean(value) => worksheet.write_boolean(row, column, value),
            Cell::Formula(value) => worksheet.write_formula(row, column, value),
            Cell::Empty => Ok(&mut *worksheet),
        }
        .map(drop)
        .map_err(|source| refused(at, source))
    })
}

fn error_formula(error: &CellErrorType) -> Result<Formula, XlsxError> {
    let token = match error {
        CellErrorType::GettingData => Ok("#GETTING_DATA".to_owned()),
        CellErrorType::Div0 | CellErrorType::NA | CellErrorType::Name | CellErrorType::Null | CellErrorType::Num | CellErrorType::Ref | CellErrorType::Value => Ok(error.to_string()),
        _ => Err(XlsxError::ParameterError(format!("XLSX writer cannot encode the cell error {error}"))),
    }?;
    Ok(Formula::new(&token).set_result(token))
}
