use core::assert_matches;
use core::convert::Infallible;
use core::iter;
use core::panic::Location;

use calamine::{CellErrorType, Data, DataRef, Dimensions, ExcelDateTime, ExcelDateTimeType, Range};
use chrono::{NaiveDate, NaiveTime};
use csv::{ErrorKind, ReaderBuilder, Terminator, Writer, WriterBuilder};
use formualizer_common::LiteralValue;
use jiff::{SignedDuration, civil};
use rasm_workbooks::delimited::{read, rows, write};
use rasm_workbooks::projection::{Cell, Columns};
use rasm_workbooks::reading::{Headers, records};
use rasm_workbooks::views::{Sort, View};
use rasm_workbooks::{Field, FieldId, FieldKind, RecordId, RowError, Sheet, SheetId, Workbook, WorkbookId, WorkbooksError, Workspace};
use rstest::rstest;
use serde::Deserialize;
use uuid::Uuid;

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
fn rows_streams_a_sorted_workbook_view_with_distinct_date_and_clock_values() -> Result<(), Failure> {
    let [due, time] = [1, 2].map(|id| FieldId(Uuid::from_u128(id)));
    let [first, second] = [3, 4].map(|id| RecordId(Uuid::from_u128(id)));
    let sheet = SheetId(Uuid::from_u128(5));
    let definition = Sheet::new("Visits", [(due, Field::new("Due", FieldKind::Date)), (time, Field::new("Time", FieldKind::Time))]);
    let book = Workbook::new("Dispatch", [(sheet, definition)]);
    let mut workspace = Workspace::new([(WorkbookId(Uuid::from_u128(6)), book)])?;
    let visit = |day, hour, minute| {
        let day = NaiveDate::from_ymd_opt(2026, 12, day).ok_or(Location::caller())?;
        let time = NaiveTime::from_hms_opt(hour, minute, 0).ok_or(Location::caller())?;
        Ok::<_, Failure>([LiteralValue::Date(day), LiteralValue::Time(time)])
    };
    let [later, earlier] = [visit(16, 12, 0)?, visit(15, 8, 15)?];
    workspace.edit(|edit| {
        edit.insert(sheet, first, iter::zip([due, time], later))?;
        edit.insert(sheet, second, iter::zip([due, time], earlier))?;
        Ok(())
    })?;
    let view = View { sort: vec![Sort { field: due, descending: false, blanks_first: false }], fields: Some(vec![time, due]), ..View::default() };
    let selection = view.select(&workspace, sheet)?;
    let columns = Columns::new(&workspace, selection.sheet, selection.fields.iter().copied())?;
    let headers = columns.headers().map(Data::from).collect::<Vec<_>>();
    let data = iter::once(Ok(headers)).chain(columns.rows(selection.rows.iter().copied(), Cell::to_data));
    let mut bytes = Vec::new();
    let mut writer = WriterBuilder::new().delimiter(b'\t').from_writer(&mut bytes);
    assert_matches!(rows(&mut writer, (15, 4), data), Ok(Some(area)) if area == Dimensions::new((15, 4), (17, 5)));
    writer.flush()?;
    drop(writer);
    assert_eq!(bytes, b"Time\tDue\n08:15:00\t2026-12-15\n12:00:00\t2026-12-16\n");
    Ok(())
}

#[test]
fn rows_reports_a_source_failure_without_reading_ahead_and_can_resume_output() -> Result<(), Failure> {
    let initial = [DataRef::SharedString("record"), DataRef::Int(12)];
    let recovered = [DataRef::SharedString("recovered"), DataRef::Int(15)];
    let mut source = [Ok(&initial), Err("source unavailable"), Ok(&recovered)].into_iter();
    let mut bytes = Vec::new();
    let mut writer = Writer::from_writer(&mut bytes);
    assert_matches!(rows(&mut writer, (41, 3), source.by_ref()), Err(RowError::Source { row: 42, source: "source unavailable" }));
    assert_matches!(rows(&mut writer, (42, 3), source), Ok(Some(area)) if area == Dimensions::new((42, 3), (42, 4)));
    writer.flush()?;
    drop(writer);
    assert_eq!(bytes, b"record,12\nrecovered,15\n");
    Ok(())
}

#[test]
fn rows_keeps_ragged_widths_and_preserves_zero_width_rows_as_empty_records() -> Result<(), Failure> {
    let wide = [Data::Int(5), Data::Empty];
    let narrow = [Data::Int(8)];
    let source = [wide.as_slice(), &[], narrow.as_slice()].map(Ok::<_, Infallible>);
    let mut bytes = Vec::new();
    let mut writer = WriterBuilder::new().flexible(true).from_writer(&mut bytes);
    assert_matches!(rows(&mut writer, (0, 7), source), Ok(Some(area)) if area == Dimensions::new((0, 7), (2, 8)));
    writer.flush()?;
    drop(writer);
    assert_eq!(bytes, b"5,\n\"\"\n8\n");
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
