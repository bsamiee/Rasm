use core::assert_matches;
use std::io::{Cursor, Read};

use calamine::{Data, Dimensions, Reader, Xlsx};
use rasm_workbooks::WorkbooksError;
use rasm_workbooks::printing::{Page, Pagination, PaginationError};
use rasm_workbooks::xlsx::printing::{PrintError, worksheet};
use rasm_workbooks::xlsx::table;
use roxmltree::Document;
use rstest::rstest;
use rust_xlsxwriter::{Table, TableColumn, Workbook, XlsxError};
use spreadsheet_ods::sheet::Visibility;
use spreadsheet_ods::{CellRange, Length, Sheet, WorkBook, read_fods_buf, write_fods_buf};
use zip::ZipArchive;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

fn sheet_xml(bytes: &[u8], number: u32) -> Result<String, Failure> {
    let mut zip = ZipArchive::new(Cursor::new(bytes))?;
    let mut xml = String::new();
    Read::read_to_string(&mut zip.by_name(&format!("xl/worksheets/sheet{number}.xml"))?, &mut xml)?;
    Ok(xml)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PAGINATION]

#[test]
fn merges_overlapping_keep_together_groups_and_keeps_adjacent_groups_independent() -> Result<(), Failure> {
    let page = Page { area: Dimensions::new((0, 0), (5, 1)), repeated_rows: 0, printable_height_points: 36.0, scale_percent: 100 };
    let layout = Pagination::new(page, &[9.0; 6], [2..=4, 1..=2, 5..=5])?;
    assert_eq!(layout.pages().collect::<Vec<_>>(), [0..=0, 1..=4, 5..=5]);
    Ok(())
}

#[test]
fn splits_an_oversized_group_using_the_current_pages_remaining_space() -> Result<(), Failure> {
    let page = Page { area: Dimensions::new((0, 0), (3, 1)), repeated_rows: 0, printable_height_points: 24.0, scale_percent: 100 };
    let layout = Pagination::new(page, &[12.0, 6.0, 6.0, 15.0], core::iter::once(1..=3))?;
    assert_eq!(layout.pages().collect::<Vec<_>>(), [0..=2, 3..=3]);
    Ok(())
}

#[rstest]
#[case::short(3, 0.3)]
#[case::many_rows(10_000, 1_000.0)]
fn decimal_heights_at_the_physical_capacity_use_one_page(#[case] rows: u32, #[case] capacity: f64) -> Result<(), Failure> {
    let area = Dimensions::new((0, 0), (rows - 1, 0));
    let page = Page { area, repeated_rows: 0, printable_height_points: capacity, scale_percent: 100 };
    let layout = Pagination::new(page, &vec![0.1; rows as usize], [])?;
    assert!(layout.pages().eq(core::iter::once(0..=rows - 1)));
    Ok(())
}

#[test]
fn refuses_a_row_taller_than_the_space_remaining_after_titles() {
    let page = Page { area: Dimensions::new((7, 4), (8, 5)), repeated_rows: 1, printable_height_points: 60.0, scale_percent: 100 };
    assert_matches!(Pagination::new(page, &[12.0, 48.75], []), Err(PaginationError::RowTooTall(8)));
    assert_matches!(Pagination::new(page, &[60.75, 12.0], []), Err(PaginationError::TitlesTooTall));
}

#[test]
fn refuses_groups_that_overlap_titles_and_accepts_a_title_only_area() -> Result<(), Failure> {
    let page = Page { area: Dimensions::new((7, 4), (7, 5)), repeated_rows: 1, printable_height_points: 15.0, scale_percent: 100 };
    assert_matches!(Pagination::new(page, &[15.0], core::iter::once(7..=7)), Err(PaginationError::Group(group)) if group == (7..=7));
    assert!(Pagination::new(page, &[15.0], [])?.pages().eq(core::iter::once(7..=7)));
    Ok(())
}

// --- [XLSX]

