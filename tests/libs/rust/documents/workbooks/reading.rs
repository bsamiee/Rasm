use core::assert_matches;

use calamine::{Data, ExcelDateTime, ExcelDateTimeType, Range, RangeDeserializerBuilder, Reader as _};
use jiff::{SignedDuration, civil};
use rasm_workbooks::{Value, WorkbooksError, open, records, value};
use rstest::rstest;
use rust_xlsxwriter::Workbook;
use secrecy::SecretString;
use serde::Deserialize;

use crate::{Failure, Missing};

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
    sheet.write_string(0, 0, "hello")?;
    sheet.write_number(0, 1, 123.5)?;
    Ok(book.save_to_buffer()?)
}

#[rstest]
#[case::agile_ooxml(msoffice_crypto::encrypt_ooxml)]
#[case::standard_ooxml(msoffice_crypto::encrypt_ooxml_standard)]
fn open_decrypts_ooxml_with_matching_password_and_refuses_wrong_or_missing_password(#[case] encrypt: fn(&[u8], &str) -> Result<Vec<u8>, msoffice_crypto::Error>) -> Result<(), Failure> {
    let plain = sample_xlsx()?;
    let secret = SecretString::from("s3cr3t-pass");
    let encrypted = encrypt(&plain, "s3cr3t-pass")?;

    let mut opened = open(encrypted.clone(), Some(&secret))?;
    let sheet_name = opened.sheet_names().first().cloned().ok_or(Failure::Missing(Missing::Sheet))?;
    let range = opened.worksheet_range(&sheet_name)?;
    assert_eq!(range.get((0, 0)), Some(&Data::String("hello".to_owned())));
    assert_eq!(range.get((0, 1)), Some(&Data::Float(123.5)));

    let wrong = SecretString::from("wrong-pass");
    assert_matches!(open(encrypted.clone(), Some(&wrong)).err(), Some(WorkbooksError::Decrypt(msoffice_crypto::Error::WrongPassword)));
    assert_matches!(open(encrypted, None).err(), Some(WorkbooksError::Read(calamine::Error::Msg(_))));
    Ok(())
}

#[test]
fn open_reads_unencrypted_xlsx_and_refuses_corrupt_bytes() -> Result<(), Failure> {
    let mut opened = open(sample_xlsx()?, None)?;
    let sheet_name = opened.sheet_names().first().cloned().ok_or(Failure::Missing(Missing::Sheet))?;
    assert_eq!(opened.worksheet_range(&sheet_name)?.get((0, 0)), Some(&Data::String("hello".to_owned())));

    assert_matches!(open(b"not-a-workbook".to_vec(), None).err(), Some(WorkbooksError::Read(_)));
    Ok(())
}

#[rstest]
#[case::xls(include_bytes!("fixtures/date.xls"), Data::DateTime(ExcelDateTime::new(44_197.0, ExcelDateTimeType::DateTime, false)), 918_610.0)]
#[case::xlsb(include_bytes!("fixtures/date.xlsb"), Data::DateTime(ExcelDateTime::new(44_197.0, ExcelDateTimeType::DateTime, false)), 918_610.0)]
#[case::ods(include_bytes!("fixtures/date.ods"), Data::DateTimeIso("2021-01-01".to_owned()), 36_610.0)]
fn open_reads_real_binary_and_open_document_spreadsheets(#[case] bytes: &[u8], #[case] date: Data, #[case] seconds: f64) -> Result<(), Failure> {
    let mut workbook = open(bytes.to_vec(), None)?;
    let sheet_name = workbook.sheet_names().first().cloned().ok_or(Failure::Missing(Missing::Sheet))?;
    let range = workbook.worksheet_range(&sheet_name)?;
    assert_eq!(range.get_value((0, 0)), Some(&date));
    let duration = range.get_value((2, 0)).ok_or(Failure::Missing(Missing::A3Cell))?;
    assert_matches!(value((2, 0), duration)?, Value::Duration(observed) if (observed.as_secs_f64() - seconds).abs() < 0.000_001);
    Ok(())
}

#[rstest]
#[case::rc4(include_bytes!("fixtures/excel97_password.xls"), "msoffice-crypto fixture: excel97 xls binary format password testpass")]
#[case::xor(include_bytes!("fixtures/excel97_xor.xls"), "msoffice-crypto unencrypted fixture")]
fn open_decrypts_legacy_excel_to_independently_known_text(#[case] bytes: &[u8], #[case] expected: &str) -> Result<(), Failure> {
    let mut workbook = open(bytes.to_vec(), Some(&SecretString::from("testpass")))?;
    let range = workbook.worksheet_range_at(0).ok_or(Failure::Missing(Missing::Sheet))??;
    let text: Vec<_> = range
        .used_cells()
        .filter_map(|(_, _, data)| match data {
            Data::String(text) => Some(text.as_str()),
            _ => None,
        })
        .collect();
    assert!(text.contains(&expected), "expected source workbook text {expected}, got {}", text.join(", "));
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
    let at = |row, column| (top + row, left + column);
    let mut range = Range::new(at(0, 0), at(2, 3));
    (0_u32..).zip(["name", "count", "when", "elapsed"]).for_each(|(col, header)| {
        range.set_value(at(0, col), Data::String(header.to_owned()));
    });
    range.set_value(at(1, 0), Data::String("first".to_owned()));
    range.set_value(at(1, 1), Data::Int(7));
    range.set_value(at(1, 2), Data::DateTime(ExcelDateTime::new(45_678.5, ExcelDateTimeType::DateTime, false)));
    range.set_value(at(1, 3), Data::DateTime(ExcelDateTime::new(0.25, ExcelDateTimeType::TimeDelta, false)));

    range.set_value(at(2, 0), Data::String("second".to_owned()));
    range.set_value(at(2, 1), Data::Int(11));
    range.set_value(at(2, 2), Data::DateTimeIso("2025-01-22T00:00:00Z".to_owned()));
    range.set_value(at(2, 3), Data::DurationIso("P1DT12H".to_owned()));

    let builder = RangeDeserializerBuilder::with_headers(&["name", "count", "when", "elapsed"]);
    let decoded = records::<Entry, _>(range.clone(), &builder)?;
    assert_eq!(
        decoded,
        vec![
            Entry { name: "first".to_owned(), count: 7, when: civil::date(2025, 1, 21).at(12, 0, 0, 0), elapsed: SignedDuration::from_hours(6) },
            Entry { name: "second".to_owned(), count: 11, when: civil::date(2025, 1, 22).at(0, 0, 0, 0), elapsed: SignedDuration::from_hours(36) },
        ]
    );

    range.set_value(at(2, 1), Data::String("not-an-int".to_owned()));
    assert_matches!(records::<Entry, _>(range, &builder), Err(WorkbooksError::Record { index: 1, .. }));
    Ok(())
}
