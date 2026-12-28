use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;

use arrow_array::cast::AsArray as _;
use arrow_array::types::Int64Type;
use formualizer_common::LiteralValue::{self, Array, Int, Text};
use formualizer_eval::engine::EvalConfig;
use formualizer_eval::traits::SourceResolver as _;
use formualizer_parse::parser::parse;
use rasm_workbooks::arrow::{REVISION, batches};
use rasm_workbooks::formulas::{Compiled, Formula};
use rasm_workbooks::grid::Grid;
use rasm_workbooks::views::pivot::{AggregationError, Pivot};
use rasm_workbooks::views::{Comparison, Filter, GroupBy, Selection, Sort, View};
use rasm_workbooks::{Content, Field, FieldId, FieldKind, Link, ModelError, RecordId, Sheet, SheetId, Workbook, WorkbookId, Workspace};
use uuid::Uuid;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

const RUNS: SheetId = SheetId(Uuid::from_u128(1));
const PLANTS: SheetId = SheetId(Uuid::from_u128(2));
const PLANT: FieldId = FieldId(Uuid::from_u128(3));
const LINE: FieldId = FieldId(Uuid::from_u128(4));
const SHIFT: FieldId = FieldId(Uuid::from_u128(5));
const FLAGS: FieldId = FieldId(Uuid::from_u128(6));
const HOURS: FieldId = FieldId(Uuid::from_u128(7));
const EAST: RecordId = RecordId(Uuid::from_u128(8));
const WEST: RecordId = RecordId(Uuid::from_u128(9));
const RUN_IDS: [RecordId; 4] = [RecordId(Uuid::from_u128(10)), RecordId(Uuid::from_u128(11)), RecordId(Uuid::from_u128(12)), RecordId(Uuid::from_u128(13))];
const NAME: FieldId = FieldId(Uuid::from_u128(14));
const FEE: FieldId = FieldId(Uuid::from_u128(15));
const CHARGE: FieldId = FieldId(Uuid::from_u128(16));

fn text(value: &str) -> LiteralValue { Text(value.to_owned()) }

fn measure(expression: &str, field: FieldId) -> Result<Compiled, Failure> { Ok(Formula { expression: expression.to_owned(), bindings: [("Duration".to_owned(), field)].into() }.compile()?) }

fn factory() -> Result<Workspace, ModelError> {
    let runs = Sheet::new("Production runs", [
        (PLANT, Field::new("Plant", FieldKind::Link { sheet: PLANTS, many: false })),
        (LINE, Field::new("Line", FieldKind::Text)),
        (SHIFT, Field::new("Shift", FieldKind::Text)),
        (FLAGS, Field::new("Flags", FieldKind::MultiSelect(["Routine", "Urgent"].map(|key| (key.to_owned(), key.to_owned())).into()))),
        (HOURS, Field::new("Duration", FieldKind::Integer)),
        (CHARGE, Field::new("Charge", FieldKind::Lookup { relation: Link::Forward(PLANT).into(), field: FEE })),
    ]);
    let mut plants = Sheet::new("Plants", [(NAME, Field::new("Name", FieldKind::Text)), (FEE, Field::new("Setup fee", FieldKind::Integer))]);
    plants.primary = Some(NAME);
    let mut workspace =
        Workspace::new([(WorkbookId(Uuid::from_u128(1)), Workbook::new("Operations", [(RUNS, runs)])), (WorkbookId(Uuid::from_u128(2)), Workbook::new("Facilities", [(PLANTS, plants)]))])?;
    workspace.edit(|edit| {
        edit.insert(PLANTS, EAST, [(NAME, text("Assembly")), (FEE, Int(90))])?;
        edit.insert(PLANTS, WEST, [(NAME, text("Assembly")), (FEE, Int(10))])?;
        core::iter::zip(RUN_IDS, [
            (EAST, "A", "Day", &["Routine", "Urgent"][..], 8),
            (WEST, "A", "Night", &["Urgent"][..], 20),
            (EAST, "B", "Day", &["Routine"][..], 4),
            (EAST, "A", "Day", &["Routine"][..], 10),
        ])
        .try_for_each(|(id, (plant, line, shift, flags, hours))| {
            let flags = Array(flags.iter().map(|flag| vec![text(flag)]).collect());
            edit.insert(RUNS, id, [(LINE, text(line)), (SHIFT, text(shift)), (FLAGS, flags), (HOURS, Int(hours))])?;
            edit.link(id, PLANT, plant)
        })
    })?;
    Ok(workspace)
}