#[test]
fn paginates_offset_rows_and_persists_the_actual_excel_print_settings() -> Result<(), Failure> {
    let page = Page { area: Dimensions::new((8, 2), (17, 6)), repeated_rows: 2, printable_height_points: 33.0, scale_percent: 50 };
    let heights = [12.0, 18.0, 12.0, 9.0, 12.0, 18.0, 27.0, 9.0, 15.0, 18.0];
    let (mut sheet, layout) = worksheet(page, &heights, [12..=13, 14..=16])?;
    assert_eq!(layout.breaks(), [12, 14, 16]);
    assert_eq!(layout.pages().collect::<Vec<_>>(), [8..=11, 12..=13, 14..=15, 16..=17]);

    sheet.set_name("Observations")?.write(8, 2, "Sampling campaign")?;
    let columns = ["Run", "Accepted", "Mean", "Uncertainty", "Notes"].map(|title| TableColumn::new().set_header(title));
    let samples = (10..=17).map(|run| Ok::<_, !>([Data::Int(run), Data::Bool(run.rem_euclid(2) == 0)]));
    let (sheet, table_area) = table(sheet, (9, 2), (Table::new().set_name("Samples"), &columns), samples).map_err(WorkbooksError::from)?;
    assert_eq!(table_area, Dimensions::new((9, 2), (17, 6)));
    let mut workbook = Workbook::new();
    workbook.push_worksheet(sheet);
    let bytes = workbook.save_to_buffer()?;

    let mut reopened = Xlsx::new(Cursor::new(&bytes)).map_err(calamine::Error::from)?;
    let name = |kind| Reader::defined_names(&reopened).iter().find(|(name, _)| name == kind).map(|(_, address)| address.as_str());
    assert_eq!(name("_xlnm.Print_Area"), Some("Observations!$C$9:$G$18"));
    assert_eq!(name("_xlnm.Print_Titles"), Some("Observations!$9:$10"));
    reopened.load_tables().map_err(calamine::Error::from)?;
    let data = reopened.table_by_name("Samples").map_err(calamine::Error::from)?;
    assert_eq!(data.columns(), ["Run", "Accepted", "Mean", "Uncertainty", "Notes"]);

    let xml = sheet_xml(&bytes, 1)?;
    let document = Document::parse(&xml)?;
    let elements = |tag| document.descendants().filter(move |node| node.has_tag_name(tag));
    let setup = elements("pageSetup").next();
    assert_eq!(setup.and_then(|setup| setup.attribute("scale")), Some("50"));
    assert_eq!(setup.and_then(|setup| setup.attribute("fitToHeight")), None);
    assert_eq!(elements("brk").map(|node| (node.attribute("id"), node.attribute("man"))).collect::<Vec<_>>(), [(Some("12"), Some("1")), (Some("14"), Some("1")), (Some("16"), Some("1")),]);
    let row = elements("row").find(|row| row.attribute("r") == Some("12"));
    assert_eq!(row.and_then(|row| row.attribute("ht")), Some("9"));
    Ok(())
}

#[test]
fn a_single_page_uses_native_xlsx_heights_without_inheriting_other_sheet_settings() -> Result<(), Failure> {
    let page = Page { area: Dimensions::new((0, 0), (2, 0)), repeated_rows: 0, printable_height_points: 19.5, scale_percent: 100 };
    let (mut sheet, layout) = worksheet(page, &[10.1, 0.0, 10.1], [])?;
    assert!(layout.pages().eq(core::iter::once(0..=2)));
    sheet.set_name("Export")?.write_column(0, 0, ["a", "b", "c"])?;
    let mut workbook = Workbook::new();
    workbook.add_worksheet().set_name("Original")?.write_column(0, 0, ["a", "b", "c"])?.set_repeat_rows(0, 0)?.set_page_breaks(&[2])?.set_row_hidden(1)?;
    workbook.push_worksheet(sheet);

    let bytes = workbook.save_to_buffer()?;
    let previous = sheet_xml(&bytes, 1)?;
    let previous = Document::parse(&previous)?;
    assert_eq!(previous.descendants().find(|node| node.has_tag_name("brk")).and_then(|node| node.attribute("id")), Some("2"));
    let row = |document: &Document<'_>, number| {
        document
            .descendants()
            .find(|node| node.has_tag_name("row") && node.attribute("r") == Some(number))
            .map(|node| (node.attribute("ht").map(str::to_owned), node.attribute("hidden").map(str::to_owned)))
    };
    assert_eq!(row(&previous, "2").and_then(|(_, hidden)| hidden).as_deref(), Some("1"));

    let xml = sheet_xml(&bytes, 2)?;
    let printed = Document::parse(&xml)?;
    assert_eq!(row(&printed, "1").and_then(|(height, _)| height).as_deref(), Some("9.75"));
    assert_eq!(row(&printed, "2").and_then(|(_, hidden)| hidden).as_deref(), Some("1"));
    assert_eq!(row(&printed, "3").and_then(|(height, _)| height).as_deref(), Some("9.75"));
    assert!(!printed.descendants().any(|node| node.has_tag_name("rowBreaks")));

    let reopened = Xlsx::new(Cursor::new(bytes)).map_err(calamine::Error::from)?;
    let titles = Reader::defined_names(&reopened).iter().filter(|(name, _)| name == "_xlnm.Print_Titles").map(|(_, address)| address.as_str()).collect::<Vec<_>>();
    assert_eq!(titles, ["Original!$1:$1"]);
    Ok(())
}

