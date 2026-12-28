use core::mem;
use std::collections::BTreeMap;

use ironcalc::import::load_from_xlsx_bytes;
use ironcalc_base::Model;
use ironcalc_base::cell::CellValue;
use ironcalc_base::expressions::token::Error;
use ironcalc_base::expressions::types::CellReferenceIndex;
use ironcalc_base::language::get_default_language;
use ironcalc_base::types::{ArrayKind, Cell, ErrorDetails, FormulaValue, SheetData, SpillValue};
use itertools::Itertools as _;
use rust_xlsxwriter::cell_range;
use umya_spreadsheet::{CellErrorType, Workbook, Worksheet, writer};

use crate::WorkbooksError;
use crate::cells::Value;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub enum Uncached {
    Error { at: CellReferenceIndex, kind: Error, details: Option<ErrorDetails> },
    Unevaluated { at: CellReferenceIndex },
    TextTooLong { at: CellReferenceIndex },
}

#[derive(derive_more::Debug)]
pub struct Session<'document, 'language> {
    #[debug(skip)]
    book: &'document mut Workbook,
    #[debug(skip)]
    model: Model<'language>,
    pending: BTreeMap<usize, BTreeMap<(i32, i32), CellValue>>,
    spills: Vec<Vec<(i32, i32)>>,
}

impl<'document, 'language> Session<'document, 'language> {
    pub fn new(book: &'document mut Workbook, locale: &str, timezone: &str, language: &'language str) -> Result<Self, WorkbooksError> {
        let model = model(book, locale, timezone, language)?;
        let spills = model
            .workbook
            .worksheets
            .iter()
            .map(|sheet| {
                (!sheet.shared_formulas.is_empty())
                    .then(|| sheet.sheet_data.cells().filter_map(|(row, column, cell)| matches!(*cell, Cell::SpillCell { .. }).then_some((row, column))).collect())
                    .unwrap_or_default()
            })
            .collect();
        Ok(Self { book, model, pending: BTreeMap::new(), spills })
    }

    #[must_use]
    pub const fn model(&self) -> &Model<'language> { &self.model }

    pub fn set_input(&mut self, at: CellReferenceIndex, value: CellValue) -> Result<(), WorkbooksError> {
        let CellReferenceIndex { sheet, row, column } = at;
        let refused = |reason| WorkbooksError::Calculation { at, reason };
        let worksheet = self.model.workbook.worksheet(sheet).map_err(refused)?;
        let input = !worksheet.is_covered_cell(row, column) && worksheet.cell(row, column).is_none_or(|cell| !cell.has_formula() && !matches!(*cell, Cell::SpillCell { .. }));
        input.then_some(()).ok_or_else(|| refused("cell belongs to a formula or covered merged area".to_owned()))?;
        match &value {
            CellValue::None => Value::Empty,
            CellValue::String(text) => Value::Text(text),
            CellValue::Number(number) => Value::Number(*number),
            CellValue::Boolean(flag) => Value::Boolean(*flag),
        }
        .excel()
        .map_err(|source| refused(source.to_string()))?;
        match &value {
            CellValue::None => self.model.workbook.worksheet_mut(sheet).and_then(|worksheet| worksheet.cell_clear_contents(row, column)),
            CellValue::String(text) => self.model.update_cell_with_text(sheet, row, column, text),
            CellValue::Number(number) => self.model.update_cell_with_number(sheet, row, column, *number),
            CellValue::Boolean(flag) => self.model.update_cell_with_bool(sheet, row, column, *flag),
        }
        .map_err(refused)?;
        drop(self.pending.entry(sheet.saturating_cast()).or_default().insert((row, column), value));
        Ok(())
    }

    pub fn recalculate(&mut self) -> Result<Vec<Uncached>, WorkbooksError> {
        let active = self.model.workbook.worksheets.iter().enumerate().filter_map(|(index, sheet)| (!sheet.shared_formulas.is_empty()).then_some(index));
        let sheets = active.merge(self.pending.keys().copied()).dedup().collect::<Vec<_>>();
        sheets.iter().try_for_each(|&index| self.book.read_sheet(index).map(drop))?;
        self.model.evaluate();

        let mut pending = mem::take(&mut self.pending);
        let mut uncached = Vec::new();
        sheets.into_iter().try_for_each(|index| {
            let target = self.book.sheet_mut(index)?;
            pending.remove(&index).into_iter().flatten().for_each(|((row, column), value)| {
                let cell = target.cell_value_mut((column.cast_unsigned(), row.cast_unsigned()));
                match value {
                    CellValue::None => cell.set_blank(),
                    CellValue::String(text) => cell.set_value_string(text),
                    CellValue::Number(number) => cell.set_value_number(number),
                    CellValue::Boolean(flag) => cell.set_value_bool(flag),
                };
            });
            let sheet = &self.model.workbook.worksheets[index];
            (!sheet.shared_formulas.is_empty()).then(|| {
                uncached.extend(publish(target, index.saturating_cast(), &sheet.sheet_data, &mut self.spills[index]));
            });
            Ok::<_, WorkbooksError>(())
        })?;
        Ok(uncached)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn model<'language>(book: &mut Workbook, locale: &str, timezone: &str, language: &'language str) -> Result<Model<'language>, WorkbooksError> {
    let mut bytes = Vec::new();
    let preferences = book.calculation_properties().full_calc_on_load().then(|| {
        let preferences = book.calculation_properties_mut();
        let original = preferences.clone();
        preferences.set_full_calc_on_load(false);
        original
    });
    let written = writer::xlsx::write_writer_light(book, &mut bytes);
    preferences.into_iter().for_each(|preferences| _ = book.set_calculation_properties(preferences));
    written?;

