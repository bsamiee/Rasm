use core::assert_matches;
use core::panic::Location;

use calamine::{CellErrorType, Data, Dimensions, ExcelDateTime, ExcelDateTimeType, MAX_CELLS};
use chrono::{NaiveDate, NaiveTime, TimeDelta};
use formualizer_common::{ExcelError, ExcelErrorKind, LiteralValue};
use rasm_workbooks::projection::{Cell, Columns, Coverage, Import, ProjectionError, Refusal};
use rasm_workbooks::{Content, Field, FieldId, FieldKind, ModelError, RecordId, Sheet, SheetId, Workbook, WorkbookId, WorkbooksError, Workspace, reading, xlsx};
use uuid::Uuid;

use crate::errors::Failure;
use crate::fixtures::{grid, xlsx_sheet};

// --- [TESTS] ----------------------------------------------------------------------------

#[test]
fn imports_absolute_columns_in_the_requested_order_with_typed_values() -> Result<(), Failure> {
    let [count, observed, date, interval, failure, label] = [1, 2, 3, 4, 5, 6].map(|n| FieldId(Uuid::from_u128(n)));
    let started = NaiveDate::from_ymd_opt(1904, 1, 1).ok_or(Location::caller())?;
    let when = started.and_hms_opt(12, 0, 0).ok_or(Location::caller())?;
    let source = grid((6, 12), [[
        Data::String("0014".to_owned()),
        Data::Error(CellErrorType::Ref),
        Data::DurationIso("-PT2.000000001S".to_owned()),
        Data::DateTimeIso(started.to_string()),
        Data::DateTime(ExcelDateTime::new(0.5, ExcelDateTimeType::DateTime, true)),
        Data::Int(i64::MAX),
    ]])?;
    let mapping = [(17, count), (16, observed), (15, date), (14, interval), (13, failure), (12, label)];
    assert_eq!(
        Import::new(mapping)?.range(&source, Coverage::Overlay(None)).collect::<Result<Vec<_>, _>>()?,
        [(6, vec![
            (count, LiteralValue::Int(i64::MAX)),
            (observed, LiteralValue::DateTime(when)),
            (date, LiteralValue::Date(started)),
            (interval, LiteralValue::Duration(TimeDelta::nanoseconds(-2_000_000_001))),
            (failure, ExcelError::new(ExcelErrorKind::Ref).into()),
            (label, LiteralValue::Text("0014".to_owned())),
        ])]
    );
    assert_matches!(Import::new([(11, count)])?.range(&source, Coverage::Overlay(None)).next(), None);
    assert_matches!(Import::new([(12, count), (13, count)]), Err(ModelError::DuplicateField(field)) if field == count);
    Ok(())
}

#[test]
fn applies_sparse_workbook_rows_by_key_without_erasing_absent_fields() -> Result<(), Failure> {
    let [key, label, stock] = [1, 2, 3].map(|id| FieldId(Uuid::from_u128(id)));
    let [existing, added] = [5, 6].map(|id| RecordId(Uuid::from_u128(id)));
    let sheet = SheetId(Uuid::from_u128(7));
    let model = Sheet {
        primary: Some(key),
        ..Sheet::new("Inventory", [
            (key, Field { unique: true, ..Field::new("SKU", FieldKind::Text) }),
            (label, Field::new("Label", FieldKind::Text)),
            (stock, Field::new("Stock", FieldKind::Number)),
        ])
    };
    let mut workspace = Workspace::new([(WorkbookId(Uuid::from_u128(8)), Workbook::new("Inventory", [(sheet, model)]))])?;
    workspace.edit(|edit| edit.insert(sheet, existing, [
        (key, LiteralValue::Text("0007".into())),
        (label, LiteralValue::Text("Warehouse".into())),
        (stock, LiteralValue::Number(12.0)),
    ]))?;

    let mut workbook = rust_xlsxwriter::Workbook::new();
    workbook.add_worksheet().set_name("Inventory")?
        .write_string(4, 0, "0007")?
        .write_blank(4, 2, &rust_xlsxwriter::Format::new().set_bold())?
        .write_string(6, 1, "unselected cell")?
        .write_string(1_048_575, 0, "0070")?
        .write_number(1_048_575, 16_383, 42.0)?;
    let mut source = reading::open(workbook.save_to_buffer()?, None)?;
    let import = Import::new([(16_383, stock), (2, label), (0, key)])?;
    let coverage = Coverage::Overlay(None);
    let before = workspace.snapshot();
    let interrupted = reading::cells(&mut source, "Inventory", None)?.chain([Err(calamine::Error::Msg("interrupted worksheet"))]);
    let mut delivered = 0;
    let rows = import.cells(interrupted, coverage).inspect(|row| delivered += usize::from(row.is_ok()));
    let failure = workspace.try_upsert(key, rows.map(|row| row.map(|(_, values)| values)), || added);
    assert_matches!(failure, Err(ProjectionError::Workbook(WorkbooksError::Read(calamine::Error::Msg("interrupted worksheet")))));
    assert_eq!(delivered, 1);
    assert_eq!(workspace.snapshot(), before);

    let input = reading::cells(&mut source, "Inventory", None)?;
    let (records, _) = workspace.try_upsert(key, import.cells(input, coverage).map(|row| row.map(|(_, values)| values)), || added)?;
    assert_eq!(records, [existing, added]);
    assert_eq!(workspace.value(existing, label)?, &LiteralValue::Empty);
    assert_eq!(workspace.value(existing, stock)?, &LiteralValue::Number(12.0));
    assert_eq!(workspace.value(added, stock)?, &LiteralValue::Number(42.0));
    Ok(())
}

