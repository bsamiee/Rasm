use core::assert_matches;
use core::panic::Location;

use formualizer_common::LiteralValue::{self, Array, Int, Text};
use rasm_workbooks::formulas::{Compiled, Formula};
use rasm_workbooks::views::pivot::PivotError;
use rasm_workbooks::views::{GroupBy, View};
use rasm_workbooks::{Content, Field, FieldId, FieldKind, ModelError, RecordId, Sheet, SheetId, Workbook, WorkbookId, Workspace};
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

fn text(value: &str) -> LiteralValue { Text(value.to_owned()) }

fn measure(expression: &str, field: FieldId) -> Result<Compiled, Failure> {
    Ok(Formula { expression: expression.to_owned(), bindings: [("Duration".to_owned(), field)].into() }.compile()?)
}

fn factory() -> Result<Workspace, ModelError> {
    let runs = Sheet::new("Production runs", [
        (PLANT, Field::new("Plant", FieldKind::Link { sheet: PLANTS, many: false })),
        (LINE, Field::new("Line", FieldKind::Text)),
        (SHIFT, Field::new("Shift", FieldKind::Text)),
        (FLAGS, Field::new("Flags", FieldKind::MultiSelect(["Routine".to_owned(), "Urgent".to_owned()].into()))),
        (HOURS, Field::new("Duration", FieldKind::Integer)),
    ]);
    let mut workspace = Workspace::new([(WorkbookId(Uuid::from_u128(1)), Workbook::new("Operations", [(RUNS, runs), (PLANTS, Sheet::new("Plants", []))]))])?;
    workspace.edit(|edit| {
        edit.insert(PLANTS, EAST, [])?;
        edit.insert(PLANTS, WEST, [])?;
        RUN_IDS.into_iter().zip([
            (EAST, "A", "Day", &["Routine", "Urgent"][..], 8),
            (WEST, "A", "Night", &["Urgent"][..], 20),
            (EAST, "B", "Day", &["Routine"][..], 4),
            (EAST, "A", "Day", &["Routine"][..], 10),
        ]).try_for_each(|(id, (plant, line, shift, flags, hours))| {
            let flags = Array(flags.iter().map(|flag| vec![text(flag)]).collect());
            edit.insert(RUNS, id, [(LINE, text(line)), (SHIFT, text(shift)), (FLAGS, flags), (HOURS, Int(hours))])?;
            edit.link(id, PLANT, plant)
        })
    })?;
    Ok(workspace)
}

// --- [TESTS] ---------------------------------------------------------------------------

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
    assert!(pivot.cells[&(0, 0)].values.is_empty());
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
    assert_matches!(empty.pivot(2, [("Hours", &sum)]), Err(PivotError::Axis { row_levels: 2, dimensions: 1 }));
    assert_matches!(empty.pivot(1, [("Broken", &wrong)]), Err(PivotError::Model(ModelError::WrongField { sheet: RUNS, field })) if field == wrong_field);

    let ungrouped = View::default().select(&workspace, RUNS)?.pivot(0, [("Hours", &sum)])?;
    assert_eq!(ungrouped.cells.len(), 1);
    assert_eq!(ungrouped.cells[&(0, 0)].records, RUN_IDS);
    assert_eq!(ungrouped.cells[&(0, 0)].values[0].as_serial_number(), Some(42.0));
    Ok(())
}
