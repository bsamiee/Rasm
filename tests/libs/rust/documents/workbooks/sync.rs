use core::cell::Cell;
use core::{assert_matches, iter};

use formualizer_common::LiteralValue;
use indexmap::{IndexMap, IndexSet};
use rasm_workbooks::formulas::Formula;
use rasm_workbooks::sync::{Change, Departure, Member, Refresh, RefreshError, Source};
use rasm_workbooks::views::View;
use rasm_workbooks::views::live::{Delta, Placement};
use rasm_workbooks::{Changes, Field, FieldId, FieldKind, ModelError, Record, RecordId, Sheet, SheetId, Snapshot, Workbook, WorkbookId, WorkbooksError, Workspace};
use uuid::Uuid;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

const INVENTORY: SheetId = SheetId(Uuid::from_u128(1));
const PEOPLE: SheetId = SheetId(Uuid::from_u128(2));
const QUANTITY: FieldId = FieldId(Uuid::from_u128(3));
const NOTE: FieldId = FieldId(Uuid::from_u128(4));
const CONTACT: FieldId = FieldId(Uuid::from_u128(5));
const NAME: FieldId = FieldId(Uuid::from_u128(6));
const MANUAL: RecordId = RecordId(Uuid::from_u128(7));
const PERSON: RecordId = RecordId(Uuid::from_u128(8));

fn inventory() -> Result<Workspace, Failure> {
    let mut workspace = Workspace::new([(
        WorkbookId(Uuid::from_u128(9)),
        Workbook::new("Stock", [
            (
                INVENTORY,
                Sheet::new("Items", [
                    (QUANTITY, Field::new("Quantity", FieldKind::Integer)),
                    (NOTE, Field::new("Review note", FieldKind::Text)),
                    (CONTACT, Field::new("Contact", FieldKind::Link { sheet: PEOPLE, many: false })),
                ]),
            ),
            (PEOPLE, Sheet::new("People", [(NAME, Field::new("Name", FieldKind::Text))])),
        ]),
    )])?;
    workspace.edit(|draft| {
        draft.insert(INVENTORY, MANUAL, [(QUANTITY, LiteralValue::Int(7))])?;
        draft.insert(PEOPLE, PERSON, [(NAME, LiteralValue::Text("Jordan".to_owned()))])
    })?;
    Ok(workspace)
}

fn quantity<K>(key: K, value: LiteralValue) -> Change<K> { Change::Merge { key, record: Record { sheet: INVENTORY, values: IndexMap::from([(QUANTITY, value)]), links: IndexMap::new() } } }

fn contact<K>(key: K, targets: Vec<RecordId>) -> Change<K> { Change::Merge { key, record: Record { sheet: INVENTORY, values: IndexMap::new(), links: IndexMap::from([(CONTACT, targets)]) } } }

#[derive(serde::Deserialize)]
enum Observation {
    Quantity,
    Contact,
    ClearContact,
    Leave,
    Delete,
}

