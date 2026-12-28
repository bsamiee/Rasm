use core::assert_matches;
use std::collections::BTreeMap;

use formualizer_common::{CellAddress, Coord, ExcelError, ExcelErrorKind, LiteralValue};
use formualizer_eval::engine::EvalConfig;
use formualizer_eval::traits::SourceResolver as _;
use formualizer_parse::parser::parse;
use rasm_workbooks::formulas::Formula;
use rasm_workbooks::grid::{Area, Grid, GridError, Source};
use rasm_workbooks::views::{Comparison, Filter, GroupBy, Sort, View};
use rasm_workbooks::{Content, Field, FieldId, FieldKind, Link, RecordId, Sheet, SheetId, Workbook, WorkbookId, Workspace};
use uuid::Uuid;

use crate::errors::Failure;

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn external_range_recalculates_across_independent_workbooks_after_source_rename() -> Result<(), Failure> {
    let workbook = WorkbookId(Uuid::from_u128(211));
    let sheet = SheetId(Uuid::from_u128(310));
    let mut source = Grid::new(EvalConfig::default());
    let native = source.engine_mut().add_sheet("Revenue")?;
    source.engine_mut().set_cell_value("Revenue", 1, 1, LiteralValue::Number(18.0))?;
    source.engine_mut().set_cell_formula("Revenue", 2, 1, parse("=A1*2")?)?;
    source.engine_mut().evaluate_all()?;

    let mut receiver = Grid::new(EvalConfig::default());
    let destination = receiver.engine_mut();
    destination.add_sheet("Revenue")?;
    destination.set_cell_value("Revenue", 1, 1, LiteralValue::Number(11.0))?;
    receiver.set_formula(&CellAddress { sheet: "Summary".into(), row: 4, column: 2 }, parse("=SUM([7]Revenue!$A$1:$A$2)+Revenue!A1")?)?;
    receiver.engine_mut().set_cell_formula("Summary", 5, 2, parse("=B4*2")?)?;
    receiver.engine_mut().evaluate_all()?;
    assert_matches!(receiver.engine().get_cell_value("Summary", 4, 2), Some(LiteralValue::Error(error)) if error.kind == ExcelErrorKind::Ref);

    receiver.bind("[7]Revenue!$A$1:$A$2", Source {
        workbook,
        sheet,
        area: Area::Range { first: Coord::try_from_a1("A1")?, last: Coord::try_from_a1("A2")?, headings: Vec::new() },
    })?;
    let publish = |receiver: &mut Grid, source: &Grid, revision| receiver.publish(workbook, revision, &[], |read_sheet, coord| {
        assert_eq!(read_sheet, sheet);
        let engine = source.engine();
        Ok(engine.get_cell_value(engine.sheet_name(native), coord.row() + 1, coord.col() + 1).unwrap_or(LiteralValue::Empty))
    });
    publish(&mut receiver, &source, 9)?;
    receiver.engine_mut().evaluate_all()?;
    assert_eq!(receiver.engine().get_cell_value("Summary", 4, 2), Some(LiteralValue::Number(65.0)));
    assert_eq!(receiver.engine().get_cell_value("Summary", 5, 2), Some(LiteralValue::Number(130.0)));

    source.engine_mut().rename_sheet(native, "Net revenue")?;
    source.engine_mut().set_cell_value("Net revenue", 1, 1, LiteralValue::Number(26.0))?;
    source.engine_mut().evaluate_all()?;
    publish(&mut receiver, &source, 10)?;
    receiver.engine_mut().evaluate_all()?;
    assert_eq!(receiver.engine().get_cell_value("Summary", 5, 2), Some(LiteralValue::Number(178.0)));
    assert_eq!(receiver.engine().get_cell_value("Revenue", 1, 1), Some(LiteralValue::Number(11.0)));

    receiver.disconnect(workbook, 11)?;
    receiver.engine_mut().evaluate_all()?;
    assert_matches!(receiver.engine().get_cell_value("Summary", 5, 2), Some(LiteralValue::Error(error)) if error.kind == ExcelErrorKind::Ref);
    assert_matches!(publish(&mut receiver, &source, 10), Err(GridError::Revision { revision: 10, published: 11, .. }));
    assert_matches!(publish(&mut receiver, &source, 11), Err(GridError::Revision { revision: 11, published: 11, .. }));
    publish(&mut receiver, &source, 12)?;
    receiver.engine_mut().evaluate_all()?;
    assert_eq!(receiver.engine().get_cell_value("Summary", 5, 2), Some(LiteralValue::Number(178.0)));
    Ok(())
}