#[track_caller]
fn orders<'workspace>(grid: &mut Grid, revision: u64, selection: &Selection<'workspace>, sum: &Compiled, expected: &[(RecordId, i64, i64)]) -> Result<Pivot<'workspace>, Failure> {
    let pivot = selection.pivot(2, [("Setup", sum)])?;
    let total = &pivot.cells[&(0, 0)];
    grid.publish_selection("Orders", revision, selection)?;
    let table = grid.engine().resolve_source_table("Orders")?;
    let batch = batches(selection, NonZero::<usize>::MAX)?.next().transpose()?.ok_or(Location::caller())?;
    let schema = batch.schema_ref();
    assert_eq!(schema.metadata().get(REVISION), Some(&pivot.revision.to_string()));
    let headings = selection
        .fields
        .iter()
        .map(|&field| match field {
            CHARGE => "Charge",
            _ => "Duration",
        })
        .collect::<Vec<_>>();
    assert_eq!(table.columns(), headings);
    assert_eq!(schema.fields().iter().skip(1).map(|field| field.name().as_str()).collect::<Vec<_>>(), headings);
    let charges = batch.column_by_name("Charge").ok_or(Location::caller())?.as_primitive::<Int64Type>();
    let durations = batch.column_by_name("Duration").ok_or(Location::caller())?.as_primitive::<Int64Type>();
    let rows = batch
        .column(0)
        .as_fixed_size_binary()
        .iter()
        .zip(charges.iter())
        .zip(durations.iter())
        .map(|((id, charge), duration)| (id.and_then(<[u8]>::as_array::<16>).copied(), charge, duration))
        .collect::<Vec<_>>();
    assert_eq!(rows, expected.iter().map(|&(id, charge, hours)| (Some(id.0.into_bytes()), Some(charge), Some(hours))).collect::<Vec<_>>());
    assert_eq!(total.records, expected.iter().map(|&(id, ..)| id).collect::<Vec<_>>());
    let records = (0..table.data_height()).map(|row| Ok((table.get_cell(row, "Charge")?, table.get_cell(row, "Duration")?))).collect::<Result<Vec<_>, Failure>>()?;
    assert_eq!(records, expected.iter().map(|&(_, charge, hours)| (Int(charge), Int(hours))).collect::<Vec<_>>());
    let calculated = grid.engine_mut().evaluate_cell("Summary", 1, 1)?.ok_or(Location::caller())?;
    assert_eq!(calculated.as_serial_number(), total.values[0].as_serial_number());
    Ok(pivot)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn overlapping_work_orders_keep_distinct_charges_through_price_and_view_changes() -> Result<(), Failure> {
    let mut workspace = factory()?;
    let [east, west, ..] = RUN_IDS;
    let mut view = View {
        filter: Filter::Compare { field: FLAGS, comparison: Comparison::Contains, value: text("Urgent") },
        fields: Some(vec![CHARGE, HOURS]),
        group: vec![GroupBy::Value(LINE), GroupBy::Members(FLAGS), GroupBy::Members(PLANT)],
        sort: vec![Sort { field: CHARGE, descending: true, blanks_first: false }],
        ..View::default()
    };
    let sum = Formula { expression: "=SUM(Fees)".to_owned(), bindings: [("Fees".to_owned(), CHARGE)].into() }.compile()?;
    let share = Formula { expression: "=Part/Basis".to_owned(), bindings: [("Part".to_owned(), CHARGE), ("Basis".to_owned(), FEE)].into() }.compile()?;
    let mut grid = Grid::new(EvalConfig::default());
    grid.engine_mut().set_cell_formula("Summary", 1, 1, parse("=SUM(Orders[Charge])")?)?;
    let initial = orders(&mut grid, 1, &view.select(&workspace, RUNS)?, &sum, &[(east, 90, 8), (west, 10, 20)])?.with_measure("Share of line".to_owned(), |entry| {
        share.evaluate_with(&workspace.evaluation(), |field| match field {
            CHARGE => entry.cell.values[0].clone(),
            _ => entry.row_parent.unwrap_or(entry.grand_total).values[0].clone(),
        })
    });
    assert_eq!(initial.revision, workspace.revision());
    assert_eq!(initial.column_keys[1], [Content::Links(&[EAST])]);
    assert_eq!(initial.column_keys[2], [Content::Links(&[WEST])]);
    let line = text("A");
    let urgent = text("Urgent");
    let routine = text("Routine");
    let subtotals =
        initial.entries().filter(|entry| entry.column.is_empty()).map(|entry| (entry.row, entry.cell.values[0].as_serial_number(), entry.cell.values[1].as_serial_number())).collect::<Vec<_>>();
    assert_eq!(subtotals, [
        (&[][..], Some(100.0), Some(1.0)),
        (&[Content::Value(&line)][..], Some(100.0), Some(1.0)),
        (&[Content::Value(&line), Content::Value(&routine)][..], Some(90.0), Some(0.9)),
        (&[Content::Value(&line), Content::Value(&urgent)][..], Some(100.0), Some(1.0)),
    ]);
    let change = workspace.edit(|edit| edit.set(EAST, FEE, Int(5)))?;
    let repriced = orders(&mut grid, 2, &view.select(&workspace, RUNS)?, &sum, &[(west, 10, 20), (east, 5, 8)])?;
    assert_eq!(repriced.revision, change.after);
    assert_eq!(repriced.column_keys[1], [Content::Links(&[WEST])]);
    assert_eq!(repriced.cells[&(1, 0)].values[0].as_serial_number(), Some(15.0));
    view.sort[0].descending = false;
    view.fields = Some(vec![HOURS, CHARGE]);
    let reordered = orders(&mut grid, 2, &view.select(&workspace, RUNS)?, &sum, &[(east, 5, 8), (west, 10, 20)])?;
    assert_eq!(reordered.revision, repriced.revision);
    assert_eq!(reordered.column_keys[1], [Content::Links(&[EAST])]);
    view.filter = Filter::Linked { field: PLANT, record: Some(WEST) };
    let filtered = orders(&mut grid, 2, &view.select(&workspace, RUNS)?, &sum, &[(west, 10, 20)])?;
    assert_eq!(filtered.revision, repriced.revision);
    assert_eq!(filtered.cells[&(0, 0)].values[0].as_serial_number(), Some(10.0));
    Ok(())
}

