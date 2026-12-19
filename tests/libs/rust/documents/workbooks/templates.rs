use core::assert_matches;
use core::panic::Location;

use calamine::{CellErrorType, Data, ExcelDateTime, ExcelDateTimeType, Range};
use proptest::{prop_assert_eq, property_test};
use rasm_workbooks::WorkbooksError;
use rasm_workbooks::evaluation::recalculate;
use rasm_workbooks::templates::{Refusal, fill};
use rstest::rstest;
use umya_spreadsheet::helper::coordinate::string_from_column_index;
use umya_spreadsheet::{Cell, CellRawValue, DefinedName, Font, Workbook};

use crate::errors::Failure;
use crate::fixtures::{grid, serialized_sheet};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn add_named(book: &mut Workbook, name: &str, address: &str, local_sheet: Option<usize>) -> Result<(), Failure> {
    let mut defined = DefinedName::default();
    defined.set_name(name).set_address(address);
    match local_sheet {
        Some(sheet_index) => {
            defined.set_local_sheet_id(u32::try_from(sheet_index)?);
            book.sheet_mut(sheet_index)?.add_defined_names(defined);
        }
        None => {
            book.add_defined_names(defined);
        }
    }
    Ok(())
}

#[test]
fn fill_grows_template_shifts_below_rows_clones_style_and_updates_sum_formula() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    let template = book.sheet_mut(0)?;
    template.cell_mut((1, 1)).set_value_string("Item");
    template.cell_mut((2, 1)).set_value_string("Cost");
    template.cell_mut((1, 2)).set_value_string("stale-a").style_mut().font_mut().set_bold(true);
    template.cell_mut((2, 2)).set_value_number(999.0);
    template.cell_mut((1, 3)).set_value_string("Total");
    template.cell_mut((2, 3)).set_formula("SUM(Items)");
    add_named(&mut book, "Items", &format!("{sheet_name}!$A$2:$B$2"), None)?;

    let block = grid((0, 0), [["Alpha".into(), Data::Float(10.0)], ["Beta".into(), Data::Float(25.5)], ["Gamma".into(), Data::Float(4.5)]])?;
    fill(&mut book, "items", &block)?;

    let grown = book.defined_names().iter().find(|defined| defined.name() == "Items").ok_or(Location::caller())?;
    assert_eq!(grown.address(), format!("{sheet_name}!$A$2:$B$4"));

    let sheet = book.sheet(0)?;
    assert_eq!(sheet.value((1, 5)), "Total", "below row shifted down by 2");
    assert_eq!(sheet.cell((1, 4)).and_then(|cell| cell.style().font()).map(Font::bold), Some(true), "inserted row cloned template style");

    assert_eq!(recalculate(&mut book, "en", "UTC")?, []);
    let range = serialized_sheet(&book)?;
    assert_eq!(range.get_value((4, 1)), Some(&Data::Float(40.0)), "SUM(Items) evaluates over grown named range");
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
    let template = book.sheet_mut(0)?;
    template.cell_mut(interior_corner).set_value_string("stale-corner");
    template.cell_mut(outside_right).set_value_string("keep-right");
    template.cell_mut(outside_below).set_value_string("keep-below");
    add_named(&mut book, "Area", &format!("{sheet_name}!{area}"), Some(0))?;

    fill(&mut book, "area", &grid((0, 0), [["fresh".into()]])?)?;

    let sheet = book.sheet(0)?;
    assert_eq!(sheet.value((1, 2)), "fresh");
    assert_matches!(sheet.cell(interior_corner).map(Cell::raw_value), Some(CellRawValue::Empty));
    assert_eq!(sheet.value(outside_right), "keep-right", "adjacent right cell untouched");
    assert_eq!(sheet.value(outside_below), "keep-below", "adjacent below cell untouched");
    Ok(())
}