fn observations(input: &[u8]) -> impl Iterator<Item = Result<Change<String>, Failure>> + '_ {
    csv::Reader::from_reader(input).into_deserialize::<(String, Observation, Option<i64>)>().map(|row| {
        let (key, observation, count) = row.map_err(WorkbooksError::from)?;
        Ok(match observation {
            Observation::Quantity => quantity(key, count.map_or(LiteralValue::Empty, LiteralValue::Int)),
            Observation::Contact => contact(key, vec![PERSON]),
            Observation::ClearContact => contact(key, Vec::new()),
            Observation::Leave => Change::Depart { key, action: Departure::Leave },
            Observation::Delete => Change::Depart { key, action: Departure::Delete },
        })
    })
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn scoped_refresh_keeps_ids_and_local_fields_through_departure_and_return() -> Result<(), Failure> {
    let mut workspace = inventory()?;
    let mut source = Source::new(Uuid::from_u128(10), INVENTORY, [QUANTITY, CONTACT]);
    let [west, north, east] = [1, 2, 3].map(|region| (region, "frame".to_owned()));
    let [west_id, north_id, east_id] = [11, 12, 13].map(|value| RecordId(Uuid::from_u128(value)));

    let initial = source.refresh(
        &mut workspace,
        Refresh::Complete { previous: None, position: 1, absent: Departure::Leave },
        [quantity(west.clone(), LiteralValue::Int(5)), quantity(north.clone(), LiteralValue::Int(9))].map(Ok::<_, Failure>),
        |(region, _)| [west_id, north_id][region - 1],
    )?;
    assert!(initial.inserted.iter().copied().eq([west_id, north_id]));
    workspace.edit(|draft| {
        draft.set(west_id, NOTE, LiteralValue::Text("Inspect next week".to_owned()))?;
        draft.set_links(west_id, CONTACT, [PERSON])
    })?;

    let patch = source.refresh(
        &mut workspace,
        Refresh::Partial { previous: Some(1), position: 2 },
        [quantity(east.clone(), LiteralValue::Int(31)), quantity(west.clone(), LiteralValue::Empty)].map(Ok::<_, Failure>),
        |_| east_id,
    )?;
    assert_eq!(source.member(&north), Some(Member::Present(north_id)));
    assert_eq!(workspace.value(west_id, QUANTITY)?, &LiteralValue::Empty);
    assert_eq!(workspace.record(west_id)?.links[&CONTACT], [PERSON]);
    assert!(patch.removed.is_empty());

    source
        .refresh(&mut workspace, Refresh::Complete { previous: Some(2), position: 3, absent: Departure::Leave }, [quantity(north.clone(), LiteralValue::Int(11))].map(Ok::<_, Failure>), |_| MANUAL)?;
    assert_eq!(source.member(&west), Some(Member::Left(west_id)));
    assert_eq!(source.member(&east), Some(Member::Left(east_id)));

    let persisted = serde_json::to_vec(&(workspace.snapshot(), &source))?;
    let (snapshot, mut resumed): (Snapshot, Source<(usize, String), u64>) = crate::fixtures::decode(&persisted)?;
    let mut restored = Workspace::try_from(snapshot)?;
    assert_eq!(serde_json::to_vec(&(restored.snapshot(), &resumed))?, persisted);
    assert!(resumed.fields().eq([QUANTITY, CONTACT]));
    assert_eq!(resumed.sheet(), INVENTORY);
    assert_eq!(resumed.position(), Some(&3));
    let refreshed = resumed.refresh(
        &mut restored,
        Refresh::Complete { previous: Some(3), position: 4, absent: Departure::Delete },
        [quantity(west.clone(), LiteralValue::Int(18))].map(Ok::<_, Failure>),
        |_| MANUAL,
    )?;
    assert!(refreshed.inserted.is_empty());
    assert!(refreshed.removed.iter().copied().eq([north_id]));
    assert_eq!(resumed.member(&west), Some(Member::Present(west_id)));
    assert_eq!(resumed.member(&north), None);
    assert_eq!(resumed.member(&east), Some(Member::Left(east_id)));
    assert_eq!(restored.value(west_id, NOTE)?, &LiteralValue::Text("Inspect next week".to_owned()));
    assert_eq!(restored.record(west_id)?.links[&CONTACT], [PERSON]);
    assert_eq!(restored.value(east_id, QUANTITY)?, &LiteralValue::Int(31));
    assert_eq!(restored.value(MANUAL, QUANTITY)?, &LiteralValue::Int(7));
    Ok(())
}

