use core::assert_matches;
use core::panic::Location;

use calamine::{Data, DataType as _, ExcelDateTime, ExcelDateTimeType, RangeDeserializerBuilder};
use jiff::{SignedDuration, civil};
use rasm_workbooks::WorkbooksError;
use rasm_workbooks::cells::Value;
use rasm_workbooks::reading::{open, records};
use rstest::rstest;
use rust_xlsxwriter::Workbook;
use secrecy::SecretString;
use serde::Deserialize;

use crate::errors::Failure;
use crate::fixtures::{first_sheet, grid};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, PartialEq, Deserialize)]
struct Entry {
    name: String,
    count: i64,
    when: civil::DateTime,
    elapsed: SignedDuration,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sample_xlsx() -> Result<Vec<u8>, Failure> {
    let mut book = Workbook::new();
    let sheet = book.add_worksheet();
    sheet.write(0, 0, "hello")?.write(0, 1, 123.5)?;
    Ok(book.save_to_buffer()?)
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

#[test]
fn open_reads_unencrypted_xlsx_and_refuses_corrupt_bytes() -> Result<(), Failure> {
    let range = first_sheet(open(sample_xlsx()?, None)?)?;
    assert_eq!(range.get((0, 0)).and_then(Data::get_string), Some("hello"));
    assert_matches!(open(b"not-a-workbook".to_vec(), None).err(), Some(WorkbooksError::Read(_)));
    Ok(())
}

#[rstest]
#[case::xls(include_bytes!("fixtures/date.xls"), Data::DateTime(ExcelDateTime::new(44_197.0, ExcelDateTimeType::DateTime, false)), 918_610.0)]
#[case::xlsb(include_bytes!("fixtures/date.xlsb"), Data::DateTime(ExcelDateTime::new(44_197.0, ExcelDateTimeType::DateTime, false)), 918_610.0)]
#[case::ods(include_bytes!("fixtures/date.ods"), Data::DateTimeIso("2021-01-01".to_owned()), 36_610.0)]
fn open_reads_real_binary_and_open_document_spreadsheets(#[case] bytes: &[u8], #[case] date: Data, #[case] seconds: f64) -> Result<(), Failure> {
    let range = first_sheet(open(bytes.to_vec(), None)?)?;
    assert_eq!(range.get_value((0, 0)), Some(&date));
    let duration = range.get_value((2, 0)).ok_or(Location::caller())?;
    assert_matches!(Value::from_cell((2, 0), duration)?, Value::Duration(observed) if (observed.as_secs_f64() - seconds).abs() < 0.000_001);
    Ok(())
}

#[rstest]
#[case::rc4(include_bytes!("fixtures/excel97_password.xls"), "msoffice-crypto fixture: excel97 xls binary format password testpass")]
#[case::xor(include_bytes!("fixtures/excel97_xor.xls"), "msoffice-crypto unencrypted fixture")]
fn open_decrypts_legacy_excel_to_independently_known_text(#[case] bytes: &[u8], #[case] expected: &str) -> Result<(), Failure> {
    let range = first_sheet(open(bytes.to_vec(), Some(&SecretString::from("testpass")))?)?;
    let text = || range.used_cells().filter_map(|(_, _, data)| data.get_string());
    assert!(text().any(|value| value == expected), "expected source workbook text {expected}, got {}", text().collect::<Vec<_>>().join(", "));
    Ok(())
}

#[rstest]
#[case::rc4_wrong(include_bytes!("fixtures/excel97_password.xls"), "incorrect")]
#[case::xor_wrong(include_bytes!("fixtures/excel97_xor.xls"), "incorrect")]
fn open_refuses_wrong_legacy_password(#[case] bytes: &[u8], #[case] password: &str) {
    assert_matches!(open(bytes.to_vec(), Some(&SecretString::from(password))).err(), Some(WorkbooksError::Decrypt(msoffice_crypto::Error::WrongPassword)));
}

#[rstest]
#[case::rc4(include_bytes!("fixtures/excel97_password.xls"))]
#[case::xor(include_bytes!("fixtures/excel97_xor.xls"))]
fn open_refuses_legacy_encryption_without_password(#[case] bytes: &[u8]) {
    assert_matches!(open(bytes.to_vec(), None).err(), Some(WorkbooksError::Read(_)));
}

#[rstest]
#[case::sheet_origin(0, 0)]
#[case::offset_range(5, 7)]
fn records_rewrites_serial_moments_and_reports_failing_record_index(#[case] top: u32, #[case] left: u32) -> Result<(), Failure> {
    let headers = ["name", "count", "when", "elapsed"];
    let serial_date = ExcelDateTime::new(45_678.5, ExcelDateTimeType::DateTime, false);
    let serial_duration = ExcelDateTime::new(0.25, ExcelDateTimeType::TimeDelta, false);
    let mut range = grid((top, left), [headers.map(Data::from), ["first".into(), Data::Int(7), Data::DateTime(serial_date), Data::DateTime(serial_duration)], [
        "second".into(),
        Data::Int(11),
        Data::DateTimeIso("2025-01-22T00:00:00Z".to_owned()),
        Data::DurationIso("P1DT12H".to_owned()),
    ]])?;

    let builder = RangeDeserializerBuilder::with_headers(&headers);
    let decoded = records::<Entry, _>(range.clone(), &builder)?;
    assert_eq!(decoded, [Entry { name: "first".to_owned(), count: 7, when: civil::date(2025, 1, 21).at(12, 0, 0, 0), elapsed: SignedDuration::from_hours(6) }, Entry {
        name: "second".to_owned(),
        count: 11,
        when: civil::date(2025, 1, 22).at(0, 0, 0, 0),
        elapsed: SignedDuration::from_hours(36)
    },]);

    range[(2, 1)] = "not-an-int".into();
    assert_matches!(records::<Entry, _>(range, &builder), Err(WorkbooksError::Record { index: 1, .. }));
    Ok(())
}
