use core::assert_matches;
use core::panic::Location;
use std::io::Cursor;

use calamine::{CellErrorType, Data, Reader as _, Xlsx};
use ironcalc::base::cell::CellValue;
use ironcalc::base::expressions::token::Error;
use ironcalc::base::expressions::types::CellReferenceIndex;
use rasm_workbooks::WorkbooksError;
use rasm_workbooks::xlsx::evaluation::{Session, Uncached, model, recalculate};
use rstest::rstest;
use umya_spreadsheet::{CellRawValue, reader};

use crate::errors::Failure;
use crate::fixtures::{grid, serialized_sheet};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn recalculate_caches_typed_formula_results_in_a_fresh_workbook() -> Result<(), Failure> {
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
        ((2, 8), "1E308*1E308", CellErrorType::Num.into()),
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

#[rstest]
#[case::excel_1900(false, 45_678.0)]
#[case::excel_1904(true, 44_216.0)]
fn recalculate_uses_the_workbooks_date_system(#[case] date1904: bool, #[case] serial: f64) -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    book.set_date1904(date1904);
    let sheet = book.sheet_mut(0)?;
    sheet.cell_mut("A1").set_formula("DATE(2025,1,21)");
    sheet.cell_mut("B1").set_formula("YEAR(A1)");
    sheet.cell_mut("C1").set_value_number(5);
    sheet.cell_mut("D1").set_formula("C1+3");

    assert_eq!(recalculate(&mut book, "en", "UTC")?, []);
    let range = serialized_sheet(&book)?;
    assert_eq!(range.get_value((0, 0)), Some(&Data::Float(serial)));
    assert_eq!(range.get_value((0, 1)), Some(&Data::Float(2025.0)));
    assert_eq!(range.get_value((0, 3)), Some(&Data::Float(8.0)));
    Ok(())
}

#[test]
fn recalculate_updates_a_shrinking_text_spill_and_preserves_cells_and_styles() -> Result<(), Failure> {
    let mut source = rust_xlsxwriter::Workbook::new();
    let format = rust_xlsxwriter::Format::new().set_bold();
    source
        .add_worksheet()
        .write_number(0, 0, 3)?
        .write_dynamic_formula(0, 1, r#"="item "&SEQUENCE(A1)"#)?
        .write_blank(2, 1, &format)?
        .write_formula(0, 2, "=COUNTA(B1:B3)")?
        .write_string(3, 1, "neighbor")?;
    let mut book = reader::xlsx::read_reader(Cursor::new(source.save_to_buffer()?), true)?;
    book.calculation_properties_mut().set_full_calc_on_load(true);

    assert_eq!(recalculate(&mut book, "en", "UTC")?, []);
    let first = serialized_sheet(&book)?;
    assert_eq!(first.get_value((2, 1)), Some(&Data::from("item 3")));
    assert_eq!(first.get_value((0, 2)), Some(&Data::Float(3.0)));
    let sheet = book.sheet_mut(0)?;
    sheet.cell_mut("A1").set_value_number(1);
    let mut placeholder = umya_spreadsheet::CellFormula::default();
    placeholder.set_calculate_cell(true);
    sheet.cell_value_mut("B2").set_formula_obj(placeholder);

    assert_eq!(recalculate(&mut book, "en", "UTC")?, []);
    assert!(book.calculation_properties().full_calc_on_load());
    let sheet = book.sheet(0)?;
    let formula = sheet.cell("B1").and_then(umya_spreadsheet::Cell::formula_obj).ok_or(Location::caller())?;
    assert_eq!(formula.reference(), "B1");
    assert!(sheet.cell("B2").is_none_or(|cell| !cell.is_formula()));
    assert_eq!(sheet.cell("B3").and_then(|cell| cell.style().font()).map(umya_spreadsheet::Font::bold), Some(true));
    let second = serialized_sheet(&book)?;
    assert_eq!(second.get_value((0, 1)), Some(&Data::from("item 1")));
    assert_eq!(second.get_value((1, 1)), Some(&Data::Empty));
    assert_eq!(second.get_value((2, 1)), Some(&Data::Empty));
    assert_eq!(second.get_value((0, 2)), Some(&Data::Float(1.0)));
    assert_eq!(second.get_value((3, 1)), Some(&Data::from("neighbor")));
    Ok(())
}

#[test]
fn recalculate_serializes_every_spill_cell_and_dependent_sum() -> Result<(), Failure> {
    let mut source = rust_xlsxwriter::Workbook::new();
    source.add_worksheet().write_dynamic_formula(1, 2, "=SEQUENCE(2,3,10,2)")?.write_formula(4, 2, "=SUM(C2:E3)")?;
    let mut book = reader::xlsx::read_reader(Cursor::new(source.save_to_buffer()?), true)?;

    assert_eq!(recalculate(&mut book, "en", "UTC")?, []);
    let range = serialized_sheet(&book)?;
    assert_eq!(range.range((1, 2), (2, 4)), grid((1, 2), [[10.0, 12.0, 14.0], [16.0, 18.0, 20.0]].map(|row| row.map(Data::Float)))?);
    assert_eq!(range.get_value((4, 2)), Some(&Data::Float(90.0)));
    Ok(())
}

#[test]
fn session_keeps_fixed_array_extent_and_refuses_edits_to_spill_results() -> Result<(), Failure> {
    let mut source = rust_xlsxwriter::Workbook::new();
    source.add_worksheet().write_number(0, 0, 3)?.write_array_formula(1, 1, 3, 1, "=ROW(A2:A4)*A1")?;
    let mut book = reader::xlsx::read_reader(Cursor::new(source.save_to_buffer()?), true)?;
    let mut session = Session::new(&mut book, "en", "UTC", "en")?;
    let anchor = CellReferenceIndex { sheet: 0, row: 2, column: 2 };
    let member = CellReferenceIndex { row: 3, ..anchor };
    assert_eq!(session.recalculate()?, []);
    assert_matches!(session.set_input(member, 99.0.into()), Err(WorkbooksError::Calculation { at, .. }) if at == member);
    session.set_input(CellReferenceIndex { sheet: 0, row: 1, column: 1 }, 4.0.into())?;
    assert_eq!(session.recalculate()?, []);
    drop(session);
    let sheet = book.sheet(0)?;
    assert_eq!(sheet.cell("B2").and_then(umya_spreadsheet::Cell::formula_obj).map(umya_spreadsheet::CellFormula::reference), Some("B2:B4"));
    let range = serialized_sheet(&book)?;
    assert_eq!(range.range((1, 1), (3, 1)), grid((1, 1), [[8.0], [12.0], [16.0]].map(|row| row.map(Data::Float)))?);
    Ok(())
}

#[test]
fn failed_import_keeps_calculation_preferences_and_existing_caches() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    book.calculation_properties_mut().set_full_calc_on_load(true);
    book.sheet_mut(0)?.cell_mut("A1").set_formula("1+5").set_formula_result_number(6);
    assert_matches!(recalculate(&mut book, "invalid-locale", "UTC"), Err(rasm_workbooks::WorkbooksError::Load(_)));
    assert!(book.calculation_properties().full_calc_on_load());
    assert_eq!(book.sheet(0)?.value_number("A1"), Some(6.0));
    Ok(())
}

#[test]
fn what_if_data_tables_refuse_recalculation_without_discarding_saved_values() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet = book.sheet_mut(0)?;
    let mut formula = umya_spreadsheet::CellFormula::default();
    formula.set_formula_type(umya_spreadsheet::CellFormulaValues::DataTable);
    formula.set_reference("B2:B3").set_r1("A1");
    sheet.cell_value_mut("B2").set_formula_obj(formula).set_formula_result_number(17);
    sheet.cell_mut("B3").set_value_number(23);

    assert_matches!(recalculate(&mut book, "en", "UTC"), Err(WorkbooksError::Load(ironcalc::error::XlsxError::NotImplemented(feature))) if feature == "data table formulas");
    let sheet = book.sheet(0)?;
    assert_eq!((sheet.value_number("B2"), sheet.value_number("B3")), (Some(17.0), Some(23.0)));
    assert_eq!(sheet.cell("B2").and_then(umya_spreadsheet::Cell::formula_obj).map(umya_spreadsheet::CellFormula::formula_type), Some(&umya_spreadsheet::CellFormulaValues::DataTable));
    Ok(())
}

