use core::iter;
use std::io::{self, Cursor, Write as _};

use ironcalc::import;
use ironcalc_base::Model;
use ironcalc_base::expressions::token::Error;
use ironcalc_base::language::get_default_language;
use ironcalc_base::types::{Cell, FormulaValue, SpillValue};
use roxmltree::Document;
use umya_spreadsheet::{CellErrorType, Workbook, Worksheet, writer};
use zip::result::ZipError;
use zip::write::SimpleFileOptions;
use zip::{ZipArchive, ZipWriter};

use crate::WorkbooksError;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Uncached {
    pub sheet: u32,
    pub cell: (u32, u32),
    pub kind: Error,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn recalculate(book: &mut Workbook, locale: &str, timezone: &str) -> Result<Vec<Uncached>, WorkbooksError> {
    const STYLES: &str = "xl/styles.xml";
    let mut bytes = Vec::new();
    writer::xlsx::write_writer(book, &mut bytes)?;
    let mut archive = ZipArchive::new(Cursor::new(bytes))?;
    let entry = archive.by_name(STYLES)?;
    let compression = entry.compression();
    let styles = io::read_to_string(entry).map_err(ZipError::Io)?;
    let root = Document::parse(&styles)?;
    let node = |tag| root.root_element().children().find(|node| node.has_tag_name(tag));
    let (formats, names) = (node("cellStyleXfs"), node("cellStyles"));
    let replacement = node("cellXfs").filter(|_| formats.is_none() || names.is_none()).and_then(|cells| {
        let range = cells.range();
        let (before, rest) = styles.split_at_checked(range.start)?;
        let (body, after) = rest.split_at_checked(range.len())?;
        Some([
            before,
            formats.map_or(r#"<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>"#, |_| ""),
            body,
            names.map_or(r#"<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>"#, |_| ""),
            after,
        ])
    });
    let xlsx = match (replacement, archive.into_inner()) {
        (Some(parts), cursor) => {
            let mut patched = ZipWriter::new_append(cursor)?;
            patched.hide_file(STYLES)?;
            patched.start_file(STYLES, SimpleFileOptions::default().compression_method(compression))?;
            parts.into_iter().try_for_each(|part| patched.write_all(part.as_bytes()).map_err(ZipError::Io))?;
            patched.finish()?
        }
        (None, cursor) => cursor,
    }
    .into_inner();
    let workbook = import::load_from_xlsx_bytes(&xlsx, book.properties().title(), locale, timezone)?;
    drop(xlsx);
    drop(root);
    drop(styles);
    let mut model = Model::from_workbook(workbook, &get_default_language().code).map_err(WorkbooksError::Model)?;
    model.evaluate();
    let cache = |worksheet: &mut Worksheet, sheet, row: i32, column: i32, cell: &Cell| {
        (cell.has_formula() || matches!(cell, Cell::SpillCell { .. })).then_some(())?;
        let (row, column) = (row.cast_unsigned(), column.cast_unsigned());
        let target = worksheet.cell_mut((column, row));
        let result = match cell {
            Cell::CellFormula { v: FormulaValue::Unevaluated, .. } | Cell::ArrayFormula { v: FormulaValue::Unevaluated, .. } => Some(Ok(target.set_formula_result_blank())),
            Cell::CellFormula { v: FormulaValue::Boolean(value), .. } | Cell::ArrayFormula { v: FormulaValue::Boolean(value), .. } | Cell::SpillCell { v: SpillValue::Boolean(value), .. } =>
                Some(Ok(target.set_formula_result_bool(*value))),
            Cell::CellFormula { v: FormulaValue::Number(value), .. } | Cell::ArrayFormula { v: FormulaValue::Number(value), .. } | Cell::SpillCell { v: SpillValue::Number(value), .. } =>
                Some(Ok(target.set_formula_result_number(*value))),
            Cell::CellFormula { v: FormulaValue::Text(value), .. } | Cell::ArrayFormula { v: FormulaValue::Text(value), .. } | Cell::SpillCell { v: SpillValue::Text(value), .. } =>
                Some(Ok(target.set_formula_result_string(value))),
            Cell::CellFormula { v: FormulaValue::Error { ei, .. }, .. } | Cell::ArrayFormula { v: FormulaValue::Error { ei, .. }, .. } | Cell::SpillCell { v: SpillValue::Error(ei), .. } => {
                let cached = match ei {
                    Error::REF => Ok(CellErrorType::Ref),
                    Error::NAME => Ok(CellErrorType::Name),
                    Error::VALUE => Ok(CellErrorType::Value),
                    Error::DIV => Ok(CellErrorType::Div0),
                    Error::NA => Ok(CellErrorType::NA),
                    Error::NUM => Ok(CellErrorType::Num),
                    Error::NULL => Ok(CellErrorType::Null),
                    Error::ERROR | Error::NIMPL | Error::SPILL | Error::CALC | Error::CIRC => Err(ei),
                };
                Some(cached.map(|error| target.set_formula_result_error(error)))
            }
            _ => None,
        }?;
        result.err().map(|kind| {
            target.set_formula_result_blank();
            Uncached { sheet, cell: (row, column), kind: kind.clone() }
        })
    };
    Ok(iter::zip(0_u32.., iter::zip(book.sheet_collection_mut()?, &model.workbook.worksheets))
        .flat_map(|(sheet, (target, evaluated))| evaluated.sheet_data.cells().filter_map(move |(row, column, cell)| cache(target, sheet, row, column, cell.as_ref())))
        .collect())
}
