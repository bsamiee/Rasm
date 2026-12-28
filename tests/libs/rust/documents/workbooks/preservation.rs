use core::assert_matches;
use std::io::{Cursor, Read as _};

use calamine::{CellErrorType, Data, ExcelDateTime, ExcelDateTimeType, Range, Reader as _};
use formualizer_common::LiteralValue;
use formualizer_workbook::{CalculationDeferredReason, IoError, PreservationState, SourceCalculationCoverage, XlsxRecalculateOptions};
use rasm_workbooks::WorkbooksError;
use rasm_workbooks::reading::open;
use rasm_workbooks::xlsx::{append, replace_ranges, revise};
use rstest::rstest;
use rust_xlsxwriter::{Chart, ChartType, Format, Formula, Table, TableColumn, TableFunction, Workbook};
use xlsx_intact::{CellRef, CellValue, ErrorKind};
use zip::ZipArchive;

use crate::errors::Failure;
use crate::fixtures::{grid, xlsx_sheet};

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn named_table_append_projects_columns_and_preserves_styles_and_other_parts() -> Result<(), Failure> {
    let mut source = Workbook::new();
    let sheet = source.add_worksheet();
    let titles = ["Ledger", "Date", "Elapsed", "Pending", "Error", "Notes"];
    let columns = titles.map(|title| TableColumn::new().set_header(title));
    let ledger = Format::new().set_bold();
    let stamp = Format::new().set_num_format("yyyy-mm-dd hh:mm:ss");
    let elapsed = Format::new().set_num_format("[h]:mm:ss");
    sheet
        .set_name("Data")?
        .write_string_with_format(3, 1, "Previous", &ledger)?
        .write_number_with_format(3, 2, 45_678.0, &stamp)?
        .write_number_with_format(3, 3, 0.25, &elapsed)?
        .write(3, 6, "keep")?
        .write_formula(4, 7, "=SUM(1,2)")?
        .add_table(2, 1, 3, 6, &Table::new().set_name("Entries").set_columns(&columns))?;
    let mut chart = Chart::new(ChartType::Column);
    chart.add_series().set_values(("Summary", 0, 0, 1, 0));
    source.add_worksheet().set_name("Summary")?.write_column(0, 0, [3, 6])?.insert_chart(0, 2, &chart)?;
    let original = source.save_to_buffer()?;

    let date = ExcelDateTime::new(45_678.5, ExcelDateTimeType::DateTime, false);
    let duration = ExcelDateTime::new(1.25, ExcelDateTimeType::TimeDelta, false);
    let rows = grid((9, 4), [
        ["Pending".into(), "LEDGER".into(), "Elapsed".into(), "Date".into(), "Error".into()],
        [true.into(), "α & β".into(), Data::DateTime(duration), Data::DateTime(date), CellErrorType::GettingData.into()],
        [false.into(), "second".into(), Data::Empty, Data::Empty, CellErrorType::Spill.into()],
    ])?;

    let mut book = xlsx_intact::Workbook::from_bytes(original.clone())?;
    assert_eq!(append(&mut book.sheet_mut("Data")?, "entries", &rows)?, Some(4..=5));
    let edited = book.to_bytes()?;
    ["xl/worksheets/sheet2.xml", "xl/charts/chart1.xml", "xl/drawings/drawing1.xml", "xl/styles.xml"]
        .into_iter()
        .try_for_each(|part| -> Result<(), Failure> {
            assert_eq!(compressed_part(&original, part)?, compressed_part(&edited, part)?, "{part}");
            Ok(())
        })?;

    let cells = xlsx_sheet(edited)?;
    let filled = grid((4, 1), [
        ["α & β".into(), Data::DateTime(date), Data::DateTime(duration), true.into(), CellErrorType::GettingData.into()],
        ["second".into(), Data::Empty, Data::Empty, false.into(), CellErrorType::Spill.into()],
    ])?;
    assert_eq!(cells.range((4, 1), (5, 5)), filled);
    let sheet = book.sheet("Data")?;
    assert_eq!(sheet.excel_table("Entries")?.range(), (CellRef::new(2, 1)?, CellRef::new(5, 6)?));
    assert_eq!(sheet.cell("B5")?.style, sheet.cell("B4")?.style);
    assert_eq!(sheet.cell("G4")?.value, CellValue::from("keep"));
    assert_eq!(sheet.cell("H5")?.formula.as_deref(), Some("SUM(1,2)"));
    Ok(())
}

