use core::{assert_matches, mem};

use calamine::{CellErrorType, Data, ExcelDateTime, ExcelDateTimeType, Range, Reader as _};
use jiff::{SignedDuration, civil};
use proptest::prelude::*;
use proptest::property_test;
use rasm_workbooks::{Value, WorkbooksError, open, value, writing};
use rstest::rstest;
use rust_xlsxwriter::{Workbook, XlsxError};

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn writing_block_round_trips_every_value_kind_including_datetime_at_nonzero_origin() -> Result<(), Failure> {
    let mut block = Range::new((0, 0), (1, 4));
    block.set_value((0, 0), Data::Int(42));
    block.set_value((0, 1), Data::Float(3.25));
    block.set_value((0, 2), Data::String("steel".to_owned()));
    block.set_value((0, 3), Data::Bool(true));
    block.set_value((0, 4), Data::Empty);
    block.set_value((1, 0), Data::DateTime(ExcelDateTime::new(45_678.5, ExcelDateTimeType::DateTime, false)));
    block.set_value((1, 1), Data::DateTime(ExcelDateTime::new(0.25, ExcelDateTimeType::TimeDelta, false)));
    block.set_value((1, 2), Data::Error(CellErrorType::Div0));
    block.set_value((1, 3), Data::Error(CellErrorType::GettingData));

    let mut book = Workbook::new();
    let sheet = book.add_worksheet();
    writing::block(sheet, (3, 2), &block)?;
    let bytes = book.save_to_buffer()?;

    let mut reopened = open(bytes, None)?;
    let name = reopened.sheet_names().first().cloned().ok_or(Failure::Missing(Missing::Sheet))?;
    let loaded = reopened.worksheet_range(&name)?;

    assert_eq!(value((3, 2), loaded.get_value((3, 2)).ok_or(Failure::Missing(Missing::IntCell))?)?, Value::Number(42.0));
    assert_eq!(value((3, 3), loaded.get_value((3, 3)).ok_or(Failure::Missing(Missing::FloatCell))?)?, Value::Number(3.25));
    assert_eq!(value((3, 4), loaded.get_value((3, 4)).ok_or(Failure::Missing(Missing::TextCell))?)?, Value::Text("steel"));
    assert_eq!(value((3, 5), loaded.get_value((3, 5)).ok_or(Failure::Missing(Missing::BoolCell))?)?, Value::Boolean(true));
    assert_eq!(loaded.get_value((3, 6)), None);
    assert_eq!(
        value((4, 2), loaded.get_value((4, 2)).ok_or(Failure::Missing(Missing::DatetimeCell))?)?,
        Value::DateTime(civil::date(2025, 1, 21).at(12, 0, 0, 0)),
        "DateTime written by writing::block must read back as Value::DateTime, not Value::Number"
    );
    assert_eq!(value((4, 3), loaded.get_value((4, 3)).ok_or(Failure::Missing(Missing::DurationCell))?)?, Value::Duration(SignedDuration::from_hours(6)));
    assert_eq!(value((4, 4), loaded.get_value((4, 4)).ok_or(Failure::Missing(Missing::Div0Cell))?)?, Value::Error(&CellErrorType::Div0));
    assert_eq!(value((4, 5), loaded.get_value((4, 5)).ok_or(Failure::Missing(Missing::GettingDataCell))?)?, Value::Error(&CellErrorType::GettingData));
    Ok(())
}

