use core::panic::Location;
use core::{assert_matches, mem};

use calamine::{CellErrorType, Data, ExcelDateTime, ExcelDateTimeType, Range};
use jiff::{SignedDuration, civil};
use proptest::arbitrary::any;
use proptest::strategy::Strategy;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, prop_oneof, property_test};
use rasm_workbooks::cells::Value;
use rasm_workbooks::reading::open;
use rasm_workbooks::{WorkbooksError, writing};
use rstest::rstest;
use rust_xlsxwriter::{Workbook, XlsxError};

use crate::errors::Failure;
use crate::fixtures::{first_sheet, grid};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn writing_block_round_trips_every_value_kind_including_datetime_at_nonzero_origin() -> Result<(), Failure> {
    let date = ExcelDateTime::new(45_678.5, ExcelDateTimeType::DateTime, false);
    let duration = ExcelDateTime::new(0.25, ExcelDateTimeType::TimeDelta, false);
    let block = grid((0, 0), [[Data::Int(42), Data::Float(3.25), "steel".into(), Data::Bool(true), Data::Empty], [
        Data::DateTime(date),
        Data::DateTime(duration),
        CellErrorType::Div0.into(),
        CellErrorType::GettingData.into(),
        Data::Empty,
    ]])?;

    let mut book = Workbook::new();
    writing::block(book.add_worksheet(), (3, 2), &block)?;
    let loaded = first_sheet(open(book.save_to_buffer()?, None)?)?;
    let expected = [
        ((3, 2), Value::Number(42.0)),
        ((3, 3), Value::Number(3.25)),
        ((3, 4), Value::Text("steel")),
        ((3, 5), Value::Boolean(true)),
        ((4, 2), Value::DateTime(civil::date(2025, 1, 21).at(12, 0, 0, 0))),
        ((4, 3), Value::Duration(SignedDuration::from_hours(6))),
        ((4, 4), Value::Error(&CellErrorType::Div0)),
        ((4, 5), Value::Error(&CellErrorType::GettingData)),
    ];
    assert_eq!(loaded.get_value((3, 6)), None);
    expected.into_iter().try_for_each(|(at @ (row, column), value)| {
        assert_eq!(Value::from_cell(at, loaded.get_value(at).ok_or(Location::caller())?)?, value, "cell ({row}, {column})");
        Ok(())
    })
}

#[test]
fn writing_block_refuses_overflowing_coordinates_and_keeps_sheet_unchanged_on_mid_block_error() -> Result<(), Failure> {
    let overflow_block = grid((0, 0), [[Data::Int(1)], [Data::Int(2)]])?;

    let mut book = Workbook::new();
    let sheet = book.add_worksheet();
    assert_matches!(writing::block(sheet, (u32::MAX, 0), &overflow_block), Err(WorkbooksError::Coordinate { cell: (4_294_967_296, 0), .. }));

    let invalid_block = grid((0, 0), [["should-not-commit".into()], [Data::DateTime(ExcelDateTime::new(60.0, ExcelDateTimeType::DateTime, false))]])?;
    let mut atomic_book = Workbook::new();
    assert_matches!(writing::block(atomic_book.add_worksheet(), (0, 0), &invalid_block), Err(WorkbooksError::Moment { cell: (1, 0), .. }));
    assert_eq!(first_sheet(open(atomic_book.save_to_buffer()?, None)?)?, Range::empty());
    Ok(())
}

fn cell_strategy() -> impl Strategy<Value = Data> {
    prop_oneof![
        (-10_000_i64..10_000).prop_map(Data::Int),
        (-1_000.0_f64..1_000.0).prop_map(|number| Data::Float((number * 100.0).round() / 100.0)),
        "[a-zA-Z0-9]{1,8}".prop_map(Data::String),
        any::<bool>().prop_map(Data::Bool),
    ]
}

