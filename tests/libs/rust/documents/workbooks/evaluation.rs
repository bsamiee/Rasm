use core::assert_matches;
use std::io::Cursor;

use calamine::{CellErrorType, Data, Reader as _};
use ironcalc::base::expressions::token::Error;
use rasm_workbooks::{Uncached, open, recalculate};
use rstest::rstest;
use umya_spreadsheet::{reader, writer};

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn recalculate_patches_fresh_umya_styles_evaluates_formulas_and_caches_classic_errors() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet = book.sheet_mut(0)?;
    sheet.cell_mut((1, 1)).set_value_number(10.0);
    sheet.cell_mut((1, 2)).set_value_number(25.5);
    sheet.cell_mut((1, 3)).set_formula("SUM(A1:A2)");
    sheet.cell_mut((1, 4)).set_formula("A3>30");
    sheet.cell_mut((1, 5)).set_formula(r#"CONCAT("sum=",A3)"#);
    sheet.cell_mut((2, 1)).set_formula("1/0");
    sheet.cell_mut((2, 2)).set_formula("NO_SUCH_FUNC()");
    sheet.cell_mut((2, 3)).set_formula(r#""text"+1"#);
    sheet.cell_mut((2, 4)).set_formula("NA()");
    sheet.cell_mut((2, 5)).set_formula("SQRT(-1)");
    sheet.cell_mut((2, 6)).set_formula("#REF!");
    sheet.cell_mut((2, 7)).set_formula("#NULL!");

    let uncached = recalculate(&mut book, "en", "UTC")?;
    assert_eq!(uncached, []);

    let mut bytes = Vec::new();
    writer::xlsx::write_writer(&book, &mut bytes)?;
    let mut reopened = open(bytes, None)?;
    let name = reopened.sheet_names().first().cloned().ok_or(Failure::Missing(Missing::Sheet))?;
    let range = reopened.worksheet_range(&name)?;

    assert_eq!(range.get_value((2, 0)), Some(&Data::Float(35.5)), "SUM(A1:A2)");
    assert_eq!(range.get_value((3, 0)), Some(&Data::Bool(true)), "A3>30");
    assert_eq!(range.get_value((4, 0)), Some(&Data::String("sum=35.5".to_owned())), "CONCAT");
    assert_eq!(range.get_value((0, 1)), Some(&Data::Error(CellErrorType::Div0)), "1/0");
    assert_eq!(range.get_value((1, 1)), Some(&Data::Error(CellErrorType::Name)), "NO_SUCH_FUNC");
    assert_eq!(range.get_value((2, 1)), Some(&Data::Error(CellErrorType::Value)), "text+1");
    assert_eq!(range.get_value((3, 1)), Some(&Data::Error(CellErrorType::NA)), "NA()");
    assert_eq!(range.get_value((4, 1)), Some(&Data::Error(CellErrorType::Num)), "SQRT(-1)");
    assert_eq!(range.get_value((5, 1)), Some(&Data::Error(CellErrorType::Ref)), "invalid reference");
    assert_eq!(range.get_value((6, 1)), Some(&Data::Error(CellErrorType::Null)), "empty reference intersection");
    Ok(())
}

#[test]
fn recalculate_reports_non_classic_circular_errors_as_uncached() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet = book.sheet_mut(0)?;
    sheet.cell_mut((1, 1)).set_formula("B1+1");
    sheet.cell_mut((2, 1)).set_formula("A1+1");

    let mut uncached = recalculate(&mut book, "en", "UTC")?;
    uncached.sort_by_key(|error| (error.sheet, error.cell));
    assert_eq!(uncached, vec![Uncached { sheet: 0, cell: (1, 1), kind: Error::CIRC }, Uncached { sheet: 0, cell: (1, 2), kind: Error::CIRC }]);
    Ok(())
}

#[rstest]
#[case::calculation("=SEQUENCE(0)", false, Error::CALC)]
#[case::blocked_spill("=SEQUENCE(2)", true, Error::SPILL)]
#[case::unimplemented("=FORMULATEXT(C1:C2)", false, Error::NIMPL)]
#[case::invalid_formula("=1+", false, Error::ERROR)]
fn recalculate_reports_exact_uncached_error_and_keeps_formula(#[case] formula: &str, #[case] blocked: bool, #[case] kind: Error) -> Result<(), Failure> {
    let mut source = rust_xlsxwriter::Workbook::new();
    let sheet = source.add_worksheet();
    sheet.write_dynamic_formula(0, 0, formula)?;
    _ = blocked.then(|| sheet.write(1, 0, 123.0).map(|_| ())).transpose()?;
    let mut book = reader::xlsx::read_reader(Cursor::new(source.save_to_buffer()?), true)?;
    assert_eq!(recalculate(&mut book, "en", "UTC")?, vec![Uncached { sheet: 0, cell: (1, 1), kind }]);
    let cell = book.sheet(0)?.cell((1, 1)).ok_or(Failure::Missing(Missing::FormulaAnchor))?;
    assert_matches!(cell.cell_value().raw_value(), umya_spreadsheet::CellRawValue::Empty);
    assert!(cell.is_formula(), "uncached result must leave the formula available");
    Ok(())
}

#[test]
fn recalculate_serializes_every_spill_cell_and_dependent_sum() -> Result<(), Failure> {
    let mut source = rust_xlsxwriter::Workbook::new();
    let sheet = source.add_worksheet();
    sheet.write_dynamic_formula(1, 2, "=SEQUENCE(2,3,10,2)")?;
    sheet.write_formula(4, 2, "=SUM(C2:E3)")?;
    let mut book = reader::xlsx::read_reader(Cursor::new(source.save_to_buffer()?), true)?;

    assert_eq!(recalculate(&mut book, "en", "UTC")?, []);
    let mut bytes = Vec::new();
    writer::xlsx::write_writer(&book, &mut bytes)?;
    let mut reopened = open(bytes, None)?;
    let range = reopened.worksheet_range_at(0).ok_or(Failure::Missing(Missing::Sheet))??;
    let grid: Vec<_> = (1..3).flat_map(|row| (2..5).map(move |column| (row, column))).map(|at| range.get_value(at).cloned()).collect();
    assert_eq!(grid, [10.0, 12.0, 14.0, 16.0, 18.0, 20.0].map(|number| Some(Data::Float(number))));
    assert_eq!(range.get_value((4, 2)), Some(&Data::Float(90.0)));
    Ok(())
}