#[test]
fn named_and_structured_inputs_publish_together_and_preserve_previous_revision_on_failure() -> Result<(), Failure> {
    let workbook = WorkbookId(Uuid::from_u128(544));
    let sheet = SheetId(Uuid::from_u128(23));
    let mut grid = Grid::new(EvalConfig::default());
    grid.bind("Factor", Source { workbook, sheet, area: Area::Cell(Coord::try_from_a1("B1")?) })?;
    grid.bind("Activity", Source { workbook, sheet, area: Area::Range {
        first: Coord::try_from_a1("A1")?, last: Coord::try_from_a1("A2")?, headings: vec![" Amount ".into()],
    } })?;
    grid.engine_mut().set_cell_formula("Overview", 1, 1, parse("=Factor*SUM(Activity[Amount])")?)?;
    grid.publish(workbook, 1, &[], |_, coord| Ok(LiteralValue::Int(i64::from(coord.row() * 2 + coord.col() + 1))))?;
    assert_eq!(grid.engine_mut().evaluate_cell("Overview", 1, 1)?, Some(LiteralValue::Number(8.0)));

    let mut reads = Vec::new();
    let last = Coord::try_from_a1("B1")?;
    let failed = grid.publish(workbook, 2, &[], |_, coord| {
        reads.push(coord);
        Ok(match coord == last {
            true => LiteralValue::Pending,
            false => LiteralValue::Number(5.0),
        })
    });
    assert_matches!(failed, Err(GridError::Read { at, source, .. }) if at == last && source.kind == ExcelErrorKind::Ref);
    assert_eq!(reads, [Coord::try_from_a1("A1")?, Coord::try_from_a1("A2")?, last]);
    assert_eq!(grid.engine_mut().evaluate_cell("Overview", 1, 1)?, Some(LiteralValue::Number(8.0)));

    let mut reads = 0;
    grid.publish(workbook, 2, &[], |_, _| {
        reads += 1;
        Ok(LiteralValue::Number(5.0))
    })?;
    assert_eq!(reads, 3);
    assert_eq!(grid.engine_mut().evaluate_cell("Overview", 1, 1)?, Some(LiteralValue::Number(50.0)));

    grid.bind("[17]Remote!B1", Source { workbook, sheet, area: Area::Cell(last) })?;
    grid.set_formula(&CellAddress { sheet: "Overview".into(), row: 2, column: 1 }, parse("=[17]Remote!B1")?)?;
    let mut late_reads = Vec::new();
    grid.publish(workbook, 2, &[], |_, coord| {
        late_reads.push(coord);
        Ok(LiteralValue::Number(5.0))
    })?;
    assert_eq!(late_reads, [last]);
    assert_eq!(grid.engine_mut().evaluate_cell("Overview", 2, 1)?, Some(LiteralValue::Number(5.0)));
    Ok(())
}

#[test]
fn source_geometry_and_materialization_budget_are_enforced_before_reading() -> Result<(), Failure> {
    let workbook = WorkbookId(Uuid::from_u128(17));
    let sheet = SheetId(Uuid::from_u128(9));
    let mut config = EvalConfig::default();
    config.evaluation_budgets.scratch.materialized_array_cells = Some(2);
    let mut grid = Grid::new(config);
    let first = Coord::try_from_a1("D8")?;
    let last = Coord::try_from_a1("F9")?;
    assert_matches!(grid.bind("Export", Source { workbook, sheet, area: Area::Range { first: last, last: first, headings: Vec::new() } }), Err(GridError::Bounds { .. }));
    assert_matches!(grid.bind("Export", Source { workbook, sheet, area: Area::Range { first, last, headings: vec!["Part".into()] } }), Err(GridError::Headings { width: 3, count: 1 }));
    assert_matches!(grid.bind("Export", Source { workbook, sheet, area: Area::Range { first, last, headings: vec!["Part".into(), " part ".into(), "Cost".into()] } }), Err(GridError::Heading(_)));
    grid.bind("Export", Source { workbook, sheet, area: Area::Range { first, last, headings: vec!["Part".into(), "Volume".into(), "Cost".into()] } })?;

    let mut reads = 0;
    let mut read = |_, _| {
        reads += 1;
        Ok(LiteralValue::Empty)
    };
    assert_matches!(grid.publish(workbook, 3, &[], &mut read), Err(GridError::Cells { count: 6, limit: 2, .. }));
    let field = FieldId(Uuid::from_u128(10));
    let items = Sheet::new("Items", [(field, Field::new("Unit", FieldKind::Text))]);
    let workspace = Workspace::new([(workbook, Workbook::new("Stock", [(sheet, items)]))])?;
    let empty = View::default().select(&workspace, sheet)?;
    grid.bind("Export", Source { workbook, sheet, area: Area::Range { first, last: first, headings: Vec::new() } })?;
    let selections = [("Orders", &empty), ("Archive", &empty)];
    assert_matches!(grid.publish(workbook, 3, &selections, read), Err(GridError::Cells { count: 3, limit: 2, .. }));
    assert_eq!(reads, 0);
    Ok(())
}

