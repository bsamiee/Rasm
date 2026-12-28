use core::assert_matches;
use core::panic::Location;
use std::io::Cursor;

use calamine::{CellErrorType, Data, Dimensions, ExcelDateTime, ExcelDateTimeType, Range};
use proptest::{prop_assert_eq, property_test};
use rasm_workbooks::WorkbooksError;
use rasm_workbooks::reading::{Headers, records};
use rasm_workbooks::xlsx::editing::{Refusal, Target, replace};
use rasm_workbooks::xlsx::evaluation::recalculate;
use rstest::rstest;
use umya_spreadsheet::helper::address::join_address;
use umya_spreadsheet::helper::coordinate::coordinate_from_index_with_lock;
use umya_spreadsheet::{Cell, CellRawValue, DefinedName, Font, Workbook, reader, writer};

use crate::errors::Failure;
use crate::fixtures::{grid, serialized_sheet};

// --- [FIXTURES] ------------------------------------------------------------------------

fn add_named(book: &mut Workbook, name: &str, areas: impl IntoIterator<Item = impl AsRef<str>>, local_sheet: Option<usize>) -> Result<(), Failure> {
    let sheet_name = book.sheet(local_sheet.unwrap_or_default())?.name();
    let mut defined = DefinedName::default();
    defined.set_name(name);
    areas.into_iter().for_each(|area| {
        defined.add_address(join_address(sheet_name, area.as_ref()));
    });
    match local_sheet {
        Some(sheet_index) => {
            defined.set_local_sheet_id(u32::try_from(sheet_index)?);
            book.sheet_mut(sheet_index)?.add_defined_names(defined);
        }
        None => book.add_defined_names(defined),
    }
    Ok(())
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [ROW_INSERTION]

#[test]
fn replace_grows_rows_without_invalidating_a_formula_on_another_sheet() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    book.sheet_mut(0)?.cell_mut((1, 4)).set_value_number(99);
    book.new_sheet("Summary")?.cell_mut((1, 1)).set_formula(format!("{sheet_name}!A4"));
    add_named(&mut book, "Data", ["$A$2:$A$2"], None)?;

    let block = grid((0, 0), [[Data::Int(1)], [Data::Int(2)], [Data::Int(3)]])?;
    replace(&mut book, Target::Name { name: "Data", sheet: None }, &block)?;
    assert_eq!(recalculate(&mut book, "en", "UTC")?, []);
    assert_eq!(book.sheet_by_name("Summary")?.value_number((1, 1)), Some(99.0));
    Ok(())
}

#[test]
fn replace_grows_template_shifts_below_rows_clones_style_and_updates_sum_formula() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    let template = book.sheet_mut(0)?;
    template.cell_mut((1, 1)).set_value_string("Item");
    template.cell_mut((2, 1)).set_value_string("Cost");
    template.cell_mut((1, 2)).set_value_string("stale-a").style_mut().font_mut().set_bold(true);
    template.cell_mut((2, 2)).set_value_number(999.0);
    template.cell_mut((1, 3)).set_value_string("Total");
    template.cell_mut((2, 3)).set_formula("SUM(Items)");
    add_named(&mut book, "Items", ["$A$2:$B$2"], None)?;

    let rows = [("Alpha", 10.0), ("Beta", 25.5), ("Gamma", 4.5)];
    let block = grid((0, 0), rows.map(|(name, cost)| [name.into(), Data::Float(cost)]))?;
    replace(&mut book, Target::Name { name: "items", sheet: None }, &block)?;

    let grown = book.defined_names().iter().find(|defined| defined.name() == "Items").ok_or(Location::caller())?;
    assert_eq!(grown.address(), format!("{sheet_name}!$A$2:$B$4"));

    let sheet = book.sheet(0)?;
    assert_eq!(sheet.value((1, 5)), "Total", "below row shifted down by 2");
    assert_eq!(sheet.cell((1, 4)).and_then(|cell| cell.style().font()).map(Font::bold), Some(true), "inserted row cloned template style");

    assert_eq!(recalculate(&mut book, "en", "UTC")?, []);
    let range = serialized_sheet(&book)?;
    assert_eq!(range.get_value((4, 1)), Some(&Data::Float(40.0)), "SUM(Items) evaluates over grown named range");
    let items = range.range((1, 0), (3, 1));
    let items = records::<(String, f64)>(items, Headers::None)?.collect::<Result<Vec<_>, _>>()?;
    let expected = core::iter::zip(1.., rows).map(|(row, (name, cost))| (row, (name.to_owned(), cost))).collect::<Vec<_>>();
    assert_eq!(items, expected);
    Ok(())
}