#[test]
fn source_and_workspace_stay_at_same_revision_on_a_late_error() -> Result<(), Failure> {
    let mut workspace = inventory()?;
    let mut source = Source::new(Uuid::from_u128(10), INVENTORY, [QUANTITY]);
    let id = RecordId(Uuid::from_u128(11));
    source.refresh(&mut workspace, Refresh::Partial { previous: None, position: 1 }, [Ok::<_, Failure>(quantity("A", LiteralValue::Int(5)))], |_| id)?;
    let snapshot = workspace.snapshot();
    let membership = source.clone();
    let rejected = source.refresh(
        &mut workspace,
        Refresh::Complete { previous: Some(1), position: 2, absent: Departure::Delete },
        [Ok::<_, Failure>(quantity("A", LiteralValue::Int(6))), Err(std::io::Error::other("source interrupted").into())],
        |_| MANUAL,
    );
    assert_matches!(rejected, Err(Failure::Io(_)));
    assert_eq!(source, membership);
    assert_eq!(workspace.snapshot(), snapshot);

    let invalid =
        source.refresh(&mut workspace, Refresh::Partial { previous: Some(1), position: 2 }, [Ok::<_, RefreshError>(quantity("A", LiteralValue::Text("invalid quantity".to_owned())))], |_| MANUAL);
    assert_matches!(invalid, Err(RefreshError::Model(ModelError::Cell { record, field: QUANTITY, reason: rasm_workbooks::CellViolation::Invalid })) if record == id);
    assert_eq!(source, membership);
    assert_eq!(workspace.snapshot(), snapshot);

    let duplicate = source.refresh(
        &mut workspace,
        Refresh::Complete { previous: Some(1), position: 2, absent: Departure::Leave },
        [quantity("A", LiteralValue::Int(6)), quantity("A", LiteralValue::Int(6))].map(Ok::<_, RefreshError>),
        |_| MANUAL,
    );
    assert_matches!(duplicate, Err(RefreshError::DuplicateKey { first: 0, row: 1 }));
    assert_eq!(source, membership);
    assert_eq!(workspace.snapshot(), snapshot);

    let stale = source.refresh(&mut workspace, Refresh::Partial { previous: None, position: 2 }, iter::empty::<Result<_, RefreshError>>(), |_| MANUAL);
    assert_matches!(stale, Err(RefreshError::Position(_)));
    assert_eq!(source, membership);
    let before = workspace.revision();
    let polled = Cell::new(false);
    let repeated = source.refresh(
        &mut workspace,
        Refresh::Partial { previous: Some(1), position: 1 },
        iter::once_with(|| {
            polled.set(true);
            Ok::<_, RefreshError>(quantity("A", LiteralValue::Int(18)))
        }),
        |_| MANUAL,
    );
    assert_matches!(repeated, Err(RefreshError::Position(_)));
    assert!(!polled.get());
    assert_eq!(workspace.revision(), before);
    let empty = source.refresh(&mut workspace, Refresh::Partial { previous: Some(1), position: 2 }, iter::empty::<Result<_, Failure>>(), |_| MANUAL)?;
    assert_eq!(empty, Changes { before, after: workspace.revision(), ..Changes::default() });
    assert_eq!(source.position(), Some(&2));
    let committed = workspace.snapshot();
    assert_eq!(committed.records, snapshot.records);
    assert_eq!(committed.members, snapshot.members);
    assert_eq!(committed.sources[&source.id()], empty.after);
    Ok(())
}

#[test]
fn a_saved_cursor_cannot_repeat_an_insert_after_the_workspace_commits_it() -> Result<(), Failure> {
    let mut workspace = inventory()?;
    let mut source = Source::new(Uuid::from_u128(10), INVENTORY, [QUANTITY]);
    let [first, duplicate] = [11, 12].map(|id| RecordId(Uuid::from_u128(id)));
    source.refresh(&mut workspace, Refresh::Partial { previous: None, position: 1 }, iter::empty::<Result<_, Failure>>(), |_| MANUAL)?;
    let mut stale = source.clone();
    let page = Refresh::Partial { previous: Some(1), position: 2 };
    let item = quantity("B", LiteralValue::Int(7));
    workspace.edit(|draft| draft.set(MANUAL, NOTE, LiteralValue::Text("Local stock".into())))?;
    source.refresh(&mut workspace, page.clone(), [Ok::<_, Failure>(item.clone())], |_| first)?;
    let committed = workspace.snapshot();
    let mut restored = Workspace::try_from(crate::fixtures::decode::<Snapshot>(&serde_json::to_vec(&committed)?)?)?;
    [&mut workspace, &mut restored].into_iter().for_each(|data| {
        let before = data.revision();
        let mut replay = iter::once(Ok::<_, RefreshError>(item.clone()));
        let rejected = stale.refresh(data, page.clone(), &mut replay, |_| duplicate);
        assert_matches!(rejected, Err(RefreshError::Position(id)) if id == source.id());
        assert_eq!((stale.position(), replay.len(), data.revision()), (Some(&1), 1, before));
        assert_eq!(data.snapshot(), committed);
    });
    let selection = View { source: Some(source.id()), ..View::default() }.select(&workspace, INVENTORY)?;
    assert_eq!(selection.rows, [first]);
    let total = Formula { expression: "=SUM(Quantity)".into(), bindings: [("Quantity".to_owned(), QUANTITY)].into() }.compile()?;
    assert_eq!(workspace.aggregate(selection.rows.iter().copied(), &total)?.as_serial_number(), Some(7.0));
    Ok(())
}

