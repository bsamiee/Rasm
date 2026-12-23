use core::num::NonZero;
use core::{cmp, iter, mem};

use calamine::{CellType, DataType, Dimensions, Range};
use ironcalc_base::expressions::lexer::{Lexer, LexerMode};
use ironcalc_base::expressions::token::TokenType;
use ironcalc_base::expressions::utils::{is_valid_column_number, is_valid_row};
use ironcalc_base::language::get_default_language;
use ironcalc_base::locale::get_default_locale;
use rust_xlsxwriter::{ExcelDateTime, XlsxError, cell_range_absolute};
use umya_spreadsheet::helper::address::{is_address, join_address};
use umya_spreadsheet::{CellValue, Workbook, Worksheet};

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
    let (scope, index, address) = iter::once((None, book.defined_names()))
        .chain(book.sheet_collection_no_check().iter().enumerate().map(|(sheet, worksheet)| (Some(sheet), worksheet.defined_names())))
        .flat_map(|(scope, names)| names.iter().enumerate().map(move |(index, defined)| (scope, index, defined)))
        .find(|(_, _, defined)| defined.name().chars().flat_map(char::to_lowercase).eq(name.chars().flat_map(char::to_lowercase)))
        .map(|(scope, index, defined)| (scope, index, defined.address()))
        .ok_or_else(|| refused(Refusal::Missing))?;
    let (sheet_name, area) = single_area(&address).ok_or_else(|| refused(Refusal::Area))?;
    let Dimensions { start: origin @ (top, left), end: (last_row, right) } = area;
    (block.width() <= (right - left + 1) as usize).ok_or_else(|| refused(Refusal::Width))?;
    let bottom = top.checked_add(block.height().saturating_sub(1).saturating_cast::<u32>()).filter(|row| is_valid_row(row.cast_signed())).ok_or_else(|| refused(Refusal::Height))?.max(last_row);
    let growth = NonZero::new(bottom - last_row);

    let epoch = book.date1904().then(|| ExcelDateTime::from_ymd(1904, 1, 1)).transpose().map_err(|source| WorkbooksError::Write { cell: origin, source })?.map_or_default(|epoch| epoch.to_excel());
    let replacement = values(block, origin)
        .map(|placed| {
            let (at, value) = placed?;
            template_value(value, epoch).map(|value| (at, value)).map_err(|source| WorkbooksError::Write { cell: at, source })
        })
        .collect::<Result<Vec<_>, _>>()?;

    growth
        .map(|rows| {
            let template = book.sheet_by_name_mut(&sheet_name)?;
            let last_styled_row = template.row_dimensions_to_hashmap().keys().copied().max().unwrap_or_default();
            let last_occupied = template.highest_row().max(last_styled_row).max(last_row);
            last_occupied.checked_add(rows.get()).filter(|row| is_valid_row(row.cast_signed())).ok_or_else(|| refused(Refusal::Height))?;

            let styles = template
                .collection_by_row(top)
                .into_iter()
                .filter_map(|cell| {
                    let column = cell.coordinate().col_num();
                    (left..=right).contains(&column).then(|| (column, cell.style().clone()))
                })
                .collect::<Vec<_>>();
            book.insert_new_row(&sheet_name, last_row, rows.get())?;

            let names = match scope {
                Some(sheet) => book.sheet_mut(sheet)?.defined_names_mut(),
                None => book.defined_names_mut(),
            };
            let defined = &mut names[index];
            let before = mem::take(defined);
            let expanded = cell_range_absolute(top - 1, (left - 1).saturating_cast(), bottom - 1, (right - 1).saturating_cast());
            defined.set_name(before.name()).add_address(join_address(&sheet_name, &expanded)).set_hidden(before.hidden());
            before.has_local_sheet_id().then(|| defined.set_local_sheet_id(before.local_sheet_id()));

            let sheet = book.sheet_by_name_mut(&sheet_name)?;
            (last_row..bottom).flat_map(|row| styles.iter().map(move |styled| (row, styled))).for_each(|(row, (column, style))| {
                sheet.cell_mut((*column, row)).set_style(style.clone());
            });
            Ok::<_, WorkbooksError>(())
        })
        .transpose()?;

    let sheet = book.sheet_by_name_mut(&sheet_name)?;
    clear(sheet, Dimensions { end: (bottom, right), ..area });
    replacement.into_iter().for_each(|((row, column), value)| {
        sheet.cell_mut((column, row)).set_cell_value(value);
    });
    Ok(())
}

fn single_area(address: &str) -> Option<(String, Dimensions)> {
    is_address(address).then_some(())?;
    let mut lexer = Lexer::new(address, LexerMode::A1, get_default_locale(), get_default_language());
    let (sheet, edges) = match (lexer.next_token(), lexer.next_token()) {
        (TokenType::Reference { sheet: Some(sheet), row, column, .. }, TokenType::EOF) => Some((sheet, [(row, column); 2])),
        (TokenType::Range { sheet: Some(sheet), left, right }, TokenType::EOF) => Some((sheet, [(left.row, left.column), (right.row, right.column)])),
        _ => None,
    }?;
    edges.into_iter().all(|(row, column)| is_valid_row(row) && is_valid_column_number(column)).then(|| {
        let [start, end] = edges.map(|(row, column)| (row.cast_unsigned(), column.cast_unsigned()));
        (sheet, Dimensions::new(start, end))
    })
}

fn template_value(value: Value<'_>, epoch: f64) -> Result<CellValue, XlsxError> {
    let mut cell = CellValue::default();
    match value {
        Value::Integer(value) => cell.set_value_number(excel_integer(value)?),
        Value::Number(value) => cell.set_value_number(value),
        Value::Text(value) => cell.set_value_string(value),
        Value::Boolean(value) => cell.set_value_bool(value),
        Value::DateTime(value) => {
            let serial = excel_date(value)?.to_excel() - epoch;
            (serial >= 0.0).ok_or_else(|| XlsxError::DateTimeRangeError(format!("{value} precedes the workbook date epoch")))?;
            cell.set_value_number(serial)
        }
        Value::Duration(value) => cell.set_value_number(value.div_duration_f64(DAY)),
        Value::Error(error) => cell.set_error(error.to_string()),
        Value::Empty => cell.set_blank(),
    };
    Ok(cell)
}

fn clear(sheet: &mut Worksheet, area: Dimensions) {
    let Dimensions { start: (top, left), end: (bottom, right) } = area;
    let cells = sheet.collection_to_hashmap_mut();
    match area.len().cmp(&cells.len().saturating_cast::<u64>()) {
        cmp::Ordering::Less => (top..=bottom).flat_map(|row| (left..=right).map(move |column| (row, column))).for_each(|at| {
            cells.get_mut(&at).into_iter().for_each(|cell| _ = cell.set_blank());
        }),
        _ => cells.iter_mut().filter(|&(&(row, column), _)| area.contains(row, column)).for_each(|(_, cell)| _ = cell.set_blank()),
    }
}