#[test]
fn rebinding_uses_new_identity_at_the_same_revision_and_unbinding_keeps_the_watermark() -> Result<(), Failure> {
    let old = Source { workbook: WorkbookId(Uuid::from_u128(15)), sheet: SheetId(Uuid::from_u128(27)), area: Area::Cell(Coord::try_from_a1("B3")?) };
    let new_cell = Coord::try_from_a1("A6")?;
    let new = Source { workbook: WorkbookId(Uuid::from_u128(18)), sheet: SheetId(Uuid::from_u128(27)), area: Area::Cell(new_cell) };
    let mut grid = Grid::new(EvalConfig::default());
    grid.bind("Rate", old.clone())?;
    grid.engine_mut().set_cell_formula("Revenue", 1, 1, parse("=Rate*10")?)?;
    grid.publish(old.workbook, 7, &[], |_, _| Ok(LiteralValue::Number(2.0)))?;
    assert_eq!(grid.engine_mut().evaluate_cell("Revenue", 1, 1)?, Some(LiteralValue::Number(20.0)));

    grid.bind("Rate", old.clone())?;
    let mut rereads = 0;
    grid.publish(old.workbook, 7, &[], |_, _| {
        rereads += 1;
        Ok(LiteralValue::Empty)
    })?;
    assert_eq!(rereads, 0);
    let range = Source { area: Area::Range { first: new_cell, last: new_cell, headings: Vec::new() }, ..new.clone() };
    assert_matches!(grid.bind("Rate", range), Err(GridError::SourceKind(symbol)) if symbol == "Rate");
    assert_eq!(grid.engine_mut().evaluate_cell("Revenue", 1, 1)?, Some(LiteralValue::Number(20.0)));

    grid.bind("Rate", new.clone())?;
    assert_matches!(grid.engine_mut().evaluate_cell("Revenue", 1, 1)?, Some(LiteralValue::Error(err)) if err.kind == ExcelErrorKind::Ref);
    grid.publish(new.workbook, 7, &[], |sheet, cell| {
        assert_eq!((sheet, cell), (new.sheet, new_cell));
        Ok(LiteralValue::Number(4.0))
    })?;
    assert_eq!(grid.engine_mut().evaluate_cell("Revenue", 1, 1)?, Some(LiteralValue::Number(40.0)));

    assert_eq!(grid.unbind("Rate")?, Some(new.clone()));
    assert_eq!(grid.unbind("Rate")?, None);
    assert_matches!(grid.engine_mut().evaluate_cell("Revenue", 1, 1)?, Some(LiteralValue::Error(err)) if err.kind == ExcelErrorKind::Ref);
    grid.disconnect(new.workbook, 8)?;
    grid.bind("Rate", new.clone())?;
    assert_matches!(grid.publish(new.workbook, 7, &[], |_, _| Ok(LiteralValue::Empty)), Err(GridError::Revision { revision: 7, published: 8, .. }));
    grid.publish(new.workbook, 9, &[], |_, _| Ok(LiteralValue::Number(6.0)))?;
    assert_eq!(grid.engine_mut().evaluate_cell("Revenue", 1, 1)?, Some(LiteralValue::Number(60.0)));
    Ok(())
}