#[property_test]
fn replace_writes_every_non_empty_cell_and_preserves_footer_row(
    #[strategy = 1_u32..4] template_rows: u32,
    #[strategy = 1_u32..6] block_rows: u32,
    #[strategy = 1_u32..4] cols: u32,
) -> proptest::test_runner::TestCaseResult {
    let mut book = umya_spreadsheet::new_file();
    let first_row = 2_u32;
    let last_row = first_row + template_rows - 1;
    let footer_before = last_row + 1;
    book.sheet_mut(0)?.cell_mut((1, footer_before)).set_value_string("FOOTER");
    let [start, end] = [(1, first_row), (cols, last_row)].map(|(column, row)| coordinate_from_index_with_lock(column, row, true, true));
    add_named(&mut book, "Grid", [format!("{start}:{end}")], None)?;

    let rows = (0..block_rows).map(|row| (0..cols).map(move |col| (row, col)));
    let number = |row, column| row * 10 + column + 1;
    let block = grid((0, 0), rows.clone().map(|row| row.map(move |(row, col)| Data::Int(i64::from(number(row, col))))))?;
    replace(&mut book, Target::Name { name: "Grid", sheet: None }, &block)?;

    let extra = block_rows.saturating_sub(template_rows);
    let sheet = book.sheet(0)?;
    prop_assert_eq!(sheet.value((1, footer_before + extra)), "FOOTER");
    rows.flatten().try_for_each(|(row, col)| {
        prop_assert_eq!(sheet.value_number((col + 1, first_row + row)), Some(f64::from(number(row, col))));
        Ok(())
    })
}

#[test]
fn replace_grows_sheet_local_name_and_preserves_scope_and_hidden_state() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    add_named(&mut book, "Line", ["$C$4"], Some(0))?;
    book.sheet_mut(0)?.defined_names_mut()[0].set_hidden(true);
    let block = grid((4, 8), [[Data::Int(18)], [Data::Int(23)]])?;
    replace(&mut book, Target::Name { name: "line", sheet: None }, &block)?;
    let sheet = book.sheet(0)?;
    let local = sheet.defined_names().first().ok_or(Location::caller())?;
    assert_eq!((local.name(), local.address(), local.has_local_sheet_id().then_some(local.local_sheet_id()), local.hidden()), ("Line", format!("{sheet_name}!$C$4:$C$5"), Some(0), true));
    assert_eq!(sheet.value_number((3, 4)), Some(18.0));
    assert_eq!(sheet.value_number((3, 5)), Some(23.0));
    assert_matches!(book.defined_names(), []);
    Ok(())
}

// --- [CELL_CONTENTS]

#[test]
fn replace_preserves_the_merged_cell_and_refuses_a_covered_destination() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet = book.sheet_mut(0)?;
    sheet.add_merge_cells("B2:C3").cell_mut("B2").set_value_string("heading");
    sheet.cell_mut("A3").set_value_string("adjacent");

    let crossing = Target::Area { sheet: 0, bounds: Dimensions::new((2, 0), (2, 1)) };
    let data = grid((5, 7), [["uncommitted".into(), "hidden".into()]])?;
    assert_matches!(replace(&mut book, crossing, &data), Err(WorkbooksError::Edit { .. }));
    let updated = book.sheet(0)?;
    assert_eq!(updated.value("A3"), "adjacent");
    assert_eq!(updated.value("B2"), "heading");
    assert_matches!(updated.cell("B3"), None);

    let anchor = Target::Area { sheet: 0, bounds: Dimensions::new((1, 1), (1, 1)) };
    replace(&mut book, anchor, &grid((0, 0), [["title".into()]])?)?;
    assert_eq!(book.sheet(0)?.value("B2"), "title");
    assert_eq!(book.sheet(0)?.map_merged_cell("C3"), (2, 2));
    Ok(())
}

