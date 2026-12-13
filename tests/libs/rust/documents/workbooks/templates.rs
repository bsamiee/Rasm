use core::assert_matches;

use calamine::{CellErrorType, Data, ExcelDateTime, ExcelDateTimeType, Range, Reader as _};
use proptest::prelude::*;
use proptest::property_test;
use rasm_workbooks::{Refusal, WorkbooksError, fill, open, recalculate};
use rstest::rstest;
use umya_spreadsheet::{DefinedName, Workbook, writer};

use crate::{Failure, Missing};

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
    {
        let sheet = book.sheet_mut(0)?;
        sheet.cell_mut((1, 1)).set_value_string("Item");
        sheet.cell_mut((2, 1)).set_value_string("Cost");
        sheet.cell_mut((1, 2)).set_value_string("stale-a").style_mut().font_mut().set_bold(true);
        sheet.cell_mut((2, 2)).set_value_number(999.0);
        sheet.cell_mut((1, 3)).set_value_string("Total");
        sheet.cell_mut((2, 3)).set_formula("SUM(Items)")
    };
    add_named(&mut book, "Items", &format!("{sheet_name}!$A$2:$B$2"), None)?;

    let mut block = Range::new((0, 0), (2, 1));
    block.set_value((0, 0), Data::String("Alpha".to_owned()));
    block.set_value((0, 1), Data::Float(10.0));
    block.set_value((1, 0), Data::String("Beta".to_owned()));
    block.set_value((1, 1), Data::Float(25.5));
    block.set_value((2, 0), Data::String("Gamma".to_owned()));
    block.set_value((2, 1), Data::Float(4.5));

    fill(&mut book, "items", &block)?;

    let grown = book.defined_names().iter().find(|defined| defined.name() == "Items").ok_or(Failure::Missing(Missing::ItemsName))?;
    assert_eq!(grown.address(), format!("{sheet_name}!$A$2:$B$4"));

    let sheet = book.sheet(0)?;
    assert_eq!(sheet.cell((1, 5)).map(|cell| cell.value().to_string()), Some("Total".to_owned()), "below row shifted down by 2");
    assert_eq!(sheet.cell((1, 4)).and_then(|cell| cell.style().font()).map(umya_spreadsheet::Font::bold), Some(true), "inserted row cloned template style");

    assert_eq!(recalculate(&mut book, "en", "UTC")?, []);
    let mut bytes = Vec::new();
    writer::xlsx::write_writer(&book, &mut bytes)?;
    let mut reopened = open(bytes, None)?;
    let range = reopened.worksheet_range(&sheet_name)?;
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
    {
        let sheet = book.sheet_mut(0)?;
        sheet.cell_mut(interior_corner).set_value_string("stale-corner");
        sheet.cell_mut(outside_right).set_value_string("keep-right");
        sheet.cell_mut(outside_below).set_value_string("keep-below")
    };
    add_named(&mut book, "Area", &format!("{sheet_name}!{area}"), Some(0))?;

    let mut small = Range::new((0, 0), (0, 0));
    small.set_value((0, 0), Data::String("fresh".to_owned()));
    fill(&mut book, "area", &small)?;

    let sheet = book.sheet(0)?;
    assert_eq!(sheet.cell((1, 2)).map(|cell| cell.value().to_string()), Some("fresh".to_owned()));
    assert_matches!(sheet.cell(interior_corner).map(umya_spreadsheet::Cell::raw_value), Some(umya_spreadsheet::CellRawValue::Empty));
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
    assert_matches!(fill(&mut book, "Absent", &single), Err(WorkbooksError::Template { name, refusal: Refusal::Missing }) if name == "Absent");
    assert_matches!(fill(&mut book, "Multi", &single), Err(WorkbooksError::Template { name, refusal: Refusal::Area }) if name == "Multi");

    let mut wide = Range::new((0, 0), (0, 1));
    wide.set_value((0, 0), Data::Int(1));
    wide.set_value((0, 1), Data::Int(2));
    assert_matches!(fill(&mut book, "Narrow", &wide), Err(WorkbooksError::Template { name, refusal: Refusal::Width }) if name == "Narrow");

    let mut tall = Range::new((0, 0), (2, 0));
    tall.set_value((0, 0), Data::Int(1));
    tall.set_value((1, 0), Data::Int(2));
    tall.set_value((2, 0), Data::Int(3));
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

    let mut block = Range::new((0, 0), (0, 0));
    block.set_value((0, 0), Data::DateTime(ExcelDateTime::new(45_678.0, ExcelDateTimeType::DateTime, false)));
    fill(&mut book, "Dates", &block)?;
    fill(&mut wb_1904, "Dates", &block)?;

    let serial_1900 = book.sheet(0)?.cell((1, 1)).and_then(umya_spreadsheet::Cell::value_number).ok_or(Failure::Missing(Missing::Serial1900))?;
    let serial_1904 = wb_1904.sheet(0)?.cell((1, 1)).and_then(umya_spreadsheet::Cell::value_number).ok_or(Failure::Missing(Missing::Serial1904))?;
    assert_eq!((serial_1900, serial_1904), (45_678.0, 44_216.0));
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
        sheet.cell_mut((1, footer_before)).set_value_string("FOOTER")
    };
    let last_col_char = char::from(b'A' + u8::try_from(cols - 1).map_err(|error| TestCaseError::fail(error.to_string()))?);
    add_named(&mut book, "Grid", &format!("{sheet_name}!$A${first_row}:${last_col_char}${last_row}"), None).map_err(|error| TestCaseError::fail(error.to_string()))?;

    let mut block = Range::new((0, 0), (block_rows - 1, cols - 1));
    (0..block_rows).flat_map(|row| (0..cols).map(move |col| (row, col))).for_each(|(row, col)| {
        block.set_value((row, col), Data::Int(i64::from(row * 10 + col + 1)));
    });
    fill(&mut book, "Grid", &block).map_err(|error| TestCaseError::fail(error.to_string()))?;

    let extra = block_rows.saturating_sub(template_rows);
    let sheet = book.sheet(0).map_err(|error| TestCaseError::fail(error.to_string()))?;
    prop_assert_eq!(sheet.cell((1, footer_before + extra)).map(|cell| cell.value().to_string()), Some("FOOTER".to_owned()));
    (0..block_rows).flat_map(|row| (0..cols).map(move |col| (row, col))).try_for_each(|(row, col)| {
        prop_assert_eq!(sheet.cell((col + 1, first_row + row)).and_then(umya_spreadsheet::Cell::value_number), Some(f64::from(row * 10 + col + 1)));
        Ok(())
    })
}