#[test]
fn replacement_pads_only_the_declared_rows_and_columns_for_both_source_shapes() -> Result<(), Failure> {
    let [left, right, copy, outside] = [1, 2, 3, 4].map(|id| FieldId(Uuid::from_u128(id)));
    let import = Import::new([(9, right), (8, left), (10, outside), (9, copy)])?;
    let area = Dimensions::new((8, 8), (11, 9));
    let dense = grid((7, 8), [
        [Data::from("A heading"), Data::from("B heading"), Data::from("C heading")],
        [Data::Int(7), Data::Empty, Data::Int(90)],
        [Data::Empty, Data::Empty, Data::Empty],
        [Data::Int(8), Data::Int(9), Data::Int(100)],
    ])?;
    let sparse = || [
        ((7, 8), Data::from("A heading")), ((8, 8), Data::Int(7)), ((8, 9), Data::Empty), ((8, 10), Data::Int(90)),
        ((10, 8), Data::Int(8)), ((10, 9), Data::Int(9)), ((10, 10), Data::Int(100)),
    ].map(|(position, value)| Ok(calamine::Cell::new(position, value)));

    let clear = |field| (field, LiteralValue::Empty);
    let populated = vec![(right, LiteralValue::Int(9)), (left, LiteralValue::Int(8)), (copy, LiteralValue::Int(9))];
    let first = (left, LiteralValue::Int(7));
    let blank = vec![clear(right), clear(left), clear(copy)];
    let overlay = Coverage::Overlay(Some(area));
    assert_eq!(import.range(&dense, overlay).collect::<Result<Vec<_>, _>>()?, [(8, vec![first.clone()]), (10, populated.clone())]);
    assert_eq!(
        import.cells(sparse(), overlay).collect::<Result<Vec<_>, _>>()?,
        [(8, vec![clear(right), first.clone(), clear(copy)]), (10, populated.clone())],
    );
    let replacement = Coverage::Replace(area);
    let expected = [(8, vec![clear(right), first, clear(copy)]), (9, blank.clone()), (10, populated), (11, blank)];
    assert_eq!(import.range(&dense, replacement).collect::<Result<Vec<_>, _>>()?, expected);
    assert_eq!(import.cells(sparse(), replacement).collect::<Result<Vec<_>, _>>()?, expected);
    Ok(())
}

#[test]
fn large_empty_replacement_rows_are_supplied_as_the_caller_requests_them() -> Result<(), Failure> {
    let field = FieldId(Uuid::from_u128(1));
    let import = Import::new([(16_383, field)])?;
    let extent = Dimensions::new((2, 0), (1_048_575, 16_383));
    let distant = core::iter::once(Ok(calamine::Cell::new((1_048_575, 16_383), Data::Int(1))));
    let observed = import.cells(distant, Coverage::Replace(extent)).take(2).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(observed, [(2, vec![(field, LiteralValue::Empty)]), (3, vec![(field, LiteralValue::Empty)])]);
    Ok(())
}

