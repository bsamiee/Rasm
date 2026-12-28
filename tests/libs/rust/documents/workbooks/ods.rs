use core::assert_matches;
use core::panic::Location;

use calamine::{CellErrorType, Data, ExcelDateTime, ExcelDateTimeType};
use jiff::{SignedDuration, civil};
use rasm_workbooks::WorkbooksError;
use rasm_workbooks::cells;
use rasm_workbooks::ods::{Refusal, block};
use rstest::rstest;
use spreadsheet_ods::color::Rgb;
use spreadsheet_ods::{
    CellRange, CellStyle, OdsError, Sheet, Value, WorkBook, read_fods_buf, read_ods_buf,
    write_fods_buf, write_ods_buf,
};

use crate::errors::Failure;
use crate::fixtures::{first_sheet, grid};

// --- [TESTS] ----------------------------------------------------------------------------

#[rstest]
#[case::ods(write_ods_buf, read_ods_buf)]
#[case::fods(write_fods_buf, read_fods_buf)]
fn block_round_trips_through_a_styled_open_document(
    #[case] save: fn(&mut WorkBook, Vec<u8>) -> Result<Vec<u8>, OdsError>,
    #[case] load: fn(&[u8]) -> Result<WorkBook, OdsError>,
) -> Result<(), Failure> {
    let mut book = WorkBook::new_empty();
    let mut style = CellStyle::new_empty();
    style.set_name("Quantity");
    style.set_background_color(Rgb::new(12, 33, 46));
    let style = book.add_cellstyle(style);
    let mut sheet = Sheet::new("Inventory");
    sheet.set_styled_value(2, 3, 3, &style);
    sheet.set_formula(2, 3, "of:=1+2");
    sheet.set_value(2, 4, 41);
    sheet.set_formula(2, 4, "of:=40+1");
    sheet.set_value(6, 3, 42.5);
    sheet.set_formula(6, 3, "of:=SUM([.D3:.H3])");
    book.push_sheet(sheet);

    let data = grid((8, 5), [
        [
            Data::Int(18),
            Data::Empty,
            Data::DateTime(ExcelDateTime::new(0.5, ExcelDateTimeType::DateTime, true)),
            Data::DurationIso("PT27H10M4.125S".to_owned()),
            Data::from("=literal <&>"),
        ],
        [Data::Bool(true), Data::Float(2.75), Data::Empty, Data::Empty, Data::Empty],
    ])?;

    let mut opened = load(&save(&mut book, Vec::new())?)?;
    let sheet = opened.sheet_mut(0);
    let print = block(sheet, (2, 3), &data)?.ok_or(Location::caller())?;
    assert_eq!(print, CellRange::local(2, 3, 3, 7));
    sheet.add_print_range(print);
    sheet.set_header_rows(2, 2);

    let reopened = load(&save(&mut opened, Vec::new())?)?;
    let sheet = reopened.sheet(0);
    assert_eq!(sheet.cellstyle(2, 3), Some(&style));
    assert_eq!(reopened.cellstyle(style.as_str()).and_then(|style| style.cellstyle().attr("fo:background-color")), Some("#0c212e"));
    assert_eq!(sheet.formula(2, 3), None);
    assert_eq!(sheet.value(2, 3).as_i64_opt(), Some(18));
    assert_eq!(sheet.formula(2, 4).map(String::as_str), Some("of:=40+1"));
    assert_eq!(sheet.value(2, 4).as_i64_opt(), Some(41));
    assert_eq!(sheet.value(2, 5).as_datetime_opt().map(|date| date.to_string()).as_deref(), Some("1904-01-01 12:00:00"));
    assert_eq!(sheet.value(2, 6).as_timeduration_opt().map(|time| time.num_milliseconds()), Some(97_804_125));
    assert_eq!(sheet.value(2, 7).as_str_opt(), Some("=literal <&>"));
    assert_eq!(sheet.value(3, 3), &Value::Boolean(true));
    assert_eq!(sheet.value(3, 4).as_f64_opt(), Some(2.75));
    assert_eq!(sheet.formula(6, 3).map(String::as_str), Some("of:=SUM([.D3:.H3])"));
    assert_eq!(sheet.print_ranges().map(Vec::as_slice), Some([CellRange::local(2, 3, 3, 7)].as_slice()));
    Ok(())
}

#[test]
fn exported_open_document_is_readable_as_typed_data_by_calamine() -> Result<(), Failure> {
    let mut book = WorkBook::new_empty();
    let mut sheet = Sheet::new("Measurements");
    let data = grid((5, 10), [[
        Data::DateTimeIso("2026-08-04T05:40:02.01567".to_owned()),
        Data::DurationIso("PT15H20M5.425S".to_owned()),
        Data::from(" bracket  <&>\twith\n\nspace "),
        Data::from(""),
    ]])?;
    block(&mut sheet, (1, 3), &data)?;
    book.push_sheet(sheet);
    let values = first_sheet(rasm_workbooks::reading::open(write_ods_buf(&mut book, Vec::new())?, None)?)?;
    let read = |at| cells::Value::from_cell(at, values.get_value(at).ok_or(Location::caller())?).map_err(Failure::from);
    assert_eq!(read((1, 3))?, cells::Value::DateTime(civil::date(2026, 8, 4).at(5, 40, 2, 15_670_000)));
    assert_eq!(read((1, 4))?, cells::Value::Duration(SignedDuration::from_millis(55_205_425)));
    assert_eq!(read((1, 5))?, cells::Value::Text(" bracket  <&>\twith\n\nspace "));
    assert_eq!(read((1, 6))?, cells::Value::Text(""));
    Ok(())
}

