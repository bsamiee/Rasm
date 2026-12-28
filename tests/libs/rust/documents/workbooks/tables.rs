use core::assert_matches;
use core::convert::Infallible;
use core::iter;
use std::io::{self, Cursor, Write};
use std::sync::mpsc::{self, Sender};

use calamine::{Data, DataRef, Dimensions, Reader as _, Xlsx};
use formualizer_common::LiteralValue;
use rasm_workbooks::projection::{Cell, Columns, ProjectionError};
use rasm_workbooks::RowError;
use rasm_workbooks::xlsx::{rows, table};
use rasm_workbooks::{Field, FieldId, FieldKind, ModelError, RecordId, Sheet, SheetId, WorkbookId, WorkbooksError, Workspace};
use rstest::rstest;
use rust_xlsxwriter::{Format, Table, TableColumn, TableFunction, TableStyle, Workbook, Worksheet, XlsxError};
use uuid::Uuid;

use crate::errors::Failure;

// --- [FIXTURES] -------------------------------------------------------------------------

struct Output(Sender<Vec<u8>>);

impl Write for Output {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> { self.0.send(bytes.to_vec()).map(|()| bytes.len()).map_err(io::Error::other) }

    fn flush(&mut self) -> io::Result<()> { Ok(()) }
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn table_places_runtime_records_with_native_columns_totals_and_print_area() -> Result<(), Failure> {
    let mut sheet = Worksheet::new();
    sheet.set_name("Inventory")?.set_landscape().set_print_fit_to_pages(1, 0);
    sheet.write(1, 4, "Inventory by site")?;
    let columns = [
        TableColumn::new().set_header("Site").set_total_label("Total"),
        TableColumn::new().set_header("Quantity").set_format(Format::new().set_num_format("0.00")),
        TableColumn::new().set_header("Extended").set_formula("=[[#This Row],[Quantity]]*2").set_total_function(TableFunction::Sum),
    ];
    let spec = Table::new().set_name("InventoryData").set_style(TableStyle::Medium16).set_total_row(true);
    let mut records = [("North", 12.5), ("South", 7.25)].into_iter();
    let records = iter::from_fn(move || records.next().map(|(site, qty)| Ok::<_, Infallible>([Data::String(site.to_owned()), Data::Float(qty)])));
    let (mut sheet, placed) = table(sheet, (3, 4), (spec, &columns), records).map_err(WorkbooksError::from)?;
    let Dimensions { start: (first_row, first_col), end: (last_row, last_col) } = placed;
    assert_eq!(placed, Dimensions::new((3, 4), (6, 6)));
    sheet.set_print_area(first_row, u16::try_from(first_col)?, last_row, u16::try_from(last_col)?)?;
    sheet.set_repeat_rows(first_row, first_row)?;

    let mut book = Workbook::new();
    book.push_worksheet(sheet);
    let mut workbook = Xlsx::new(Cursor::new(book.save_to_buffer()?)).map_err(calamine::Error::from)?;
    workbook.load_tables().map_err(calamine::Error::from)?;
    let loaded = workbook.table_by_name("InventoryData").map_err(calamine::Error::from)?;
    assert_eq!(loaded.sheet_name(), "Inventory");
    assert_eq!(loaded.columns(), ["Site", "Quantity", "Extended"]);
    let body = loaded.data();
    assert_eq!((body.start(), body.end()), (Some((4, 4)), Some((5, 6))));
    assert_eq!(body.get_value((4, 4)), Some(&Data::from("North")));
    assert_eq!(body.get_value((5, 5)), Some(&Data::Float(7.25)));

    let formulas = workbook.worksheet_formula("Inventory").map_err(calamine::Error::from)?;
    assert_eq!(formulas.get_value((5, 6)).map(String::as_str), Some("[[#This Row],[Quantity]]*2"));
    assert_eq!(formulas.get_value((6, 6)).map(String::as_str), Some("SUBTOTAL(109,[Extended])"));
    let styles = workbook.worksheet_style("Inventory").map_err(calamine::Error::from)?;
    assert_eq!(styles.get((5, 5)).and_then(|style| style.number_format.as_ref()).map(|format| format.format_code.as_str()), Some("0.00"));
    let defined = |builtin| workbook.defined_names().iter().find(|(name, _)| name == builtin).map(|(_, address)| address.as_str());
    assert_eq!(defined("_xlnm.Print_Area"), Some("Inventory!$E$4:$G$7"));
    assert_eq!(defined("_xlnm.Print_Titles"), Some("Inventory!$4:$4"));
    Ok(())
}

#[test]
fn table_derives_ragged_extent_from_borrowed_cells_with_no_header() -> Result<(), Failure> {
    let spec = Table::new().set_header_row(false);
    let data = [vec![DataRef::SharedString("start")], vec![], vec![DataRef::Empty, DataRef::Bool(true)]];
    let (sheet, placed) = table(Worksheet::new(), (6, 2), (spec, &[]), data.iter().map(|row| Ok::<_, Infallible>(row.as_slice()))).map_err(WorkbooksError::from)?;
    assert_eq!(placed, Dimensions::new((6, 2), (8, 3)));
    let mut book = Workbook::new();
    book.push_worksheet(sheet);
    let reopened = crate::fixtures::xlsx_sheet(book.save_to_buffer()?)?;
    assert_eq!(reopened.get_value((6, 2)), Some(&Data::from("start")));
    assert_eq!(reopened.get_value((8, 3)), Some(&Data::Bool(true)));
    Ok(())
}

#[rstest]
#[case::empty(vec![], (3, 8), Table::new(), (3, 8), false)]
#[case::no_columns(vec![vec![]], (3, 8), Table::new(), (3, 8), false)]
#[case::totals_overflow(vec![vec![Data::Int(1)]], (1_048_574, 8), Table::new().set_total_row(true), (1_048_576, 8), true)]
#[case::data_past_edge(vec![vec![Data::Empty, Data::Int(1)]], (3, 16_383), Table::new(), (4, 16_384), true)]
#[case::origin_overflow(vec![vec![Data::Int(1)]], (u32::MAX, 8), Table::new(), (u32::MAX, 8), true)]
fn table_reports_shape_and_sheet_bounds(#[case] rows: Vec<Vec<Data>>, #[case] origin: (u32, u16), #[case] spec: Table, #[case] at: (u32, u32), #[case] outside_sheet: bool) {
    let result = table(Worksheet::new(), origin, (spec, &[]), rows.into_iter().map(Ok::<_, Infallible>)).map(|(_, placed)| placed);
    assert_matches!(result, Err(RowError::Write(WorkbooksError::Write { cell, source })) if cell == at
        && matches!(source, XlsxError::RowColumnLimitError | XlsxError::TableError(_))
        && matches!(source, XlsxError::RowColumnLimitError) == outside_sheet);
}

#[rstest]
#[case::duplicate_labels(Table::new(), vec![TableColumn::new().set_header("Stock"), TableColumn::new().set_header("sToCk")], false, |error: &XlsxError| matches!(error, XlsxError::TableError(_)))]
#[case::invalid_name(Table::new().set_name("A1"), vec![], false, |error: &XlsxError| matches!(error, XlsxError::NameError(..)))]
#[case::overlap(Table::new(), vec![], true, |error: &XlsxError| matches!(error, XlsxError::TableRangeOverlaps(..)))]
#[case::invalid_total(
    Table::new().set_total_row(true), vec![TableColumn::new().set_total_label("x".repeat(32_768))], false, |error: &XlsxError| matches!(error, XlsxError::MaxStringLengthExceeded),
)]
fn native_rejection_discards_worksheet_draft_and_keeps_published_sheet(
    #[case] spec: Table, #[case] columns: Vec<TableColumn>, #[case] overlaps: bool, #[case] expected: impl Fn(&XlsxError) -> bool,
) -> Result<(), Failure> {
    let mut published = Workbook::new();
    published.add_worksheet().write(4, 2, 17)?;
    let mut draft = Worksheet::new();
    overlaps.then(|| draft.add_table(3, 2, 4, 2, &Table::new()).map(drop)).transpose()?;
    let result = table(draft, (3, 2), (spec, &columns), [Ok::<_, Infallible>([Data::Int(19)])]).map(|(_, placed)| placed);
    assert_matches!(result, Err(RowError::Write(WorkbooksError::Write { cell: (3, 2), source })) if expected(&source));
    let saved = crate::fixtures::xlsx_sheet(published.save_to_buffer()?)?;
    assert_eq!(saved.get_value((4, 2)), Some(&Data::Float(17.0)));
    Ok(())
}

