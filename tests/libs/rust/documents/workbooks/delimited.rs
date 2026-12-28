use core::assert_matches;

use calamine::{CellErrorType, Data, ExcelDateTime, ExcelDateTimeType, Range};
use csv::{ErrorKind, ReaderBuilder, Terminator, Writer, WriterBuilder};
use jiff::{SignedDuration, civil};
use rasm_workbooks::WorkbooksError;
use rasm_workbooks::delimited::{read, write};
use rasm_workbooks::reading::{Headers, records};
use rstest::rstest;
use serde::Deserialize;

use crate::errors::Failure;
use crate::fixtures::grid;

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn read_flexible_tsv_preserves_explicit_empty_fields_and_pads_omitted_fields() -> Result<(), Failure> {
    let source = "\u{feff}number\tlabel\textra\r\n0013\t\"north\twest\"\t\r\n0009\t\"two\nlines\"\r\n";
    let mut reader = ReaderBuilder::new().delimiter(b'\t').has_headers(false).flexible(true).from_reader(source.as_bytes());
    let origin = (15, 3);
    let range = read(&mut reader, origin)?;
    let expected = grid(origin, [["number".into(), "label".into(), "extra".into()], ["0013".into(), "north\twest".into(), "".into()], ["0009".into(), "two\nlines".into(), Data::Empty]])?;
    assert_eq!(range, expected);
    Ok(())
}

#[test]
fn read_places_first_data_record_at_origin_when_headers_are_enabled() -> Result<(), Failure> {
    let mut reader = ReaderBuilder::new().from_reader(b"name,value\nalpha,005\n".as_slice());
    let origin = (6, 8);
    assert_eq!(read(&mut reader, origin)?, grid(origin, [["alpha".into(), "005".into()]])?);
    Ok(())
}

#[test]
fn read_composes_with_typed_workbook_records_without_inferring_types() -> Result<(), Failure> {
    #[derive(Debug, PartialEq, Deserialize)]
    struct Observation {
        label: String,
        time: civil::DateTime,
        span: SignedDuration,
        count: i64,
    }

    let source = b"count;label;span;time\r\n9007199254740993;0008;PT36H;2026-12-15T08:15:00\r\n";
    let mut reader = ReaderBuilder::new().delimiter(b';').has_headers(false).from_reader(source.as_slice());
    let data = read(&mut reader, (7, 13))?;
    let observed = records::<Observation>(data, Headers::FirstRow)?.collect::<Result<Vec<_>, _>>()?;
    let expected = Observation { label: "0008".to_owned(), time: civil::date(2026, 12, 15).at(8, 15, 0, 0), span: SignedDuration::from_hours(36), count: 9_007_199_254_740_993 };
    assert_eq!(observed, [(8, expected)]);
    Ok(())
}

#[test]
fn read_reports_ragged_records_at_native_csv_position_in_strict_mode() {
    let mut reader = ReaderBuilder::new().has_headers(false).from_reader(b"a,b\nc\n".as_slice());
    assert_matches!(read(&mut reader, (4, 7)), Err(WorkbooksError::Delimited(source)) if matches!(source.kind(), ErrorKind::UnequalLengths { pos: Some(position), expected_len: 2, len: 1 } if position.record() == 1));
}

#[test]
fn read_reports_the_invalid_utf8_field_and_record() {
    let mut reader = ReaderBuilder::new().has_headers(false).from_reader(b"a,b\nc,\xff\n".as_slice());
    assert_matches!(read(&mut reader, (4, 7)), Err(WorkbooksError::Delimited(source)) if matches!(source.kind(), ErrorKind::Utf8 { pos: Some(position), err } if position.record() == 1 && err.field() == 1));
}

#[rstest]
#[case::row(b"a\nb\n", (u32::MAX, 0), (4_294_967_296, 0))]
#[case::column(b"a,b\n", (0, u32::MAX), (0, 4_294_967_296))]
fn read_reports_overflowing_worksheet_coordinates(#[case] source: &[u8], #[case] origin: (u32, u32), #[case] refused: (u64, u64)) {
    let mut reader = ReaderBuilder::new().has_headers(false).from_reader(source);
    assert_matches!(read(&mut reader, origin), Err(WorkbooksError::Coordinate { cell, .. }) if cell == refused);
}

#[test]
fn write_preserves_native_dialect_and_renders_cell_values() -> Result<(), Failure> {
    let mut bytes = Vec::new();
    let mut writer = WriterBuilder::new().delimiter(b';').terminator(Terminator::CRLF).from_writer(&mut bytes);
    let range = grid((9, 18), [
        ["0007".into(), "a;\"b".into(), Data::Empty, Data::Bool(true)],
        [
            Data::DateTime(ExcelDateTime::new(1.5, ExcelDateTimeType::DateTime, true)),
            Data::DateTime(ExcelDateTime::new(1.5, ExcelDateTimeType::TimeDelta, false)),
            CellErrorType::Div0.into(),
            Data::Int(9_007_199_254_740_993),
        ],
    ])?;
    write(&mut writer, &range)?;
    drop(writer);
    assert_eq!(bytes, b"0007;\"a;\"\"b\";;true\r\n1904-01-02T12:00:00;PT36H;#DIV/0!;9007199254740993\r\n");
    Ok(())
}

#[test]
fn write_preserves_prior_records_without_emitting_a_partial_record_for_a_bad_moment() -> Result<(), Failure> {
    let mut bytes = Vec::new();
    let mut writer = Writer::from_writer(&mut bytes);
    let range = grid((3, 6), [["ok".into(), "first".into()], ["bad".into(), Data::DateTimeIso("invalid".to_owned())]])?;
    assert_matches!(write(&mut writer, &range), Err(WorkbooksError::Moment { cell: (4, 7), .. }));
    write(&mut writer, &grid((0, 0), [["valid".into(), "next".into()]])?)?;
    drop(writer);
    assert_eq!(bytes, b"ok,first\nvalid,next\n");
    Ok(())
}

#[test]
fn empty_input_and_ranges_emit_no_records() -> Result<(), Failure> {
    let mut reader = ReaderBuilder::new().has_headers(false).from_reader(b"".as_slice());
    let range: Range<Data> = read(&mut reader, (8, 20))?;
    let mut bytes = Vec::new();
    write(&mut Writer::from_writer(&mut bytes), &range)?;
    assert_eq!(range, Range::empty());
    assert!(bytes.is_empty());
    Ok(())
}
