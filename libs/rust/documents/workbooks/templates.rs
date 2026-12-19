use core::num::NonZero;
use core::{cmp, iter, mem};

use calamine::{CellType, DataType, Dimensions, Range};
use ironcalc::base::expressions::lexer::{Lexer, LexerMode};
use ironcalc::base::expressions::token::TokenType;
use ironcalc::base::expressions::utils::{is_valid_column_number, is_valid_row};
use ironcalc::base::language::get_default_language;
use ironcalc::base::locale::get_default_locale;
use rust_xlsxwriter::{ExcelDateTime, XlsxError};
use umya_spreadsheet::helper::address::{is_address, join_address};
use umya_spreadsheet::helper::coordinate::coordinate_from_index_with_lock;
use umya_spreadsheet::{CellValue, Workbook};

use crate::WorkbooksError;
use crate::cells::{DAY, Value, excel_date, excel_integer, values};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Refusal {
    #[display("is not defined")]
    Missing,
    #[display("is not one cell area")]
    Area,
    #[display("is narrower than the block")]
    Width,
    #[display("grows past the last sheet row")]
    Height,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn fill<D>(book: &mut Workbook, name: &str, block: &Range<D>) -> Result<(), WorkbooksError>
where D: CellType + DataType {
    let refused = |refusal| WorkbooksError::Template { name: name.to_owned(), refusal };
    book.read_sheet_collection()?;
    let (scope, index, defined) = iter::once((None, book.defined_names()))
        .chain(book.sheet_collection()?.iter().enumerate().map(|(sheet, worksheet)| (Some(sheet), worksheet.defined_names())))
        .flat_map(|(scope, names)| names.iter().enumerate().map(move |(index, defined)| (scope, index, defined)))
        .find(|(_, _, defined)| defined.name().chars().flat_map(char::to_lowercase).eq(name.chars().flat_map(char::to_lowercase)))
        .ok_or_else(|| refused(Refusal::Missing))?;
    let address = Some(defined.address()).filter(|address| is_address(address)).ok_or_else(|| refused(Refusal::Area))?;
    let mut lexer = Lexer::new(&address, LexerMode::A1, get_default_locale(), get_default_language());
    let (sheet_name, [start, end]) = match (lexer.next_token(), lexer.next_token()) {
        (TokenType::Reference { sheet: Some(sheet), row, column, .. }, TokenType::EOF) if is_valid_row(row) && is_valid_column_number(column) => Ok((sheet, [(row, column); 2])),
        (TokenType::Range { sheet: Some(sheet), left, right }, TokenType::EOF)
            if [left.row, right.row].into_iter().all(is_valid_row) && [left.column, right.column].into_iter().all(is_valid_column_number) =>
            Ok((sheet, [(left.row, left.column), (right.row, right.column)])),
        _ => Err(refused(Refusal::Area)),
    }?;
    let position = |(row, column): (i32, i32)| (row.cast_unsigned(), column.cast_unsigned());
    let area @ Dimensions { start: origin @ (first_row, first_column), end: (last_row, last_column) } = Dimensions::new(position(start), position(end));
    let (row_span, column_span) = block.start().zip(block.end()).map_or_default(|((top, left), (bottom, right))| (bottom - top, right - left));
    (column_span <= last_column - first_column).ok_or_else(|| refused(Refusal::Width))?;
    let epoch = book.date1904().then(|| ExcelDateTime::from_ymd(1904, 1, 1)).transpose().map_err(|source| WorkbooksError::Write { cell: origin, source })?.map_or_default(|epoch| epoch.to_excel());
    let values = values(block, origin)
        .map(|placed| -> Result<_, WorkbooksError> {
            let (at, value) = placed?;
            let mut cell = CellValue::default();
            let unwritable = |source| WorkbooksError::Write { cell: at, source };
            match value {
                Value::Integer(value) => cell.set_value_number(excel_integer(value).map_err(unwritable)?),
                Value::Number(value) => cell.set_value_number(value),
                Value::Text(value) => cell.set_value_string(value),
                Value::Boolean(value) => cell.set_value_bool(value),
                Value::DateTime(value) => {
                    let serial = excel_date(value).map_err(unwritable)?.to_excel() - epoch;
                    (serial >= 0.0).ok_or_else(|| unwritable(XlsxError::DateTimeRangeError(format!("{value} precedes the workbook date epoch"))))?;
                    cell.set_value_number(serial)
                }
                Value::Duration(value) => cell.set_value_number(value.div_duration_f64(DAY)),
                Value::Error(error) => cell.set_error(error.to_string()),
                Value::Empty => cell.set_blank(),
            };
            Ok((at, cell))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let template = book.sheet_by_name_mut(&sheet_name)?;
    let bottom = first_row.checked_add(row_span).filter(|row| is_valid_row(row.cast_signed())).ok_or_else(|| refused(Refusal::Height))?.max(last_row);
    let extra = bottom - last_row;
    template.highest_row().max(last_row).checked_add(extra).filter(|row| is_valid_row(row.cast_signed())).ok_or_else(|| refused(Refusal::Height))?;
    let growth = NonZero::new(extra);
    let styles = growth.map_or_default(|_| (first_column..=last_column).filter_map(|column| template.cell((column, first_row)).map(|cell| (column, cell.style().clone()))).collect::<Vec<_>>());
    growth
        .map(|grown| -> Result<(), WorkbooksError> {
            book.insert_new_row(&sheet_name, last_row, grown.get())?;
            let names = match scope {
                Some(local_sheet) => book.sheet_mut(local_sheet)?.defined_names_mut(),
                None => book.defined_names_mut(),
            };
            let renamed = names.get_mut(index).ok_or_else(|| refused(Refusal::Missing))?;
            let stated = mem::take(renamed);
            let [first, last] = [(first_column, first_row), (last_column, bottom)].map(|(column, row)| coordinate_from_index_with_lock(column, row, true, true));
            renamed.set_name(stated.name()).set_address(join_address(&sheet_name, &format!("{first}:{last}"))).set_hidden(stated.hidden());
            stated.has_local_sheet_id().then(|| renamed.set_local_sheet_id(stated.local_sheet_id()));
            Ok(())
        })
        .transpose()?;
    let sheet = book.sheet_by_name_mut(&sheet_name)?;
    (last_row..bottom).flat_map(|row| styles.iter().map(move |styled| (row, styled))).for_each(|(row, (column, style))| {
        sheet.cell_mut((*column, row)).set_style(style.clone());
    });
    let cells = sheet.collection_to_hashmap_mut();
    let filled = Dimensions { end: (bottom, last_column), ..area };
    match filled.len().cmp(&cells.len().saturating_cast::<u64>()) {
        cmp::Ordering::Less => (first_row..=bottom).flat_map(|row| (first_column..=last_column).map(move |column| (row, column))).for_each(|at| {
            cells.get_mut(&at).into_iter().for_each(|cell| _ = cell.set_blank());
        }),
        _ => cells.iter_mut().filter(|&(&(row, column), _)| filled.contains(row, column)).for_each(|(_, cell)| _ = cell.set_blank()),
    }
    values.into_iter().for_each(|((row, column), value)| {
        sheet.cell_mut((column, row)).set_cell_value(value);
    });
    Ok(())
}
