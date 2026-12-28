use formualizer_common::LiteralValue;
use rasm_workbooks::views::Filter;
use rasm_workbooks::{Field, FieldId, FieldKind, Link, RecordId, Relation, Sheet, SheetId, Workbook, WorkbookId, Workspace};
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
    let labels = LiteralValue::Array([1, 3, 2, 4].map(|label| vec![LiteralValue::Int(label)]).into());
    assert_eq!(workspace.value(ROOT, MATCHED).ok(), indexed.then_some(&labels));

    workspace.edit(|draft| {
        draft.remove(FIRST)?;
        draft.set_links(ROOT, LINKS, [RED, BLANK, BLUE])
    })?;
    assert_eq!(workspace.related(ROOT, &relation)?, [SECOND, THIRD]);
    let remaining = LiteralValue::Array([2, 3].map(|label| vec![LiteralValue::Int(label)]).into());
    assert_eq!(workspace.value(ROOT, MATCHED).ok(), indexed.then_some(&remaining));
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
