use core::panic::Location;

use formualizer_common::LiteralValue::{Int, Text};
use rasm_workbooks::formulas::Formula;
use rasm_workbooks::views::live::{Delta, Placement};
use rasm_workbooks::views::{Comparison, Filter, GroupBy, Sort, View};
use rasm_workbooks::{Field, FieldId, FieldKind, Link, ModelError, RecordId, Sheet, SheetId, Workbook, WorkbookId, Workspace};
use uuid::Uuid;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

const PORTFOLIO: WorkbookId = WorkbookId(Uuid::from_u128(1));
const REPORTS: WorkbookId = WorkbookId(Uuid::from_u128(2));
const PROJECTS: SheetId = SheetId(Uuid::from_u128(3));
const INCIDENTS: SheetId = SheetId(Uuid::from_u128(4));
const NAME: FieldId = FieldId(Uuid::from_u128(5));
const NOTES: FieldId = FieldId(Uuid::from_u128(6));
const PROJECT: FieldId = FieldId(Uuid::from_u128(7));
const COUNT: FieldId = FieldId(Uuid::from_u128(8));
const NORTH: RecordId = RecordId(Uuid::from_u128(9));
const EAST: RecordId = RecordId(Uuid::from_u128(10));
const WEST: RecordId = RecordId(Uuid::from_u128(11));
const SOUTH: RecordId = RecordId(Uuid::from_u128(12));
const FIRST: RecordId = RecordId(Uuid::from_u128(13));
const SECOND: RecordId = RecordId(Uuid::from_u128(14));
const THIRD: RecordId = RecordId(Uuid::from_u128(15));
const SEVERITY: FieldId = FieldId(Uuid::from_u128(17));

fn workspace() -> Result<Workspace, ModelError> {
    let count = FieldKind::Rollup {
        relation: Link::Reverse(PROJECT).into(),
        formula: Formula { expression: "=SUM(Severity)".into(), bindings: [("Severity".to_owned(), SEVERITY)].into() },
    };
    let projects = Sheet::new("Projects", [
        (NAME, Field::new("Project", FieldKind::Text)),
        (NOTES, Field::new("Notes", FieldKind::Text)),
        (COUNT, Field::new("Total severity", count)),
    ]);
    let incidents = Sheet::new("Incidents", [
        (PROJECT, Field::new("Project", FieldKind::Link { sheet: PROJECTS, many: false })),
        (SEVERITY, Field::new("Severity", FieldKind::Integer)),
    ]);
    let mut workspace = Workspace::new([
        (PORTFOLIO, Workbook::new("Portfolio", [(PROJECTS, projects)])),
        (REPORTS, Workbook::new("Risk register", [(INCIDENTS, incidents)])),
    ])?;
    workspace.edit(|edit| {
        [(NORTH, "North"), (EAST, "East"), (WEST, "West"), (SOUTH, "South")].into_iter()
            .try_for_each(|(id, name)| edit.insert(PROJECTS, id, [(NAME, Text(name.to_owned()))]))?;
        [(FIRST, NORTH), (SECOND, NORTH), (THIRD, EAST)].into_iter().try_for_each(|(id, project)| {
            edit.insert(INCIDENTS, id, [(SEVERITY, Int(1))])?;
            edit.link(id, PROJECT, project)
        })
    })?;
    Ok(workspace)
}

