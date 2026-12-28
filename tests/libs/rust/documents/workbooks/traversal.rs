use formualizer_common::LiteralValue;
use rasm_workbooks::formulas::Formula;
use rasm_workbooks::views::{Filter, Sort};
use rasm_workbooks::{Content, Field, FieldId, FieldKind, Link, ModelError, RecordId, Relation, Sheet, SheetId, Workbook, WorkbookId, Workspace};
use rstest::rstest;
use uuid::Uuid;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

const WORKBOOK: WorkbookId = WorkbookId(Uuid::from_u128(1));
const NODES: SheetId = SheetId(Uuid::from_u128(2));
const CATALOG: SheetId = SheetId(Uuid::from_u128(3));
const LINKS: FieldId = FieldId(Uuid::from_u128(4));
const SOURCE: FieldId = FieldId(Uuid::from_u128(5));
const TARGET: FieldId = FieldId(Uuid::from_u128(6));
const LABEL: FieldId = FieldId(Uuid::from_u128(7));
const MATCHED: FieldId = FieldId(Uuid::from_u128(8));
const ROOT: RecordId = RecordId(Uuid::from_u128(9));
const BLUE: RecordId = RecordId(Uuid::from_u128(10));
const RED: RecordId = RecordId(Uuid::from_u128(11));
const OTHER_BLUE: RecordId = RecordId(Uuid::from_u128(12));
const BLANK: RecordId = RecordId(Uuid::from_u128(13));
const UNMATCHED: RecordId = RecordId(Uuid::from_u128(14));
const FIRST: RecordId = RecordId(Uuid::from_u128(15));
const SECOND: RecordId = RecordId(Uuid::from_u128(16));
const THIRD: RecordId = RecordId(Uuid::from_u128(17));
const NEW: RecordId = RecordId(Uuid::from_u128(18));
const EMPTY: RecordId = RecordId(Uuid::from_u128(19));
const EXTERNAL: WorkbookId = WorkbookId(Uuid::from_u128(20));
const OFFERS: SheetId = SheetId(Uuid::from_u128(21));
const INVENTORY: FieldId = FieldId(Uuid::from_u128(22));
const WEIGHT: FieldId = FieldId(Uuid::from_u128(23));
const PRIORITY: FieldId = FieldId(Uuid::from_u128(24));
const AVAILABLE: FieldId = FieldId(Uuid::from_u128(25));
const REQUESTED: FieldId = FieldId(Uuid::from_u128(26));

fn labels(values: impl IntoIterator<Item = i64>) -> LiteralValue {
    LiteralValue::Array(values.into_iter().map(|value| vec![LiteralValue::Int(value)]).collect())
}

// --- [TESTS] ---------------------------------------------------------------------------