#[test]
fn fill_reaches_last_legal_excel_row_and_refuses_growing_a_footer_past_it() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    add_named(&mut book, "Bottom", &format!("{sheet_name}!$B$1048575"), None)?;
    let mut block = Range::new((0, 0), (1, 0));
    block.set_value((0, 0), Data::Int(31));
    block.set_value((1, 0), Data::Int(42));
    fill(&mut book, "Bottom", &block)?;
    assert_eq!(book.sheet(0)?.cell((2, 1_048_576)).and_then(umya_spreadsheet::Cell::value_number), Some(42.0));
    let area = book.defined_names().first().ok_or(Failure::Missing(Missing::BottomName))?;
    assert_eq!(area.address(), format!("{sheet_name}!$B$1048575:$B$1048576"));

    let mut with_footer = umya_spreadsheet::new_file();
    let footer_sheet_name = with_footer.sheet(0)?.name().to_owned();
    with_footer.sheet_mut(0)?.cell_mut((1, 1_048_576)).set_value_string("preserved");
    add_named(&mut with_footer, "NearEnd", &format!("{footer_sheet_name}!$B$1048575"), None)?;
    assert_matches!(fill(&mut with_footer, "NearEnd", &block), Err(WorkbooksError::Template { name, refusal: Refusal::Height }) if name == "NearEnd");
    assert_eq!(with_footer.sheet(0)?.cell((1, 1_048_576)).map(|cell| cell.value().to_string()), Some("preserved".to_owned()));
    Ok(())
}

