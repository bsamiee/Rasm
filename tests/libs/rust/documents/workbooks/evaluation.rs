use calamine::{CellErrorType, Data, Reader as _};
use ironcalc::base::expressions::token::Error;
use rasm_workbooks::{Uncached, open, recalculate};
use umya_spreadsheet::writer;

use crate::Failure;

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

    let uncached = recalculate(&mut book, "en", "UTC")?;
    assert!(uncached.is_empty(), "classic results and errors cache cleanly: {uncached:?}");

    let mut bytes = Vec::new();
    writer::xlsx::write_writer(&book, &mut bytes)?;
    let mut reopened = open(bytes, None)?;
    let name = reopened.sheet_names().first().cloned().ok_or(Failure::Missing("sheet"))?;
    let range = reopened.worksheet_range(&name)?;

    assert_eq!(range.get_value((2, 0)), Some(&Data::Float(35.5)), "SUM(A1:A2)");
    assert_eq!(range.get_value((3, 0)), Some(&Data::Bool(true)), "A3>30");
    assert_eq!(range.get_value((4, 0)), Some(&Data::String("sum=35.5".to_owned())), "CONCAT");
    assert_eq!(range.get_value((0, 1)), Some(&Data::Error(CellErrorType::Div0)), "1/0");
    assert_eq!(range.get_value((1, 1)), Some(&Data::Error(CellErrorType::Name)), "NO_SUCH_FUNC");
    assert_eq!(range.get_value((2, 1)), Some(&Data::Error(CellErrorType::Value)), "text+1");
    assert_eq!(range.get_value((3, 1)), Some(&Data::Error(CellErrorType::NA)), "NA()");
    assert_eq!(range.get_value((4, 1)), Some(&Data::Error(CellErrorType::Num)), "SQRT(-1)");
    Ok(())
}

#[test]
fn recalculate_reports_non_classic_circular_errors_as_uncached() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet = book.sheet_mut(0)?;
    sheet.cell_mut((1, 1)).set_formula("B1+1");
    sheet.cell_mut((2, 1)).set_formula("A1+1");

    let uncached = recalculate(&mut book, "en", "UTC")?;
    assert_eq!(uncached, vec![Uncached { sheet: 0, cell: (1, 1), kind: Error::CIRC }, Uncached { sheet: 0, cell: (1, 2), kind: Error::CIRC }]);
    Ok(())
}