#[test]
fn replace_refuses_a_partial_array_and_accepts_replacing_the_full_extent() -> Result<(), Failure> {
    let mut source = rust_xlsxwriter::Workbook::new();
    source.add_worksheet().write_array_formula(1, 1, 2, 2, "={1,2;3,4}")?;
    let mut book = reader::xlsx::read_reader(Cursor::new(source.save_to_buffer()?), true)?;
    let before = grid((0, 0), [[Data::Int(51)]])?;
    let target = |cell| Target::Area { sheet: 0, bounds: Dimensions::new(cell, cell) };
    assert_matches!(replace(&mut book, target((2, 2)), &before), Err(WorkbooksError::Edit { .. }));
    assert_matches!(replace(&mut book, target((1, 1)), &before), Err(WorkbooksError::Edit { .. }));
    assert_eq!(book.sheet(0)?.cell("B2").and_then(Cell::formula_obj).map(umya_spreadsheet::CellFormula::reference), Some("B2:C3"));

    replace(&mut book, Target::Area { sheet: 0, bounds: Dimensions::new((1, 1), (2, 2)) }, &before)?;
    let sheet = book.sheet(0)?;
    assert_eq!(sheet.value_number("B2"), Some(51.0));
    assert_matches!(sheet.cell("B2").and_then(Cell::formula_obj), None);
    let readback = serialized_sheet(&book)?;
    assert_eq!(readback.get_value((1, 1)), Some(&Data::Float(51.0)));
    Ok(())
}

#[test]
fn named_growth_moves_an_adjacent_array_and_its_reference_together() -> Result<(), Failure> {
    let mut source = rust_xlsxwriter::Workbook::new();
    source.add_worksheet().write_array_formula(3, 1, 4, 2, "={1,2;3,4}")?;
    source.define_name("LineItems", "=Sheet1!$A$2")?;
    let mut book = reader::xlsx::read_reader(Cursor::new(source.save_to_buffer()?), false)?;
    let data = grid((0, 0), [[Data::Int(4)], [Data::Int(9)]])?;
    replace(&mut book, Target::Name { name: "LineItems", sheet: None }, &data)?;
    let sheet = book.sheet(0)?;
    assert_eq!(sheet.value_number("A3"), Some(9.0));
    assert_eq!(sheet.cell("B5").and_then(Cell::formula_obj).map(umya_spreadsheet::CellFormula::reference), Some("B5:C6"));
    Ok(())
}

#[test]
fn named_growth_refuses_to_insert_rows_through_an_array_in_another_column() -> Result<(), Failure> {
    let mut source = rust_xlsxwriter::Workbook::new();
    source.add_worksheet().write_array_formula(1, 1, 2, 2, "={1,2;3,4}")?.write_string(2, 0, "below")?;
    source.define_name("LineItems", "=Sheet1!$A$2")?;
    let mut book = reader::xlsx::read_reader(Cursor::new(source.save_to_buffer()?), false)?;
    let data = grid((0, 0), [[Data::Int(4)], [Data::Int(9)]])?;
    assert_matches!(replace(&mut book, Target::Name { name: "LineItems", sheet: None }, &data), Err(WorkbooksError::Edit { .. }));
    assert_eq!(book.sheet(0)?.value("A3"), "below");
    assert_eq!(book.sheet(0)?.cell("B2").and_then(Cell::formula_obj).map(umya_spreadsheet::CellFormula::reference), Some("B2:C3"));
    Ok(())
}

#[rstest]
#[case::wide_range("A2:E3", (6, 2), (1, 4), (5, 3))]
#[case::tall_range("A2:B6", (3, 2), (1, 7), (2, 6))]
fn replace_clears_only_interior_of_nonsquare_ranges_preserving_adjacent_cells(
    #[case] area: &str,
    #[case] outside_right: (u32, u32),
    #[case] outside_below: (u32, u32),
    #[case] interior_corner: (u32, u32),
) -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let template = book.sheet_mut(0)?;
    template.cell_mut(interior_corner).set_value_string("stale-corner");
    template.cell_mut(outside_right).set_value_string("keep-right");
    template.cell_mut(outside_below).set_value_string("keep-below");
    add_named(&mut book, "Area", [area], Some(0))?;

    replace(&mut book, Target::Name { name: "area", sheet: None }, &grid((0, 0), [["fresh".into()]])?)?;

    let sheet = book.sheet(0)?;
    assert_eq!(sheet.value((1, 2)), "fresh");
    assert_matches!(sheet.cell(interior_corner).map(Cell::raw_value), Some(CellRawValue::Empty));
    assert_eq!(sheet.value(outside_right), "keep-right", "adjacent right cell untouched");
    assert_eq!(sheet.value(outside_below), "keep-below", "adjacent below cell untouched");
    Ok(())
}

