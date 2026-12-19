use core::cell::LazyCell;

use calamine::{CellErrorType, CellType, DataType, Range};
use ironcalc::base::expressions::utils::{is_valid_column_number, is_valid_row};
use rust_xlsxwriter::{ColNum, Format, Formula, RowNum, Worksheet, XlsxError};

use crate::WorkbooksError;
use crate::cells::{DAY, Value, excel_date, excel_integer, values};

pub fn block<D>(worksheet: &mut Worksheet, origin: (RowNum, ColNum), block: &Range<D>) -> Result<(), WorkbooksError>
where D: CellType + DataType {
    const MAX_STRING_LEN: usize = 32_767;
    let refused = |(row, column), source| WorkbooksError::Write { cell: (row, u32::from(column)), source };
    let cells = values(block, origin).collect::<Result<Vec<_>, _>>()?;
    cells.iter().try_for_each(|&(at @ (row, column), value)| {
        match value {
            _ if !is_valid_row(row.cast_signed().saturating_add(1)) || !is_valid_column_number(i32::from(column) + 1) => Err(XlsxError::RowColumnLimitError),
            Value::Text(text) if text.len() > MAX_STRING_LEN && text.encode_utf16().nth(MAX_STRING_LEN).is_some() => Err(XlsxError::MaxStringLengthExceeded),
            Value::Number(number) if !number.is_finite() => Err(XlsxError::ParameterError(format!("Excel cannot represent the number {number}"))),
            Value::DateTime(datetime) => excel_date(datetime).map(drop),
            Value::Integer(value) => excel_integer(value).map(drop),
            Value::Error(error) => error_formula(error).map(drop),
            Value::Number(_) | Value::Text(_) | Value::Boolean(_) | Value::Duration(_) | Value::Empty => Ok(()),
        }
        .map_err(|source| refused(at, source))
    })?;
    let datetime = LazyCell::new(|| Format::new().set_num_format("yyyy-mm-dd hh:mm:ss"));
    let duration = LazyCell::new(|| Format::new().set_num_format_index(46));
    cells.into_iter().try_for_each(|(at @ (row, column), value)| {
        match value {
            Value::Integer(value) => excel_integer(value).and_then(|number| worksheet.write_number(row, column, number)),
            Value::Number(number) => worksheet.write_number(row, column, number),
            Value::Text(text) => worksheet.write_string(row, column, text),
            Value::Boolean(boolean) => worksheet.write_boolean(row, column, boolean),
            Value::DateTime(moment) => excel_date(moment).and_then(|moment| worksheet.write_datetime_with_format(row, column, moment, &datetime)),
            Value::Duration(elapsed) => worksheet.write_number_with_format(row, column, elapsed.div_duration_f64(DAY), &duration),
            Value::Error(error) => error_formula(error).and_then(|formula| worksheet.write_formula(row, column, formula)),
            Value::Empty => Ok(&mut *worksheet),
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
