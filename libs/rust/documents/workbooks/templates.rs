use core::num::NonZero;
use core::{cmp, iter, mem};

use calamine::{Data, Range};
use ironcalc::base::expressions::lexer::{Lexer, LexerMode};
use ironcalc::base::expressions::token::TokenType;
use ironcalc::base::expressions::utils::is_valid_row;
use ironcalc::base::language::get_default_language;
use ironcalc::base::locale::get_default_locale;
use jiff::civil;
use umya_spreadsheet::helper::address::{is_address, join_address};
use umya_spreadsheet::helper::coordinate::coordinate_from_index_with_lock;
use umya_spreadsheet::{CellValue, Workbook};

use crate::WorkbooksError;
use crate::cells::{DAY, Value, excel, values};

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

pub fn fill(book: &mut Workbook, name: &str, block: &Range<Data>) -> Result<(), WorkbooksError> {
    let refused = |refusal| WorkbooksError::Template { name: name.to_owned(), refusal };
    let (scope, index, defined) = iter::once((None, book.defined_names()))
        .chain(book.sheet_collection_no_check().iter().enumerate().map(|(sheet, worksheet)| (Some(sheet), worksheet.defined_names())))
        .flat_map(|(scope, names)| names.iter().enumerate().map(move |(index, defined)| (scope, index, defined)))
        .find(|(_, _, defined)| defined.name().chars().flat_map(char::to_lowercase).eq(name.chars().flat_map(char::to_lowercase)))
        .ok_or_else(|| refused(Refusal::Missing))?;
    let address = Some(defined.address()).filter(|address| is_address(address)).ok_or_else(|| refused(Refusal::Area))?;
    let mut lexer = Lexer::new(&address, LexerMode::A1, get_default_locale(), get_default_language());
    let (sheet_name, spans) = match (lexer.next_token(), lexer.next_token()) {
        (TokenType::Reference { sheet: Some(sheet), row: row @ 1.., column, .. }, TokenType::EOF) => Ok((sheet, [[row, row], [column, column]])),
        (TokenType::Range { sheet: Some(sheet), left, right }, TokenType::EOF) if left.row.min(right.row) > 0 => Ok((sheet, [[left.row, right.row], [left.column, right.column]])),
        _ => Err(refused(Refusal::Area)),
    }?;
    let [[first_row, last_row], [first_column, last_column]] = spans.map(|[start, end]| cmp::minmax(start, end).map(i32::cast_unsigned));
    let (row_span, column_span) = block.start().zip(block.end()).map_or_default(|((top, left), (bottom, right))| (bottom - top, right - left));
    (column_span <= last_column - first_column).ok_or_else(|| refused(Refusal::Width))?;
    let origin = (first_row, first_column);
    let serial = |at, datetime| excel(datetime).map(|moment| moment.to_excel()).map_err(|source| WorkbooksError::Write { cell: at, source });
    let epoch = book.date1904().then(|| serial(origin, civil::date(1904, 1, 1).into())).transpose()?.unwrap_or_default();
    let values = values(block, origin)
        .map(|placed| -> Result<_, WorkbooksError> {
            let (at, value) = placed?;
            let mut cell = CellValue::default();
            match value {
                Value::Integer(integer) => cell.set_value_number(integer as f64),
                Value::Number(number) => cell.set_value_number(number),
                Value::Text(text) => cell.set_value_string(text),
                Value::Boolean(boolean) => cell.set_value_bool(boolean),
                Value::DateTime(datetime) => cell.set_value_number(serial(at, datetime)? - epoch),
                Value::Duration(duration) => cell.set_value_number(duration.div_duration_f64(DAY)),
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
    sheet.collection_to_hashmap_mut().iter_mut().filter(|&(&(row, column), _)| (first_row..=bottom).contains(&row) && (first_column..=last_column).contains(&column)).for_each(|(_, cell)| {
        cell.set_blank();
    });
    values.into_iter().for_each(|((row, column), value)| {
        sheet.cell_mut((column, row)).set_cell_value(value);
    });
    Ok(())
}