fn place(rows: &mut Vec<RecordId>, delta: &Delta) -> Result<(), Failure> {
    rows.retain(|id| !delta.removed.contains(id) && !delta.placements.iter().any(|placement| placement.record == *id));
    delta.placements.iter().try_for_each(|placement| {
        let at = match placement.before {
            Some(before) => rows.iter().position(|&id| id == before).ok_or(Failure::Missing(Location::caller()))?,
            None => rows.len(),
        };
        rows.insert(at, placement.record);
        Ok(())
    })
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn live_filter_and_sort_follow_computed_changes_in_another_workbook() -> Result<(), Failure> {
    let mut data = workspace()?;
    let view = View {
        filter: Filter::Compare { field: COUNT, comparison: Comparison::Greater, value: Int(0) },
        sort: vec![Sort { field: COUNT, descending: true, blanks_first: false }],
        group: vec![GroupBy::Value(COUNT)],
        fields: Some(vec![NAME, COUNT]),
        ..View::default()
    };
    let mut live = view.live(&data, PROJECTS)?;
    let mut displayed = live.rows().collect::<Vec<_>>();
    assert_eq!(displayed, [NORTH, EAST]);
    assert_eq!(live.fields(), [NAME, COUNT]);

    let hidden = data.edit(|edit| edit.set(NORTH, NOTES, Text("Ongoing investigation".into())))?;
    assert_eq!(live.update(&data, &hidden)?, Delta::default());

    let changes = data.edit(|edit| edit.set_links(SECOND, PROJECT, [WEST]))?;
    let delta = live.update(&data, &changes)?;
    assert!(delta.removed.is_empty());
    assert_eq!(delta.edited.iter().copied().collect::<Vec<_>>(), [NORTH]);
    assert_eq!(delta.placements, [Placement { record: WEST, before: None, inserted: true }]);
    place(&mut displayed, &delta)?;
    assert_eq!(displayed, [NORTH, EAST, WEST]);

    let changes = data.edit(|edit| edit.set_links(THIRD, PROJECT, [WEST]))?;
    let delta = live.update(&data, &changes)?;
    assert_eq!(delta.removed.iter().copied().collect::<Vec<_>>(), [EAST]);
    assert_eq!(delta.edited.iter().copied().collect::<Vec<_>>(), [WEST]);
    assert_eq!(delta.placements, [Placement { record: WEST, before: Some(NORTH), inserted: false }]);
    place(&mut displayed, &delta)?;
    assert_eq!(displayed, [WEST, NORTH]);
    let selected = live.selection()?;
    assert_eq!(selected.rows, displayed);
    assert_eq!(selected.groups.values().map(Vec::as_slice).collect::<Vec<_>>(), [&[WEST][..], &[NORTH][..]]);
    assert_eq!(live.update(&data, &changes)?, Delta::default());
    Ok(())
}

#[test]
fn manual_order_and_schema_changes_rebind_with_stable_anchors() -> Result<(), Failure> {
    let mut data = workspace()?;
    let view = View { fields: Some(vec![NAME]), ..View::default() };
    let mut live = view.live(&data, PROJECTS)?;
    let mut displayed = live.rows().collect::<Vec<_>>();
    let arrived = RecordId(Uuid::from_u128(16));
    let changes = data.edit(|edit| {
        edit.remove(WEST)?;
        edit.insert(PROJECTS, arrived, [(NAME, Text("Central".into()))])?;
        edit.move_to(SOUTH, 0)?;
        edit.move_to(arrived, 1)
    })?;
    let delta = live.update(&data, &changes)?;
    assert_eq!(delta.removed.iter().copied().collect::<Vec<_>>(), [WEST]);
    assert_eq!(delta.placements, [
        Placement { record: arrived, before: Some(NORTH), inserted: true },
        Placement { record: SOUTH, before: Some(arrived), inserted: false },
    ]);
    place(&mut displayed, &delta)?;
    assert_eq!(displayed, [SOUTH, arrived, NORTH, EAST]);

    data.revise(|snapshot| snapshot.books[&PORTFOLIO].sheets[&PROJECTS].fields[&NAME].name = "Reporting project".into())?;
    let rebound = live.update(&data, &changes)?;
    assert!(rebound.fields_changed);
    assert!(rebound.removed.is_empty());
    assert!(rebound.placements.is_empty());
    assert_eq!(live.fields(), [NAME]);
    assert_eq!(live.rows().collect::<Vec<_>>(), displayed);
    Ok(())
}

#[test]
fn missed_and_unrelated_change_receipts_use_the_current_workspace() -> Result<(), Failure> {
    let mut data = workspace()?;
    let mut fork = data.clone();
    let view = View {
        filter: Filter::Compare { field: NAME, comparison: Comparison::StartsWith, value: Text("S".into()) },
        fields: Some(vec![NAME]),
        ..View::default()
    };
    let mut live = view.live(&data, PROJECTS)?;
    data.edit(|edit| edit.set(NORTH, NAME, Text("Southwest".into())))?;
    let unrelated = fork.edit(|edit| edit.set(EAST, NAME, Text("Southeast".into())))?;
    let delta = live.update(&data, &unrelated)?;
    assert_eq!(delta.placements, [Placement { record: NORTH, before: Some(SOUTH), inserted: true }]);
    assert_eq!(live.rows().collect::<Vec<_>>(), [NORTH, SOUTH]);

    data.edit(|edit| edit.set(SOUTH, NAME, Text("Central".into())))?;
    let latest = data.edit(|edit| edit.set(NORTH, NAME, Text("Southwest revised".into())))?;
    let delta = live.update(&data, &latest)?;
    assert_eq!(delta.removed.iter().copied().collect::<Vec<_>>(), [SOUTH]);
    assert_eq!(delta.edited.iter().copied().collect::<Vec<_>>(), [NORTH]);
    assert_eq!(live.rows().collect::<Vec<_>>(), [NORTH]);
    Ok(())
}