#[test]
fn fill_grows_sheet_local_name_and_preserves_scope_and_hidden_state() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    add_named(&mut book, "Line", &format!("{sheet_name}!$C$4"), Some(0))?;
    book.sheet_mut(0)?.defined_names_mut()[0].set_hidden(true);
    let mut block = Range::new((4, 8), (5, 8));
    block.set_value((4, 8), Data::Int(18));
    block.set_value((5, 8), Data::Int(23));
    fill(&mut book, "line", &block)?;
    let sheet = book.sheet(0)?;
    let local = sheet.defined_names().first().ok_or(Failure::Missing(Missing::LineName))?;
    assert_eq!((local.name(), local.address(), local.local_sheet_id(), local.hidden()), ("Line", format!("{sheet_name}!$C$4:$C$5"), 0, true));
    assert_eq!(sheet.cell((3, 4)).and_then(umya_spreadsheet::Cell::value_number), Some(18.0));
    assert_eq!(sheet.cell((3, 5)).and_then(umya_spreadsheet::Cell::value_number), Some(23.0));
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

    let mut block = Range::new((0, 0), (2, 0));
    block.set_value((0, 0), Data::Int(1));
    block.set_value((1, 0), Data::Int(2));
    block.set_value((2, 0), Data::Int(3));
    fill(&mut book, "Data", &block)?;
    assert_eq!(recalculate(&mut book, "en", "UTC")?, []);
    assert_eq!(book.sheet_by_name("Summary")?.cell((1, 1)).and_then(umya_spreadsheet::Cell::value_number), Some(99.0));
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
    assert_matches!(sheet.cell((3, 4)).map(umya_spreadsheet::Cell::raw_value), Some(umya_spreadsheet::CellRawValue::Empty));
    let former_formula = sheet.cell((4, 4)).ok_or(Failure::Missing(Missing::D4Cell))?;
    assert_eq!(former_formula.formula(), "");
    assert_matches!(former_formula.raw_value(), umya_spreadsheet::CellRawValue::Empty);
    assert_eq!(sheet.cell((3, 5)).and_then(umya_spreadsheet::Cell::value_number), Some(19.0));
    Ok(())
}

#[test]
fn fill_keeps_cell_kinds_when_reopened_and_preserves_date_and_duration_styles() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    let sheet = book.sheet_mut(0)?;
    sheet.cell_mut((4, 3)).style_mut().number_format_mut().set_format_code("yyyy-mm-dd hh:mm:ss");
    sheet.cell_mut((5, 3)).style_mut().number_format_mut().set_format_code("[h]:mm:ss");
    add_named(&mut book, "Values", &format!("{sheet_name}!B3:H3"), None)?;
    let date = ExcelDateTime::new(45_678.5, ExcelDateTimeType::DateTime, false);
    let duration = ExcelDateTime::new(1.25, ExcelDateTimeType::TimeDelta, false);
    let mut block = Range::new((0, 0), (0, 6));
    (0_u32..)
        .zip([
            Data::Int(11),
            Data::Float(3.25),
            Data::DateTime(date),
            Data::DateTime(duration),
            Data::Bool(true),
            Data::String("concrete".to_owned()),
            Data::Error(CellErrorType::GettingData),
        ])
        .for_each(|(column, data)| {
            block.set_value((0, column), data);
        });
    fill(&mut book, "Values", &block)?;
    let mut bytes = Vec::new();
    writer::xlsx::write_writer(&book, &mut bytes)?;
    let mut reopened = open(bytes, None)?;
    let range = reopened.worksheet_range(&sheet_name)?;
    let got: Vec<_> = (1..8).map(|column| range.get_value((2, column)).cloned()).collect();
    assert_eq!(
        got,
        [Data::Float(11.0), Data::Float(3.25), Data::DateTime(date), Data::DateTime(duration), Data::Bool(true), Data::String("concrete".to_owned()), Data::Error(CellErrorType::GettingData),]
            .map(Some)
    );
    Ok(())
}