#[test]
fn pivot_builds_sparse_outlines_and_recalculates_totals_over_unique_source_records() -> Result<(), Failure> {
    let workspace = factory()?;
    let view = View { group: vec![GroupBy::Members(PLANT), GroupBy::Value(LINE), GroupBy::Value(SHIFT), GroupBy::Members(FLAGS)], ..View::default() };
    let selection = view.select(&workspace, RUNS)?;
    let sum = measure("=SUM(Duration)", HOURS)?;
    let average = measure("=AVERAGE(Duration)", HOURS)?;
    let second = measure("=INDEX(Duration,2)", HOURS)?;
    let pivot = selection.pivot(2, [("Total hours", &sum), ("Mean hours", &average), ("Second run", &second)])?;
    assert_eq!(pivot.sheet, RUNS);
    assert_eq!(pivot.row_dimensions, [GroupBy::Members(PLANT), GroupBy::Value(LINE)]);
    assert_eq!(pivot.column_dimensions, [GroupBy::Value(SHIFT), GroupBy::Members(FLAGS)]);
    assert_eq!(pivot.measures, ["Total hours", "Mean hours", "Second run"]);
    assert_eq!(pivot.row_keys.iter().map(Vec::len).collect::<Vec<_>>(), [0, 1, 2, 2, 1, 2]);
    assert_eq!(pivot.column_keys.iter().map(Vec::len).collect::<Vec<_>>(), [0, 1, 2, 2, 1, 2]);
    assert_eq!(pivot.row_keys[1], [Content::Links(&[EAST])]);
    assert_eq!(pivot.row_keys[4], [Content::Links(&[WEST])]);
    let day = text("Day");
    let day_column = pivot.column_keys.get_index_of(&[Content::Value(&day)][..]).ok_or(Location::caller())?;
    assert!(!pivot.cells.contains_key(&(4, day_column)));
    let grand = &pivot.cells[&(0, 0)];
    assert_eq!(grand.records, RUN_IDS);
    assert_eq!(grand.values.iter().map(LiteralValue::as_serial_number).collect::<Vec<_>>(), [Some(42.0), Some(10.5), Some(20.0)]);
    let east_day = &pivot.cells[&(1, day_column)];
    assert_eq!(east_day.records, [RUN_IDS[0], RUN_IDS[2], RUN_IDS[3]]);
    assert_eq!(east_day.values.iter().map(LiteralValue::as_serial_number).collect::<Vec<_>>(), [Some(22.0), Some(22.0 / 3.0), Some(4.0)]);
    let routine = text("Routine");
    let line = text("A");
    let detail =
        pivot.entries().find(|entry| entry.row == [Content::Links(&[EAST]), Content::Value(&line)] && entry.column == [Content::Value(&day), Content::Value(&routine)]).ok_or(Location::caller())?;
    assert_eq!(detail.cell.records, [RUN_IDS[0], RUN_IDS[3]]);
    assert_eq!(detail.row_parent.ok_or(Location::caller())?.records, [RUN_IDS[0], RUN_IDS[2], RUN_IDS[3]]);
    assert_eq!(detail.column_parent.ok_or(Location::caller())?.records, [RUN_IDS[0], RUN_IDS[3]]);
    assert_eq!(detail.row_total.values[0].as_serial_number(), Some(18.0));
    assert_eq!(detail.column_total.values[0].as_serial_number(), Some(22.0));
    assert_eq!(serde_json::to_value(&pivot)?["cells"][0][0], serde_json::json!([0, 0]));
    Ok(())
}