#[rstest]
#[case::adhoc(false)]
#[case::indexed(true)]
fn matches_keep_frontier_order_and_sort_each_key_bucket(#[case] indexed: bool) -> Result<(), Failure> {
    let relation = Relation { via: vec![Link::Forward(LINKS), Link::Match { from: SOURCE, to: TARGET }], filter: Filter::default(), sort: Vec::new() };
    let mut nodes = Sheet::new("Nodes", [
        (LINKS, Field::new("Links", FieldKind::Link { sheet: NODES, many: true })),
        (SOURCE, Field::new("Source", FieldKind::Text)),
    ]);
    indexed.then(|| nodes.fields.insert(MATCHED, Field::new("Labels", FieldKind::Lookup { relation: relation.clone(), field: LABEL })));
    let catalog = Sheet::new("Catalog", [(TARGET, Field::new("Key", FieldKind::Text)), (LABEL, Field::new("Label", FieldKind::Integer))]);
    let mut workspace = Workspace::new([(WORKBOOK, Workbook::new("Catalog", [(NODES, nodes), (CATALOG, catalog)]))])?;

    workspace.edit(|draft| {
        draft.insert(NODES, ROOT, [])?;
        draft.insert(NODES, BLANK, [(SOURCE, LiteralValue::Empty)])?;
        [(BLUE, "blue"), (RED, "red"), (OTHER_BLUE, "blue"), (UNMATCHED, "green")].into_iter().try_for_each(|(id, key)| {
            draft.insert(NODES, id, [(SOURCE, LiteralValue::Text(key.into()))])
        })?;
        [(THIRD, "blue", 3), (SECOND, "red", 2), (FIRST, "blue", 1)].into_iter().try_for_each(|(id, key, label)| {
            draft.insert(CATALOG, id, [(TARGET, LiteralValue::Text(key.into())), (LABEL, LiteralValue::Int(label))])
        })?;
        draft.insert(CATALOG, EMPTY, [(LABEL, LiteralValue::Int(0))])?;
        draft.set_links(ROOT, LINKS, [BLUE, RED, OTHER_BLUE, BLANK, UNMATCHED])
    })?;
    assert_eq!(workspace.related(ROOT, &relation)?, [FIRST, THIRD, SECOND]);
    assert_eq!(Workspace::try_from(workspace.snapshot())?.related(ROOT, &relation)?, [FIRST, THIRD, SECOND]);

    let changes = workspace.edit(|draft| draft.insert(CATALOG, NEW, [(TARGET, LiteralValue::Text("green".into())), (LABEL, LiteralValue::Int(4))]))?;
    assert_eq!(workspace.related(ROOT, &relation)?, [FIRST, THIRD, SECOND, NEW]);
    assert_eq!(changes.cells.get(&MATCHED).and_then(|rows| rows.first()).copied(), indexed.then_some(ROOT));
    assert_eq!(workspace.value(ROOT, MATCHED).ok(), indexed.then_some(&labels([1, 3, 2, 4])));

    workspace.edit(|draft| {
        draft.remove(FIRST)?;
        draft.set_links(ROOT, LINKS, [RED, BLANK, BLUE])
    })?;
    assert_eq!(workspace.related(ROOT, &relation)?, [SECOND, THIRD]);
    assert_eq!(workspace.value(ROOT, MATCHED).ok(), indexed.then_some(&labels([2, 3])));
    assert_eq!(Workspace::try_from(workspace.snapshot())?.related(ROOT, &relation)?, [SECOND, THIRD]);
    Ok(())
}

#[test]
fn finite_self_link_paths_revisit_records_and_deduplicate_a_diamond() -> Result<(), Failure> {
    let sheet = Sheet::new("Nodes", [(LINKS, Field::new("Next", FieldKind::Link { sheet: NODES, many: true }))]);
    let mut workspace = Workspace::new([(WORKBOOK, Workbook::new("Graph", [(NODES, sheet)]))])?;
    workspace.edit(|draft| {
        [THIRD, ROOT, BLUE, RED, FIRST].into_iter().try_for_each(|row| draft.insert(NODES, row, []))?;
        draft.set_links(ROOT, LINKS, [RED, BLUE])?;
        draft.set_links(RED, LINKS, [THIRD, FIRST])?;
        draft.set_links(BLUE, LINKS, [FIRST, THIRD])?;
        draft.set_links(THIRD, LINKS, [ROOT])
    })?;
    let path = |hops| Relation { via: vec![Link::Forward(LINKS); hops], filter: Filter::default(), sort: Vec::new() };
    assert_eq!(workspace.related(ROOT, &path(0))?, [ROOT]);
    assert_eq!(workspace.related(ROOT, &path(1))?, [RED, BLUE]);
    assert_eq!(workspace.related(ROOT, &path(2))?, [THIRD, FIRST]);
    assert_eq!(workspace.related(ROOT, &path(3))?, [ROOT]);
    assert_eq!(workspace.related(ROOT, &path(4))?, [RED, BLUE]);
    assert_eq!(workspace.related(THIRD, &Link::Reverse(LINKS).into())?, [BLUE, RED]);
    assert_eq!(Workspace::try_from(workspace.snapshot())?.related(THIRD, &Link::Reverse(LINKS).into())?, [BLUE, RED]);
    Ok(())
}