#[test]
fn a_source_view_tracks_membership_when_the_values_stay_the_same() -> Result<(), Failure> {
    let mut workspace = inventory()?;
    let mut source = Source::new(Uuid::from_u128(10), INVENTORY, [QUANTITY]);
    let mut other = Source::new(Uuid::from_u128(11), INVENTORY, [QUANTITY]);
    let [part, other_part] = [12, 13].map(|id| RecordId(Uuid::from_u128(id)));
    let first = Refresh::Partial { previous: None, position: 1 };
    let item = quantity("B", LiteralValue::Int(7));
    source.refresh(&mut workspace, first.clone(), [Ok::<_, Failure>(item.clone())], |_| part)?;
    other.refresh(&mut workspace, first, [Ok::<_, Failure>(item.clone())], |_| other_part)?;
    let note = LiteralValue::Text("Counted by hand".into());
    workspace.edit(|draft| draft.set(part, NOTE, note.clone()))?;
    let view = View { source: Some(source.id()), ..View::default() };
    let mut live = view.live(&workspace, INVENTORY)?;
    let mut all = View::default().live(&workspace, INVENTORY)?;
    assert_eq!(live.selection()?.rows, [part]);
    let before = workspace.revision();
    let left = source.refresh(&mut workspace, Refresh::Complete { previous: Some(1), position: 2, absent: Departure::Leave }, iter::empty::<Result<_, Failure>>(), |_| MANUAL)?;
    assert_eq!(left, Changes { before, after: workspace.revision(), members: IndexSet::from([part]), ..Changes::default() });
    assert_eq!(live.update(&workspace, &left)?, Delta { removed: IndexSet::from([part]), ..Delta::default() });
    assert_eq!(all.update(&workspace, &left)?, Delta::default());
    assert_eq!(all.selection()?.rows, [MANUAL, part, other_part]);
    assert_eq!(view.select_from(&workspace, INVENTORY, [part, other_part])?.rows, []);
    let returned = source.refresh(&mut workspace, Refresh::Partial { previous: Some(2), position: 3 }, [Ok::<_, Failure>(item.clone())], |_| MANUAL)?;
    assert_eq!(returned, Changes { before: left.after, after: workspace.revision(), members: IndexSet::from([part]), ..Changes::default() });
    assert_eq!(live.update(&workspace, &returned)?, Delta { placements: vec![Placement { record: part, before: None, inserted: true }], ..Delta::default() });
    assert_eq!(live.selection()?.rows, [part]);
    assert_eq!(workspace.value(part, NOTE)?, &note);
    let unchanged =
        source.refresh(&mut workspace, Refresh::Partial { previous: Some(3), position: 4 }, [Change::Depart { key: "B", action: Departure::Leave }, item].map(Ok::<_, Failure>), |_| MANUAL)?;
    assert_eq!(unchanged, Changes { before: returned.after, after: workspace.revision(), ..Changes::default() });
    assert_eq!(live.update(&workspace, &unchanged)?, Delta::default());
    Ok(())
}

#[test]
fn explicit_departures_and_allocation_apply_only_to_source_records() -> Result<(), Failure> {
    let mut workspace = inventory()?;
    let mut source = Source::new(Uuid::from_u128(10), INVENTORY, [QUANTITY, CONTACT]);
    let id = RecordId(Uuid::from_u128(11));
    let insert = quantity("part", LiteralValue::Int(19));
    let refused = source.refresh(&mut workspace, Refresh::Partial { previous: None, position: 1 }, [Ok::<_, RefreshError>(insert.clone())], |_| MANUAL);
    assert_matches!(refused, Err(RefreshError::Claimed(record)) if record == MANUAL);
    assert_eq!(source.position(), None);
    assert_eq!(workspace.value(MANUAL, QUANTITY)?, &LiteralValue::Int(7));
    let patched = source.refresh(&mut workspace, Refresh::Partial { previous: None, position: 1 }, [insert, quantity("part", LiteralValue::Int(20))].map(Ok::<_, Failure>), |_| id)?;
    assert_eq!(patched.inserted.len(), 1);
    assert_eq!(workspace.value(id, QUANTITY)?, &LiteralValue::Int(20));

    source.refresh(&mut workspace, Refresh::Partial { previous: Some(1), position: 2 }, [Ok::<_, Failure>(Change::Depart { key: "part", action: Departure::Delete })], |_| MANUAL)?;
    assert_eq!(source.member(&"part"), None);
    assert_matches!(workspace.record(id), Err(ModelError::MissingRecord(record)) if record == id);
    assert_eq!(source.position(), Some(&2));
    assert_eq!(workspace.value(MANUAL, QUANTITY)?, &LiteralValue::Int(7));
    Ok(())
}

