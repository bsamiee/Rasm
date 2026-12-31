use core::assert_matches;
use core::panic::Location;

use formualizer_common::LiteralValue;
use rasm_workbooks::formulas::Formula;
use rasm_workbooks::{Field, FieldId, FieldKind, Link, ModelError, RecordId, Relation, Sheet, SheetId, Workbook, WorkbookId, Workspace};
use uuid::Uuid;

use crate::errors::Failure;
use crate::fixtures::{roundtrip, text};
use crate::ids;

// --- [FIXTURES] ------------------------------------------------------------------------

ids!(SheetId, 1, JOBS, SITES);
ids!(WorkbookId, 3, BILLING);
ids!(FieldId, 5, TITLE, SITE, SITE_NAMES, HOURS, HOURLY, COST, TOTAL, COUNT);
ids!(RecordId, 13, NORTH, SOUTH, DESIGN, REVIEW);

fn appointments() -> Result<Workspace, ModelError> {
    const DIRECTORY: WorkbookId = WorkbookId(Uuid::from_u128(4));

    let costing = Formula::new("=Hours*Rate", [("Hours", HOURS), ("Rate", HOURLY)]);
    let assigned = Relation::from(Link::Reverse(SITE));
    let sum = Formula::new("=SUM(Costs)", [("Costs", COST)]);
    let jobs = Sheet::new("Work", [
        (SITE, Field::new("Location", FieldKind::Link { sheet: SITES, many: false })),
        (SITE_NAMES, Field::new("Names", FieldKind::Lookup { relation: Link::Forward(SITE).into(), field: TITLE })),
        (HOURS, Field { required: true, ..Field::new("Duration", FieldKind::Number) }),
        (HOURLY, Field { default: Some(LiteralValue::Int(30)), ..Field::new("Rate", FieldKind::Number) }),
        (COST, Field::new("Estimate", FieldKind::Formula(costing))),
    ]);
    let sites = Sheet::new("Work", [
        (TITLE, Field::new("Site", FieldKind::Text)),
        (COUNT, Field::new("Jobs", FieldKind::Count(assigned.clone()))),
        (TOTAL, Field::new("Work", FieldKind::Rollup { relation: assigned, formula: sum })),
    ]);
    let mut data = Workspace::new([(BILLING, Workbook::new("Billing", [(JOBS, jobs)])), (DIRECTORY, Workbook::new("Locations", [(SITES, sites)]))])?;
    data.edit(|draft| {
        draft.insert(JOBS, DESIGN, [(HOURS, LiteralValue::Int(3))])?;
        draft.insert(JOBS, REVIEW, [(HOURS, LiteralValue::Int(2))])?;
        draft.link(DESIGN, SITE, NORTH)?;
        draft.link(REVIEW, SITE, NORTH)?;
        [NORTH, SOUTH].into_iter().try_for_each(|site| draft.insert(SITES, site, [(TITLE, text("Shared label"))]))
    })?;
    Ok(data)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn relinking_uses_old_and_new_endpoints_and_updates_only_affected_rows() -> Result<(), Failure> {
    let mut data = appointments()?;
    let first = data.clone();
    assert_eq!(data.value(NORTH, TOTAL)?.as_serial_number(), Some(150.0));
    assert_eq!(data.value(SOUTH, TOTAL)?.as_serial_number(), Some(0.0));
    assert_eq!(data.value(NORTH, COUNT)?, &LiteralValue::Int(2));

    let changes = data.edit(|draft| {
        draft.set_links(DESIGN, SITE, [SOUTH])?;
        draft.set(DESIGN, HOURS, LiteralValue::Int(4))?;
        draft.set(SOUTH, TITLE, text("Southern"))
    })?;
    assert_eq!(changes.cells.get(&COST).ok_or(Location::caller())?.iter().copied().collect::<Vec<_>>(), [DESIGN]);
    assert_eq!(changes.cells.get(&TOTAL).ok_or(Location::caller())?.len(), 2);
    assert_eq!(data.value(NORTH, TOTAL)?.as_serial_number(), Some(60.0));
    assert_eq!(data.value(SOUTH, TOTAL)?.as_serial_number(), Some(120.0));
    assert_eq!(data.value(DESIGN, SITE_NAMES)?, &text("Southern"));
    assert_eq!(data.related(NORTH, &Link::Reverse(SITE).into())?, [REVIEW]);
    assert_eq!(first.value(NORTH, TOTAL)?.as_serial_number(), Some(150.0));
    assert_eq!(first.related(SOUTH, &Link::Reverse(SITE).into())?, []);

    let deleted = data.edit(|draft| draft.remove(SOUTH))?;
    assert!(deleted.removed.contains(&SOUTH));
    assert_eq!(data.related(DESIGN, &Link::Forward(SITE).into())?, []);
    assert_eq!(data.value_if_present(DESIGN, SITE_NAMES)?, None);
    assert_eq!(data.value(DESIGN, SITE_NAMES)?, &LiteralValue::Empty);
    Ok(())
}

#[test]
fn snapshot_roundtrip_rebinds_renamed_and_reordered_schema_without_persisting_derived_cells() -> Result<(), Failure> {
    let data = appointments()?;
    let mut snapshot = roundtrip(&data.snapshot())?;
    assert!(!snapshot.records[&DESIGN].values.contains_key(&COST));
    let jobs = &mut snapshot.books[&BILLING].sheets[&JOBS];
    jobs.fields[&HOURS].name = "Logged hours".into();
    jobs.fields.move_index(0, 2);
    snapshot.records.move_index(0, 1);
    let mut restored = Workspace::try_from(snapshot)?;
    restored.edit(|draft| draft.set(DESIGN, HOURS, LiteralValue::Int(10)))?;
    assert_eq!(restored.value(NORTH, TOTAL)?.as_serial_number(), Some(360.0));
    assert_eq!(restored.rows(JOBS)?.collect::<Vec<_>>(), [REVIEW, DESIGN]);
    assert_eq!(restored.field(JOBS, HOURS)?.name, "Logged hours");
    Ok(())
}

#[test]
fn computed_cycles_are_rejected_without_restricting_real_relationship_cycles() -> Result<(), Failure> {
    let data = appointments()?;
    let mut snapshot = data.snapshot();
    snapshot.books[&BILLING].sheets[&JOBS].fields[&COST].kind = FieldKind::Lookup { relation: Link::Forward(SITE).into(), field: TOTAL };
    assert_matches!(Workspace::try_from(snapshot), Err(ModelError::Cycle(fields)) if fields.contains(&COST) && fields.contains(&TOTAL));
    Ok(())
}

#[test]
fn invalid_late_mutations_leave_indexes_formulas_and_records_intact() -> Result<(), Failure> {
    let mut data = appointments()?;
    let before = data.snapshot();
    let result = data.edit(|draft| {
        draft.set(DESIGN, HOURS, LiteralValue::Int(9))?;
        draft.link(REVIEW, SITE, SOUTH)
    });
    assert_matches!(result, Err(ModelError::Cell { record: REVIEW, field: SITE, reason: rasm_workbooks::CellViolation::Cardinality }));
    assert_eq!(data.snapshot(), before);
    assert_eq!(data.value(NORTH, TOTAL)?.as_serial_number(), Some(150.0));
    assert_matches!(data.edit(|draft| draft.set(DESIGN, COST, LiteralValue::Int(1))), Err(ModelError::Field { field: COST, reason: rasm_workbooks::FieldViolation::Computed }));
    assert_matches!(data.edit(|draft| draft.set_links(DESIGN, SITE, [REVIEW])), Err(ModelError::WrongSheet { record: REVIEW, sheet: SITES, .. }));
    assert_matches!(data.edit(|draft| draft.set(REVIEW, HOURS, LiteralValue::Empty)), Err(ModelError::Cell { record: REVIEW, field: HOURS, reason: rasm_workbooks::CellViolation::Required }));
    assert_eq!(data.snapshot(), before);
    Ok(())
}
