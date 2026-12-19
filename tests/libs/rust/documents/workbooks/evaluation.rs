use core::assert_matches;
use core::panic::Location;
use std::io::Cursor;

use calamine::{CellErrorType, Data, DataType as _};
use ironcalc::base::expressions::token::Error;
use rasm_workbooks::evaluation::{Uncached, recalculate};
use rstest::rstest;
use umya_spreadsheet::{CellRawValue, reader};

use crate::errors::Failure;
use crate::fixtures::serialized_sheet;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn recalculate_patches_fresh_umya_styles_evaluates_formulas_and_caches_classic_errors() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet = book.sheet_mut(0)?;
    sheet.cell_mut((1, 1)).set_value_number(10.0);
    sheet.cell_mut((1, 2)).set_value_number(25.5);
    let formulas = [
        ((1, 3), "SUM(A1:A2)", Data::Float(35.5)),
        ((1, 4), "A3>30", Data::Bool(true)),
        ((1, 5), r#"CONCAT("sum=",A3)"#, Data::from("sum=35.5")),
        ((2, 1), "1/0", CellErrorType::Div0.into()),
        ((2, 2), "NO_SUCH_FUNC()", CellErrorType::Name.into()),
        ((2, 3), r#""text"+1"#, CellErrorType::Value.into()),
        ((2, 4), "NA()", CellErrorType::NA.into()),
        ((2, 5), "SQRT(-1)", CellErrorType::Num.into()),
        ((2, 6), "#REF!", CellErrorType::Ref.into()),
        ((2, 7), "#NULL!", CellErrorType::Null.into()),
    ];
    formulas.iter().for_each(|&(at, formula, _)| {
        sheet.cell_mut(at).set_formula(formula);
    });

    assert_eq!(recalculate(&mut book, "en", "UTC")?, []);
    let range = serialized_sheet(&book)?;
    formulas.iter().for_each(|((column, row), formula, expected)| {
        assert_eq!(range.get_value((row - 1, column - 1)), Some(expected), "{formula}");
    });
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
    assert_eq!(uncached, [(1, 1), (1, 2)].map(|cell| Uncached { sheet: 0, cell, kind: Error::CIRC }));
    Ok(())
}

#[rstest]
#[case::calculation("=SEQUENCE(0)", None, Error::CALC)]
#[case::blocked_spill("=SEQUENCE(2)", Some(123.0), Error::SPILL)]
#[case::unimplemented("=FORMULATEXT(C1:C2)", None, Error::NIMPL)]
#[case::invalid_formula("=1+", None, Error::ERROR)]
fn recalculate_reports_exact_uncached_error_and_keeps_formula(#[case] formula: &str, #[case] obstruction: Option<f64>, #[case] kind: Error) -> Result<(), Failure> {
    let mut source = rust_xlsxwriter::Workbook::new();
    let sheet = source.add_worksheet();
    sheet.write_dynamic_formula(0, 0, formula)?;
    sheet.write_column(1, 0, obstruction)?;
    let mut book = reader::xlsx::read_reader(Cursor::new(source.save_to_buffer()?), true)?;
    assert_eq!(recalculate(&mut book, "en", "UTC")?, [Uncached { sheet: 0, cell: (1, 1), kind }]);
    let cell = book.sheet(0)?.cell((1, 1)).ok_or(Location::caller())?;
    assert_matches!(cell.raw_value(), CellRawValue::Empty);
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
    let range = serialized_sheet(&book)?;
    let spill = [(1, 2), (1, 3), (1, 4), (2, 2), (2, 3), (2, 4)].map(|at| range.get_value(at).and_then(Data::get_float));
    assert_eq!(spill, [10.0, 12.0, 14.0, 16.0, 18.0, 20.0].map(Some));
    assert_eq!(range.get_value((4, 2)), Some(&Data::Float(90.0)));
    Ok(())
}
