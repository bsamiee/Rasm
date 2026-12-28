use core::assert_matches;

use chrono::DateTime;
use formualizer_common::{DateSystem, date_to_serial_for};
use rasm_workbooks::formulas::{Evaluation, Formula};
use formualizer_common::LiteralValue::{self, Empty, Int, Text};
use futures::executor::block_on;
use futures::stream;
use rasm_workbooks::{Field, FieldId, FieldKind, ModelError, RecordId, Sheet, SheetId, Workbook, WorkbookId, Workspace};
use uuid::Uuid;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

const INTAKE: SheetId = SheetId(Uuid::from_u128(1));
const CODE: FieldId = FieldId(Uuid::from_u128(2));
const NOTE: FieldId = FieldId(Uuid::from_u128(3));
const PLACED: FieldId = FieldId(Uuid::from_u128(4));
const RANK: FieldId = FieldId(Uuid::from_u128(5));

fn queue() -> Result<Workspace, ModelError> {
    let sheet = Sheet::new("Requests", [
        (CODE, Field { unique: true, required: true, ..Field::new("Code", FieldKind::Integer) }),
        (NOTE, Field { default: Some(Text("triage".into())), ..Field::new("Notes", FieldKind::Text) }),
        (RANK, Field { default: Some(Int(10)), ..Field::new("Rank", FieldKind::Integer) }),
        (PLACED, Field::new("Placed", FieldKind::Date)),
    ]);
    Workspace::new([(WorkbookId(Uuid::from_u128(6)), Workbook::new("Inbox", [(INTAKE, sheet)]))])
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn keyed_upserts_return_aligned_identities_and_distinguish_omit_clear_and_empty() -> Result<(), Failure> {
    let mut data = queue()?;
    let first = RecordId(Uuid::from_u128(7));
    let second = RecordId(Uuid::from_u128(8));
    let (ids, initial) = data.upsert(CODE, [[(CODE, Int(27))]], || first)?;
    assert_eq!(ids, [first]);
    assert!(initial.inserted.contains(&first));
    let edits = [
        vec![(CODE, LiteralValue::Number(32.0)), (NOTE, Text(String::new()))],
        vec![(CODE, Int(27)), (NOTE, Empty)],
    ];
    let mut allocations = 0;
    let (ids, changes) = data.upsert(CODE, edits, || {
        allocations += 1;
        second
    })?;
    assert_eq!(allocations, 1);
    assert_eq!(ids, [second, first]);
    assert!(changes.inserted.contains(&second));
    assert_eq!(data.value(first, NOTE)?, &Empty);
    assert_eq!(data.value(first, RANK)?, &Int(10));
    assert_eq!(data.value(second, NOTE)?, &Text(String::new()));
    assert_eq!(Workspace::try_from(data.snapshot())?.value(first, NOTE)?, &Empty);
    assert_eq!(data.find(CODE, Int(32))?, Some(second));

    let previous = data.snapshot();
    let duplicate = [[(CODE, Int(27))], [(CODE, LiteralValue::Number(27.0))]];
    assert_matches!(data.upsert(CODE, duplicate, || second), Err(ModelError::DuplicateKey { field: CODE, first: 0, row: 1 }));
    assert_matches!(data.upsert(CODE, [[(NOTE, Empty)]], || second), Err(ModelError::Key { field: CODE, row: 0 }));
    assert_matches!(data.upsert(NOTE, [[(CODE, Int(1))]], || second), Err(ModelError::NotUnique(NOTE)));
    assert_eq!(data.snapshot(), previous);
    Ok(())
}

#[test]
fn async_stream_publishes_exact_identifiers_once_and_conflicts_preserve_the_index() -> Result<(), Failure> {
    let mut data = queue()?;
    let stream = stream::try_unfold(0_u16, async |index| { Ok::<_, ModelError>((index < 256).then_some((index, index + 1))) });
    let start = 9_007_199_254_740_993_i64;
    let id = |offset| RecordId(Uuid::from_u128(u128::from(offset)));
    let receipt = block_on(data.ingest(stream, |draft, offset| draft.insert(INTAKE, id(offset), [(CODE, Int(start + i64::from(offset)))])))?;
    assert_eq!(receipt.inserted.len(), 256);
    assert_eq!(data.find(CODE, Int(start))?, Some(id(0)));
    assert_matches!(data.edit(|draft| draft.set(id(1), CODE, Int(start))), Err(ModelError::Conflict { field: CODE, .. }));
    assert_eq!(data.find(CODE, Int(start + 1))?, Some(id(1)));
    let noop = data.edit(|draft| {
        draft.set(id(1), RANK, Int(3))?;
        draft.set(id(1), RANK, Int(10))
    })?;
    assert!(noop.cells.is_empty());
    Ok(())
}

#[test]
fn failed_schema_change_leaves_existing_handles_and_values_usable() -> Result<(), Failure> {
    let mut data = queue()?;
    let id = RecordId(Uuid::from_u128(8));
    data.edit(|draft| draft.insert(INTAKE, id, [(CODE, Int(7))]))?;
    let previous = data.clone();
    let revision = data.revise(|snapshot| snapshot.books.values_mut().for_each(|book| {
        book.sheets[&INTAKE].fields[&RANK].kind = FieldKind::Text;
    }));
    assert_matches!(revision, Err(ModelError::Definition(RANK)));
    assert_eq!(data.snapshot(), previous.snapshot());
    Ok(())
}

#[test]
fn calculation_settings_follow_all_rows_through_edits_revisions_and_restoration() -> Result<(), Failure> {
    let clock = FieldId(Uuid::from_u128(11));
    let serial = FieldId(Uuid::from_u128(12));
    let first = RecordId(Uuid::from_u128(13));
    let second = RecordId(Uuid::from_u128(14));
    let calculated = |expression: &str| Field::new(expression, FieldKind::Formula(Formula { expression: expression.into(), bindings: Default::default() }));
    let mut data = queue()?;
    data.revise(|snapshot| {
        let fields = &mut snapshot.books[0].sheets[&INTAKE].fields;
        fields.insert(clock, calculated("=NOW()"));
        fields.insert(serial, calculated("=DATE(1970,1,1)+0"));
    })?;
    data.edit(|draft| draft.insert(INTAKE, first, [(CODE, Int(7))]))?;
    let evaluation = Evaluation { date_system: DateSystem::Excel1904, ..Evaluation::default() };
    let expected = date_to_serial_for(evaluation.date_system, &DateTime::UNIX_EPOCH.date_naive());
    data.edit_with(&evaluation, |draft| draft.insert(INTAKE, second, [(CODE, Int(8))]))?;
    data.edit(|draft| draft.set(second, RANK, Int(4)))?;
    let restored = Workspace::try_from(serde_json::from_slice::<rasm_workbooks::Snapshot>(&serde_json::to_vec(&data.snapshot())?)?)?;
    let mut revised = data.clone();
    revised.revise(|snapshot| snapshot.books[0].name.push_str(" (reviewed)"))?;
    for workspace in [data, restored, revised] {
        for record in [first, second] {
            for field in [clock, serial] {
                assert_eq!(workspace.value(record, field)?.as_serial_number(), Some(expected));
            }
        }
    }
    Ok(())
}