#[test]
fn recalculate_reports_oversized_text_and_removes_its_stale_cache() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet = book.sheet_mut(0)?;
    sheet.cell_mut("A1").set_value_string("😀".repeat(10_000));
    sheet.cell_mut("B1").set_formula("A1&A1").set_formula_result_string("stale");
    sheet.cell_mut("C1").set_formula("1+2");

    assert_matches!(
        recalculate(&mut book, "en", "UTC")?.as_slice(),
        [Uncached::TextTooLong { at: CellReferenceIndex { sheet: 0, row: 1, column: 2 } }]
    );
    let sheet = book.sheet(0)?;
    let cell = sheet.cell("B1").ok_or(Location::caller())?;
    assert_eq!(cell.formula(), "A1&A1");
    assert_matches!(cell.raw_value(), CellRawValue::Empty);
    assert_eq!(serialized_sheet(&book)?.get_value((0, 2)), Some(&Data::Float(3.0)));
    Ok(())
}

#[rstest]
#[case::calculation("=SEQUENCE(0)", None, Error::CALC)]
#[case::blocked_spill("=SEQUENCE(2)", Some(123.0), Error::SPILL)]
#[case::unimplemented("=FORECAST.ETS(5,{1,2,3},{1,2,3})", None, Error::NIMPL)]
#[case::invalid_formula("=1+", None, Error::ERROR)]
fn recalculate_reports_exact_uncached_error_and_keeps_formula(#[case] formula: &str, #[case] obstruction: Option<f64>, #[case] kind: Error) -> Result<(), Failure> {
    let mut source = rust_xlsxwriter::Workbook::new();
    let sheet = source.add_worksheet();
    sheet.write_dynamic_formula(0, 0, formula)?;
    sheet.write_column(1, 0, obstruction)?;
    let mut book = reader::xlsx::read_reader(Cursor::new(source.save_to_buffer()?), true)?;
    assert_matches!(
        recalculate(&mut book, "en", "UTC")?.as_slice(),
        [Uncached::Error { at: CellReferenceIndex { sheet: 0, row: 1, column: 1 }, kind: observed, details: Some(_) }] if *observed == kind
    );
    let cell = book.sheet(0)?.cell((1, 1)).ok_or(Location::caller())?;
    assert_matches!(cell.raw_value(), CellRawValue::Empty);
    assert!(cell.is_formula(), "uncached result must leave the formula available");
    Ok(())
}

