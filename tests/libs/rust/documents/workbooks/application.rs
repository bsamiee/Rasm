use core::assert_matches;
use core::cell::Cell;
use core::panic::Location;
use core::pin::pin;
use core::task::{Context, Poll, Waker};

use formualizer_common::LiteralValue;
use formualizer_common::LiteralValue::{Array, Boolean, Int, Text};
use futures::executor::block_on;
use futures::{StreamExt as _, stream};
use rasm_workbooks::formulas::Formula;
use rasm_workbooks::views::{Comparison, Filter, GroupBy, Sort, View};
use rasm_workbooks::{Content, Edit, Field, FieldId, FieldKind, Link, ModelError, RecordId, Relation, Sheet, SheetId, Workbook, WorkbookId, Workspace};
use uuid::Uuid;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

const RACKS: SheetId = SheetId(Uuid::from_u128(1));
const KITS: SheetId = SheetId(Uuid::from_u128(2));
const LOANS: SheetId = SheetId(Uuid::from_u128(3));
const MEMBERS: SheetId = SheetId(Uuid::from_u128(4));
const RACK: FieldId = FieldId(Uuid::from_u128(5));
const BARCODE: FieldId = FieldId(Uuid::from_u128(6));
const SCAN: FieldId = FieldId(Uuid::from_u128(7));
const RETURNED: FieldId = FieldId(Uuid::from_u128(8));
const DAYS: FieldId = FieldId(Uuid::from_u128(9));
const PURPOSE: FieldId = FieldId(Uuid::from_u128(10));
const BORROWER: FieldId = FieldId(Uuid::from_u128(11));
const NAME: FieldId = FieldId(Uuid::from_u128(12));
const CHECKED_OUT: FieldId = FieldId(Uuid::from_u128(13));
const LOAN_DAYS: FieldId = FieldId(Uuid::from_u128(14));
const BORROWERS: FieldId = FieldId(Uuid::from_u128(15));
const EAST: RecordId = RecordId(Uuid::from_u128(16));
const WEST: RecordId = RecordId(Uuid::from_u128(17));
const CAMERA: RecordId = RecordId(Uuid::from_u128(18));
const LIGHT: RecordId = RecordId(Uuid::from_u128(19));
const MEMBER: RecordId = RecordId(Uuid::from_u128(20));
const FIRST_LOAN: RecordId = RecordId(Uuid::from_u128(21));

fn text(value: &str) -> LiteralValue { Text(value.to_owned()) }

fn sums_days() -> Formula {
    Formula { expression: "=SUM(Durations)".into(), bindings: [("Durations".to_owned(), DAYS)].into() }
}