#[test]
fn single_row_appends_move_a_supported_excel_table_total_across_pending_edits() -> Result<(), Failure> {
    let mut source = Workbook::new();
    let columns = [TableColumn::new().set_header("Item").set_total_label("Total"), TableColumn::new().set_header("Amount").set_total_function(TableFunction::Sum)];
    let total = "SUBTOTAL(109,Entries[Amount])";
    source
        .add_worksheet()
        .set_name("Data")?
        .write(1, 0, "First")?
        .write(1, 1, 7)?
        .add_table(0, 0, 2, 1, &Table::new().set_name("Entries").set_columns(&columns).set_total_row(true))?
        .write_formula(2, 1, total)?;
    let mut book = xlsx_intact::Workbook::from_bytes(source.save_to_buffer()?)?;
    let rows = grid((0, 0), [["Item".into(), "Amount".into()], ["Second".into(), Data::Int(19)]])?;
    let more = grid((0, 0), [["Item".into(), "Amount".into()], ["Third".into(), Data::Int(23)]])?;

    assert_eq!(append(&mut book.sheet_mut("Data")?, "Entries", &rows)?, Some(2..=2));
    assert_eq!(append(&mut book.sheet_mut("Data")?, "Entries", &more)?, Some(3..=3));
    let sheet = book.sheet("Data")?;
    assert_eq!(sheet.excel_table("Entries")?.totals_rows(), 1);
    assert_eq!(sheet.cell("A3")?.value, CellValue::from("Second"));
    assert_eq!(sheet.cell("A4")?.value, CellValue::from("Third"));
    assert_eq!(sheet.cell("A5")?.value, CellValue::from("Total"));
    assert_eq!(sheet.cell("B5")?.formula.as_deref(), Some(total));
    Ok(())
}

#[rstest]
#[case::blocked(Data::Int(11), Some("retain"), |error: &WorkbooksError| matches!(error, WorkbooksError::Preservation(source) if matches!(source.kind(), ErrorKind::Unsupported(_))))]
#[case::inexact_integer(Data::Int(9_007_199_254_740_993), None, |error: &WorkbooksError| matches!(error, WorkbooksError::Write { cell: (10, 4), .. }))]
fn a_refused_batch_leaves_every_row_and_original_package_unchanged(
    #[case] final_value: Data,
    #[case] obstruction: Option<&str>,
    #[case] refused: fn(&WorkbooksError) -> bool,
) -> Result<(), Failure> {
    let mut source = Workbook::new();
    let columns = [TableColumn::new().set_header("Amount")];
    let sheet = source.add_worksheet().set_name("Data")?.write(1, 0, 5)?.add_table(0, 0, 1, 0, &Table::new().set_name("Entries").set_columns(&columns))?;
    obstruction.map(|text| sheet.write(3, 0, text).map(drop)).transpose()?;
    let original = source.save_to_buffer()?;
    let mut book = xlsx_intact::Workbook::from_bytes(original.clone())?;
    let rows = grid((8, 4), [["Amount".into()], [Data::Int(7)], [final_value]])?;
    let result = append(&mut book.sheet_mut("Data")?, "Entries", &rows);

    assert_matches!(result, Err(error) if refused(&error));
    assert_eq!(book.to_bytes()?, original);
    Ok(())
}

#[test]
fn table_append_refuses_blank_headings_and_skips_empty_batches() -> Result<(), Failure> {
    let mut book = xlsx_intact::Workbook::new();
    let mut sheet = book.sheet_mut("Sheet1")?;
    let blank = grid((8, 4), [["  ".into()], [Data::Int(7)]])?;
    assert_matches!(append(&mut sheet, "Entries", &blank), Err(WorkbooksError::Header { row: 8, .. }));
    assert_eq!(append(&mut sheet, "Entries", &Range::<Data>::empty())?, None);
    assert_eq!(append(&mut sheet, "Entries", &grid((8, 4), [["Amount".into()]])?)?, None);
    Ok(())
}

#[test]
fn table_append_converts_1904_dates_and_keeps_duration_serials_relative() -> Result<(), Failure> {
    let mut source = umya_spreadsheet::new_file();
    source.set_date1904(true);
    let sheet = source.sheet_mut(0)?;
    let name = sheet.name().to_owned();
    let headings = ["Start", "Elapsed"];
    let mut table = umya_spreadsheet::Table::new("Entries", ("A1", "B2"));
    (1_u32..).zip(headings).for_each(|(column, heading)| {
        sheet.cell_mut((column, 1)).set_value_string(heading);
        table.add_column(umya_spreadsheet::TableColumn::new(heading));
    });
    sheet.cell_mut("A2").set_value_number(44_216.0).style_mut().number_format_mut().set_format_code("yyyy-mm-dd hh:mm:ss");
    sheet.cell_mut("B2").set_value_number(0.25).style_mut().number_format_mut().set_format_code("[h]:mm:ss");
    sheet.add_table(table);
    let mut bytes = Vec::new();
    umya_spreadsheet::writer::xlsx::write_writer(&source, &mut bytes)?;
    let mut book = xlsx_intact::Workbook::from_bytes(bytes)?;

    let date = ExcelDateTime::new(45_678.5, ExcelDateTimeType::DateTime, false);
    let elapsed = ExcelDateTime::new(1.25, ExcelDateTimeType::TimeDelta, false);
    let rows = grid((0, 0), [headings.map(Data::from), [Data::DateTime(date), Data::DateTime(elapsed)]])?;
    assert_eq!(append(&mut book.sheet_mut(&name)?, "Entries", &rows)?, Some(2..=2));
    let cells = xlsx_sheet(book.to_bytes()?)?;
    assert_eq!(cells.get_value((2, 0)), Some(&Data::DateTime(ExcelDateTime::new(44_216.5, ExcelDateTimeType::DateTime, true))));
    assert_eq!(cells.get_value((2, 1)), Some(&Data::DateTime(ExcelDateTime::new(1.25, ExcelDateTimeType::TimeDelta, true))));
    Ok(())
}