#[test]
fn replace_with_empty_block_clears_stale_values_and_formulas_without_touching_neighbor() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let stale = book.sheet_mut(0)?;
    stale.cell_mut((3, 4)).set_value_string("stale");
    stale.cell_mut((4, 4)).set_formula("1+2");
    stale.cell_mut((3, 5)).set_value_number(19);
    add_named(&mut book, "Area", ["$C$4:$D$4"], None)?;

    replace(&mut book, Target::Name { name: "Area", sheet: None }, &Range::<Data>::empty())?;
    let sheet = book.sheet(0)?;
    assert_matches!(sheet.cell((3, 4)).map(Cell::raw_value), Some(CellRawValue::Empty));
    let former_formula = sheet.cell((4, 4)).ok_or(Location::caller())?;
    assert_eq!(former_formula.formula(), "");
    assert_matches!(former_formula.raw_value(), CellRawValue::Empty);
    assert_eq!(sheet.value_number((3, 5)), Some(19.0));
    Ok(())
}

#[test]
fn replace_adjusts_datetime_serial_under_date1904_system() -> Result<(), Failure> {
    let block = grid((0, 0), [[Data::DateTime(ExcelDateTime::new(45_678.0, ExcelDateTimeType::DateTime, false))]])?;
    let serial = |date1904| -> Result<_, Failure> {
        let mut book = umya_spreadsheet::new_file();
        book.set_date1904(date1904);
        add_named(&mut book, "Dates", ["$A$1:$A$1"], None)?;
        replace(&mut book, Target::Name { name: "Dates", sheet: None }, &block)?;
        Ok(book.sheet(0)?.value_number((1, 1)))
    };
    assert_eq!((serial(false)?, serial(true)?), (Some(45_678.0), Some(44_216.0)));
    Ok(())
}

#[test]
fn replace_keeps_cell_kinds_when_reopened_and_preserves_date_and_duration_styles() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let template = book.sheet_mut(0)?;
    template.cell_mut((4, 3)).style_mut().number_format_mut().set_format_code("yyyy-mm-dd hh:mm:ss");
    template.cell_mut((5, 3)).style_mut().number_format_mut().set_format_code("[h]:mm:ss");
    add_named(&mut book, "Values", ["B3:H3"], None)?;
    let date = ExcelDateTime::new(45_678.5, ExcelDateTimeType::DateTime, false);
    let duration = ExcelDateTime::new(1.25, ExcelDateTimeType::TimeDelta, false);
    let block = grid((0, 0), [[Data::Int(11), Data::Float(3.25), Data::DateTime(date), Data::DateTime(duration), Data::Bool(true), "concrete".into(), CellErrorType::GettingData.into()]])?;
    replace(&mut book, Target::Name { name: "Values", sheet: None }, &block)?;
    let range = serialized_sheet(&book)?;
    let expected = [Data::Float(11.0), Data::Float(3.25), Data::DateTime(date), Data::DateTime(duration), Data::Bool(true), "concrete".into(), CellErrorType::GettingData.into()];
    (1_u32..).zip(&expected).for_each(|(column, value)| {
        assert_eq!(range.get_value((2, column)), Some(value), "column {column}");
    });
    Ok(())
}

// --- [RANGE_CONSTRAINTS]