#[test]
fn ordered_csv_observations_retain_identity_and_abort_on_late_decode_failure() -> Result<(), Failure> {
    let mut workspace = inventory()?;
    let mut source = Source::new(Uuid::from_u128(10), INVENTORY, [QUANTITY, CONTACT]);
    let [first, second] = [11, 12].map(|id| RecordId(Uuid::from_u128(id)));
    let mut ids = [first, second].into_iter();
    source.refresh(&mut workspace, Refresh::Partial { previous: None, position: 1 }, observations(b"sku,observation,quantity\nA,Quantity,5\nB,Quantity,3\nA,Contact,\nA,Quantity,7\n"), |_| {
        ids.next().unwrap_or(MANUAL)
    })?;
    assert_eq!(workspace.value(first, QUANTITY)?, &LiteralValue::Int(7));
    assert_eq!(workspace.record(first)?.links[&CONTACT], [PERSON]);
    let note = LiteralValue::Text("Check packaging".to_owned());
    workspace.edit(|draft| draft.set(first, NOTE, note.clone()))?;

    let change = source.refresh(
        &mut workspace,
        Refresh::Partial { previous: Some(1), position: 2 },
        observations(b"sku,observation,quantity\nA,Delete,\nB,Quantity,12\nA,Quantity,8\nA,ClearContact,\nA,Quantity,13\n"),
        |_| MANUAL,
    )?;
    assert!(change.inserted.is_empty() && change.removed.is_empty());
    assert!(workspace.rows(INVENTORY)?.eq([MANUAL, first, second]));
    assert_eq!(source.member(&"A".to_owned()), Some(Member::Present(first)));
    assert_eq!(workspace.value(first, NOTE)?, &note);
    assert_eq!(workspace.value(first, QUANTITY)?, &LiteralValue::Int(13));
    assert!(!workspace.record(first)?.links.contains_key(&CONTACT));
    assert_eq!(workspace.value(second, QUANTITY)?, &LiteralValue::Int(12));

    let unchanged = (workspace.revision(), workspace.snapshot(), source.clone());
    let rejected =
        source.refresh(&mut workspace, Refresh::Partial { previous: Some(2), position: 3 }, observations(b"sku,observation,quantity\nA,Quantity,99\nB,Leave,\nA,Quantity,invalid\n"), |_| MANUAL);
    assert_matches!(rejected, Err(Failure::Workbooks(WorkbooksError::Delimited(_))));
    assert_eq!((workspace.revision(), workspace.snapshot(), source.clone()), unchanged);

    let removed = source.refresh(&mut workspace, Refresh::Partial { previous: Some(2), position: 3 }, observations(b"sku,observation,quantity\nA,Delete,\nB,Delete,\nA,Delete,\n"), |_| MANUAL)?;
    assert!(removed.removed.iter().copied().eq([first, second]));
    assert_eq!(source.members().len(), 0);
    assert!(workspace.rows(INVENTORY)?.eq([MANUAL]));
    Ok(())
}

#[test]
fn empty_complete_refresh_applies_only_declared_membership_and_links_require_ownership() -> Result<(), Failure> {
    let mut workspace = inventory()?;
    let mut source = Source::new(Uuid::from_u128(10), INVENTORY, [QUANTITY]);
    let id = RecordId(Uuid::from_u128(11));
    source.refresh(&mut workspace, Refresh::Partial { previous: None, position: 1 }, [Ok::<_, Failure>(quantity("A", LiteralValue::Int(5)))], |_| id)?;
    workspace.edit(|draft| draft.set_links(id, CONTACT, [PERSON]))?;

    let rejected = source.refresh(&mut workspace, Refresh::Partial { previous: Some(1), position: 2 }, [Ok::<_, RefreshError>(contact("A", Vec::new()))], |_| MANUAL);
    assert_matches!(rejected, Err(RefreshError::Field(field)) if field == CONTACT);
    assert_eq!(source.position(), Some(&1));
    assert_eq!(workspace.record(id)?.links[&CONTACT], [PERSON]);

    let mut foreign = Source::<&str, u64>::new(Uuid::from_u128(12), INVENTORY, [NAME]);
    let foreign_sheet = foreign.refresh(&mut workspace, Refresh::Complete { previous: None, position: 1, absent: Departure::Delete }, iter::empty::<Result<_, RefreshError>>(), |_| MANUAL);
    assert_matches!(foreign_sheet, Err(RefreshError::Model(ModelError::WrongField { sheet: INVENTORY, field: NAME })));
    assert_eq!(foreign.position(), None);

    let empty = source.refresh(&mut workspace, Refresh::Complete { previous: Some(1), position: 2, absent: Departure::Delete }, iter::empty::<Result<_, Failure>>(), |_| MANUAL)?;
    assert_eq!(source.member(&"A"), None);
    assert!(empty.removed.iter().copied().eq([id]));
    assert!(workspace.rows(INVENTORY)?.eq([MANUAL]));
    assert_eq!(workspace.rows(PEOPLE)?.collect::<Vec<_>>(), [PERSON]);
    Ok(())
}