// --- [CALCULATION]

#[test]
fn range_revision_updates_cross_sheet_formula_caches_and_preserves_unowned_parts() -> Result<(), Failure> {
    let mut source = Workbook::new();
    let formula = "SUM(C3:E3)+Rates!B2";
    source.add_worksheet().set_name("Input")?
        .write_number_with_format(2, 2, 7, &Format::new().set_num_format("0.00"))?
        .write(2, 3, "obsolete")?
        .write(2, 4, 6)?
        .write_formula(2, 5, Formula::new(formula).set_result("999"))?
        .write_formula(2, 6, "COUNT(C3:E3)")?;
    source.add_worksheet().set_name("Rates")?.write(1, 1, 3)?;
    let mut chart = Chart::new(ChartType::Column);
    chart.add_series().set_values(("Archive", 0, 0, 1, 0));
    source.add_worksheet().set_name("Archive")?.write_column(0, 0, [3, 6])?.insert_chart(0, 2, &chart)?;
    let original = source.save_to_buffer()?;

    let inputs = grid((20, 9), [[Data::Int(12), Data::Empty, Data::Int(8)]])?;
    let rates = grid((0, 0), [[Data::Int(5)]])?;
    let output = revise(original.clone().into(), XlsxRecalculateOptions::workbook(), [("Input", (2, 2), &inputs), ("Rates", (1, 1), &rates)])?;
    assert_eq!(output.cache_cells_changed, 2);
    ["xl/worksheets/sheet3.xml", "xl/charts/chart1.xml", "xl/drawings/drawing1.xml", "xl/styles.xml"]
        .into_iter()
        .try_for_each(|part| -> Result<(), Failure> {
            assert_eq!(compressed_part(&original, part)?, compressed_part(&output.bytes, part)?, "{part}");
            Ok(())
        })?;

    let mut edited = open(output.bytes, None)?;
    let values = edited.worksheet_range("Input")?;
    let formulas = edited.worksheet_formula("Input")?;
    assert_eq!(values.get_value((2, 2)), Some(&Data::Float(12.0)));
    assert_eq!(values.get_value((2, 3)), Some(&Data::Empty));
    assert_eq!(values.get_value((2, 5)), Some(&Data::Float(25.0)));
    assert_eq!(values.get_value((2, 6)), Some(&Data::Float(2.0)));
    assert_eq!(formulas.get_value((2, 5)).map(String::as_str), Some(formula));
    Ok(())
}

#[test]
fn range_replacement_refuses_native_owned_cells_with_no_partial_change() -> Result<(), Failure> {
    let mut source = Workbook::new();
    source.add_worksheet().set_name("Inputs")?.write_column(0, 0, [4, 5])?;
    source.add_worksheet().set_name("Locked")?.merge_range(0, 0, 0, 1, "Merged", &Format::new())?;
    let mut book = formualizer_workbook::Workbook::open_preserving(source.save_to_buffer()?, XlsxRecalculateOptions::workbook()).map_err(WorkbooksError::from)?;
    let replacement = grid((4, 5), [[Data::Int(12)]])?;
    replace_ranges(&mut book, [("Inputs", (0, 0), &replacement)])?;
    let held = book.preserving_edits();
    let batch = [("Inputs", (1, 0), &replacement), ("Locked", (0, 1), &replacement)];
    assert_matches!(replace_ranges(&mut book, batch), Err(WorkbooksError::PreservingCalculation(IoError::Unsupported { .. })));
    assert_eq!(book.preserving_edits(), held);
    assert_eq!(book.get_value("Inputs", 1, 1), Some(LiteralValue::Number(12.0)));
    assert_eq!(book.get_value("Inputs", 2, 1), Some(LiteralValue::Number(5.0)));
    Ok(())
}