#[test]
fn replace_reaches_last_legal_excel_row_and_refuses_growing_a_footer_past_it() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet_name = book.sheet(0)?.name().to_owned();
    add_named(&mut book, "Bottom", ["$B$1048575"], None)?;
    let block = grid((0, 0), [[Data::Int(31)], [Data::Int(42)]])?;
    replace(&mut book, Target::Name { name: "Bottom", sheet: None }, &block)?;
    assert_eq!(book.sheet(0)?.value_number((2, 1_048_576)), Some(42.0));
    let area = book.defined_names().first().ok_or(Location::caller())?;
    assert_eq!(area.address(), format!("{sheet_name}!$B$1048575:$B$1048576"));

    let mut with_footer = umya_spreadsheet::new_file();
    with_footer.sheet_mut(0)?.cell_mut((1, 1_048_576)).set_value_string("preserved");
    add_named(&mut with_footer, "NearEnd", ["$B$1048575"], None)?;
    assert_matches!(replace(&mut with_footer, Target::Name { name: "NearEnd", sheet: None }, &block), Err(WorkbooksError::Edit { target, refusal: Refusal::Height }) if target == "NearEnd");
    assert_eq!(with_footer.sheet(0)?.value((1, 1_048_576)), "preserved");
    Ok(())
}

#[test]
fn replace_refuses_missing_non_area_too_wide_and_past_excel_max_row() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    add_named(&mut book, "Multi", ["$A$1:$A$2", "$C$1:$C$2"], None)?;
    add_named(&mut book, "Narrow", ["$A$1:$A$2"], None)?;
    add_named(&mut book, "NearBottom", ["$A$1048575:$A$1048575"], None)?;

    let single = grid((0, 0), [[Data::Int(1)]])?;
    assert_matches!(replace(&mut book, Target::Name { name: "Absent", sheet: None }, &single), Err(WorkbooksError::Edit { target, refusal: Refusal::Missing }) if target == "Absent");
    assert_matches!(replace(&mut book, Target::Name { name: "Multi", sheet: None }, &single), Err(WorkbooksError::Edit { target, refusal: Refusal::Area }) if target == "Multi");

    let wide = grid((0, 0), [[Data::Int(1), Data::Int(2)]])?;
    assert_matches!(replace(&mut book, Target::Name { name: "Narrow", sheet: None }, &wide), Err(WorkbooksError::Edit { target, refusal: Refusal::Width }) if target == "Narrow");

    let tall = grid((0, 0), [[Data::Int(1)], [Data::Int(2)], [Data::Int(3)]])?;
    assert_matches!(
        replace(&mut book, Target::Name { name: "NearBottom", sheet: None }, &tall),
        Err(WorkbooksError::Edit { target, refusal: Refusal::Height }) if target == "NearBottom",
        "growing past Excel row 1,048,576 must be refused with Refusal::Height"
    );
    Ok(())
}

#[test]
fn replace_resolves_local_shadowing_and_reopened_workbook_names() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    book.new_sheet("Office")?;
    book.new_sheet("Field")?;
    add_named(&mut book, "Input", ["$A$1"], None)?;
    add_named(&mut book, "input", ["$B$2"], Some(1))?;
    add_named(&mut book, "INPUT", ["$C$3"], Some(2))?;
    let mut bytes = Vec::new();
    writer::xlsx::write_writer(&book, &mut bytes)?;
    let mut reopened = reader::xlsx::read_reader(Cursor::new(bytes), true)?;
    let data = grid((3, 4), [[Data::Int(8)]])?;
    [(Some(1), (1, Dimensions::new((1, 1), (1, 1)))), (Some(2), (2, Dimensions::new((2, 2), (2, 2)))), (None, (0, Dimensions::new((0, 0), (0, 0))))].into_iter().try_for_each(
        |(sheet, expected)| {
            assert_eq!(replace(&mut reopened, Target::Name { name: "INPUT", sheet }, &data)?, expected);
            let (index, bounds) = expected;
            assert_eq!(reopened.sheet(index)?.value_number((bounds.start.1 + 1, bounds.start.0 + 1)), Some(8.0));
            Ok::<_, Failure>(())
        },
    )?;
    Ok(())
}

#[test]
fn replace_refuses_ambiguous_local_names_without_a_sheet_context() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    book.new_sheet("Other")?;
    add_named(&mut book, "Input", ["A2"], Some(0))?;
    add_named(&mut book, "input", ["B2"], Some(1))?;
    let data = grid((0, 0), [[Data::Int(8)]])?;
    assert_matches!(replace(&mut book, Target::Name { name: "INPUT", sheet: None }, &data), Err(WorkbooksError::Edit { refusal: Refusal::Ambiguous, .. }));
    assert_eq!(book.sheet(0)?.value_number((1, 2)), None);
    assert_eq!(book.sheet(1)?.value_number((2, 2)), None);
    Ok(())
}

