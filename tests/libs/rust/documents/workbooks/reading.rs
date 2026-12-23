use core::assert_matches;
use core::panic::Location;

use calamine::{Data, DataType as _, ExcelDateTime, ExcelDateTimeType};
use jiff::{SignedDuration, civil};
use rasm_workbooks::WorkbooksError;
use rasm_workbooks::cells::Value;
use rasm_workbooks::reading::{Headers, open, records};
use rstest::rstest;
use rust_xlsxwriter::Workbook;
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
    let mut decoded = records::<Entry, _>(range, Headers::Selected(&headers))?;
    assert_eq!(decoded.next().transpose()?, Some((top + 1, Entry { name: "first".to_owned(), count: 7, when: civil::date(2025, 1, 21).at(12, 0, 0, 0), elapsed: SignedDuration::from_hours(6) })));
    assert_matches!(decoded.next(), Some(Err(WorkbooksError::Record { index: 1, row, .. })) if row == top + 2);
    assert_eq!(decoded.next().transpose()?, Some((top + 3, Entry { name: "second".to_owned(), count: 11, when: civil::date(2025, 1, 22).at(0, 0, 0, 0), elapsed: SignedDuration::from_hours(36) })));
    assert_matches!(decoded.next(), None);
    Ok(())
}