#[test]
fn published_ranges_spill_and_keep_errors_and_prior_snapshots() -> Result<(), Failure> {
    let workbook = WorkbookId(Uuid::from_u128(104));
    let first = Coord::try_from_a1("A1")?;
    let second = Coord::try_from_a1("A2")?;
    let mut grid = Grid::new(EvalConfig::default());
    grid.bind("[1]Stock!A1:A2", Source {
        workbook,
        sheet: SheetId(Uuid::from_u128(206)),
        area: Area::Range { first, last: second, headings: Vec::new() },
    })?;
    grid.set_formula(&CellAddress { sheet: "Targets".into(), row: 3, column: 2 }, parse("=TRANSPOSE([1]Stock!A1:A2)")?)?;
    grid.publish(workbook, 1, &[], |_, at| Ok(LiteralValue::Int(i64::from(at.row() + 1))))?;
    grid.engine_mut().evaluate_all()?;
    let earlier = grid.engine().resolve_source_table("[1]Stock!A1:A2")?;
    assert_eq!(grid.engine().get_cell_value("Targets", 3, 2), Some(LiteralValue::Number(1.0)));
    assert_eq!(grid.engine().get_cell_value("Targets", 3, 3), Some(LiteralValue::Number(2.0)));

    let arrays = grid.publish(workbook, 2, &[], |_, _| Ok(LiteralValue::Array(vec![vec![LiteralValue::Pending]])));
    assert_matches!(arrays, Err(GridError::Read { at, source, .. }) if at == first && source.kind == ExcelErrorKind::Value);
    let cancelled = grid.publish(workbook, 2, &[], |_, _| Ok(LiteralValue::Error(ExcelErrorKind::Cancelled.into())));
    assert_matches!(cancelled, Err(GridError::Read { at, source, .. }) if at == first && source.kind == ExcelErrorKind::Cancelled);
    assert_eq!(grid.engine().get_cell_value("Targets", 3, 3), Some(LiteralValue::Number(2.0)));

    let published = std::thread::scope(|scope| {
        let read = scope.spawn(move || earlier.data_body().ok_or_else(|| ExcelError::from(ExcelErrorKind::Ref))?.get(1, 0));
        let publication = grid.publish(workbook, 2, &[], |_, at| Ok(match at == first {
            true => LiteralValue::Boolean(true),
            false => LiteralValue::Error(ExcelErrorKind::Na.into()),
        }));
        assert_matches!(read.join(), Ok(Ok(LiteralValue::Int(2))));
        publication
    });
    published?;
    grid.engine_mut().evaluate_all()?;
    assert_eq!(grid.engine().get_cell_value("Targets", 3, 2), Some(LiteralValue::Boolean(true)));
    assert_matches!(grid.engine().get_cell_value("Targets", 3, 3), Some(LiteralValue::Error(err)) if err.kind == ExcelErrorKind::Na);
    Ok(())
}

#[test]
fn external_range_intersection_refusal_keeps_the_previous_formula() -> Result<(), Failure> {
    let mut grid = Grid::new(EvalConfig::default());
    let at = CellAddress { sheet: "Summary".into(), row: 2, column: 1 };
    grid.set_formula(&at, parse("=2*3")?)?;
    ["=@[7]Prices!A1:A3", "=_xlfn.SINGLE([7]Prices!A1:A3)"].into_iter().try_for_each(|expression| {
        assert_matches!(grid.set_formula(&at, parse(expression)?), Err(err) if err.kind == ExcelErrorKind::NImpl);
        Ok::<_, Failure>(())
    })?;
    assert_eq!(grid.engine_mut().evaluate_cell(&at.sheet, at.row, at.column)?, Some(LiteralValue::Number(6.0)));
    Ok(())
}

