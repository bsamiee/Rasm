use formualizer_common::LiteralValue;
use rasm_workbooks::formulas::Formula;
use rasm_workbooks::views::Sort;
use rasm_workbooks::{Content, Field, FieldId, FieldKind, Link, ModelError, RecordId, Relation, Sheet, SheetId, Workbook, WorkbookId, Workspace};
use rstest::rstest;
use uuid::Uuid;

use crate::errors::Failure;
use crate::ids;

// --- [FIXTURES] ------------------------------------------------------------------------

ids!(WorkbookId, 1, WORKBOOK);
ids!(SheetId, 2, NODES, CATALOG);
ids!(FieldId, 4, LINKS);
ids!(FieldId, 7, LABEL, MATCHED);
ids!(RecordId, 9, ROOT, BLUE, RED);
ids!(RecordId, 13, BLANK);
ids!(RecordId, 15, FIRST, SECOND, THIRD);
ids!(WorkbookId, 20, EXTERNAL);

fn labels(values: impl IntoIterator<Item = i64>) -> LiteralValue { LiteralValue::Array(values.into_iter().map(|value| vec![LiteralValue::Int(value)]).collect()) }

// --- [TESTS] ---------------------------------------------------------------------------

// --- [PATHS]

#[rstest]
#[case::adhoc(false)]
#[case::indexed(true)]
fn matches_keep_frontier_order_and_sort_each_key_bucket(#[case] indexed: bool) -> Result<(), Failure> {
    let [source, target] = [5, 6].map(Uuid::from_u128).map(FieldId);
    let [other_blue, unmatched, added, empty] = [12, 14, 18, 19].map(Uuid::from_u128).map(RecordId);
    let relation = Relation { via: vec![Link::Forward(LINKS), Link::Match { from: source, to: target }], ..Relation::default() };
    let mut nodes = Sheet::new("Nodes", [(LINKS, Field::new("Links", FieldKind::Link { sheet: NODES, many: true })), (source, Field::new("Source", FieldKind::Text))]);
    indexed.then(|| nodes.fields.insert(MATCHED, Field::new("Labels", FieldKind::Lookup { relation: relation.clone(), field: LABEL })));
    let catalog = Sheet::new("Catalog", [(target, Field::new("Key", FieldKind::Text)), (LABEL, Field::new("Label", FieldKind::Integer))]);
    let mut workspace = Workspace::new([(WORKBOOK, Workbook::new("Catalog", [(NODES, nodes), (CATALOG, catalog)]))])?;

    workspace.edit(|draft| {
        draft.insert(NODES, ROOT, [])?;
        draft.insert(NODES, BLANK, [(source, LiteralValue::Empty)])?;
        [(BLUE, "blue"), (RED, "red"), (other_blue, "blue"), (unmatched, "green")].into_iter().try_for_each(|(id, key)| draft.insert(NODES, id, [(source, LiteralValue::Text(key.into()))]))?;
        [(THIRD, "blue", 3), (SECOND, "red", 2), (FIRST, "blue", 1)]
            .into_iter()
            .try_for_each(|(id, key, label)| draft.insert(CATALOG, id, [(target, LiteralValue::Text(key.into())), (LABEL, LiteralValue::Int(label))]))?;
        draft.insert(CATALOG, empty, [(LABEL, LiteralValue::Int(0))])?;
        draft.set_links(ROOT, LINKS, [BLUE, RED, other_blue, BLANK, unmatched])
    })?;
    assert_eq!(workspace.related(ROOT, &relation)?, [FIRST, THIRD, SECOND]);
    assert_eq!(Workspace::try_from(workspace.snapshot())?.related(ROOT, &relation)?, [FIRST, THIRD, SECOND]);

    let changes = workspace.edit(|draft| draft.insert(CATALOG, added, [(target, LiteralValue::Text("green".into())), (LABEL, LiteralValue::Int(4))]))?;
    assert_eq!(workspace.related(ROOT, &relation)?, [FIRST, THIRD, SECOND, added]);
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
    let path = |hops| Relation { via: vec![Link::Forward(LINKS); hops], ..Relation::default() };
    assert_eq!(workspace.related(ROOT, &path(0))?, [ROOT]);
    assert_eq!(workspace.related(ROOT, &path(1))?, [RED, BLUE]);
    assert_eq!(workspace.related(ROOT, &path(2))?, [THIRD, FIRST]);
    assert_eq!(workspace.related(ROOT, &path(3))?, [ROOT]);
    assert_eq!(workspace.related(ROOT, &path(4))?, [RED, BLUE]);
    assert_eq!(workspace.related(THIRD, &Link::Reverse(LINKS).into())?, [BLUE, RED]);
    assert_eq!(Workspace::try_from(workspace.snapshot())?.related(THIRD, &Link::Reverse(LINKS).into())?, [BLUE, RED]);
    Ok(())
}

