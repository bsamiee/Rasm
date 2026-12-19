use core::cell::LazyCell;

use calamine::{CellErrorType, Data, Range};
use ironcalc::base::expressions::utils::{is_valid_column_number, is_valid_row};
use rust_xlsxwriter::{ColNum, Format, Formula, RowNum, Worksheet, XlsxError};

use crate::WorkbooksError;
use crate::cells::{DAY, Value, excel, values};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn block(worksheet: &mut Worksheet, origin: (RowNum, ColNum), block: &Range<Data>) -> Result<(), WorkbooksError> {
    const MAX_STRING_LEN: usize = 32_767;
    let datetime_format = LazyCell::new(|| Format::new().set_num_format("yyyy-mm-dd hh:mm:ss"));
    let duration_format = LazyCell::new(|| Format::new().set_num_format_index(46));
    let values = values(block, origin).collect::<Result<Vec<_>, _>>()?;
    values.iter().try_for_each(|&((row, column), value)| {
        match value {
            _ if !is_valid_row(row.cast_signed().saturating_add(1)) || !is_valid_column_number(i32::from(column) + 1) => Err(XlsxError::RowColumnLimitError),
            Value::Text(text) if text.len() > MAX_STRING_LEN && text.encode_utf16().nth(MAX_STRING_LEN).is_some() => Err(XlsxError::MaxStringLengthExceeded),
            Value::DateTime(datetime) => excel(datetime).map(drop),
            Value::Integer(_) | Value::Number(_) | Value::Text(_) | Value::Boolean(_) | Value::Duration(_) | Value::Error(_) | Value::Empty => Ok(()),
        }
        .map_err(|source| WorkbooksError::Write { cell: (row, u32::from(column)), source })
    })?;
    values.into_iter().try_for_each(|((row, column), value)| {
        match value {
            Value::Integer(integer) => worksheet.write(row, column, integer),
            Value::Number(number) => worksheet.write(row, column, number),
            Value::Text(text) => worksheet.write(row, column, text),
            Value::Boolean(boolean) => worksheet.write(row, column, boolean),
            Value::DateTime(datetime) => excel(datetime).and_then(|moment| worksheet.write_with_format(row, column, moment, &datetime_format)),
            Value::Duration(duration) => worksheet.write_with_format(row, column, duration.div_duration_f64(DAY), &duration_format),
            Value::Error(CellErrorType::GettingData) => worksheet.write(row, column, Formula::new("=#GETTING_DATA").set_result("#GETTING_DATA")),
            Value::Error(error) => {
                let text = error.to_string();
                worksheet.write(row, column, Formula::new(&text).set_result(text))
            }
            Value::Empty => Ok(&mut *worksheet),
        }
        .map(drop)
        .map_err(|source| WorkbooksError::Write { cell: (row, u32::from(column)), source })
    })
}