    let mut model = load_from_xlsx_bytes(&bytes, book.properties().title(), locale, timezone, language)?;
    let workbook = &mut model.workbook;
    workbook
        .worksheets
        .iter_mut()
        .filter(|sheet| !sheet.shared_formulas.is_empty() && !workbook.shared_strings.is_empty())
        .for_each(|sheet| restore_spill_strings(&mut sheet.sheet_data, &workbook.shared_strings));
    Ok(model)
}

pub fn recalculate(book: &mut Workbook, locale: &str, timezone: &str) -> Result<Vec<Uncached>, WorkbooksError> {
    Session::new(book, locale, timezone, &get_default_language().code)?.recalculate()
}

fn publish<'sheet>(
    target: &'sheet mut Worksheet,
    sheet: u32,
    data: &'sheet SheetData,
    spills: &'sheet mut Vec<(i32, i32)>,
) -> impl Iterator<Item = Uncached> {
    spills.drain(..).filter(|&(row, column)| data.cell(row, column).is_none_or(|cell| matches!(*cell, Cell::EmptyCell { .. }))).for_each(|(row, column)| {
        target.cell_value_mut((column.cast_unsigned(), row.cast_unsigned())).set_blank();
    });
    data.cells().filter_map(move |(row, column, cell)| {
        matches!(*cell, Cell::SpillCell { .. }).then(|| spills.push((row, column)));
        cache(target, CellReferenceIndex { sheet, row, column }, cell.as_ref())
    })
}

fn restore_spill_strings(data: &mut SheetData, strings: &[String]) {
    let restored = data
        .cells()
        .filter_map(|(row, column, cell)| match *cell {
            Cell::ArrayFormula { r: (width, height), .. } if width > 1 || height > 1 => Some((row, column, width, height)),
            _ => None,
        })
        .flat_map(|(top, left, width, height)| (top..top + height).map(move |row| (row, (top, left), left + width - 1)))
        .flat_map(|(row, anchor, right)| data.cells_in_row_between(row, anchor.1, right).map(move |(column, cell)| (row, column, anchor, cell)))
        .filter_map(|(row, column, anchor, cell)| match *cell {
            Cell::SharedString { si, s } => {
                let value = strings.get(usize::try_from(si).ok()?)?;
                Some((row, column, Cell::SpillCell { a: anchor, v: SpillValue::Text(value.clone()), s }))
            }
            _ => None,
        })
        .collect::<Vec<_>>();
    restored.into_iter().for_each(|(row, column, cell)| drop(data.set_cell(row, column, cell)));
}

fn cache(worksheet: &mut Worksheet, at: CellReferenceIndex, cell: &Cell) -> Option<Uncached> {
    let address = (at.column.cast_unsigned(), at.row.cast_unsigned());
    let target = match cell {
        Cell::ArrayFormula { kind: ArrayKind::Dynamic, r: (width, height), .. } => {
            let target = worksheet.cell_value_mut(address);
            let (column, row) = (address.0 - 1, address.1 - 1);
            let reference = cell_range(
                row,
                column.saturating_cast(),
                row + height.cast_unsigned().saturating_sub(1),
                (column + width.cast_unsigned().saturating_sub(1)).saturating_cast(),
            );
            target
                .formula_obj()
                .filter(|formula| formula.reference() != reference)
                .cloned()
                .map(|mut formula| {
                    formula.set_reference(reference);
                    formula
                })
                .into_iter()
                .for_each(|formula| _ = target.set_formula_obj(formula));
            Some(target)
        }
        Cell::CellFormula { .. } | Cell::ArrayFormula { .. } | Cell::SpillCell { .. } => Some(worksheet.cell_value_mut(address)),
        _ => None,
    }?;
    let cell_error = |target: &mut umya_spreadsheet::CellValue, kind: &Error, details: Option<&ErrorDetails>| match kind.to_string().parse::<CellErrorType>() {
        Ok(error) => {
            target.set_formula_result_error(error);
            None
        }
        Err(_) => Some(Uncached::Error { at, kind: kind.clone(), details: details.cloned() }),
    };
    let missing = match cell {
        Cell::CellFormula { v: FormulaValue::Error { ei, d }, .. } | Cell::ArrayFormula { v: FormulaValue::Error { ei, d }, .. } => cell_error(target, ei, Some(d)),
        Cell::SpillCell { v: SpillValue::Error(ei), .. } => cell_error(target, ei, None),
        Cell::CellFormula { v: FormulaValue::Boolean(value), .. } | Cell::ArrayFormula { v: FormulaValue::Boolean(value), .. } | Cell::SpillCell { v: SpillValue::Boolean(value), .. } => {
            target.set_formula_result_bool(*value);
            None
        }
        Cell::CellFormula { v: FormulaValue::Number(value), .. } | Cell::ArrayFormula { v: FormulaValue::Number(value), .. } | Cell::SpillCell { v: SpillValue::Number(value), .. } => {
            target.set_formula_result_number(*value);
            None
        }
        Cell::CellFormula { v: FormulaValue::Text(value), .. } | Cell::ArrayFormula { v: FormulaValue::Text(value), .. } | Cell::SpillCell { v: SpillValue::Text(value), .. } => {
            match Value::Text(value).excel() {
                Ok(_) => {
                    target.set_formula_result_string(value);
                    None
                }
                Err(_) => Some(Uncached::TextTooLong { at }),
            }
        }
        _ => Some(Uncached::Unevaluated { at }),
    };
    missing.is_some().then(|| _ = target.set_formula_result_blank());
    missing
}