#[test]
fn record_projection_recalculates_structured_formulas_in_primary_view_order() -> Result<(), Failure> {
    let workbook = WorkbookId(Uuid::from_u128(650));
    let sheet = SheetId(Uuid::from_u128(651));
    let quantity = FieldId(Uuid::from_u128(652));
    let tags = FieldId(Uuid::from_u128(653));
    let total = FieldId(Uuid::from_u128(654));
    let first = RecordId(Uuid::from_u128(655));
    let second = RecordId(Uuid::from_u128(656));
    let previous = FieldId(Uuid::from_u128(657));
    let text = |value: &str| LiteralValue::Text(value.to_owned());
    let orders = Sheet::new("Orders", [
        (quantity, Field::new("Quantity", FieldKind::Integer)),
        (tags, Field::new("Tags", FieldKind::MultiSelect(["Open".to_owned(), "Rush".to_owned()].into_iter().collect()))),
        (total, Field::new("Total", FieldKind::Formula(Formula { expression: "=Qty*2".to_owned(), bindings: BTreeMap::from([("qty".to_owned(), quantity)]) }))),
        (previous, Field::new("Previous", FieldKind::Link { sheet, many: false })),
    ]);
    let mut workspace = Workspace::new([(workbook, Workbook::new("Sales", [(sheet, orders)]))])?;
    workspace.edit(|edit| {
        edit.insert(sheet, first, [(quantity, LiteralValue::Int(4)), (tags, LiteralValue::Array(vec![vec![text("Open")], vec![text("Rush")]]))])?;
        edit.insert(sheet, second, [(quantity, LiteralValue::Int(8)), (tags, LiteralValue::Array(vec![vec![text("Rush")]]))])?;
        edit.set_links(second, previous, [first])?;
        Ok(())
    })?;
    let view = View {
        fields: Some(vec![total, quantity]),
        group: vec![GroupBy::Members(tags)],
        sort: vec![Sort { field: quantity, descending: true, blanks_first: false }],
        ..View::default()
    };
    let mut grid = Grid::new(EvalConfig::default());
    grid.bind("Factor", Source { workbook, sheet, area: Area::Cell(Coord::try_from_a1("A1")?) })?;
    grid.engine_mut().set_cell_formula("Summary", 1, 1, parse("=Factor*SUM(Orders[total])")?)?;
    grid.engine_mut().set_cell_formula("Summary", 2, 1, parse("=INDEX(Orders[Quantity],1,1)")?)?;
    grid.engine_mut().set_cell_formula("Summary", 3, 1, parse("=SUM(Archive[total])")?)?;
    let orders = view.select(&workspace, sheet)?;
    let archive = view.select_from(&workspace, sheet, [first])?;
    grid.publish(workbook, 1, &[("Orders", &orders), ("Archive", &archive)], |_, _| Ok(LiteralValue::Int(3)))?;
    let earlier = grid.engine().resolve_source_table("Orders")?;
    assert_eq!(earlier.columns(), ["Total", "Quantity"]);
    assert_eq!(earlier.data_height(), 2);
    assert_eq!(earlier.get_cell(0, "quantity")?, LiteralValue::Int(8));
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 1, 1)?, Some(LiteralValue::Number(72.0)));
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 2, 1)?, Some(LiteralValue::Number(8.0)));
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 3, 1)?, Some(LiteralValue::Number(8.0)));

    let linked = View { fields: Some(vec![total, quantity, previous]), ..view.clone() }.select_from(&workspace, sheet, [second])?;
    let revision = [("Archive", &orders), ("Orders", &linked)];
    let versions = |grid: &Grid| [grid.engine().source_scalar_version("Factor"), grid.engine().source_table_version("Orders"), grid.engine().source_table_version("Archive")];
    let mut reads = Vec::new();
    let mut factor = |source, at| {
        reads.push((source, at));
        Ok(LiteralValue::Int(5))
    };
    assert_matches!(grid.publish(workbook, 2, &revision[..1], &mut factor), Err(GridError::MissingSelection(symbol)) if symbol == "Orders");
    assert_matches!(grid.publish(workbook, 2, &[revision[0]; 2], &mut factor), Err(GridError::Symbol(symbol)) if symbol == "Archive");
    assert_matches!(grid.publish(workbook, 2, &revision, &mut factor),
        Err(GridError::Record { record, field, source }) if record == second && field == previous && source.kind == ExcelErrorKind::NImpl);
    assert_eq!(reads, [(sheet, Coord::try_from_a1("A1")?)]);
    assert_eq!(versions(&grid), [Some(1); 3]);
    assert_eq!(grid.engine().resolve_source_scalar("Factor")?, LiteralValue::Int(3));
    assert_eq!(grid.engine().resolve_source_table("Orders")?.columns(), ["Total", "Quantity"]);
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 1, 1)?, Some(LiteralValue::Number(72.0)));
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 3, 1)?, Some(LiteralValue::Number(8.0)));
    grid.publish_selection("Archive", 1, &archive)?;
    grid.publish_with(workbook, 2, &revision, |_, _| Ok(LiteralValue::Int(5)), |_, _, content| match content {
        Content::Links([target]) => Ok(workspace.value(*target, quantity).map_err(|_| ExcelErrorKind::Ref)?.clone()),
        _ => Err(ExcelErrorKind::Ref.into()),
    })?;
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 1, 1)?, Some(LiteralValue::Number(80.0)));
    assert_eq!(versions(&grid), [Some(2); 3]);
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 3, 1)?, Some(LiteralValue::Number(24.0)));
    assert_eq!(grid.engine().resolve_source_table("Orders")?.get_cell(0, "Previous")?, LiteralValue::Int(4));
    let ascending = View { sort: vec![Sort { field: quantity, descending: false, blanks_first: false }], ..view.clone() };
    grid.publish_selection("Orders", 2, &view.select(&workspace, sheet)?)?;
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 2, 1)?, Some(LiteralValue::Number(8.0)));
    grid.publish_selection("Orders", 2, &ascending.select(&workspace, sheet)?)?;
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 2, 1)?, Some(LiteralValue::Number(4.0)));

    let filtered = View {
        filter: Filter::Compare { field: quantity, comparison: Comparison::Less, value: LiteralValue::Int(8) },
        ..ascending
    };
    grid.publish_selection("Orders", 2, &filtered.select_from(&workspace, sheet, [first, second, first])?)?;
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 1, 1)?, Some(LiteralValue::Number(40.0)));
    assert_eq!(earlier.data_height(), 2);
    grid.publish_selection("Orders", 2, &view.select_from(&workspace, sheet, [])?)?;
    let empty = grid.engine().resolve_source_table("Orders")?;
    assert_eq!(empty.data_body().map(|body| body.dimensions()), Some((0, 2)));
    assert_eq!(empty.get_column("total")?.dimensions(), (0, 1));
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 1, 1)?, Some(LiteralValue::Number(0.0)));
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 3, 1)?, Some(LiteralValue::Number(24.0)));

    let reordered = View { fields: Some(vec![quantity, total]), ..view.clone() };
    grid.publish_selection("Orders", 2, &reordered.select_from(&workspace, sheet, [])?)?;
    assert_eq!(grid.engine().resolve_source_table("Orders")?.columns(), ["Quantity", "Total"]);
    assert_eq!(empty.columns(), ["Total", "Quantity"]);
    grid.publish_selection("Orders", 2, &reordered.select(&workspace, sheet)?)?;
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 1, 1)?, Some(LiteralValue::Number(120.0)));

    grid.disconnect(workbook, 4)?;
    assert_matches!(grid.engine().resolve_source_table("Orders"), Err(error) if error.kind == ExcelErrorKind::Ref);
    assert_matches!(grid.publish_selection("Orders", 4, &view.select(&workspace, sheet)?), Err(GridError::Revision { .. }));
    Ok(())
}