#[test]
fn streaming_rows_extend_native_headers_and_column_formats_on_write_only_output() -> Result<(), Failure> {
    let (output, chunks) = mpsc::channel();
    let mut workbook = Workbook::new();
    workbook.save_to_writer_start(Output(output))?;
    let worksheet = workbook.add_worksheet_with_streaming()?;
    worksheet.set_name("Readings")?.set_column_format(3, &Format::new().set_num_format("0.000"))?.set_column_width(2, 18)?;
    worksheet.write_row(3, 2, ["Device", "Reading"])?;
    let mut bytes = chunks.try_iter().flatten().collect::<Vec<_>>();
    let header_size = bytes.len();
    let count = 32_768_u32;
    let middle = count / 2;
    let halfway = iter::once_with(|| {
        bytes.extend(chunks.try_iter().flatten());
        assert!(bytes.len() > header_size);
        middle
    });
    let source = (0..middle).chain(halfway).chain(middle + 1..count)
        .map(|index| Ok::<_, Infallible>([Data::String(format!("=Sensor-{index:04}")), Data::Float(f64::from(index) / 4.0)]));
    let placed = rows(worksheet, (4, 2), source).map_err(WorkbooksError::from)?;
    assert_eq!(placed, Some(Dimensions::new((4, 2), (32_771, 3))));
    workbook.save_to_writer_finish()?;
    bytes.extend(chunks.try_iter().flatten());

    let mut reopened = Xlsx::new(Cursor::new(bytes)).map_err(calamine::Error::from)?;
    let values = reopened.worksheet_range("Readings").map_err(calamine::Error::from)?;
    assert_eq!(values.get_value((3, 3)), Some(&Data::from("Reading")));
    assert_eq!(values.get_value((4, 2)), Some(&Data::from("=Sensor-0000")));
    assert_eq!(values.get_value((32_771, 3)), Some(&Data::Float(8_191.75)));
    let formulas = reopened.worksheet_formula("Readings").map_err(calamine::Error::from)?;
    assert!(formulas.is_empty());
    let styles = reopened.worksheet_style("Readings").map_err(calamine::Error::from)?;
    assert_eq!(styles.get((32_771, 3)).and_then(|style| style.number_format.as_ref()).map(|format| format.format_code.as_str()), Some("0.000"));
    Ok(())
}