#[test]
fn sparse_rows_expose_duplicate_cells_and_stop_when_row_order_reverses() -> Result<(), Failure> {
    let [field, other] = [1, 2].map(|id| FieldId(Uuid::from_u128(id)));
    let import = Import::new([(3, field), (3, other)])?;
    let mut rows = import.cells([10, 10, 20, 15, 30].map(|row| Ok(calamine::Cell::new((row, 3), Data::Int(i64::from(row))))), Coverage::Overlay(None));
    assert_matches!(rows.next(), Some(Err(ProjectionError::RepeatedCell { row: 10, column: 3 })));
    assert_eq!(rows.next().transpose()?, Some((20, vec![(field, LiteralValue::Int(20)), (other, LiteralValue::Int(20))])));
    assert_matches!(rows.next(), Some(Err(ProjectionError::RowOrder { previous: 20, row: 15 })));
    assert_matches!(rows.next(), None);
    Ok(())
}

#[test]
fn sparse_rows_do_not_expose_a_record_interrupted_by_a_read_error() -> Result<(), Failure> {
    let field = FieldId(Uuid::from_u128(1));
    let import = Import::new([(2, field)])?;
    let mut rows = import.cells([
        Ok(calamine::Cell::new((1, 2), Data::Int(7))),
        Ok(calamine::Cell::new((2, 2), Data::Int(9))),
        Err(calamine::Error::Msg("interrupted worksheet")),
        Ok(calamine::Cell::new((3, 2), Data::Int(10))),
    ], Coverage::Overlay(None));
    assert_eq!(rows.next().transpose()?, Some((1, vec![(field, LiteralValue::Int(7))])));
    assert_matches!(rows.next(), Some(Err(ProjectionError::Workbook(WorkbooksError::Read(calamine::Error::Msg("interrupted worksheet"))))));
    assert_matches!(rows.next(), None);
    assert_matches!(rows.next(), None);
    Ok(())
}

#[test]
fn import_reports_the_exact_host_error_code_when_the_engine_has_no_equivalent() -> Result<(), Failure> {
    let field = FieldId(Uuid::from_u128(1));
    let import = Import::new([(9, field)])?;
    let range = grid((4, 9), [[Data::Error(CellErrorType::Blocked)], [Data::Error(CellErrorType::Calc)]])?;
    let mut rows = import.range(&range, Coverage::Overlay(None));
    assert_matches!(rows.next(), Some(Err(ProjectionError::Import { row: 4, column: 9, source: Refusal::ErrorCode(code) })) if code == "#BLOCKED!");
    assert_eq!(rows.next().transpose()?, Some((5, vec![(field, ExcelError::new(ExcelErrorKind::Calc).into())])));
    Ok(())
}

#[test]
fn iso_clock_times_keep_their_type_and_chrono_leap_seconds_cannot_be_written_as_a_duration() -> Result<(), Failure> {
    let field = FieldId(Uuid::from_u128(1));
    let record = RecordId(Uuid::from_u128(2));
    let [clock, leap] = [
        NaiveTime::from_hms_nano_opt(9, 17, 6, 123_456_789).ok_or(Location::caller())?,
        NaiveTime::from_hms_nano_opt(23, 59, 59, 1_250_000_000).ok_or(Location::caller())?,
    ];
    let range = grid((4, 6), [[Data::DateTimeIso(clock.to_string())], [Data::DateTimeIso(leap.to_string())]])?;
    let import = Import::new([(6, field)])?;
    let times = import.range(&range, Coverage::Overlay(None)).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(times, [(4, vec![(field, LiteralValue::Time(clock))]), (5, vec![(field, LiteralValue::Time(leap))])]);
    let to_cell = |value| Cell { record, field, content: Content::Value(value) };
    let value = to_cell(&times[0].1[0].1).to_data()?;
    let as_duration = grid((4, 6), [[value]])?;
    assert_eq!(import.range(&as_duration, Coverage::Overlay(None)).next().transpose()?, Some((4, vec![(field, LiteralValue::Duration(clock.signed_duration_since(NaiveTime::MIN)))])));
    assert_matches!(to_cell(&times[1].1[0].1).to_data(), Err(ProjectionError::Export { source: Refusal::Civil(_), .. }));
    Ok(())
}