#[test]
fn record_projection_rejects_ambiguous_cells_and_can_retry_the_same_revision_with_a_renderer() -> Result<(), Failure> {
    let workbook = WorkbookId(Uuid::from_u128(670));
    let sheet = SheetId(Uuid::from_u128(671));
    let label = FieldId(Uuid::from_u128(672));
    let link = FieldId(Uuid::from_u128(673));
    let record = RecordId(Uuid::from_u128(674));
    let target = RecordId(Uuid::from_u128(675));
    let lookup = FieldId(Uuid::from_u128(676));
    let mut entries = Sheet::new("Entries", [
        (label, Field::new("Label", FieldKind::Text)),
        (link, Field::new("Related", FieldKind::Link { sheet, many: true })),
        (lookup, Field::new("Related labels", FieldKind::Lookup { relation: Link::Forward(link).into(), field: label })),
    ]);
    entries.primary = Some(label);
    let mut workspace = Workspace::new([(workbook, Workbook::new("Project", [(sheet, entries)]))])?;
    workspace.edit(|edit| {
        edit.insert(sheet, record, [(label, LiteralValue::Text("Quote".to_owned()))])?;
        edit.insert(sheet, target, [(label, LiteralValue::Text("Estimate".to_owned()))])?;
        edit.set_links(record, link, [target])?;
        Ok(())
    })?;
    let labels = View { fields: Some(vec![label]), ..View::default() };
    let links = View { fields: Some(vec![link, lookup]), ..View::default() };
    let selected = links.select_from(&workspace, sheet, [record])?;
    let mut grid = Grid::new(EvalConfig::default());
    grid.publish_selection("Entries", 1, &labels.select_from(&workspace, sheet, [record])?)?;
    assert_matches!(grid.publish_selection("Entries", 2, &selected),
        Err(GridError::Record { record: id, field, source }) if id == record && field == link && source.kind == ExcelErrorKind::NImpl);
    assert_matches!(grid.publish_selection_with("Entries", 2, &selected, |_, field, _| Ok(match field == lookup {
        true => LiteralValue::Array(Vec::new()),
        false => LiteralValue::Empty,
    })), Err(GridError::Record { field, source, .. }) if field == lookup && source.kind == ExcelErrorKind::Value);
    assert_eq!(grid.engine().resolve_source_table("Entries")?.get_cell(0, "Label")?, LiteralValue::Text("Quote".to_owned()));
    grid.publish_selection_with("Entries", 2, &selected, |id, field, content| {
        assert_eq!(id, record);
        match (field, content) {
            (field, Content::Links([target])) if field == link => Ok(workspace.label(*target).map_err(|error| ExcelError::new(ExcelErrorKind::Ref).with_message(error.to_string()))?
                .cloned().unwrap_or(LiteralValue::Empty)),
            (field, Content::Value(LiteralValue::Array(rows))) if field == lookup =>
                Ok(LiteralValue::Boolean(matches!(rows.as_slice(), [row] if matches!(row.as_slice(), [LiteralValue::Text(label)] if label == "Estimate")))),
            _ => Err(ExcelErrorKind::Ref.into()),
        }
    })?;
    let published = grid.engine().resolve_source_table("Entries")?;
    assert_eq!(published.get_cell(0, "Related")?, LiteralValue::Text("Estimate".to_owned()));
    assert_eq!(published.get_cell(0, "Related labels")?, LiteralValue::Boolean(true));

    grid.engine_mut().set_cell_formula("Summary", 1, 1, parse("=CONCAT(Entries[Related])")?)?;
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 1, 1)?, Some(LiteralValue::Text("Estimate".to_owned())));
    assert_matches!(grid.publish_selection("Entries", 2, &selected), Err(GridError::Record { field, .. }) if field == link);
    let mut rendered = Vec::new();
    grid.publish_selection_with("Entries", 2, &selected, |id, field, _| {
        rendered.push((id, field));
        Ok(match field == link {
            true => LiteralValue::Text("ESTIMATE".to_owned()),
            false => LiteralValue::Boolean(true),
        })
    })?;
    assert_eq!(rendered, [(record, link), (record, lookup)]);
    assert_eq!(grid.engine_mut().evaluate_cell("Summary", 1, 1)?, Some(LiteralValue::Text("ESTIMATE".to_owned())));
    assert_eq!(published.get_cell(0, "Related")?, LiteralValue::Text("Estimate".to_owned()));
    Ok(())
}