fn catalog() -> Result<Workspace, ModelError> {
    let open_loans = Relation {
        sort: Vec::new(),
        via: vec![Link::Reverse(RACK), Link::Match { from: BARCODE, to: SCAN }],
        filter: Filter::Compare { field: RETURNED, comparison: Comparison::Equal, value: Boolean(false) },
    };
    let borrowers = Relation {
        sort: Vec::new(),
        via: [open_loans.via.as_slice(), &[Link::Forward(BORROWER)]].concat(),
        filter: Filter::default(),
    };
    let racks = Sheet::new("Storage racks", [
        (CHECKED_OUT, Field::new("Open loans", FieldKind::Count(open_loans.clone()))),
        (LOAN_DAYS, Field::new("Days on loan", FieldKind::Rollup { relation: open_loans, formula: sums_days() })),
        (BORROWERS, Field::new("Member names", FieldKind::Lookup { relation: borrowers, field: NAME })),
    ]);
    let kits = Sheet::new("Equipment kits", [
        (RACK, Field::new("Storage rack", FieldKind::Link { sheet: RACKS, many: false })),
        (BARCODE, Field { unique: true, ..Field::new("Barcode", FieldKind::Text) }),
    ]);
    let loans = Sheet::new("Loan ledger", [
        (SCAN, Field::new("Scanned code", FieldKind::Text)),
        (RETURNED, Field { default: Some(Boolean(false)), ..Field::new("Returned", FieldKind::Boolean) }),
        (DAYS, Field::new("Requested days", FieldKind::Integer)),
        (PURPOSE, Field::new("Purpose", FieldKind::Select(["Studio".to_owned(), "Field".to_owned()].into()))),
        (BORROWER, Field::new("Member", FieldKind::Link { sheet: MEMBERS, many: false })),
    ]);
    let mut workspace = Workspace::new([
        (WorkbookId(Uuid::from_u128(1)), Workbook::new("Catalog", [(RACKS, racks), (KITS, kits)])),
        (WorkbookId(Uuid::from_u128(2)), Workbook::new("Lending", [(LOANS, loans), (MEMBERS, Sheet::new("Members", [(NAME, Field::new("Name", FieldKind::Text))]))])),
    ])?;
    workspace.edit(|draft| {
        draft.insert(RACKS, EAST, [])?;
        draft.insert(RACKS, WEST, [])?;
        draft.insert(KITS, CAMERA, [(BARCODE, text("CAM-22"))])?;
        draft.insert(KITS, LIGHT, [(BARCODE, text("LUX-11"))])?;
        draft.link(CAMERA, RACK, EAST)?;
        draft.link(LIGHT, RACK, WEST)?;
        draft.insert(MEMBERS, MEMBER, [(NAME, text("Ada Bell"))])?;
        draft.insert(LOANS, FIRST_LOAN, [(SCAN, text("Manual review")), (DAYS, Int(9)), (PURPOSE, text("Studio"))])?;
        draft.link(FIRST_LOAN, BORROWER, MEMBER)
    })?;
    Ok(workspace)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn matched_loan_batches_update_rack_rollups_and_keep_group_drill_down_by_id() -> Result<(), Failure> {
    let mut workspace = catalog()?;
    assert_eq!(workspace.value(EAST, CHECKED_OUT)?, &Int(0));
    assert_eq!(workspace.value(EAST, LOAN_DAYS)?.as_serial_number(), Some(0.0));

    let first_match = workspace.edit(|draft| draft.set(FIRST_LOAN, SCAN, text("CAM-22")))?;
    assert_eq!(first_match.cells[&CHECKED_OUT].iter().copied().collect::<Vec<_>>(), [EAST]);
    assert_eq!(workspace.value(EAST, CHECKED_OUT)?, &Int(1));
    assert_eq!(workspace.value(EAST, LOAN_DAYS)?.as_serial_number(), Some(9.0));
    assert_eq!(workspace.value(EAST, BORROWERS)?, &Array(vec![vec![text("Ada Bell")]]));

    workspace.edit(|draft| draft.set(FIRST_LOAN, RETURNED, Boolean(true)))?;
    assert_eq!(workspace.value(EAST, CHECKED_OUT)?, &Int(0));
    assert_eq!(workspace.value(EAST, LOAN_DAYS)?.as_serial_number(), Some(0.0));

    let loan = |days: u32| RecordId(Uuid::from_u128(100 + u128::from(days)));
    let requests = 1_u32..=32;
    workspace.edit(|draft| {
        draft.set(FIRST_LOAN, RETURNED, Boolean(false))?;
        requests.clone().try_for_each(|days| {
            let purpose = match days % 3 { 0 => "Field", _ => "Studio" };
            draft.insert(LOANS, loan(days), [(SCAN, text("CAM-22")), (PURPOSE, text(purpose)), (DAYS, Int(days.into()))])?;
            draft.link(loan(days), BORROWER, MEMBER)
        })
    })?;
    let total = 9 + requests.clone().sum::<u32>();
    assert_eq!(workspace.value(EAST, CHECKED_OUT)?, &Int(i64::from(requests.end() + 1)));
    assert_eq!(workspace.value(EAST, LOAN_DAYS)?.as_serial_number(), Some(f64::from(total)));
    assert_eq!(workspace.value(EAST, BORROWERS)?, &Array(vec![vec![text("Ada Bell")]]));

    let before = workspace.clone();
    let moved = workspace.edit(|draft| {
        draft.set(CAMERA, BARCODE, text("LUX-11"))?;
        draft.set(LIGHT, BARCODE, text("CAM-22"))?;
        draft.move_to(loan(*requests.end()), 0)
    })?;
    assert_eq!(moved.cells[&LOAN_DAYS].len(), 2);
    assert_eq!(moved.reordered.iter().copied().collect::<Vec<_>>(), [LOANS]);
    assert_eq!(workspace.find(BARCODE, text("CAM-22"))?, Some(LIGHT));
    assert_eq!(before.find(BARCODE, text("CAM-22"))?, Some(CAMERA));
    assert_eq!(workspace.value(EAST, LOAN_DAYS)?.as_serial_number(), Some(0.0));
    assert_eq!(workspace.value(WEST, LOAN_DAYS)?.as_serial_number(), Some(f64::from(total)));

    let FieldKind::Count(open_loans) = &workspace.field(RACKS, CHECKED_OUT)?.kind else { return Err(Location::caller().into()) };
    let view = View {
        fields: Some(vec![PURPOSE, DAYS]),
        sort: vec![Sort { field: DAYS, descending: true, blanks_first: false }],
        group: vec![GroupBy::Value(PURPOSE)],
        ..View::default()
    };
    assert_eq!(workspace.rows(LOANS)?.next(), Some(loan(*requests.end())));
    let grouped = view.select_related(&workspace, WEST, open_loans)?;
    let field = text("Field");
    let field_members = grouped.groups.get(&vec![Content::Value(&field)]).ok_or(Location::caller())?;
    let field_days = requests.clone().filter(|days| days % 3 == 0).sum::<u32>();
    assert_eq!(field_members.first(), Some(&loan(30)));
    assert_eq!(workspace.aggregate(field_members.iter().copied(), &sums_days().compile()?)?.as_serial_number(), Some(f64::from(field_days)));
    assert_eq!(grouped.groups.values().map(Vec::len).sum::<usize>(), usize::try_from(requests.end() + 1)?);

    let deleted = workspace.edit(|draft| draft.remove(MEMBER))?;
    assert_eq!(deleted.cells[&BORROWER].len(), usize::try_from(requests.end() + 1)?);
    assert_eq!(workspace.value(WEST, BORROWERS)?, &Array(Vec::new()));
    assert_eq!(workspace.value(WEST, LOAN_DAYS)?.as_serial_number(), Some(f64::from(total)));
    workspace.edit(|draft| draft.remove(LIGHT))?;
    assert_eq!(workspace.value(WEST, LOAN_DAYS)?.as_serial_number(), Some(0.0));
    assert_eq!(workspace.rows(LOANS)?.len(), usize::try_from(requests.end() + 1)?);
    Ok(())
}

#[test]
fn missing_record_updates_can_fall_back_to_insert_in_the_same_batch() -> Result<(), Failure> {
    let mut workspace = catalog()?;
    let late_scan = RecordId(Uuid::from_u128(22));
    let inserted = workspace.edit(|draft| match draft.set(late_scan, SCAN, text("LUX-11")) {
        Err(ModelError::MissingRecord(id)) if id == late_scan => draft.insert(LOANS, late_scan, [(SCAN, text("LUX-11")), (DAYS, Int(4))]),
        outcome => outcome,
    })?;
    assert!(inserted.inserted.contains(&late_scan));
    assert_eq!(workspace.value(WEST, LOAN_DAYS)?.as_serial_number(), Some(4.0));
    Ok(())
}

#[test]
fn repeated_record_moves_follow_batch_order() -> Result<(), Failure> {
    let mut workspace = catalog()?;
    let [second, third] = [22, 23].map(|id| RecordId(Uuid::from_u128(id)));
    workspace.edit(|draft| {
        draft.insert(LOANS, second, [])?;
        draft.insert(LOANS, third, [])?;
        draft.move_to(FIRST_LOAN, 2)?;
        draft.move_to(third, 0)?;
        draft.move_to(FIRST_LOAN, 1)
    })?;
    assert_eq!(workspace.rows(LOANS)?.collect::<Vec<_>>(), [third, FIRST_LOAN, second]);
    Ok(())
}

#[test]
fn interrupted_ingest_discards_a_partially_applied_stream() -> Result<(), Failure> {
    let mut workspace = catalog()?;
    let initial = workspace.snapshot();
    let staged = Cell::new(0);
    let apply = |draft: &mut Edit<'_>, scan| {
        staged.set(staged.get() + 1);
        draft.set(FIRST_LOAN, SCAN, scan).map_err(Failure::from)
    };
    let scan = || stream::once(async { Ok::<_, Failure>(text("CAM-22")) });
    {
        let source = scan().chain(stream::pending());
        let mut transaction = pin!(workspace.ingest(source, apply));
        assert_matches!(transaction.as_mut().poll(&mut Context::from_waker(Waker::noop())), Poll::Pending);
    }
    assert_eq!(staged.get(), 1);
    assert_eq!(workspace.snapshot(), initial);
    assert_eq!(workspace.value(EAST, CHECKED_OUT)?, &Int(0));

    let source = scan().chain(stream::once(async { Err(Location::caller().into()) }));
    let failed = block_on(workspace.ingest(source, apply));
    assert_matches!(failed, Err(Failure::Missing(_)));
    assert_eq!(staged.get(), 2);
    assert_eq!(workspace.snapshot(), initial);
    assert_eq!(workspace.value(EAST, CHECKED_OUT)?, &Int(0));
    Ok(())
}
