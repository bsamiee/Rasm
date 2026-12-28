use core::assert_matches;
use core::panic::Location;
use std::io::{Cursor, Write};

use calamine::{DataRef, Dimensions, ExcelDateTime, ExcelDateTimeType, Reader, XlsxError};
use rasm_workbooks::WorkbooksError;
use rasm_workbooks::reading::{cells, open};
use rstest::rstest;
use rust_xlsxwriter::{Formula, Workbook};
use zip::ZipWriter;
use zip::write::SimpleFileOptions;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

fn sparse_xlsx() -> Result<Vec<u8>, Failure> {
    let mut book = Workbook::new();
    book.add_worksheet()
        .set_name("Ledger")?
        .write(0, 0, "Warehouse")?
        .write_formula(37, 2, Formula::new("=6*7").set_result("42"))?
        .write(1_048_575, 16_383, true)?;
    Ok(book.save_to_buffer()?)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn streams_cells_at_opposite_worksheet_corners_with_borrowed_text_and_cached_formulas() -> Result<(), Failure> {
    let mut book = open(sparse_xlsx()?, None)?;
    let observed = cells(&mut book, "Ledger", None)?
        .map(|cell| cell.map(|cell| (cell.get_position(), cell.get_value().clone())))
        .collect::<Result<Vec<_>, _>>()?;

    assert_eq!(observed, [
        ((0, 0), DataRef::SharedString("Warehouse")),
        ((37, 2), DataRef::Float(42.0)),
        ((1_048_575, 16_383), DataRef::Bool(true)),
    ]);
    Ok(())
}

#[test]
fn projects_absolute_coordinates_and_stays_exhausted() -> Result<(), Failure> {
    let mut book = open(sparse_xlsx()?, None)?;
    let mut projected = cells(&mut book, "Ledger", Some(Dimensions::new((36, 2), (38, 3))))?;
    let cell = projected.next().transpose()?.ok_or(Location::caller())?;
    assert_eq!((cell.get_position(), cell.get_value()), ((37, 2), &DataRef::Float(42.0)));
    assert_matches!(projected.next(), None);
    assert_matches!(projected.next(), None);
    Ok(())
}

#[test]
fn streams_native_dates_from_binary_workbooks() -> Result<(), Failure> {
    let mut book = open(include_bytes!("fixtures/date.xlsb").as_slice(), None)?;
    let name = book.sheet_names().into_iter().next().ok_or(Location::caller())?;
    let mut projected = cells(&mut book, &name, Some(Dimensions::new((0, 0), (0, 0))))?;
    let date = projected.next().transpose()?.ok_or(Location::caller())?;
    assert_eq!((date.get_position(), date.get_value()), ((0, 0), &DataRef::DateTime(ExcelDateTime::new(44_197.0, ExcelDateTimeType::DateTime, false))));
    assert_matches!(projected.next(), None);
    Ok(())
}

#[rstest]
#[case::xls(include_bytes!("fixtures/date.xls").as_slice())]
#[case::ods(include_bytes!("fixtures/date.ods").as_slice())]
fn preloaded_formats_signal_the_need_for_range_based_reading(#[case] bytes: &'static [u8]) -> Result<(), Failure> {
    let mut book = open(bytes, None)?;
    let name = book.sheet_names().into_iter().next().ok_or(Location::caller())?;
    assert_matches!(cells(&mut book, &name, None).err(), Some(WorkbooksError::StreamingUnsupported));
    Ok(())
}

#[test]
fn missing_worksheet_retains_its_native_error() -> Result<(), Failure> {
    let mut book = open(sparse_xlsx()?, None)?;
    assert_matches!(
        cells(&mut book, "Missing", None).err(),
        Some(WorkbooksError::Read(calamine::Error::Xlsx(XlsxError::WorksheetNotFound(name)))) if name == "Missing"
    );
    Ok(())
}

#[test]
fn streams_in_file_order_and_reports_a_decoder_failure_once_even_outside_the_projection() -> Result<(), Failure> {
    let worksheet = "xl/worksheets/sheet1.xml";
    let mut archive = ZipWriter::new_append(Cursor::new(sparse_xlsx()?))?;
    archive.hide_file(worksheet)?;
    archive.start_file(worksheet, SimpleFileOptions::default())?;
    archive.write_all(br#"<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        <sheetData>
            <row r="3"><c r="A3"><v>3</v></c></row>
            <row r="1"><c r="A1"><v>1</v></c></row>
            <row r="2"><c r="A2" t="n"><v>invalid</v></c></row>
        </sheetData>
    </worksheet>"#)?;

    let mut book = open(archive.finish()?.into_inner(), None)?;
    let mut projected = cells(&mut book, "Ledger", Some(Dimensions::new((0, 0), (0, 0))))?;
    let cell = projected.next().transpose()?.ok_or(Location::caller())?;
    assert_eq!((cell.get_position(), cell.get_value()), ((0, 0), &DataRef::Float(1.0)));
    assert_matches!(projected.next(), Some(Err(calamine::Error::Xlsx(XlsxError::ParseFloat(_)))));
    assert_matches!(projected.next(), None);
    assert_matches!(projected.next(), None);
    Ok(())
}