#[rstest]
#[case::non_finite(f64::NAN)]
#[case::over_excel_limit(409.5)]
#[case::negative(-15.0)]
#[case::disappears_on_pixel_rounding(0.15)]
fn xlsx_refuses_row_heights_it_cannot_preserve(#[case] height: f64) {
    let page = Page { area: Dimensions::new((7, 4), (8, 5)), repeated_rows: 1, printable_height_points: 150.0, scale_percent: 100 };
    assert_matches!(worksheet(page, &[15.0, height], []).err(), Some(PrintError::Layout(PaginationError::RowHeight { row: 8, .. })));
}

#[test]
fn native_page_break_limit_can_refuse_authoring_a_previewable_plan() -> Result<(), Failure> {
    let page = Page { area: Dimensions::new((0, 0), (1024, 1)), repeated_rows: 0, printable_height_points: 30.0, scale_percent: 100 };
    let heights = [30.0; 1025];
    assert_eq!(Pagination::new(page, &heights, [])?.pages().count(), heights.len());
    assert_matches!(worksheet(page, &heights, []).err(), Some(PrintError::Write(XlsxError::ParameterError(_))));
    Ok(())
}

// --- [ODS]

#[test]
fn sparse_print_titles_keep_an_empty_spacer_inside_the_header() -> Result<(), Failure> {
    let page = Page { area: Dimensions::new((0, 0), (5, 2)), repeated_rows: 4, printable_height_points: 75.0, scale_percent: 100 };
    let mut sheet = Sheet::new("Register");
    sheet.set_value(0, 0, "Register");
    sheet.set_value(1, 1, "Survey");
    sheet.set_row_height(2, Length::Pt(5.0));
    sheet.set_value(3, 0, "Mark");
    sheet.set_value(4, 0, "A");
    sheet.set_value(5, 0, "B");
    let layout = Pagination::new(page, &[14.0; 6], [])?;
    layout.set_ods_print_ranges(&mut sheet);
    let mut book = WorkBook::new_empty();
    book.push_sheet(sheet);
    let xml = write_fods_buf(&mut book, Vec::new())?;
    let text = core::str::from_utf8(&xml).map_err(std::io::Error::other)?;
    let parsed = Document::parse(text)?;
    assert!(parsed.descendants().any(|node| node.has_tag_name("table-header-rows")));
    let restored = read_fods_buf(&xml)?;
    assert_eq!(restored.sheet(0).value(4, 0), &spreadsheet_ods::Value::from("A"));
    Ok(())
}

#[test]
fn ods_print_ranges_replace_prior_titles_and_areas_and_keep_row_layout() -> Result<(), Failure> {
    let page = Page { area: Dimensions::new((4, 2), (9, 3)), repeated_rows: 1, printable_height_points: 24.0, scale_percent: 100 };
    let heights = [8.0, 6.125, 0.0, 8.0, 8.0, 8.0];
    let layout = Pagination::new(page, &heights, core::iter::once(7..=8))?;
    let mut sheet = Sheet::new("Survey");
    (4..=9).for_each(|row| sheet.set_value(row, 2, f64::from(row)));
    sheet.add_print_range(CellRange::local(0, 0, 1, 1));
    sheet.set_header_rows(1, 1);
    sheet.set_row_height(5, Length::Pt(6.125));
    sheet.set_row_visible(6, Visibility::Collapsed);
    layout.set_ods_print_ranges(&mut sheet);

    let mut workbook = WorkBook::new_empty();
    workbook.push_sheet(sheet);
    let mut reopened = read_fods_buf(&write_fods_buf(&mut workbook, Vec::new())?)?;
    let restored = reopened.sheet_mut(0);
    assert_eq!(restored.print_ranges().map(Vec::as_slice), Some([CellRange::local(4, 2, 6, 3), CellRange::local(7, 2, 8, 3), CellRange::local(9, 2, 9, 3)].as_slice()));
    assert_eq!(restored.header_rows().map(|rows| (rows.from, rows.to)), Some((4, 4)));
    assert_eq!(restored.row_height(5), Length::Pt(6.125));
    assert_eq!(restored.row_visible(6), Visibility::Collapsed);

    let page = Page { printable_height_points: 60.0, repeated_rows: 0, ..page };
    Pagination::new(page, &heights, [])?.set_ods_print_ranges(restored);
    assert_eq!(restored.print_ranges().map(Vec::as_slice), Some([CellRange::local(4, 2, 9, 3)].as_slice()));
    assert_matches!(restored.header_rows(), None);
    Ok(())
}