#[test]
fn block_edits_a_libreoffice_workbook_and_keeps_the_surrounding_dates_and_styles() -> Result<(), Failure> {
    let mut book = read_ods_buf(include_bytes!("fixtures/date.ods"))?;
    let sheet = book.sheet_mut(0);
    let style = sheet.cellstyle(3, 0).cloned().ok_or(Location::caller())?;
    let data = grid((0, 0), [[Data::DurationIso("PT12H1M2.250S".to_owned())]])?;
    block(sheet, (3, 0), &data)?;

    let bytes = write_ods_buf(&mut book, Vec::new())?;
    let reopened = read_ods_buf(&bytes)?;
    assert_eq!(reopened.sheet(0).cellstyle(3, 0), Some(&style));
    let values = first_sheet(rasm_workbooks::reading::open(bytes, None)?)?;
    let read = |at| cells::Value::from_cell(at, values.get_value(at).ok_or(Location::caller())?).map_err(Failure::from);
    assert_eq!(read((0, 0))?, cells::Value::DateTime(civil::date(2021, 1, 1).at(0, 0, 0, 0)));
    assert_eq!(read((1, 0))?, cells::Value::DateTime(civil::date(2021, 1, 1).at(10, 10, 10, 0)));
    assert_eq!(read((2, 0))?, cells::Value::Duration(SignedDuration::from_secs(36_610)));
    assert_eq!(read((3, 0))?, cells::Value::Duration(SignedDuration::from_millis(43_262_250)));
    assert_eq!(values.get_value((3, 1)), Some(&Data::Float(18.0)));
    Ok(())
}

#[rstest]
#[case::inexact_integer(Data::Int(i64::MAX))]
#[case::nonfinite(Data::Float(f64::INFINITY))]
#[case::duration_negative(Data::DurationIso("-PT1H".to_owned()))]
#[case::duration_fraction(Data::DurationIso("PT0.015S".to_owned()))]
#[case::duration_submillisecond(Data::DurationIso("PT0.250000001S".to_owned()))]
#[case::error(CellErrorType::Div0.into())]
#[case::invalid_text(Data::from("invalid\0xml"))]
fn block_preserves_values_and_formulas_when_a_later_cell_cannot_be_encoded(#[case] unsupported: Data) -> Result<(), Failure> {
    let mut sheet = Sheet::new("Inventory");
    sheet.set_value(5, 8, 37);
    sheet.set_formula(5, 8, "of:=SUM(26;11)");
    let values = grid((1, 2), [[Data::Int(3), unsupported]])?;
    assert_matches!(block(&mut sheet, (5, 8), &values), Err(WorkbooksError::OpenDocument { cell: (5, 9), .. }));
    assert_eq!(sheet.value(5, 8).as_i64_opt(), Some(37));
    assert_eq!(sheet.formula(5, 8).map(String::as_str), Some("of:=SUM(26;11)"));
    assert!(sheet.is_empty(5, 9));
    Ok(())
}

#[rstest]
#[case::row_repeat(|sheet: &mut Sheet| sheet.set_row_repeat(3, 4), (4, 0))]
#[case::column_repeat(|sheet: &mut Sheet| sheet.set_cell_repeat(3, 2, 4), (3, 4))]
#[case::merged(|sheet: &mut Sheet| sheet.set_col_span(3, 2, 3), (3, 4))]
#[case::array_anchor(|sheet: &mut Sheet| sheet.set_matrix_col_span(3, 2, 3), (3, 2))]
#[case::array_result(|sheet: &mut Sheet| sheet.set_matrix_row_span(3, 2, 3), (5, 2))]
fn block_refuses_to_change_linked_cells(
    #[case] prepare: fn(&mut Sheet),
    #[case] origin: (u32, u32),
) -> Result<(), Failure> {
    let mut sheet = Sheet::new("Inventory");
    sheet.set_value(3, 2, "preserved");
    prepare(&mut sheet);
    let values = grid((0, 0), [[Data::Int(71)]])?;
    assert_matches!(
        block(&mut sheet, origin, &values),
        Err(WorkbooksError::OpenDocument { cell, source: Refusal::Linked { anchor: (3, 2) } }) if cell == origin
    );
    assert_eq!(sheet.value(3, 2).as_str_opt(), Some("preserved"));
    Ok(())
}

#[test]
fn block_updates_a_merged_anchor_without_breaking_the_span() -> Result<(), Failure> {
    let mut sheet = Sheet::new("Inventory");
    sheet.set_value(3, 2, "previous");
    sheet.set_col_span(3, 2, 3);
    let values = grid((0, 0), [[Data::from("label"), Data::Empty, Data::Empty]])?;
    assert_eq!(block(&mut sheet, (3, 2), &values)?, Some(CellRange::local(3, 2, 3, 4)));
    let anchor = sheet.cell_ref(3, 2).ok_or(Location::caller())?;
    assert_eq!(anchor.value().as_str_opt(), Some("label"));
    assert_eq!(anchor.col_span(), 3);
    Ok(())
}