#[test]
fn growth_leaves_neighbors_on_the_last_row_and_updates_names_in_other_scopes() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let title = "Office's data, West!";
    book.sheet_mut(0)?.set_name(title);
    book.new_sheet("Summary")?;
    add_named(&mut book, "Input", ["$A$1:$A$2"], None)?;
    add_named(&mut book, "Footer", ["$A$3"], None)?;
    let mut other_scope = DefinedName::default();
    other_scope.set_name("LocalFooter").add_address(join_address(title, "$A$3")).set_local_sheet_id(1);
    book.sheet_mut(1)?.add_defined_names(other_scope);
    let sheet = book.sheet_mut(0)?;
    sheet.cell_mut((2, 2)).set_value_string("same row");
    sheet.cell_mut((1, 3)).set_value_number(77);
    sheet.cell_mut((1, 1)).style_mut().font_mut().set_bold(true);
    sheet.row_dimension_mut(1).set_height(24.0);

    let data = grid((0, 0), [[Data::Int(1)], [Data::Int(2)], [Data::Int(3)]])?;
    assert_eq!(replace(&mut book, Target::Name { name: "input", sheet: None }, &data)?, (0, Dimensions::new((0, 0), (2, 0))));
    assert_eq!(book.defined_names()[0].address(), join_address(title, "$A$1:$A$3"));
    assert_eq!(book.defined_names()[1].address(), join_address(title, "$A$4"));
    assert_eq!(book.sheet(1)?.defined_names()[0].address(), join_address(title, "$A$4"));
    let updated = book.sheet(0)?;
    assert_eq!(updated.value((2, 2)), "same row");
    assert_eq!(updated.value_number((1, 4)), Some(77.0));
    assert_eq!(updated.row_dimension(3).map(umya_spreadsheet::Row::height), Some(24.0));
    assert_eq!(updated.cell((1, 3)).and_then(|cell| cell.style().font()).map(Font::bold), Some(true));
    Ok(())
}

#[test]
fn bounded_replace_clears_unused_cells_without_moving_rows_and_refuses_overflow() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet = book.sheet_mut(0)?;
    sheet.cell_mut((2, 2)).set_value_string("old");
    sheet.cell_mut((2, 3)).set_formula("1+2").style_mut().font_mut().set_bold(true);
    sheet.cell_mut((2, 4)).set_value_string("neighbor");
    let bounds = Dimensions::new((1, 1), (2, 1));
    let target = Target::Area { sheet: 0, bounds };
    let over = grid((0, 0), [[Data::Int(1)], [Data::Int(2)], [Data::Int(3)]])?;
    assert_matches!(replace(&mut book, target, &over), Err(WorkbooksError::Edit { refusal: Refusal::Height, .. }));
    assert_eq!(book.sheet(0)?.value((2, 2)), "old");

    assert_eq!(replace(&mut book, target, &grid((7, 0), [["fresh".into()]])?)?, (0, bounds));
    let updated = book.sheet(0)?;
    assert_eq!(updated.value((2, 2)), "fresh");
    let cleared = updated.cell((2, 3)).ok_or(Location::caller())?;
    assert_matches!(cleared.raw_value(), CellRawValue::Empty);
    assert!(!cleared.is_formula());
    assert!(cleared.style().font().is_some_and(Font::bold));
    assert_eq!(updated.value((2, 4)), "neighbor");
    assert!(book.calculation_properties().full_calc_on_load());
    Ok(())
}

