use std::io::{self, Cursor, Write as _};

use ironcalc::import;
use ironcalc_base::Model;
use ironcalc_base::expressions::token::Error;
use ironcalc_base::expressions::types::CellReferenceIndex;
use ironcalc_base::language::get_default_language;
use ironcalc_base::types::{ArrayKind, Cell, FormulaValue, SheetData, SpillValue};
use roxmltree::Document;
use rust_xlsxwriter::cell_range;
use umya_spreadsheet::{CellErrorType, Workbook, Worksheet, writer};
use zip::result::ZipError;
use zip::write::SimpleFileOptions;
use zip::{ZipArchive, ZipWriter};

use crate::WorkbooksError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Uncached {
    pub sheet: u32,
    pub cell: (u32, u32),

    pub kind: Error,
    pub origin: Option<CellReferenceIndex>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn recalculate(book: &mut Workbook, locale: &str, timezone: &str) -> Result<Vec<Uncached>, WorkbooksError> {
    let mut bytes = Vec::new();
    writer::xlsx::write_writer(book, &mut bytes)?;
    let workbook = import::load_from_xlsx_bytes(&compatible_styles(bytes)?, book.properties().title(), locale, timezone)?;
    let mut model = Model::from_workbook(workbook, &get_default_language().code).map_err(WorkbooksError::Model)?;

    let strings = &model.workbook.shared_strings;
    let spills = model
        .workbook
        .worksheets
        .iter_mut()
        .enumerate()
        .filter(|(_, sheet)| !sheet.shared_formulas.is_empty())
        .map(|(index, sheet)| (index, previous_spills(&mut sheet.sheet_data, strings)))
        .collect::<Vec<_>>();
    model.evaluate();

    spills.iter().try_for_each(|(index, _)| book.read_sheet(*index).map(drop))?;
    let mut uncached = Vec::new();
    spills.into_iter().try_for_each(|(index, previous)| {
        let target = book.sheet_mut(index)?;
        let data = &model.workbook.worksheets[index].sheet_data;
        previous.into_iter().filter(|&(row, column)| data.cell(row, column).is_none_or(|cell| matches!(*cell, Cell::EmptyCell { .. }))).for_each(|(row, column)| {
            target.cell_value_mut((column.cast_unsigned(), row.cast_unsigned())).set_formula_result_blank();
        });
        uncached.extend(data.cells().filter_map(|(row, column, cell)| {
            let at = (row.cast_unsigned(), column.cast_unsigned());
            let (kind, origin) = cache(target, at, cell.as_ref())?;
            Some(Uncached { sheet: index.saturating_cast(), cell: at, kind, origin: origin.and_then(|reference| model.parse_reference(reference)) })
        }));
        Ok::<_, WorkbooksError>(())
    })?;
    Ok(uncached)
}

fn compatible_styles(bytes: Vec<u8>) -> Result<Vec<u8>, WorkbooksError> {
    const STYLES: &str = "xl/styles.xml";
    let mut archive = ZipArchive::new(Cursor::new(bytes))?;
    let entry = archive.by_name(STYLES)?;
    let compression = entry.compression();
    let styles = io::read_to_string(entry).map_err(ZipError::Io)?;
    let document = Document::parse(&styles)?;

    let node = |tag| document.root_element().children().find(|node| node.has_tag_name(tag));
    let parts = match (node("cellStyleXfs"), node("cellStyles"), node("cellXfs")) {
        (Some(_), Some(_), _) | (_, _, None) => None,
        (formats, names, Some(cells)) => {
            let range = cells.range();
            let xml = styles.as_bytes();
            Some([
                &xml[..range.start],
                formats.map_or(br#"<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>"#.as_slice(), |_| b""),
                &xml[range.clone()],
                names.map_or(br#"<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>"#.as_slice(), |_| b""),
                &xml[range.end..],
            ])
        }
    };

    let cursor = archive.into_inner();
    let xlsx = match parts {
        Some(parts) => {
            let mut patched = ZipWriter::new_append(cursor)?;
            patched.hide_file(STYLES)?;
            patched.start_file(STYLES, SimpleFileOptions::default().compression_method(compression))?;
            parts.into_iter().try_for_each(|part| patched.write_all(part).map_err(ZipError::Io))?;
            patched.finish()?
        }
        None => cursor,
    };
    Ok(xlsx.into_inner())
}

fn previous_spills(data: &mut SheetData, strings: &[String]) -> Vec<(i32, i32)> {
    let snapshot = &*data;
    let restored = snapshot
        .cells()
        .filter_map(|(row, column, cell)| match cell.as_ref() {
            Cell::ArrayFormula { r: (width, height), .. } if !strings.is_empty() && (*width > 1 || *height > 1) => Some((row, column, *width, *height)),
            _ => None,
        })
        .flat_map(|(top, left, width, height)| (top..top + height).map(move |row| ((top, left), row, left + width - 1)))
        .flat_map(|(anchor, row, right)| snapshot.cells_in_row_between(row, anchor.1, right).map(move |(column, cell)| ((row, column), anchor, cell)))
        .filter_map(|(at, anchor, cell)| match cell.as_ref() {
            Cell::SharedString { si, s: style } => {
                let value = strings.get(usize::try_from(*si).ok()?)?;
                Some((at, Cell::SpillCell { a: anchor, v: SpillValue::Text(value.clone()), s: *style }))
            }
            _ => None,
        })
        .collect::<Vec<_>>();

    let spills = snapshot.cells().filter_map(|(row, column, cell)| matches!(cell.as_ref(), Cell::SpillCell { .. }).then_some((row, column))).chain(restored.iter().map(|&(at, _)| at)).collect();
    restored.into_iter().for_each(|((row, column), cell)| {
        data.set_cell(row, column, cell);
    });
    spills
}

fn cache<'cell>(worksheet: &mut Worksheet, (row, column): (u32, u32), cell: &'cell Cell) -> Option<(Error, Option<&'cell str>)> {
    let target = match cell {
        Cell::ArrayFormula { kind: ArrayKind::Dynamic, r: (width, height), .. } => {
            let target = worksheet.cell_value_mut((column, row));
            let first = (row - 1, column - 1);
            let end = (first.0 + height.cast_unsigned().saturating_sub(1), first.1 + width.cast_unsigned().saturating_sub(1));
            let reference = cell_range(first.0, first.1.saturating_cast(), end.0, end.1.saturating_cast());
            target
                .formula_obj()
                .filter(|formula| formula.reference() != reference)
                .cloned()
                .map(|mut formula| {
                    formula.set_reference(reference);
                    formula
                })
                .into_iter()
                .for_each(|formula| {
                    target.set_formula_obj(formula);
                });
            Some(target)
        }
        Cell::CellFormula { .. } | Cell::ArrayFormula { .. } | Cell::SpillCell { .. } => Some(worksheet.cell_value_mut((column, row))),
        _ => None,
    }?;

    let outcome = match cell {
        Cell::CellFormula { v: FormulaValue::Error { ei, .. }, .. } | Cell::ArrayFormula { v: FormulaValue::Error { ei, .. }, .. } | Cell::SpillCell { v: SpillValue::Error(ei), .. } => match ei {
            Error::REF => Ok(target.set_formula_result_error(CellErrorType::Ref)),
            Error::NAME => Ok(target.set_formula_result_error(CellErrorType::Name)),
            Error::VALUE => Ok(target.set_formula_result_error(CellErrorType::Value)),
            Error::DIV => Ok(target.set_formula_result_error(CellErrorType::Div0)),
            Error::NA => Ok(target.set_formula_result_error(CellErrorType::NA)),
            Error::NUM => Ok(target.set_formula_result_error(CellErrorType::Num)),
            Error::NULL => Ok(target.set_formula_result_error(CellErrorType::Null)),
            Error::ERROR | Error::NIMPL | Error::SPILL | Error::CALC | Error::CIRC => Err(ei.clone()),
        },
        Cell::CellFormula { v: FormulaValue::Boolean(value), .. } | Cell::ArrayFormula { v: FormulaValue::Boolean(value), .. } | Cell::SpillCell { v: SpillValue::Boolean(value), .. } =>
            Ok(target.set_formula_result_bool(*value)),
        Cell::CellFormula { v: FormulaValue::Number(value), .. } | Cell::ArrayFormula { v: FormulaValue::Number(value), .. } | Cell::SpillCell { v: SpillValue::Number(value), .. } =>
            Ok(target.set_formula_result_number(*value)),
        Cell::CellFormula { v: FormulaValue::Text(value), .. } | Cell::ArrayFormula { v: FormulaValue::Text(value), .. } | Cell::SpillCell { v: SpillValue::Text(value), .. } =>
            Ok(target.set_formula_result_string(value)),
        _ => Ok(target.set_formula_result_blank()),
    };

    let error = outcome.err()?;
    target.set_formula_result_blank();
    let origin = match cell {
        Cell::CellFormula { v: FormulaValue::Error { d: details, .. }, .. } | Cell::ArrayFormula { v: FormulaValue::Error { d: details, .. }, .. } => Some(details.o.as_str()),
        _ => None,
    };
    Some((error, origin))
}
