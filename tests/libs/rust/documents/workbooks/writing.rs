use core::assert_matches;

use calamine::{CellErrorType, Data, ExcelDateTime, ExcelDateTimeType, Range, Reader as _};
use jiff::{SignedDuration, civil};
use proptest::prelude::*;
use proptest::property_test;
use rasm_workbooks::{Value, WorkbooksError, open, value, writing};
use rust_xlsxwriter::Workbook;

use crate::Failure;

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
    let name = reopened.sheet_names().first().cloned().ok_or(Failure::Missing("sheet"))?;
    let loaded = reopened.worksheet_range(&name)?;

    assert_eq!(value((3, 2), loaded.get_value((3, 2)).ok_or(Failure::Missing("int"))?)?, Value::Number(42.0));
    assert_eq!(value((3, 3), loaded.get_value((3, 3)).ok_or(Failure::Missing("float"))?)?, Value::Number(3.25));
    assert_eq!(value((3, 4), loaded.get_value((3, 4)).ok_or(Failure::Missing("text"))?)?, Value::Text("steel"));
    assert_eq!(value((3, 5), loaded.get_value((3, 5)).ok_or(Failure::Missing("bool"))?)?, Value::Boolean(true));
    assert_eq!(loaded.get_value((3, 6)), None);
    assert_eq!(
        value((4, 2), loaded.get_value((4, 2)).ok_or(Failure::Missing("datetime"))?)?,
        Value::DateTime(civil::date(2025, 1, 21).at(12, 0, 0, 0)),
        "DateTime written by writing::block must read back as Value::DateTime, not Value::Number"
    );
    assert_eq!(value((4, 3), loaded.get_value((4, 3)).ok_or(Failure::Missing("duration"))?)?, Value::Duration(SignedDuration::from_hours(6)));
    assert_eq!(value((4, 4), loaded.get_value((4, 4)).ok_or(Failure::Missing("div0"))?)?, Value::Error(&CellErrorType::Div0));
    assert_eq!(value((4, 5), loaded.get_value((4, 5)).ok_or(Failure::Missing("getting_data"))?)?, Value::Error(&CellErrorType::GettingData));
    Ok(())
}

#[test]
fn writing_block_refuses_overflowing_coordinates_and_keeps_sheet_unchanged_on_mid_block_error() -> Result<(), Failure> {
    let mut overflow_block = Range::new((0, 0), (1, 0));
    overflow_block.set_value((0, 0), Data::Int(1));
    overflow_block.set_value((1, 0), Data::Int(2));

    let mut book = Workbook::new();
    let sheet = book.add_worksheet();
    assert_matches!(writing::block(sheet, (u32::MAX, 0), &overflow_block), Err(WorkbooksError::Coordinate { .. }));
    assert_matches!(writing::block(sheet, (1_048_575, 0), &overflow_block), Err(WorkbooksError::Write { cell: (1_048_576, 0), .. }));

    let mut invalid_block = Range::new((0, 0), (1, 0));
    invalid_block.set_value((0, 0), Data::String("should-not-commit".to_owned()));
    invalid_block.set_value((1, 0), Data::DateTime(ExcelDateTime::new(60.0, ExcelDateTimeType::DateTime, false)));

    let mut atomic_book = Workbook::new();
    let atomic_sheet = atomic_book.add_worksheet();
    assert_matches!(writing::block(atomic_sheet, (0, 0), &invalid_block), Err(WorkbooksError::Moment { cell: (1, 0), .. }));
    let mut reopened = open(atomic_book.save_to_buffer()?, None)?;
    let name = reopened.sheet_names().first().cloned().ok_or(Failure::Missing("sheet"))?;
    assert!(reopened.worksheet_range(&name)?.is_empty(), "pre-validated mid-block failure must write zero cells");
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
    #[strategy = 1_usize..5] height: usize,
    #[strategy = 1_usize..5] width: usize,
    #[strategy = 0_u32..8] row_origin: u32,
    #[strategy = 0_u16..8] col_origin: u16,
    #[strategy = prop::collection::vec(cell_strategy(), 25)] pool: Vec<Data>,
) -> Result<(), TestCaseError> {
    let mut block = Range::new((0, 0), (u32::try_from(height - 1).unwrap_or(0), u32::try_from(width - 1).unwrap_or(0)));
    for row in 0..height {
        for col in 0..width {
            block.set_value((u32::try_from(row).unwrap_or(0), u32::try_from(col).unwrap_or(0)), pool[row * width + col].clone());
        }
    }
    let mut book = Workbook::new();
    let sheet = book.add_worksheet();
    writing::block(sheet, (row_origin, col_origin), &block).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let bytes = book.save_to_buffer().map_err(|error| TestCaseError::fail(error.to_string()))?;
    let mut reopened = open(bytes, None).map_err(|error| TestCaseError::fail(error.to_string()))?;
    let name = reopened.sheet_names().first().cloned().ok_or_else(|| TestCaseError::fail("missing sheet"))?;
    let loaded = reopened.worksheet_range(&name).map_err(|error| TestCaseError::fail(error.to_string()))?;
    for row in 0..height {
        for col in 0..width {
            let target = (row_origin + u32::try_from(row).unwrap_or(0), u32::from(col_origin) + u32::try_from(col).unwrap_or(0));
            let got = loaded.get_value(target).ok_or_else(|| TestCaseError::fail(format!("missing cell {target:?}")))?;
            match (&pool[row * width + col], got) {
                (Data::Int(expected), Data::Float(actual)) => approx::assert_abs_diff_eq!(*actual, f64::from(i32::try_from(*expected).unwrap_or(0)), epsilon = 1e-9),
                (Data::Float(expected), Data::Float(actual)) => approx::assert_abs_diff_eq!(*actual, *expected, epsilon = 1e-9),
                (expected, actual) => prop_assert_eq!(actual, expected),
            }
        }
    }
    Ok(())
}
