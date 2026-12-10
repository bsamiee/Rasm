use core::assert_matches;

use calamine::{Data, ExcelDateTime, ExcelDateTimeType, Range, RangeDeserializerBuilder, Reader as _};
use jiff::{SignedDuration, civil};
use rasm_workbooks::{WorkbooksError, open, records};
use rstest::rstest;
use rust_xlsxwriter::Workbook;
use secrecy::SecretString;
use serde::Deserialize;

use crate::Failure;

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
#[case::agile_ooxml(false)]
#[case::standard_ooxml(true)]
fn open_decrypts_ooxml_with_matching_password_and_refuses_wrong_or_missing_password(#[case] standard: bool) -> Result<(), Failure> {
    let plain = sample_xlsx()?;
    let secret = SecretString::from("s3cr3t-pass");
    let encrypted = if standard { msoffice_crypto::encrypt_ooxml_standard(&plain, "s3cr3t-pass")? } else { msoffice_crypto::encrypt_ooxml(&plain, "s3cr3t-pass")? };

    let mut opened = open(encrypted.clone(), Some(&secret))?;
    let sheet_name = opened.sheet_names().first().cloned().ok_or(Failure::Missing("sheet"))?;
    let range = opened.worksheet_range(&sheet_name)?;
    assert_eq!(range.get((0, 0)), Some(&Data::String("hello".to_owned())));
    assert_eq!(range.get((0, 1)), Some(&Data::Float(123.5)));

    let wrong = SecretString::from("wrong-pass");
    assert_matches!(open(encrypted.clone(), Some(&wrong)).err(), Some(WorkbooksError::Decrypt(_)));
    assert_matches!(open(encrypted, None).err(), Some(WorkbooksError::Read(_)));
    Ok(())
}

#[test]
fn open_reads_unencrypted_xlsx_and_refuses_corrupt_bytes() -> Result<(), Failure> {
    let mut opened = open(sample_xlsx()?, None)?;
    let sheet_name = opened.sheet_names().first().cloned().ok_or(Failure::Missing("sheet"))?;
    assert_eq!(opened.worksheet_range(&sheet_name)?.get((0, 0)), Some(&Data::String("hello".to_owned())));

    assert_matches!(open(b"not-a-workbook".to_vec(), None).err(), Some(WorkbooksError::Read(_)));
    Ok(())
}

#[test]
fn records_rewrites_serial_moments_and_reports_failing_record_index() -> Result<(), Failure> {
    let mut range = Range::new((0, 0), (2, 3));
    for (col, header) in ["name", "count", "when", "elapsed"].into_iter().enumerate() {
        range.set_value((0, u32::try_from(col).unwrap_or(0)), Data::String(header.to_owned()));
    }
    range.set_value((1, 0), Data::String("first".to_owned()));
    range.set_value((1, 1), Data::Int(7));
    range.set_value((1, 2), Data::DateTime(ExcelDateTime::new(45_678.5, ExcelDateTimeType::DateTime, false)));
    range.set_value((1, 3), Data::DateTime(ExcelDateTime::new(0.25, ExcelDateTimeType::TimeDelta, false)));

    range.set_value((2, 0), Data::String("second".to_owned()));
    range.set_value((2, 1), Data::Int(11));
    range.set_value((2, 2), Data::DateTime(ExcelDateTime::new(45_679.0, ExcelDateTimeType::DateTime, false)));
    range.set_value((2, 3), Data::DateTime(ExcelDateTime::new(0.5, ExcelDateTimeType::TimeDelta, false)));

    let builder = RangeDeserializerBuilder::with_headers(&["name", "count", "when", "elapsed"]);
    let decoded = records::<Entry, _>(range.clone(), &builder)?;
    assert_eq!(
        decoded,
        vec![
            Entry { name: "first".to_owned(), count: 7, when: civil::date(2025, 1, 21).at(12, 0, 0, 0), elapsed: SignedDuration::from_hours(6) },
            Entry { name: "second".to_owned(), count: 11, when: civil::date(2025, 1, 22).at(0, 0, 0, 0), elapsed: SignedDuration::from_hours(12) },
        ]
    );

    range.set_value((2, 1), Data::String("not-an-int".to_owned()));
    assert_matches!(records::<Entry, _>(range, &builder), Err(WorkbooksError::Record { index: 1, .. }));
    Ok(())
}