#[test]
fn projects_selected_record_order_and_fields_into_an_xlsx_writer() -> Result<(), Failure> {
    let book = WorkbookId(Uuid::from_u128(1));
    let [sheet, elsewhere] = [2, 3].map(|n| SheetId(Uuid::from_u128(n)));
    let [location, stock, archived_location] = [4, 5, 9].map(|n| FieldId(Uuid::from_u128(n)));
    let [north, west, other] = [6, 7, 8].map(|n| RecordId(Uuid::from_u128(n)));
    let fields = [(location, Field::new("Location", FieldKind::Text)), (stock, Field::new("Stock", FieldKind::Integer))];
    let mut data = Workspace::new([(book, Workbook::new("Inventory", [
        (sheet, Sheet::new("Available", fields)),
        (elsewhere, Sheet::new("Archive", [(archived_location, Field::new("Location", FieldKind::Text))])),
    ]))])?;
    data.edit(|draft| {
        draft.insert(sheet, north, [(location, LiteralValue::Text("North".to_owned())), (stock, LiteralValue::Int(12))])?;
        draft.insert(sheet, west, [(location, LiteralValue::Text("West".to_owned())), (stock, LiteralValue::Int(0))])?;
        draft.insert(elsewhere, other, [])?;
        Ok(())
    })?;
    let columns = Columns::new(&data, sheet, [stock, location])?;
    let rows = columns.rows([west, north], Cell::to_data).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(rows, [[Data::Int(0), Data::from("West")], [Data::Int(12), Data::from("North")]]);
    let table = columns.range([west, north], Cell::to_data)?;
    let mut output = rust_xlsxwriter::Workbook::new();
    xlsx::block(output.add_worksheet(), (3, 8), &table)?;
    assert_eq!(
        xlsx_sheet(output.save_to_buffer()?)?,
        grid((3, 8), [[Data::from("Stock"), Data::from("Location")], [Data::Float(0.0), Data::from("West")], [Data::Float(12.0), Data::from("North")]])?
    );
    assert_matches!(columns.rows([other], Cell::to_data).next(), Some(Err(ProjectionError::Model(ModelError::WrongSheet { record, sheet: target }))) if record == other && target == sheet);
    assert_matches!(columns.range(core::iter::repeat_n(north, MAX_CELLS), Cell::to_data), Err(ProjectionError::Range(_)));
    Ok(())
}

#[test]
fn caller_renders_a_cross_workbook_link_with_its_target_value() -> Result<(), Failure> {
    let [work_orders, staff] = [1, 2].map(|n| WorkbookId(Uuid::from_u128(n)));
    let [orders, people] = [3, 4].map(|n| SheetId(Uuid::from_u128(n)));
    let [assignee, name] = [5, 6].map(|n| FieldId(Uuid::from_u128(n)));
    let [order, person] = [7, 8].map(|n| RecordId(Uuid::from_u128(n)));
    let mut data = Workspace::new([
        (staff, Workbook::new("Staff", [(people, Sheet::new("People", [(name, Field::new("Name", FieldKind::Text))]))])),
        (work_orders, Workbook::new("Work orders", [(orders, Sheet::new("Orders", [(assignee, Field::new("Assignee", FieldKind::Link { sheet: people, many: false }))]))])),
    ])?;
    data.edit(|draft| {
        draft.insert(orders, order, [])?;
        draft.insert(people, person, [(name, LiteralValue::Text("Jordan".to_owned()))])?;
        draft.set_links(order, assignee, [person])
    })?;
    let columns = Columns::new(&data, orders, [assignee])?;
    let rendered = columns.range([order], |cell| match cell.content {
        Content::Links([target]) => Cell { record: *target, field: name, content: Content::Value(data.value(*target, name)?) }.to_data(),
        Content::Value(_) | Content::Links(_) => cell.to_data(),
    })?;
    assert_eq!(rendered, grid((0, 0), [[Data::from("Assignee")], [Data::from("Jordan")]])?);
    Ok(())
}

#[test]
fn lists_and_links_require_an_explicit_representation() {
    let record = RecordId(Uuid::from_u128(1));
    let field = FieldId(Uuid::from_u128(2));
    let list = LiteralValue::Array(vec![vec![LiteralValue::Text("A".to_owned()), LiteralValue::Text("B".to_owned())]]);
    let linked = [RecordId(Uuid::from_u128(3))];
    [Content::Value(&list), Content::Links(&linked)].into_iter().for_each(|content| {
        let cell = Cell { record, field, content };
        assert_matches!(cell.to_data(), Err(ProjectionError::Export { record: got_record, field: got_field, .. }) if (got_record, got_field) == (record, field));
    });
}