#[test]
fn already_current_cache_and_noop_range_return_the_original_bytes() -> Result<(), Failure> {
    let mut source = Workbook::new();
    source.add_worksheet().set_name("Input")?.write(0, 0, 11)?.write_formula(0, 1, Formula::new("A1*2").set_result("22"))?;
    let original = source.save_to_buffer()?;
    let input = grid((0, 0), [[Data::Int(11)]])?;
    let options = XlsxRecalculateOptions::workbook();
    let direct = revise(original.clone().into(), options.clone(), [("Input", (0, 0), &Range::<Data>::empty())])?;
    assert_eq!(direct.cache_cells_changed, 0);
    assert_eq!(direct.bytes, original);
    let mut book = formualizer_workbook::Workbook::open_preserving(original.clone(), options).map_err(WorkbooksError::from)?;
    replace_ranges(&mut book, [("Input", (0, 0), &input)])?;
    assert!(book.preserving_edits().is_empty());
    book.evaluate_all().map_err(WorkbooksError::from)?;
    assert_eq!(book.preservation_status().state, PreservationState::Clean);
    assert_eq!(book.to_preserved_xlsx_bytes().map_err(WorkbooksError::from)?.bytes, original);
    Ok(())
}

#[test]
fn package_revision_reports_partial_calculation_or_defers_by_policy() -> Result<(), Failure> {
    let mut source = Workbook::new();
    source
        .add_worksheet()
        .set_name("Input")?
        .write(0, 0, 2)?
        .write_formula(0, 1, Formula::new("SOME_MISSING_FN(A1)").set_result("99"))?
        .write_formula(0, 2, Formula::new("B1+1").set_result("100"))?
        .write_formula(0, 3, "A1*3")?;
    let original = source.save_to_buffer()?;
    let value = grid((0, 0), [[Data::Int(5)]])?;
    let edits = [("Input", (0, 0), &value)];
    let options = XlsxRecalculateOptions::workbook();
    let projected = revise(original.clone().into(), options.clone(), edits)?;
    assert_eq!(projected.coverage, SourceCalculationCoverage::Partial);
    assert_eq!(projected.caches_invalidated, 2);
    assert!(projected.summary.unknown_functions.contains_key("SOME_MISSING_FN"));
    let values = xlsx_sheet(projected.bytes)?;
    assert_eq!(values.get_value((0, 1)), Some(&Data::Empty));
    assert_eq!(values.get_value((0, 2)), Some(&Data::Empty));
    assert_eq!(values.get_value((0, 3)), Some(&Data::Float(15.0)));

    let required = XlsxRecalculateOptions { require_complete: true, ..options };
    assert_matches!(
        revise(original.into(), required, edits),
        Err(WorkbooksError::PreservingCalculation(IoError::CalculationDeferred { reason: CalculationDeferredReason::KnownCoverageIncomplete, .. }))
    );
    Ok(())
}

#[test]
fn range_revision_uses_the_destinations_temporal_epoch_and_style() -> Result<(), Failure> {
    let mut source = umya_spreadsheet::new_file();
    source.set_date1904(true);
    let sheet = source.sheet_mut(0)?;
    let name = sheet.name().to_owned();
    sheet.cell_mut("A1").set_value_number(44_216.0).style_mut().number_format_mut().set_format_code("yyyy-mm-dd hh:mm:ss");
    sheet.cell_mut("B1").set_value_number(0.25).style_mut().number_format_mut().set_format_code("[h]:mm:ss");
    sheet.cell_mut("C1").set_formula("YEAR(A1)");
    let mut original = Vec::new();
    umya_spreadsheet::writer::xlsx::write_writer(&source, &mut original)?;
    let date = ExcelDateTime::new(45_678.5, ExcelDateTimeType::DateTime, false);
    let elapsed = ExcelDateTime::new(1.25, ExcelDateTimeType::TimeDelta, false);
    let input = grid((0, 0), [[Data::DateTime(date), Data::DateTime(elapsed)]])?;
    let result = revise(original.into(), XlsxRecalculateOptions::workbook(), [(name.as_str(), (0, 0), &input)])?;
    let read = xlsx_sheet(result.bytes)?;
    assert_eq!(read.get_value((0, 0)), Some(&Data::DateTime(ExcelDateTime::new(44_216.5, ExcelDateTimeType::DateTime, true))));
    assert_eq!(read.get_value((0, 1)), Some(&Data::DateTime(ExcelDateTime::new(1.25, ExcelDateTimeType::TimeDelta, true))));
    assert_eq!(read.get_value((0, 2)), Some(&Data::Float(2025.0)));
    Ok(())
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn compressed_part(bytes: &[u8], part: &str) -> Result<Vec<u8>, Failure> {
    let mut archive = ZipArchive::new(Cursor::new(bytes))?;
    let mut file = archive.get_raw_by_raw_name(part.as_bytes())?;
    let mut raw = Vec::new();
    file.read_to_end(&mut raw).map(|_| raw).map_err(Failure::from)
}
