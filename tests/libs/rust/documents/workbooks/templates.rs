use core::assert_matches;

use calamine::{Data, ExcelDateTime, ExcelDateTimeType, Range, Reader as _};
use proptest::prelude::*;
use proptest::property_test;
use rasm_workbooks::{Refusal, WorkbooksError, fill, open, recalculate};
use rstest::rstest;
use umya_spreadsheet::{DefinedName, Workbook, writer};

use crate::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn add_named(book: &mut Workbook, name: &str, address: &str, local_sheet: Option<usize>) -> Result<(), Failure> {
    let mut defined = DefinedName::default();
    defined.set_name(name).set_address(address);
    if let Some(sheet_index) = local_sheet {
        defined.set_local_sheet_id(u32::try_from(sheet_index).unwrap_or(0));
        book.sheet_mut(sheet_index)?.add_defined_names(defined);
    } else {
        book.add_defined_names(defined);
    }
    Ok(())
}

#[test]
fn fill_grows_template_shifts_below_rows_clones_style_and_updates_sum_formula() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    {
        let sheet = book.sheet_mut(0)?;
        sheet.cell_mut((1, 1)).set_value_string("Item");
        sheet.cell_mut((2, 1)).set_value_string("Cost");
        sheet.cell_mut((1, 2)).set_value_string("stale-a").style_mut().font_mut().set_bold(true);
        sheet.cell_mut((2, 2)).set_value_number(999.0);
        sheet.cell_mut((1, 3)).set_value_string("Total");
        sheet.cell_mut((2, 3)).set_formula("SUM(Costs)");
    }
    add_named(&mut book, "Items", &format!("{sheet_name}!$A$2:$B$2"), None)?;
    add_named(&mut book, "Costs", &format!("{sheet_name}!$B$2:$B$2"), None)?;

    let mut block = Range::new((0, 0), (2, 1));
    block.set_value((0, 0), Data::String("Alpha".to_owned()));
    block.set_value((0, 1), Data::Float(10.0));
    block.set_value((1, 0), Data::String("Beta".to_owned()));
    block.set_value((1, 1), Data::Float(25.5));
    block.set_value((2, 0), Data::String("Gamma".to_owned()));
    block.set_value((2, 1), Data::Float(4.5));

    fill(&mut book, "items", &block)?;

    let grown = book.defined_names().iter().find(|defined| defined.name() == "Items").ok_or(Failure::Missing("Items"))?;
    assert_eq!(grown.address(), format!("{sheet_name}!$A$2:$B$4"));

    let sheet = book.sheet(0)?;
    assert_eq!(sheet.cell((1, 5)).map(|cell| cell.value().to_string()), Some("Total".to_owned()), "below row shifted down by 2");
    assert_eq!(sheet.cell((1, 4)).and_then(|cell| cell.style().font()).map(umya_spreadsheet::Font::bold), Some(true), "inserted row cloned template style");

    let mut costs = Range::new((0, 0), (2, 0));
    costs.set_value((0, 0), Data::Float(10.0));
    costs.set_value((1, 0), Data::Float(25.5));
    costs.set_value((2, 0), Data::Float(4.5));
    let mut sum_book = umya_spreadsheet::new_file();
    let sum_sheet_name = sum_book.sheet(0)?.name().to_owned();
    {
        let sum_sheet = sum_book.sheet_mut(0)?;
        sum_sheet.cell_mut((1, 2)).set_value_number(1.0);
        sum_sheet.cell_mut((1, 3)).set_formula("SUM(Costs)");
    }
    add_named(&mut sum_book, "Costs", &format!("{sum_sheet_name}!$A$2:$A$2"), None)?;
    fill(&mut sum_book, "COSTS", &costs)?;
    let _uncached = recalculate(&mut sum_book, "en", "UTC")?;
    let mut bytes = Vec::new();
    writer::xlsx::write_writer(&sum_book, &mut bytes)?;
    let mut reopened = open(bytes, None)?;
    let range = reopened.worksheet_range(&sum_sheet_name)?;
    assert_eq!(range.get_value((4, 0)), Some(&Data::Float(40.0)), "SUM(Costs) evaluates over grown named range");
    Ok(())
}

#[rstest]
#[case::wide_range("A2:E3", (6, 2), (1, 4), (5, 3))]
#[case::tall_range("A2:B6", (3, 2), (1, 7), (2, 6))]
fn fill_clears_only_interior_of_nonsquare_ranges_preserving_adjacent_cells(
    #[case] area: &str,
    #[case] outside_right: (u32, u32),
    #[case] outside_below: (u32, u32),
    #[case] interior_corner: (u32, u32),
) -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    {
        let sheet = book.sheet_mut(0)?;
        sheet.cell_mut(interior_corner).set_value_string("stale-corner");
        sheet.cell_mut(outside_right).set_value_string("keep-right");
        sheet.cell_mut(outside_below).set_value_string("keep-below");
    }
    add_named(&mut book, "Area", &format!("{sheet_name}!{area}"), Some(0))?;

    let mut small = Range::new((0, 0), (0, 0));
    small.set_value((0, 0), Data::String("fresh".to_owned()));
    fill(&mut book, "area", &small)?;

    let sheet = book.sheet(0)?;
    assert_eq!(sheet.cell((1, 2)).map(|cell| cell.value().to_string()), Some("fresh".to_owned()));
    assert_eq!(sheet.cell(interior_corner).map(|cell| cell.value().to_string()).unwrap_or_default(), "", "stale corner inside range cleared");
    assert_eq!(sheet.cell(outside_right).map(|cell| cell.value().to_string()), Some("keep-right".to_owned()), "adjacent right cell untouched");
    assert_eq!(sheet.cell(outside_below).map(|cell| cell.value().to_string()), Some("keep-below".to_owned()), "adjacent below cell untouched");
    Ok(())
}