#[test]
fn writing_block_refuses_overflowing_coordinates_and_keeps_sheet_unchanged_on_mid_block_error() -> Result<(), Failure> {
    let mut overflow_block = Range::new((0, 0), (1, 0));
    overflow_block.set_value((0, 0), Data::Int(1));
    overflow_block.set_value((1, 0), Data::Int(2));

    let mut book = Workbook::new();
    let sheet = book.add_worksheet();
    assert_matches!(writing::block(sheet, (u32::MAX, 0), &overflow_block), Err(WorkbooksError::Coordinate { cell: (4_294_967_296, 0), .. }));

    let mut invalid_block = Range::new((0, 0), (1, 0));
    invalid_block.set_value((0, 0), Data::String("should-not-commit".to_owned()));
    invalid_block.set_value((1, 0), Data::DateTime(ExcelDateTime::new(60.0, ExcelDateTimeType::DateTime, false)));

    let mut atomic_book = Workbook::new();
    let atomic_sheet = atomic_book.add_worksheet();
    assert_matches!(writing::block(atomic_sheet, (0, 0), &invalid_block), Err(WorkbooksError::Moment { cell: (1, 0), .. }));
    let mut reopened = open(atomic_book.save_to_buffer()?, None)?;
    let name = reopened.sheet_names().first().cloned().ok_or(Failure::Missing(Missing::Sheet))?;
    assert_eq!(reopened.worksheet_range(&name)?, Range::empty());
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
    #[strategy = prop::collection::vec(cell_strategy(), 16)] pool: Vec<Data>,
) -> Result<(), TestCaseError> {
    let cells = (0..height).flat_map(|row| (0..width).map(move |column| (row, column))).zip(&pool);
    let mut block = Range::new((7, 9), (6 + height, 8 + width));
    cells.clone().for_each(|((row, column), cell)| {
        block.set_value((7 + row, 9 + column), cell.clone());
    });
    let mut book = Workbook::new();
    writing::block(book.add_worksheet(), (row_origin, col_origin), &block).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let bytes = book.save_to_buffer().map_err(|error| TestCaseError::fail(error.to_string()))?;
    let mut reopened = open(bytes, None).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let loaded = reopened.worksheet_range_at(0).ok_or_else(|| TestCaseError::fail("missing sheet"))?.map_err(|error| TestCaseError::fail(error.to_string()))?;
    cells.try_for_each(|((row, column), expected)| {
        let target = (row_origin + row, u32::from(col_origin) + column);
        let actual = loaded.get_value(target).ok_or_else(|| TestCaseError::fail(format!("missing cell ({}, {})", target.0, target.1)))?;
        match (expected, actual) {
            (Data::Int(expected), Data::Float(actual)) => {
                let integer = i32::try_from(*expected).map_err(|error| TestCaseError::fail(error.to_string()))?;
                prop_assert_eq!(actual.to_bits(), f64::from(integer).to_bits(), "cell ({}, {})", target.0, target.1);
            }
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

    let mut reopened = open(workbook.save_to_buffer()?, None)?;
    let range = reopened.worksheet_range_at(0).ok_or(Failure::Missing(Missing::Sheet))??;
    let at = (origin.0, u32::from(origin.1));
    let mut expected = Range::new(at, at);
    expected.set_value(at, Data::String("untouched".to_owned()));
    assert_eq!(range, expected);
    Ok(())
}

#[rstest]
#[case::before_excel_epoch(Data::DateTimeIso("-000001-01-01T00:00:00".to_owned()), XlsxError::DateTimeRangeError(String::new()))]
#[case::oversized_utf16(Data::String("😀".repeat(16_384)), XlsxError::MaxStringLengthExceeded)]
fn writing_block_is_atomic_when_a_later_cell_is_not_encodable_in_excel(#[case] unsupported: Data, #[case] expected_error: XlsxError) -> Result<(), Failure> {
    let mut block = Range::new((0, 0), (1, 0));
    block.set_value((0, 0), Data::String("changed".to_owned()));
    block.set_value((1, 0), unsupported);
    let mut workbook = Workbook::new();
    let sheet = workbook.add_worksheet();
    sheet.write(2, 4, "original")?;
    assert_matches!(writing::block(sheet, (2, 4), &block), Err(WorkbooksError::Write { cell: (3, 4), source }) if mem::discriminant(&source) == mem::discriminant(&expected_error));
    let mut reopened = open(workbook.save_to_buffer()?, None)?;
    let range = reopened.worksheet_range_at(0).ok_or(Failure::Missing(Missing::Sheet))??;
    let mut expected = Range::new((2, 4), (2, 4));
    expected.set_value((2, 4), Data::String("original".to_owned()));
    assert_eq!(range, expected);
    Ok(())
}