#[test]
fn fill_refuses_missing_non_area_too_wide_and_past_excel_max_row() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    add_named(&mut book, "Multi", &format!("{sheet_name}!$A$1:$A$2,{sheet_name}!$C$1:$C$2"), None)?;
    add_named(&mut book, "Narrow", &format!("{sheet_name}!$A$1:$A$2"), None)?;
    add_named(&mut book, "NearBottom", &format!("{sheet_name}!$A$1048575:$A$1048575"), None)?;

    let single = grid((0, 0), [[Data::Int(1)]])?;
    assert_matches!(fill(&mut book, "Absent", &single), Err(WorkbooksError::Template { name, refusal: Refusal::Missing }) if name == "Absent");
    assert_matches!(fill(&mut book, "Multi", &single), Err(WorkbooksError::Template { name, refusal: Refusal::Area }) if name == "Multi");

    let wide = grid((0, 0), [[Data::Int(1), Data::Int(2)]])?;
    assert_matches!(fill(&mut book, "Narrow", &wide), Err(WorkbooksError::Template { name, refusal: Refusal::Width }) if name == "Narrow");

    let tall = grid((0, 0), [[Data::Int(1)], [Data::Int(2)], [Data::Int(3)]])?;
    assert_matches!(
        fill(&mut book, "NearBottom", &tall),
        Err(WorkbooksError::Template { name, refusal: Refusal::Height }) if name == "NearBottom",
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

    let block = grid((0, 0), [[Data::DateTime(ExcelDateTime::new(45_678.0, ExcelDateTimeType::DateTime, false))]])?;
    fill(&mut book, "Dates", &block)?;
    fill(&mut wb_1904, "Dates", &block)?;

    assert_eq!((book.sheet(0)?.value_number((1, 1)), wb_1904.sheet(0)?.value_number((1, 1))), (Some(45_678.0), Some(44_216.0)));
    Ok(())
}

#[property_test]
fn fill_writes_every_non_empty_cell_and_preserves_footer_row(
    #[strategy = 1_u32..4] template_rows: u32,
    #[strategy = 1_u32..6] block_rows: u32,
    #[strategy = 1_u32..4] cols: u32,
) -> proptest::test_runner::TestCaseResult {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    let first_row = 2_u32;
    let last_row = first_row + template_rows - 1;
    let footer_before = last_row + 1;
    book.sheet_mut(0)?.cell_mut((1, footer_before)).set_value_string("FOOTER");
    let last_column = string_from_column_index(cols);
    add_named(&mut book, "Grid", &format!("{sheet_name}!$A${first_row}:${last_column}${last_row}"), None)?;

    let mut block = Range::new((0, 0), (block_rows - 1, cols - 1));
    let positions = || (0..block_rows).flat_map(|row| (0..cols).map(move |col| (row, col)));
    let number = |row, column| row * 10 + column + 1;
    positions().for_each(|(row, col)| {
        block.set_value((row, col), Data::Int(i64::from(number(row, col))));
    });
    fill(&mut book, "Grid", &block)?;

    let extra = block_rows.saturating_sub(template_rows);
    let sheet = book.sheet(0)?;
    prop_assert_eq!(sheet.value((1, footer_before + extra)), "FOOTER");
    positions().try_for_each(|(row, col)| {
        prop_assert_eq!(sheet.value_number((col + 1, first_row + row)), Some(f64::from(number(row, col))));
        Ok(())
    })
}

#[test]
fn fill_reaches_last_legal_excel_row_and_refuses_growing_a_footer_past_it() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    add_named(&mut book, "Bottom", &format!("{sheet_name}!$B$1048575"), None)?;
    let block = grid((0, 0), [[Data::Int(31)], [Data::Int(42)]])?;
    fill(&mut book, "Bottom", &block)?;
    assert_eq!(book.sheet(0)?.value_number((2, 1_048_576)), Some(42.0));
    let area = book.defined_names().first().ok_or(Location::caller())?;
    assert_eq!(area.address(), format!("{sheet_name}!$B$1048575:$B$1048576"));

    let mut with_footer = umya_spreadsheet::new_file();
    let footer_sheet_name = with_footer.sheet(0)?.name().to_owned();
    with_footer.sheet_mut(0)?.cell_mut((1, 1_048_576)).set_value_string("preserved");
    add_named(&mut with_footer, "NearEnd", &format!("{footer_sheet_name}!$B$1048575"), None)?;
    assert_matches!(fill(&mut with_footer, "NearEnd", &block), Err(WorkbooksError::Template { name, refusal: Refusal::Height }) if name == "NearEnd");
    assert_eq!(with_footer.sheet(0)?.value((1, 1_048_576)), "preserved");
    Ok(())
}