#[test]
fn cross_workbook_relations_recalculate_on_order_changes_and_removed_hops() -> Result<(), Failure> {
    let prioritized = Relation {
        via: vec![Link::Forward(LINKS), Link::Forward(INVENTORY)],
        filter: Filter::default(),
        sort: vec![Sort { field: PRIORITY, descending: false, blanks_first: false }],
    };
    let requests_by_offer = Relation {
        via: vec![Link::Reverse(INVENTORY), Link::Reverse(LINKS)],
        filter: Filter::default(),
        sort: Vec::new(),
    };
    let requests = Sheet::new("Requests", [
        (LINKS, Field::new("Suppliers", FieldKind::Link { sheet: CATALOG, many: true })),
        (MATCHED, Field::new("Offers by priority", FieldKind::Lookup { relation: prioritized.clone(), field: LABEL })),
        (AVAILABLE, Field::new("Offer count", FieldKind::Count(prioritized.clone()))),
    ]);
    let suppliers = Sheet::new("Suppliers", [(INVENTORY, Field::new("Offers", FieldKind::Link { sheet: OFFERS, many: true }))]);
    let offers = Sheet::new("Offers", [
        (LABEL, Field::new("Label", FieldKind::Integer)),
        (WEIGHT, Field::new("Weight", FieldKind::Integer)),
        (PRIORITY, Field::new("Priority", FieldKind::Formula(Formula {
            expression: "=-WEIGHT".into(),
            bindings: [("WEIGHT".into(), WEIGHT)].into(),
        }))),
        (REQUESTED, Field::new("Request count", FieldKind::Count(requests_by_offer.clone()))),
    ]);
    let mut workspace = Workspace::new([
        (WORKBOOK, Workbook::new("Purchasing", [(NODES, requests)])),
        (EXTERNAL, Workbook::new("Supply", [(CATALOG, suppliers), (OFFERS, offers)])),
    ])?;
    workspace.edit(|draft| {
        [ROOT, BLANK].into_iter().try_for_each(|record| draft.insert(NODES, record, []))?;
        [BLUE, RED].into_iter().try_for_each(|record| draft.insert(CATALOG, record, []))?;
        [(FIRST, 1, 1), (SECOND, 2, 1), (THIRD, 3, 3)].into_iter().try_for_each(|(record, label, weight)| {
            draft.insert(OFFERS, record, [(LABEL, LiteralValue::Int(label)), (WEIGHT, LiteralValue::Int(weight))])
        })?;
        draft.set_links(ROOT, LINKS, [BLUE, RED])?;
        draft.set_links(BLANK, LINKS, [BLUE])?;
        draft.set_links(BLUE, INVENTORY, [FIRST])?;
        draft.set_links(RED, INVENTORY, [SECOND, THIRD])
    })?;
    assert_eq!(workspace.value(ROOT, MATCHED)?, &labels([3, 1, 2]));
    assert_eq!(workspace.value(FIRST, REQUESTED)?, &LiteralValue::Int(2));

    let changes = workspace.edit(|draft| {
        draft.move_to(BLANK, 0)?;
        draft.move_to(FIRST, 2)
    })?;
    assert!(changes.cells.is_empty());
    assert_eq!(workspace.related(FIRST, &requests_by_offer)?, [ROOT, BLANK]);
    assert_eq!(workspace.value(ROOT, MATCHED)?, &labels([3, 1, 2]));

    let changes = workspace.edit(|draft| draft.set_links(ROOT, LINKS, [RED, BLUE]))?;
    assert_eq!(workspace.value(ROOT, MATCHED)?, &labels([3, 2, 1]));
    assert_eq!(workspace.related(FIRST, &requests_by_offer)?, [ROOT, BLANK]);
    assert!(!changes.cells.contains_key(&AVAILABLE));
    assert!(!changes.cells.contains_key(&REQUESTED));

    let changes = workspace.edit(|draft| draft.set(THIRD, WEIGHT, LiteralValue::Int(0)))?;
    assert_eq!(workspace.value(ROOT, MATCHED)?, &labels([2, 1, 3]));
    assert_eq!(changes.cells[&MATCHED].as_slice(), &[ROOT]);
    assert!(!changes.cells.contains_key(&AVAILABLE));

    let before = workspace.clone();
    let changes = workspace.edit(|draft| {
        draft.remove(BLUE)?;
        draft.remove(THIRD)?;
        draft.set_links(RED, INVENTORY, [FIRST, SECOND])
    })?;
    assert_eq!(changes.removed.as_slice(), &[BLUE, THIRD]);
    assert_eq!(workspace.content(ROOT, LINKS)?, Content::Links(&[RED]));
    assert_eq!(workspace.content(BLANK, LINKS)?, Content::Links(&[]));
    assert_eq!(workspace.related(ROOT, &prioritized)?, [FIRST, SECOND]);
    assert_eq!(workspace.value(ROOT, MATCHED)?, &labels([1, 2]));
    assert_eq!(workspace.value(BLANK, MATCHED)?, &labels([]));
    assert_eq!(workspace.value(BLANK, AVAILABLE)?, &LiteralValue::Int(0));
    assert_eq!(workspace.value(FIRST, REQUESTED)?, &LiteralValue::Int(1));
    assert_eq!(before.related(ROOT, &prioritized)?, [SECOND, FIRST, THIRD]);
    assert_eq!(before.related(FIRST, &requests_by_offer)?, [ROOT, BLANK]);
    assert_eq!(Workspace::try_from(workspace.snapshot())?.value(ROOT, MATCHED)?, &labels([1, 2]));

    workspace.edit(|draft| draft.remove(ROOT))?;
    assert_eq!(workspace.related(FIRST, &requests_by_offer)?, []);
    assert_eq!(workspace.value(FIRST, REQUESTED)?, &LiteralValue::Int(0));
    assert_eq!(workspace.value(SECOND, REQUESTED)?, &LiteralValue::Int(0));
    assert!(workspace.record(RED).is_ok());
    Ok(())
}