#[property_test]
fn writing_block_round_trips_arbitrary_grids_at_arbitrary_origins(
    #[strategy = 1_u32..5] height: u32,
    #[strategy = 1_u32..5] width: u32,
    #[strategy = 0_u32..8] row_origin: u32,
    #[strategy = 0_u16..8] col_origin: u16,
    #[strategy = proptest::collection::vec(cell_strategy(), 16)] pool: Vec<Data>,
) -> proptest::test_runner::TestCaseResult {
    let mut block = Range::new((7, 9), (6 + height, 8 + width));
    let mut values = pool.iter().cloned();
    (0..block.height()).for_each(|row| {
        core::iter::zip(&mut block[row], &mut values).for_each(|(cell, value)| *cell = value);
    });
    let mut book = Workbook::new();
    writing::block(book.add_worksheet(), (row_origin, col_origin), &block)?;
    let loaded = first_sheet(open(book.save_to_buffer()?, None)?)?;
    let coordinates = (0..height).flat_map(|row| (0..width).map(move |column| (row, column)));
    coordinates.zip(&pool).try_for_each(|((row, column), expected)| {
        let target = (row_origin + row, u32::from(col_origin) + column);
        let actual = loaded.get_value(target).ok_or_else(|| TestCaseError::fail(format!("missing cell ({}, {})", target.0, target.1)))?;
        match (expected, actual) {
            (Data::Int(integer), Data::Float(actual)) => prop_assert_eq!(actual.to_bits(), f64::from(i32::try_from(*integer)?).to_bits(), "cell ({}, {})", target.0, target.1),
            (Data::Float(expected), Data::Float(actual)) => prop_assert!((actual - expected).abs() < 1.0e-9, "cell ({}, {}): {} != {}", target.0, target.1, actual, expected),
            (expected, actual) => prop_assert_eq!(actual, expected, "cell ({}, {})", target.0, target.1),
        }
        Ok(())
    })
}

#[rstest]
#[case::row((1_048_575, 3), (1, 0), (1_048_576, 3))]
#[case::column((7, 16_383), (0, 1), (7, 16_384))]
fn writing_block_does_not_commit_earlier_cells_when_later_cell_exceeds_excel_limits(#[case] origin: (u32, u16), #[case] end: (u32, u32), #[case] refused: (u32, u32)) -> Result<(), Failure> {
    let mut block = Range::new((0, 0), end);
    block.set_value((0, 0), Data::Int(9));
    block.set_value(end, Data::Int(12));
    let mut workbook = Workbook::new();
    let sheet = workbook.add_worksheet();
    sheet.write(origin.0, origin.1, "untouched")?;
    assert_matches!(writing::block(sheet, origin, &block), Err(WorkbooksError::Write { cell, source: XlsxError::RowColumnLimitError }) if cell == refused);

    let range = first_sheet(open(workbook.save_to_buffer()?, None)?)?;
    assert_eq!(range, grid((origin.0, u32::from(origin.1)), [["untouched".into()]])?);
    Ok(())
}

#[rstest]
#[case::before_excel_epoch(Data::DateTimeIso("-000001-01-01T00:00:00".to_owned()), XlsxError::DateTimeRangeError(String::new()))]
#[case::oversized_utf16(Data::String("😀".repeat(16_384)), XlsxError::MaxStringLengthExceeded)]
fn writing_block_is_atomic_when_a_later_cell_is_not_encodable_in_excel(#[case] unsupported: Data, #[case] expected_error: XlsxError) -> Result<(), Failure> {
    let block = grid((0, 0), [["changed".into()], [unsupported]])?;
    let mut workbook = Workbook::new();
    let sheet = workbook.add_worksheet();
    sheet.write(2, 4, "original")?;
    assert_matches!(writing::block(sheet, (2, 4), &block), Err(WorkbooksError::Write { cell: (3, 4), source }) if mem::discriminant(&source) == mem::discriminant(&expected_error));
    let range = first_sheet(open(workbook.save_to_buffer()?, None)?)?;
    assert_eq!(range, grid((2, 4), [["original".into()]])?);
    Ok(())
}