#[test]
fn row_source_failure_keeps_position_and_does_not_consume_following_rows() -> Result<(), Failure> {
    let mut workbook = Workbook::new();
    let worksheet = workbook.add_worksheet();
    let mut source = [
        Ok([Data::Int(11)]),
        Err(io::Error::from(io::ErrorKind::UnexpectedEof)),
        Ok([Data::Int(23)]),
    ].into_iter();
    assert_matches!(rows(worksheet, (7, 6), &mut source), Err(RowError::Source { row: 8, source }) if source.kind() == io::ErrorKind::UnexpectedEof);
    assert_matches!(source.next(), Some(Ok([Data::Int(23)])));
    let saved = crate::fixtures::xlsx_sheet(workbook.save_to_buffer()?)?;
    assert_eq!(saved.get_value((7, 6)), Some(&Data::Float(11.0)));
    assert_eq!(saved.get_value((8, 6)), None);
    Ok(())
}

#[test]
fn table_consumes_workspace_projection_and_preserves_missing_record_identity() -> Result<(), Failure> {
    let sheet = SheetId(Uuid::from_u128(1));
    let stock = FieldId(Uuid::from_u128(2));
    let [known, missing] = [3, 4].map(|id| RecordId(Uuid::from_u128(id)));
    let model = rasm_workbooks::Workbook::new("Inventory", [(sheet, Sheet::new("Counts", [(stock, Field::new("Stock", FieldKind::Integer))]))]);
    let mut data = Workspace::new([(WorkbookId(Uuid::from_u128(5)), model)])?;
    data.edit(|draft| draft.insert(sheet, known, [(stock, LiteralValue::Int(19))]))?;
    let columns = Columns::new(&data, sheet, [stock])?;
    let definitions = columns.headers().map(|name| TableColumn::new().set_header(name)).collect::<Vec<_>>();
    let candidate = table(Worksheet::new(), (3, 2), (Table::new(), &definitions), columns.rows([known, missing], Cell::to_data)).map(|(_, placed)| placed);
    assert_matches!(candidate,
        Err(RowError::Source { row: 5, source: ProjectionError::Model(ModelError::MissingRecord(record)) }) if record == missing
    );
    Ok(())
}
