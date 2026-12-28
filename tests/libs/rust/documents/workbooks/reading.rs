use core::assert_matches;
use core::panic::Location;
use std::collections::BTreeMap;

use calamine::{CellErrorType, Data, DataType as _, DeError, ExcelDateTime, ExcelDateTimeType, Range, Sheets};
use jiff::{SignedDuration, civil};
use rasm_workbooks::WorkbooksError;
use rasm_workbooks::cells::Value;
use rasm_workbooks::reading::{HeaderError, Headers, open, records, table_records};
use rstest::rstest;
use rust_xlsxwriter::{Table, TableColumn, Workbook};
use secrecy::SecretString;
use serde::Deserialize;

use crate::errors::Failure;
use crate::fixtures::{first_sheet, grid};

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Debug, PartialEq, Deserialize)]
struct Entry {
    name: String,
    count: i64,
    when: civil::DateTime,
    elapsed: SignedDuration,
}

fn sample_xlsx() -> Result<Vec<u8>, Failure> {
    let mut book = Workbook::new();
    book.add_worksheet().write(0, 0, "hello")?.write(0, 1, 123.5)?;
    book.save_to_buffer().map_err(Failure::from)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [FORMATS]

#[rstest]
#[case::xls(include_bytes!("fixtures/date.xls"), Data::DateTime(ExcelDateTime::new(44_197.0, ExcelDateTimeType::DateTime, false)), 918_610.0)]
#[case::xlsb(include_bytes!("fixtures/date.xlsb"), Data::DateTime(ExcelDateTime::new(44_197.0, ExcelDateTimeType::DateTime, false)), 918_610.0)]
#[case::ods(include_bytes!("fixtures/date.ods"), Data::DateTimeIso("2021-01-01".to_owned()), 36_610.0)]
fn open_reads_real_binary_and_open_document_spreadsheets(#[case] bytes: &'static [u8], #[case] date: Data, #[case] seconds: f64) -> Result<(), Failure> {
    let range = first_sheet(open(bytes, None)?)?;
    assert_eq!(range.get_value((0, 0)), Some(&date));
    let duration = range.get_value((2, 0)).ok_or(Location::caller())?;
    assert_matches!(Value::from_cell((2, 0), duration)?, Value::Duration(observed) if (observed.as_secs_f64() - seconds).abs() < 0.000_001);
    Ok(())
}

#[test]
fn open_reads_unencrypted_xlsx_and_refuses_corrupt_bytes() -> Result<(), Failure> {
    let range = first_sheet(open(sample_xlsx()?, None)?)?;
    assert_eq!(range.get_value((0, 0)).and_then(Data::get_string), Some("hello"));
    assert_matches!(open("not-a-workbook", None).err(), Some(WorkbooksError::Read(_)));
    Ok(())
}

// --- [ENCRYPTION]

#[rstest]
#[case::rc4(include_bytes!("fixtures/excel97_password.xls"), "msoffice-crypto fixture: excel97 xls binary format password testpass")]
#[case::xor(include_bytes!("fixtures/excel97_xor.xls"), "msoffice-crypto unencrypted fixture")]
fn open_decrypts_legacy_excel_to_independently_known_text(#[case] bytes: &'static [u8], #[case] expected: &str) -> Result<(), Failure> {
    let range = first_sheet(open(bytes, Some(&SecretString::from("testpass")))?)?;
    let text = || range.used_cells().filter_map(|(_, _, data)| data.get_string());
    assert!(text().any(|value| value == expected), "expected source workbook text {expected}, got {}", text().collect::<Vec<_>>().join(", "));
    Ok(())
}

#[rstest]
#[case::agile_ooxml(msoffice_crypto::encrypt_ooxml)]
#[case::standard_ooxml(msoffice_crypto::encrypt_ooxml_standard)]
fn open_decrypts_ooxml_with_matching_password_and_refuses_wrong_or_missing_password(#[case] encrypt: fn(&[u8], &str) -> Result<Vec<u8>, msoffice_crypto::Error>) -> Result<(), Failure> {
    let plain = sample_xlsx()?;
    let secret = SecretString::from("s3cr3t-pass");
    let encrypted = encrypt(&plain, "s3cr3t-pass")?;

    let range = first_sheet(open(encrypted.clone(), Some(&secret))?)?;
    assert_eq!(range.get((0, 0)).and_then(Data::get_string), Some("hello"));
    assert_eq!(range.get((0, 1)), Some(&Data::Float(123.5)));

    let wrong = SecretString::from("wrong-pass");
    assert_matches!(open(encrypted.clone(), Some(&wrong)).err(), Some(WorkbooksError::Decrypt(msoffice_crypto::Error::WrongPassword)));
    assert_matches!(open(encrypted, None).err(), Some(WorkbooksError::Read(calamine::Error::Msg(_))));
    Ok(())
}

#[rstest]
#[case::rc4(include_bytes!("fixtures/excel97_password.xls"))]
#[case::xor(include_bytes!("fixtures/excel97_xor.xls"))]
fn open_refuses_legacy_encryption_without_password(#[case] bytes: &'static [u8]) {
    assert_matches!(open(bytes, None).err(), Some(WorkbooksError::Read(_)));
}

#[rstest]
#[case::rc4_wrong(include_bytes!("fixtures/excel97_password.xls"), "incorrect")]
#[case::xor_wrong(include_bytes!("fixtures/excel97_xor.xls"), "incorrect")]
fn open_refuses_wrong_legacy_password(#[case] bytes: &'static [u8], #[case] password: &str) {
    assert_matches!(open(bytes, Some(&SecretString::from(password))).err(), Some(WorkbooksError::Decrypt(msoffice_crypto::Error::WrongPassword)));
}

// --- [RECORDS]

#[rstest]
#[case::sheet_origin((0, 0))]
#[case::offset_range((5, 7))]
fn records_decode_moments_and_keep_absolute_rows_across_a_failure(#[case] origin: (u32, u32)) -> Result<(), Failure> {
    let headers = ["name", "count", "when", "elapsed"];
    let serial_date = ExcelDateTime::new(45_678.5, ExcelDateTimeType::DateTime, false);
    let serial_duration = ExcelDateTime::new(0.25, ExcelDateTimeType::TimeDelta, false);
    let range = grid(origin, [
        headers.map(Data::from),
        ["first".into(), Data::Int(7), Data::DateTime(serial_date), Data::DateTime(serial_duration)],
        ["invalid".into(), "not-an-int".into(), Data::DateTime(serial_date), Data::DateTime(serial_duration)],
        ["second".into(), Data::Int(11), Data::DateTimeIso("2025-01-22T00:00:00Z".to_owned()), Data::DurationIso("P1DT12H".to_owned())],
    ])?;

    let (top, _) = origin;
    let mut decoded = records::<Entry>(range, Headers::Selected(&headers))?;
    assert_eq!(decoded.next().transpose()?, Some((top + 1, Entry { name: "first".to_owned(), count: 7, when: civil::date(2025, 1, 21).at(12, 0, 0, 0), elapsed: SignedDuration::from_hours(6) })));
    assert_matches!(decoded.next(), Some(Err(WorkbooksError::Record { index: 1, row, .. })) if row == top + 2);
    assert_eq!(decoded.next().transpose()?, Some((top + 3, Entry { name: "second".to_owned(), count: 11, when: civil::date(2025, 1, 22).at(0, 0, 0, 0), elapsed: SignedDuration::from_hours(36) })));
    assert_matches!(decoded.next(), None);
    Ok(())
}

#[test]
fn named_projection_trims_headers_reorders_tuples_and_skips_unrelated_cells() -> Result<(), Failure> {
    let range = grid((5, 7), [
        [" name ".into(), CellErrorType::Ref.into(), " count ".into()],
        ["fastener".into(), Data::DateTimeIso("invalid".to_owned()), Data::Int(3)],
    ])?;
    let selection = Headers::Selected(&[" count", "name "]);

    let tuple = records::<(i64, String)>(range.clone(), selection)?.next().transpose()?;
    assert_eq!(tuple, Some((6, (3, "fastener".to_owned()))));

    let map = records::<BTreeMap<String, Data>>(range, selection)?.next().transpose()?;
    assert_eq!(map, Some((6, BTreeMap::from([("count".to_owned(), Data::Int(3)), ("name".to_owned(), "fastener".into())]))));
    Ok(())
}

#[test]
fn blank_records_keep_sheet_rows_and_blank_columns_follow_serde_defaults() -> Result<(), Failure> {
    #[derive(Debug, PartialEq, Deserialize)]
    struct Line {
        count: Option<i64>,
        #[serde(default)]
        label: String,
    }

    let range = grid((9, 4), [["count".into(), "label".into()], [Data::Empty, "first".into()], [Data::Empty, Data::Empty], [Data::Int(7), Data::Empty]])?;
    let named = records::<Line>(range.clone(), Headers::FirstRow)?.collect::<Result<Vec<_>, _>>()?;
    assert_eq!(named, [
        (10, Line { count: None, label: "first".to_owned() }),
        (11, Line { count: None, label: String::new() }),
        (12, Line { count: Some(7), label: String::new() }),
    ]);

    let positional = records::<(Option<i64>, Option<String>)>(range.range((10, 4), (12, 5)), Headers::None)?.collect::<Result<Vec<_>, _>>()?;
    assert_eq!(positional, [(10, (None, Some("first".to_owned()))), (11, (None, None)), (12, (Some(7), None))]);
    assert_eq!(records::<Line>(Range::empty(), Headers::FirstRow)?.len(), 0);
    Ok(())
}

#[test]
fn record_error_preserves_physical_column_after_projection() -> Result<(), Failure> {
    let range = grid((9, 4), [
        ["name".into(), "other".into(), "count".into()],
        ["first".into(), Data::Empty, CellErrorType::Div0.into()],
        ["invalid moment".into(), Data::Empty, Data::DateTimeIso("invalid".to_owned())],
        ["second".into(), Data::Empty, Data::Int(7)],
    ])?;
    let mut rows = {
        let labels = ["count".to_owned(), "name".to_owned()];
        records::<(i64, String)>(range, Headers::Selected(&labels.each_ref().map(String::as_str)))?
    };
    assert_matches!(rows.next(), Some(Err(WorkbooksError::Record { index: 0, row: 10, column: Some(6), source }))
        if matches!(source.inner(), DeError::CellError { err: CellErrorType::Div0, pos: (10, 6) }));
    assert_matches!(rows.next(), Some(Err(WorkbooksError::Moment { cell: (11, 6), .. })));
    assert_eq!(rows.next().transpose()?, Some((12, (7, "second".to_owned()))));
    Ok(())
}

#[rstest]
#[case::ambiguous_source([" Name ", "Name"], Headers::Selected(&["Name"]), 9)]
#[case::duplicate_in_full_header(["Name", " Name "], Headers::FirstRow, 9)]
#[case::duplicate_selection(["Name", "Count"], Headers::Selected(&["Name", " Name "]), 8)]
fn duplicate_headers_report_absolute_coordinates(#[case] labels: [&str; 2], #[case] headers: Headers<'_>, #[case] expected_column: u32) -> Result<(), Failure> {
    let range = grid((12, 8), [labels.map(Data::from)])?;
    assert_matches!(records::<Vec<Data>>(range, headers).err(), Some(WorkbooksError::DuplicateHeader { name, row: 12, column }) if name == "Name" && column == expected_column);
    Ok(())
}

#[test]
fn selected_header_refuses_missing_name() -> Result<(), Failure> {
    let range = grid((12, 8), [["Name".into(), "Price".into()]])?;
    assert_matches!(records::<Vec<Data>>(range, Headers::Selected(&["Count"])).err(),
        Some(WorkbooksError::Header { row: 12, source: DeError::HeaderNotFound(name) }) if name == "Count");
    Ok(())
}

#[test]
fn full_header_reports_error_cell_position() -> Result<(), Failure> {
    let range = grid((7, 8), [["valid".into(), CellErrorType::Ref.into()]])?;
    assert_matches!(records::<Vec<Data>>(range, Headers::FirstRow).err(),
        Some(WorkbooksError::Header { row: 7, source: DeError::CellError { err: CellErrorType::Ref, pos: (7, 9) } }));
    Ok(())
}

#[rstest]
#[case::fraction(Data::Float(3.5))]
#[case::unsigned_overflow(Data::Float(4_294_967_296.0))]
#[case::narrowing_int(Data::Int(4_294_967_296))]
#[case::negative(Data::Int(-1))]
#[case::nonfinite(Data::Float(f64::INFINITY))]
#[case::nan(Data::Float(f64::NAN))]
#[case::text_overflow("4294967296".into())]
fn reading_an_integer_refuses_fractional_or_out_of_range_cells(#[case] cell: Data) -> Result<(), Failure> {
    let sheet = grid((4, 7), [["ignored".into(), "count".into()], ["first".into(), cell]])?;
    let mut rows = records::<BTreeMap<String, Option<u32>>>(sheet, Headers::Selected(&["count"]))?;
    assert_matches!(rows.next(), Some(Err(WorkbooksError::Record { index: 0, row: 5, column: Some(8), source })) if source.path().to_string() == "count");
    Ok(())
}

#[test]
fn numeric_text_integer_floats_and_wide_targets_are_exact() -> Result<(), Failure> {
    let sheet = grid((4, 7), [[Data::Float(4_294_967_295.0), "-9223372036854775809".into(), Data::Float(2_f64.powi(127))]])?;
    let decoded = records::<(u32, i128, u128)>(sheet, Headers::None)?.next().transpose()?;
    assert_eq!(decoded, Some((4, (u32::MAX, -9_223_372_036_854_775_809, 1_u128 << 127))));

    let sheet = grid((4, 7), [[Data::Float(-0.0), Data::Float(19.0)]])?;
    let decoded = records::<(f64, Data)>(sheet, Headers::None)?.next().transpose()?;
    assert_matches!(decoded, Some((4, (zero, Data::Float(19.0)))) if zero.is_sign_negative());
    Ok(())
}

#[test]
fn float_record_fields_refuse_unrepresentable_integers_and_exponents() -> Result<(), Failure> {
    let sheet = grid((1, 2), [[Data::Int(9_007_199_254_740_993)], [Data::Int(9_007_199_254_740_992)]])?;
    let mut values = records::<(f64,)>(sheet, Headers::None)?;
    assert_matches!(values.next(), Some(Err(WorkbooksError::Record { row: 1, column: Some(2), .. })));
    assert_eq!(values.next().transpose()?, Some((2, (9_007_199_254_740_992.0,))));

    let sheet = grid((3, 2), [[Data::Float(f64::MAX)], [Data::Float(f64::MIN_POSITIVE)], [Data::Float(0.1)]])?;
    let mut values = records::<(f32,)>(sheet, Headers::None)?;
    assert_matches!(values.next(), Some(Err(WorkbooksError::Record { row: 3, column: Some(2), .. })));
    assert_matches!(values.next(), Some(Err(WorkbooksError::Record { row: 4, column: Some(2), .. })));
    assert_eq!(values.next().transpose()?, Some((5, (0.1,))));
    Ok(())
}

#[rstest]
#[case::implicit(Headers::FirstRow)]
#[case::explicit(Headers::Selected(&["count", "date", "elapsed", "imported formula"]))]
fn ignored_cells_do_not_block_a_derived_record(#[case] headers: Headers<'_>) -> Result<(), Failure> {
    #[derive(Debug, PartialEq, Deserialize)]
    struct Quantity {
        count: u32,
    }

    let sheet = grid((4, 7), [
        ["count".into(), "date".into(), "elapsed".into(), "imported formula".into()],
        [Data::Float(3.0), Data::DateTimeIso("malformed".to_owned()), Data::DurationIso("P1M".to_owned()), CellErrorType::Ref.into()],
    ])?;
    assert_eq!(records::<Quantity>(sheet, headers)?.next().transpose()?, Some((5, Quantity { count: 3 })));
    Ok(())
}

#[rstest]
#[case::visible(true)]
#[case::hidden(false)]
fn excel_tables_decode_using_metadata_with_or_without_visible_headers(#[case] header_row: bool) -> Result<(), Failure> {
    let mut book = Workbook::new();
    let top = 8;
    let row = top + u32::from(header_row);
    let sheet = book.add_worksheet();
    sheet.set_name("Inventory")?.write(row, 5, "bracket")?.write(row, 6, 2)?;
    sheet.add_table(top, 5, row + 1, 6, &Table::new().set_name("Stock").set_header_row(header_row).set_columns(&[
        TableColumn::new().set_header("Item"),
        TableColumn::new().set_header("Count"),
    ]))?;
    let Sheets::Xlsx(mut book) = open(book.save_to_buffer()?, None)? else {
        return Err(Location::caller().into());
    };
    book.load_tables().map_err(calamine::Error::from)?;
    let table = book.table_by_name("Stock").map_err(calamine::Error::from)?;
    let mut rows = table_records::<(Option<u16>, Option<String>)>(table, Some(&[" Count ", "Item"]))?;
    assert_eq!(rows.next().transpose()?, Some((row, (Some(2), Some("bracket".to_owned())))));
    assert_eq!(rows.next().transpose()?, Some((row + 1, (None, None))));
    assert_matches!(rows.next(), None);

    let table = book.table_by_name("Stock").map_err(calamine::Error::from)?;
    assert_matches!(table_records::<Vec<Data>>(table, Some(&["Unavailable"])).err(),
        Some(WorkbooksError::TableHeader { table, sheet, source: HeaderError::Missing(label) })
        if table == "Stock" && sheet == "Inventory" && label == "Unavailable");

    let table = book.table_by_name("Stock").map_err(calamine::Error::from)?;
    assert_matches!(table_records::<Vec<Data>>(table, Some(&["Count", " Count "])).err(),
        Some(WorkbooksError::TableHeader { table, sheet, source: HeaderError::Duplicate { name, column: 1 } })
        if table == "Stock" && sheet == "Inventory" && name == "Count");
    Ok(())
}