#[test]
fn deleting_the_required_target_restricts_or_accepts_the_entire_batch() -> Result<(), Failure> {
    let mut required = Field::new("Supplier", FieldKind::Link { sheet: CATALOG, many: false });
    required.required = true;
    let requests = Sheet::new("Requests", [(LINKS, required)]);
    let suppliers = Sheet::new("Suppliers", [(LABEL, Field::new("Label", FieldKind::Integer))]);
    let mut workspace = Workspace::new([
        (WORKBOOK, Workbook::new("Purchasing", [(NODES, requests)])),
        (EXTERNAL, Workbook::new("Supply", [(CATALOG, suppliers)])),
    ])?;
    let inverse = Link::Reverse(LINKS).into();
    workspace.edit(|draft| {
        draft.insert(NODES, ROOT, [])?;
        draft.insert(CATALOG, FIRST, [])?;
        draft.link(ROOT, LINKS, FIRST)
    })?;
    assert!(matches!(workspace.edit(|draft| draft.remove(FIRST)), Err(ModelError::Required { record: ROOT, field: LINKS })));
    assert_eq!(workspace.related(FIRST, &inverse)?, [ROOT]);

    workspace.edit(|draft| {
        draft.remove(FIRST)?;
        draft.insert(CATALOG, SECOND, [])?;
        draft.set_links(ROOT, LINKS, [SECOND])
    })?;
    assert_eq!(workspace.related(SECOND, &inverse)?, [ROOT]);
    assert_eq!(workspace.content(ROOT, LINKS)?, Content::Links(&[SECOND]));
    workspace.edit(|draft| {
        draft.remove(SECOND)?;
        draft.remove(ROOT)
    })?;
    assert_eq!(workspace.rows(NODES)?.len(), 0);
    assert_eq!(workspace.rows(CATALOG)?.len(), 0);
    Ok(())
}