#[test]
fn growth_updates_table_filters_and_page_breaks_at_and_below_inserted_rows() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet = book.sheet_mut(0)?;
    let mut first = umya_spreadsheet::Table::new("Schedule", ((4, 2), (4, 4)));
    first.add_column(umya_spreadsheet::TableColumn::new("Task"));
    first.set_totals_row_count(1);
    first.set_auto_filter("D2:D3");
    let mut second = umya_spreadsheet::Table::new("Other", ((4, 6), (4, 8)));
    second.add_column(umya_spreadsheet::TableColumn::new("Code"));
    sheet.add_table(first);
    sheet.add_table(second);
    let mut page_break = umya_spreadsheet::Break::default();
    page_break.set_id(5).set_manual_page_break(true);
    sheet.row_breaks_mut().add_break_list(page_break);
    add_named(&mut book, "Input", ["$A$2:$A$3"], None)?;

    let data = grid((0, 0), [1, 2, 3, 4].map(|value| [Data::Int(value)]))?;
    replace(&mut book, Target::Name { name: "Input", sheet: None }, &data)?;
    let updated = book.sheet(0)?;
    let layouts = updated
        .tables()
        .iter()
        .map(|table| {
            let (start, last) = table.area();
            (start.row_num(), last.row_num(), table.auto_filter().range().range())
        })
        .collect::<Vec<_>>();
    assert_eq!(layouts, [(2, 6, String::from("D2:D5")), (8, 10, String::from("D8:D10"))]);
    assert_eq!(updated.row_breaks().break_list().first().map(umya_spreadsheet::Break::id), Some(7));
    Ok(())
}

#[test]
fn growth_preserves_reversed_reference_orientation_and_mixed_anchors() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let name = book.sheet(0)?.name().to_owned();
    add_named(&mut book, "Input", ["B$2:$A1"], None)?;
    let data = grid((0, 0), [[1, 2], [3, 4], [5, 6]].map(|row| row.map(Data::Int)))?;
    assert_eq!(replace(&mut book, Target::Name { name: "INPUT", sheet: None }, &data)?, (0, Dimensions::new((0, 0), (2, 1))));
    assert_eq!(book.defined_names()[0].address(), join_address(&name, "B$3:$A1"));
    Ok(())
}

#[test]
fn replacement_keeps_original_cells_and_names_when_a_later_input_cannot_be_written() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet = book.sheet_mut(0)?;
    sheet.cell_mut((1, 1)).set_value_string("original");
    sheet.cell_mut((1, 2)).set_formula("1+2");
    add_named(&mut book, "Input", ["A1"], None)?;
    let name = book.defined_names()[0].address();
    let data = grid((4, 7), [["new".into()], [Data::Float(f64::INFINITY)]])?;
    assert_matches!(replace(&mut book, Target::Name { name: "Input", sheet: None }, &data), Err(WorkbooksError::Write { cell: (1, 0), .. }));
    let updated = book.sheet(0)?;
    assert_eq!(updated.value((1, 1)), "original");
    assert_eq!(updated.cell((1, 2)).map(Cell::formula), Some("1+2"));
    assert_eq!(book.defined_names()[0].address(), name);
    Ok(())
}

#[test]
fn sheet_local_name_can_qualify_its_own_rectangular_reference() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let sheet = book.new_sheet("Field")?;
    let mut local = DefinedName::default();
    local.set_name("Input").add_address("$B$2").set_local_sheet_id(1);
    sheet.add_defined_names(local);
    let data = grid((0, 0), [[Data::Int(2)], [Data::Int(9)]])?;
    assert_eq!(replace(&mut book, Target::Name { name: "Input", sheet: Some(1) }, &data)?, (1, Dimensions::new((1, 1), (2, 1))));
    let updated = book.sheet(1)?;
    assert_eq!(updated.value_number((2, 3)), Some(9.0));
    assert_eq!(updated.defined_names()[0].address(), "Field!$B$2:$B$3");
    Ok(())
}

#[test]
fn replacement_preserves_date_and_duration_types_without_requiring_manual_formats() -> Result<(), Failure> {
    let mut book = umya_spreadsheet::new_file();
    let instant = ExcelDateTime::new(45_678.5, ExcelDateTimeType::DateTime, false);
    let duration = ExcelDateTime::new(1.25, ExcelDateTimeType::TimeDelta, false);
    let data = grid((0, 0), [[Data::DateTime(instant), Data::DateTime(duration)]])?;
    let bounds = Dimensions::new((4, 6), (4, 7));
    replace(&mut book, Target::Area { sheet: 0, bounds }, &data)?;
    let row = serialized_sheet(&book)?;
    assert_eq!(row.range(bounds.start, bounds.end), grid(bounds.start, [[Data::DateTime(instant), Data::DateTime(duration)]])?);
    Ok(())
}