#[test]
fn recalculate_reports_non_classic_circular_errors_as_uncached() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet = book.sheet_mut(0)?;
    sheet.cell_mut((1, 1)).set_formula("B1+1");
    sheet.cell_mut((2, 1)).set_formula("A1+1");

    assert_matches!(
        recalculate(&mut book, "en", "UTC")?.as_slice(),
        [
            Uncached::Error { at: CellReferenceIndex { sheet: 0, row: 1, column: 1 }, kind: Error::CIRC, .. },
            Uncached::Error { at: CellReferenceIndex { sheet: 0, row: 1, column: 2 }, kind: Error::CIRC, .. }
        ]
    );
    Ok(())
}

#[test]
fn model_supports_repeated_calculation_without_rebuilding_the_workbook() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let editable = book.sheet_mut(0)?;
    editable.cell_mut("A1").set_value_number(10);
    editable.cell_mut("B1").set_formula("A1*3").set_formula_result_number(30);
    let mut calculation = model(&mut book, "en", "UTC", "en")?;
    calculation.update_cell_with_number(0, 1, 1, 4.0).map_err(|_| Location::caller())?;
    calculation.evaluate();
    assert_eq!(calculation.get_cell_value_by_index(0, 1, 2).map_err(|_| Location::caller())?, CellValue::Number(12.0));
    assert_eq!(book.sheet(0)?.value_number("B1"), Some(30.0));
    Ok(())
}

#[test]
fn session_publishes_literal_edits_and_cross_sheet_caches_in_the_same_revision() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    book.set_sheet_name(0, "Inputs")?;
    let inputs = book.sheet_mut(0)?;
    inputs.cell_mut("A1").set_value_number(10).style_mut().font_mut().set_bold(true);
    let summary = book.new_sheet("Summary")?;
    summary.cell_mut("A1").set_formula("Inputs!A1*3").set_formula_result_number(30);
    summary.cell_mut("B1").set_formula("ISTEXT(Inputs!B1)").set_formula_result_bool(false);
    let amount = CellReferenceIndex { sheet: 0, row: 1, column: 1 };
    let text = CellReferenceIndex { column: 2, ..amount };
    let formula = CellReferenceIndex { sheet: 1, ..amount };
    {
        let mut session = Session::new(&mut book, "en", "UTC", "en")?;
        session.set_input(amount, 4.0.into())?;
        session.set_input(text, "=1+2".into())?;
        assert_matches!(session.set_input(formula, 99.0.into()), Err(WorkbooksError::Calculation { at, .. }) if at == formula);
        assert_matches!(session.set_input(amount, f64::NAN.into()), Err(WorkbooksError::Calculation { at, .. }) if at == amount);
        assert_eq!(session.recalculate()?, []);
        assert_eq!(session.model().get_cell_value_by_index(1, 1, 1).map_err(|_| Location::caller())?, CellValue::Number(12.0));
        session.set_input(amount, 7.0.into())?;
        assert_eq!(session.recalculate()?, []);
        session.set_input(amount, CellValue::None)?;
    }
    let inputs = book.sheet_by_name("Inputs")?;
    assert_eq!(inputs.value_number("A1"), Some(7.0));
    assert_eq!(inputs.cell("A1").and_then(|cell| cell.style().font()).map(umya_spreadsheet::Font::bold), Some(true));
    assert_matches!(inputs.cell("B1").map(umya_spreadsheet::Cell::raw_value), Some(CellRawValue::String(text)) if text.as_ref() == "=1+2");
    let mut bytes = Vec::new();
    umya_spreadsheet::writer::xlsx::write_writer(&book, &mut bytes)?;
    let mut loaded = Xlsx::new(Cursor::new(bytes)).map_err(calamine::Error::from)?;
    let summary = loaded.worksheet_range("Summary").map_err(calamine::Error::from)?;
    assert_eq!(summary, grid((0, 0), [[Data::Float(21.0), Data::Bool(true)]])?);
    Ok(())
}