#[test]
fn one_axis_outline_keeps_blank_and_empty_text_keys_distinct() -> Result<(), Failure> {
    let mut workspace = factory()?;
    workspace.edit(|edit| {
        edit.set(RUN_IDS[0], LINE, LiteralValue::Empty)?;
        edit.set(RUN_IDS[1], LINE, text(""))
    })?;
    let view = View { group: vec![GroupBy::Value(LINE)], ..View::default() };
    let pivot = view.select(&workspace, RUNS)?.pivot(1, [])?;
    let blank = pivot.row_keys.get_index_of(&[Content::Value(&LiteralValue::Empty)][..]).ok_or(Location::caller())?;
    let empty = pivot.row_keys.get_index_of(&[Content::Value(&text(""))][..]).ok_or(Location::caller())?;
    assert_eq!(pivot.cells[&(blank, 0)].records, [RUN_IDS[0]]);
    assert_eq!(pivot.cells[&(empty, 0)].records, [RUN_IDS[1]]);
    assert_matches!(&pivot.cells[&(0, 0)].values, deref!([]));
    Ok(())
}

#[test]
fn a_column_only_outline_distinguishes_no_members_blank_and_missing_links() -> Result<(), Failure> {
    let mut workspace = factory()?;
    let [first, second, ..] = RUN_IDS;
    let no_flags = Array(Vec::new());
    workspace.edit(|edit| {
        edit.set(first, FLAGS, no_flags.clone())?;
        edit.set(second, FLAGS, LiteralValue::Empty)?;
        edit.set_links(first, PLANT, [])
    })?;
    let view = View { group: vec![GroupBy::Members(FLAGS), GroupBy::Members(PLANT)], fields: Some(Vec::new()), ..View::default() };
    let sum = measure("=SUM(Duration)", HOURS)?;
    let pivot = view.select_from(&workspace, RUNS, [first, second, first])?.pivot(0, [("Hours", &sum)])?;
    let blank = Content::Value(&LiteralValue::Empty);
    let empty = Content::Value(&no_flags);
    assert_eq!(pivot.entries().map(|entry| (entry.row.len(), entry.column, entry.cell.values[0].as_serial_number())).collect::<Vec<_>>(), [
        (0, &[][..], Some(28.0)),
        (0, &[empty][..], Some(8.0)),
        (0, &[empty, Content::Links(&[])][..], Some(8.0)),
        (0, &[blank][..], Some(20.0)),
        (0, &[blank, Content::Links(&[WEST])][..], Some(20.0)),
    ]);
    Ok(())
}

#[test]
fn empty_pivots_keep_axes_and_bind_measures_without_manufacturing_cells() -> Result<(), Failure> {
    let workspace = factory()?;
    let view = View { group: vec![GroupBy::Value(LINE)], ..View::default() };
    let empty = view.select_from(&workspace, RUNS, [])?;
    let sum = measure("=SUM(Duration)", HOURS)?;
    let wrong_field = FieldId(Uuid::from_u128(806));
    let wrong = measure("=SUM(Duration)", wrong_field)?;
    let pivot = empty.pivot(1, [("Hours", &sum)])?;
    assert_eq!(pivot.row_keys.len(), 1);
    assert_eq!(pivot.column_keys.len(), 1);
    assert!(pivot.cells.is_empty());
    assert_matches!(pivot.entries().next(), None);
    assert_matches!(empty.pivot(2, [("Hours", &sum)]), Err(AggregationError::Axis { row_levels: 2, dimensions: 1 }));
    assert_matches!(empty.pivot(1, [("Broken", &wrong)]), Err(AggregationError::Model(ModelError::WrongField { sheet: RUNS, field })) if field == wrong_field);

    let ungrouped = View::default().select(&workspace, RUNS)?.pivot(0, [("Hours", &sum)])?;
    assert_eq!(ungrouped.cells.len(), 1);
    assert_eq!(ungrouped.cells[&(0, 0)].records, RUN_IDS);
    assert_eq!(ungrouped.cells[&(0, 0)].values[0].as_serial_number(), Some(42.0));
    let total = ungrouped.entries().next().ok_or(Location::caller())?;
    assert_matches!((total.row, total.column, total.row_parent, total.column_parent), ([], [], None, None));
    assert_eq!(total.row_total.records, total.column_total.records);
    assert_eq!(total.grand_total.records, RUN_IDS);
    Ok(())
}