// --- [MUTATIONS]

#[test]
fn cross_workbook_relations_recalculate_on_order_changes_and_removed_hops() -> Result<(), Failure> {
    let offer_sheet = SheetId(Uuid::from_u128(21));
    let [inventory, weight_field, priority, available, requested] = [22, 23, 24, 25, 26].map(Uuid::from_u128).map(FieldId);
    let prioritized = Relation { via: vec![Link::Forward(LINKS), Link::Forward(inventory)], sort: vec![Sort::ascending(priority)], ..Relation::default() };
    let requests_by_offer = Relation { via: vec![Link::Reverse(inventory), Link::Reverse(LINKS)], ..Relation::default() };
    let requests = Sheet::new("Requests", [
        (LINKS, Field::new("Suppliers", FieldKind::Link { sheet: CATALOG, many: true })),
        (MATCHED, Field::new("Offers by priority", FieldKind::Lookup { relation: prioritized.clone(), field: LABEL })),
        (available, Field::new("Offer count", FieldKind::Count(prioritized.clone()))),
    ]);
    let suppliers = Sheet::new("Suppliers", [(inventory, Field::new("Offers", FieldKind::Link { sheet: offer_sheet, many: true }))]);
    let offers = Sheet::new("Offers", [
        (LABEL, Field::new("Label", FieldKind::Integer)),
        (weight_field, Field::new("Weight", FieldKind::Integer)),
        (priority, Field::new("Priority", FieldKind::Formula(Formula::new("=-WEIGHT", [("WEIGHT", weight_field)])))),
        (requested, Field::new("Request count", FieldKind::Count(requests_by_offer.clone()))),
    ]);
    let mut workspace = Workspace::new([(WORKBOOK, Workbook::new("Purchasing", [(NODES, requests)])), (EXTERNAL, Workbook::new("Supply", [(CATALOG, suppliers), (offer_sheet, offers)]))])?;
    workspace.edit(|draft| {
        [ROOT, BLANK].into_iter().try_for_each(|record| draft.insert(NODES, record, []))?;
        [BLUE, RED].into_iter().try_for_each(|record| draft.insert(CATALOG, record, []))?;
        [(FIRST, 1, 1), (SECOND, 2, 1), (THIRD, 3, 3)]
            .into_iter()
            .try_for_each(|(record, label, weight)| draft.insert(offer_sheet, record, [(LABEL, LiteralValue::Int(label)), (weight_field, LiteralValue::Int(weight))]))?;
        draft.set_links(ROOT, LINKS, [BLUE, RED])?;
        draft.set_links(BLANK, LINKS, [BLUE])?;
        draft.set_links(BLUE, inventory, [FIRST])?;
        draft.set_links(RED, inventory, [SECOND, THIRD])
    })?;
    assert_eq!(workspace.value(ROOT, MATCHED)?, &labels([3, 1, 2]));
    assert_eq!(workspace.value(FIRST, requested)?, &LiteralValue::Int(2));

    let changes = workspace.edit(|draft| {
        draft.move_to(BLANK, 0)?;
        draft.move_to(FIRST, 2)
    })?;
    assert!(changes.cells.is_empty());
    assert_eq!(workspace.related(FIRST, &requests_by_offer)?, [ROOT, BLANK]);
    assert_eq!(workspace.value(ROOT, MATCHED)?, &labels([3, 1, 2]));

    let reordered = workspace.edit(|draft| draft.set_links(ROOT, LINKS, [RED, BLUE]))?;
    assert_eq!(workspace.value(ROOT, MATCHED)?, &labels([3, 2, 1]));
    assert_eq!(workspace.related(FIRST, &requests_by_offer)?, [ROOT, BLANK]);
    assert!(!reordered.cells.contains_key(&available));
    assert!(!reordered.cells.contains_key(&requested));

    let reweighted = workspace.edit(|draft| draft.set(THIRD, weight_field, LiteralValue::Int(0)))?;
    assert_eq!(workspace.value(ROOT, MATCHED)?, &labels([2, 1, 3]));
    assert_eq!(reweighted.cells[&MATCHED].as_slice(), &[ROOT]);
    assert!(!reweighted.cells.contains_key(&available));

    let before = workspace.clone();
    let deleted = workspace.edit(|draft| {
        draft.remove(BLUE)?;
        draft.remove(THIRD)?;
        draft.set_links(RED, inventory, [FIRST, SECOND])
    })?;
    assert_eq!(deleted.removed.as_slice(), &[BLUE, THIRD]);
    assert_eq!(workspace.content(ROOT, LINKS)?, Content::Links(&[RED]));
    assert_eq!(workspace.content(BLANK, LINKS)?, Content::Links(&[]));
    assert_eq!(workspace.related(ROOT, &prioritized)?, [FIRST, SECOND]);
    assert_eq!(workspace.value(ROOT, MATCHED)?, &labels([1, 2]));
    assert_eq!(workspace.value(BLANK, MATCHED)?, &labels([]));
    assert_eq!(workspace.value(BLANK, available)?, &LiteralValue::Int(0));
    assert_eq!(workspace.value(FIRST, requested)?, &LiteralValue::Int(1));
    assert_eq!(before.related(ROOT, &prioritized)?, [SECOND, FIRST, THIRD]);
    assert_eq!(before.related(FIRST, &requests_by_offer)?, [ROOT, BLANK]);
    assert_eq!(Workspace::try_from(workspace.snapshot())?.value(ROOT, MATCHED)?, &labels([1, 2]));

    workspace.edit(|draft| draft.remove(ROOT))?;
    assert_eq!(workspace.related(FIRST, &requests_by_offer)?, []);
    assert_eq!(workspace.value(FIRST, requested)?, &LiteralValue::Int(0));
    assert_eq!(workspace.value(SECOND, requested)?, &LiteralValue::Int(0));
    workspace.record(RED)?;
    Ok(())
}

#[test]
fn deleting_the_required_target_restricts_or_accepts_the_entire_batch() -> Result<(), Failure> {
    let mut required = Field::new("Supplier", FieldKind::Link { sheet: CATALOG, many: false });
    required.required = true;
    let requests = Sheet::new("Requests", [(LINKS, required)]);
    let suppliers = Sheet::new("Suppliers", [(LABEL, Field::new("Label", FieldKind::Integer))]);
    let mut workspace = Workspace::new([(WORKBOOK, Workbook::new("Purchasing", [(NODES, requests)])), (EXTERNAL, Workbook::new("Supply", [(CATALOG, suppliers)]))])?;
    let inverse = Link::Reverse(LINKS).into();
    workspace.edit(|draft| {
        draft.insert(NODES, ROOT, [])?;
        draft.insert(CATALOG, FIRST, [])?;
        draft.link(ROOT, LINKS, FIRST)
    })?;
    core::assert_matches!(workspace.edit(|draft| draft.remove(FIRST)), Err(ModelError::Cell { record: ROOT, field: LINKS, reason: rasm_workbooks::CellViolation::Required }));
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