#[test]
fn fill_grows_sheet_local_name_and_preserves_scope_and_hidden_state() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    add_named(&mut book, "Line", &format!("{sheet_name}!$C$4"), Some(0))?;
    book.sheet_mut(0)?.defined_names_mut()[0].set_hidden(true);
    let block = grid((4, 8), [[Data::Int(18)], [Data::Int(23)]])?;
    fill(&mut book, "line", &block)?;
    let sheet = book.sheet(0)?;
    let local = sheet.defined_names().first().ok_or(Location::caller())?;
    assert_eq!((local.name(), local.address(), local.local_sheet_id(), local.hidden()), ("Line", format!("{sheet_name}!$C$4:$C$5"), 0, true));
    assert_eq!(sheet.value_number((3, 4)), Some(18.0));
    assert_eq!(sheet.value_number((3, 5)), Some(23.0));
    assert_matches!(book.defined_names(), []);
    Ok(())
}

#[test]
fn fill_grows_rows_without_invalidating_a_formula_on_another_sheet() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    book.sheet_mut(0)?.cell_mut((1, 4)).set_value_number(99);
    book.new_sheet("Summary")?.cell_mut((1, 1)).set_formula(format!("{sheet_name}!A4"));
    add_named(&mut book, "Data", &format!("{sheet_name}!$A$2:$A$2"), None)?;

    let block = grid((0, 0), [[Data::Int(1)], [Data::Int(2)], [Data::Int(3)]])?;
    fill(&mut book, "Data", &block)?;
    assert_eq!(recalculate(&mut book, "en", "UTC")?, []);
    assert_eq!(book.sheet_by_name("Summary")?.value_number((1, 1)), Some(99.0));
    Ok(())
}

#[test]
fn fill_with_empty_block_clears_stale_values_and_formulas_without_touching_neighbor() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    let stale = book.sheet_mut(0)?;
    stale.cell_mut((3, 4)).set_value_string("stale");
    stale.cell_mut((4, 4)).set_formula("1+2");
    stale.cell_mut((3, 5)).set_value_number(19);
    add_named(&mut book, "Area", &format!("{sheet_name}!$C$4:$D$4"), None)?;

    fill(&mut book, "Area", &Range::empty())?;
    let sheet = book.sheet(0)?;
    assert_matches!(sheet.cell((3, 4)).map(Cell::raw_value), Some(CellRawValue::Empty));
    let former_formula = sheet.cell((4, 4)).ok_or(Location::caller())?;
    assert_eq!(former_formula.formula(), "");
    assert_matches!(former_formula.raw_value(), CellRawValue::Empty);
    assert_eq!(sheet.value_number((3, 5)), Some(19.0));
    Ok(())
}

#[test]
fn fill_keeps_cell_kinds_when_reopened_and_preserves_date_and_duration_styles() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    let template = book.sheet_mut(0)?;
    template.cell_mut((4, 3)).style_mut().number_format_mut().set_format_code("yyyy-mm-dd hh:mm:ss");
    template.cell_mut((5, 3)).style_mut().number_format_mut().set_format_code("[h]:mm:ss");
    add_named(&mut book, "Values", &format!("{sheet_name}!B3:H3"), None)?;
    let date = ExcelDateTime::new(45_678.5, ExcelDateTimeType::DateTime, false);
    let duration = ExcelDateTime::new(1.25, ExcelDateTimeType::TimeDelta, false);
    let block = grid((0, 0), [[Data::Int(11), Data::Float(3.25), Data::DateTime(date), Data::DateTime(duration), Data::Bool(true), "concrete".into(), CellErrorType::GettingData.into()]])?;
    fill(&mut book, "Values", &block)?;
    let range = serialized_sheet(&book)?;
    let expected = [Data::Float(11.0), Data::Float(3.25), Data::DateTime(date), Data::DateTime(duration), Data::Bool(true), "concrete".into(), CellErrorType::GettingData.into()];
    (1_u32..).zip(&expected).for_each(|(column, value)| {
        assert_eq!(range.get_value((2, column)), Some(value), "column {column}");
    });
    Ok(())
}