#[test]
fn fill_refuses_missing_non_area_too_wide_and_past_excel_max_row() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    add_named(&mut book, "Multi", &format!("{sheet_name}!$A$1:$A$2,{sheet_name}!$C$1:$C$2"), None)?;
    add_named(&mut book, "Narrow", &format!("{sheet_name}!$A$1:$A$2"), None)?;
    add_named(&mut book, "NearBottom", &format!("{sheet_name}!$A$1048575:$A$1048575"), None)?;

    let mut single = Range::new((0, 0), (0, 0));
    single.set_value((0, 0), Data::Int(1));
    assert_matches!(fill(&mut book, "Absent", &single), Err(WorkbooksError::Template { refusal: Refusal::Missing, .. }));
    assert_matches!(fill(&mut book, "Multi", &single), Err(WorkbooksError::Template { refusal: Refusal::Area, .. }));

    let mut wide = Range::new((0, 0), (0, 1));
    wide.set_value((0, 0), Data::Int(1));
    wide.set_value((0, 1), Data::Int(2));
    assert_matches!(fill(&mut book, "Narrow", &wide), Err(WorkbooksError::Template { refusal: Refusal::Width, .. }));

    let mut tall = Range::new((0, 0), (2, 0));
    tall.set_value((0, 0), Data::Int(1));
    tall.set_value((1, 0), Data::Int(2));
    tall.set_value((2, 0), Data::Int(3));
    assert_matches!(
        fill(&mut book, "NearBottom", &tall),
        Err(WorkbooksError::Template { refusal: Refusal::Height, .. }),
        "growing past Excel row 1,048,576 must be refused with Refusal::Height"
    );
    Ok(())
}

#[test]
fn fill_adjusts_datetime_serial_under_date1904_system() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    let mut wb_1904 = umya_spreadsheet::new_file();
    wb_1904.set_date1904(true);
    add_named(&mut book, "Dates", &format!("{sheet_name}!$A$1:$A$1"), None)?;
    add_named(&mut wb_1904, "Dates", &format!("{sheet_name}!$A$1:$A$1"), None)?;

    let mut block = Range::new((0, 0), (0, 0));
    block.set_value((0, 0), Data::DateTime(ExcelDateTime::new(45_678.0, ExcelDateTimeType::DateTime, false)));
    fill(&mut book, "Dates", &block)?;
    fill(&mut wb_1904, "Dates", &block)?;

    let serial_1900 = book.sheet(0)?.cell((1, 1)).and_then(umya_spreadsheet::Cell::value_number).ok_or(Failure::Missing("1900 serial"))?;
    let serial_1904 = wb_1904.sheet(0)?.cell((1, 1)).and_then(umya_spreadsheet::Cell::value_number).ok_or(Failure::Missing("1904 serial"))?;
    approx::assert_abs_diff_eq!(serial_1900 - serial_1904, 1462.0, epsilon = 1e-9);
    Ok(())
}

#[property_test]
fn fill_writes_every_non_empty_cell_and_preserves_footer_row(
    #[strategy = 1_u32..4] template_rows: u32,
    #[strategy = 1_u32..6] block_rows: u32,
    #[strategy = 1_u32..4] cols: u32,
) -> Result<(), TestCaseError> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0).map_err(|error| TestCaseError::fail(error.to_string()))?.name().to_owned();
    let first_row = 2_u32;
    let last_row = first_row + template_rows - 1;
    let footer_before = last_row + 1;
    {
        let sheet = book.sheet_mut(0).map_err(|error| TestCaseError::fail(error.to_string()))?;
        sheet.cell_mut((1, footer_before)).set_value_string("FOOTER");
    }
    let last_col_char = char::from(b'A' + u8::try_from(cols - 1).unwrap_or(0));
    add_named(&mut book, "Grid", &format!("{sheet_name}!$A${first_row}:${last_col_char}${last_row}"), None).map_err(|error| TestCaseError::fail(error.to_string()))?;

    let mut block = Range::new((0, 0), (block_rows - 1, cols - 1));
    for row in 0..block_rows {
        for col in 0..cols {
            block.set_value((row, col), Data::Int(i64::from(row * 10 + col + 1)));
        }
    }
    fill(&mut book, "Grid", &block).map_err(|error| TestCaseError::fail(error.to_string()))?;

    let extra = block_rows.saturating_sub(template_rows);
    let sheet = book.sheet(0).map_err(|error| TestCaseError::fail(error.to_string()))?;
    prop_assert_eq!(sheet.cell((1, footer_before + extra)).map(|cell| cell.value().to_string()), Some("FOOTER".to_owned()));
    for row in 0..block_rows {
        for col in 0..cols {
            let expected = (row * 10 + col + 1).to_string();
            prop_assert_eq!(sheet.cell((col + 1, first_row + row)).map(|cell| cell.value().to_string()), Some(expected));
        }
    }
    Ok(())
}