#[test]
fn identical_coordinate_sources_share_reads_without_sharing_headings() -> Result<(), Failure> {
    let workbook = WorkbookId(Uuid::from_u128(690));
    let sheet = SheetId(Uuid::from_u128(691));
    let first = Coord::try_from_a1("A1")?;
    let last = Coord::try_from_a1("A2")?;
    let mut grid = Grid::new(EvalConfig::default());
    for (symbol, heading) in [("Quotes", "Length"), ("Estimates", "Distance")] {
        grid.bind(symbol, Source { workbook, sheet, area: Area::Range { first, last, headings: vec![heading.to_owned()] } })?;
    }
    grid.bind("Factor", Source { workbook, sheet, area: Area::Cell(first) })?;
    grid.bind("Initial", Source { workbook, sheet, area: Area::Range { first, last: first, headings: vec!["Length".to_owned()] } })?;
    let mut reads = Vec::new();
    grid.publish(workbook, 1, &[], |_, at| {
        reads.push(at);
        Ok(LiteralValue::Int(i64::from(at.row() + 1)))
    })?;
    assert_eq!(reads, [first, last]);
    assert_eq!(grid.engine().resolve_source_table("Quotes")?.get_cell(1, "length")?, LiteralValue::Int(2));
    assert_eq!(grid.engine().resolve_source_table("Estimates")?.get_cell(1, "distance")?, LiteralValue::Int(2));
    assert_eq!(grid.engine().resolve_source_table("Initial")?.get_cell(0, "Length")?, LiteralValue::Int(1));
    assert_eq!(grid.engine().resolve_source_scalar("Factor")?, LiteralValue::Int(1));
    Ok(())
}
