use core::assert_matches;

use formualizer_common::LiteralValue;
use rasm_workbooks::formulas::Formula;
use rasm_workbooks::views::{Comparison, Filter, GroupBy, Input, Sort, View};
use rasm_workbooks::{Content, Field, FieldId, FieldKind, Link, ModelError, RecordId, Relation, Sheet, SheetId, Workbook, WorkbookId, Workspace};
use rstest::rstest;
use uuid::Uuid;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

const WORKBOOK: WorkbookId = WorkbookId(Uuid::from_u128(1));
const JOBS: SheetId = SheetId(Uuid::from_u128(2));
const REQUESTS: SheetId = SheetId(Uuid::from_u128(3));
const SUMMARY: FieldId = FieldId(Uuid::from_u128(4));
const STATUS: FieldId = FieldId(Uuid::from_u128(5));
const EFFORT: FieldId = FieldId(Uuid::from_u128(6));
const LABELS: FieldId = FieldId(Uuid::from_u128(7));
const TEAMS: FieldId = FieldId(Uuid::from_u128(8));
const RELATED: FieldId = FieldId(Uuid::from_u128(9));
const JOB_STATUSES: FieldId = FieldId(Uuid::from_u128(10));
const FIRST: RecordId = RecordId(Uuid::from_u128(11));
const SECOND: RecordId = RecordId(Uuid::from_u128(12));
const THIRD: RecordId = RecordId(Uuid::from_u128(13));
const FOURTH: RecordId = RecordId(Uuid::from_u128(14));
const EXTERNAL: RecordId = RecordId(Uuid::from_u128(15));
const INTAKE: WorkbookId = WorkbookId(Uuid::from_u128(16));
const CAPACITY: FieldId = FieldId(Uuid::from_u128(21));

fn text(value: &str) -> LiteralValue { LiteralValue::Text(value.to_owned()) }

fn choices<const N: usize>(values: [&str; N]) -> LiteralValue { LiteralValue::Array(values.into_iter().map(|value| vec![text(value)]).collect()) }

fn statuses(urgent: &str) -> FieldKind { FieldKind::Select([("Urgent".to_owned(), urgent.to_owned()), ("Backlog".to_owned(), "Backlog".to_owned())].into()) }

fn jobs() -> Result<Workspace, Failure> {
    let labels = ["Inspection", "Supplies"].map(|key| (key.to_owned(), key.to_owned())).into();
    let teams = ["North", "South"].map(|key| (key.to_owned(), key.to_owned())).into();
    let jobs = Sheet::new("Jobs", [
        (SUMMARY, Field::new("Summary", FieldKind::Text)),
        (STATUS, Field::new("Status", statuses("Urgent"))),
        (EFFORT, Field::new("Hours", FieldKind::Integer)),
        (LABELS, Field::new("Labels", FieldKind::MultiSelect(labels))),
        (TEAMS, Field::new("Teams", FieldKind::MultiSelect(teams))),
    ]);
    let requests = Sheet::new("Requests", [
        (RELATED, Field::new("Related jobs", FieldKind::Link { sheet: JOBS, many: true })),
        (JOB_STATUSES, Field::new("Job statuses", FieldKind::Lookup { relation: Link::Forward(RELATED).into(), field: STATUS })),
        (CAPACITY, Field::new("Available hours", FieldKind::Integer)),
    ]);
    let mut workspace = Workspace::new([(WORKBOOK, Workbook::new("Field service", [(JOBS, jobs)])), (INTAKE, Workbook::new("Intake", [(REQUESTS, requests)]))])?;
    workspace.edit(|edit| {
        edit.insert(JOBS, SECOND, [
            (SUMMARY, text("Inspect ventilation")),
            (STATUS, text("Urgent")),
            (LABELS, choices(["Inspection", "Supplies"])),
            (TEAMS, choices(["North", "South"])),
            (EFFORT, LiteralValue::Int(4)),
        ])?;
        edit.insert(JOBS, FIRST, [(SUMMARY, text("Inspect wiring")), (STATUS, text("Urgent")), (LABELS, choices(["Inspection"])), (TEAMS, choices(["North"])), (EFFORT, LiteralValue::Int(4))])?;
        edit.insert(JOBS, THIRD, [(SUMMARY, text("Repair lighting")), (STATUS, text("Backlog")), (LABELS, choices(["Supplies"])), (TEAMS, choices(["South"])), (EFFORT, LiteralValue::Int(11))])?;
        edit.insert(JOBS, FOURTH, [(SUMMARY, text("Recheck equipment")), (STATUS, text("Urgent")), (LABELS, choices([]))])?;
        edit.insert(REQUESTS, EXTERNAL, [(CAPACITY, LiteralValue::Int(5))])?;
        edit.set_links(EXTERNAL, RELATED, [FIRST, FOURTH])?;
        Ok(())
    })?;
    Ok(workspace)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn relabeling_choices_preserves_ids_and_updates_linked_displays() -> Result<(), Failure> {
    let mut workspace = jobs()?;
    workspace.revise(|snapshot| {
        let sheet = &mut snapshot.books[&WORKBOOK].sheets[&JOBS];
        sheet.primary = Some(SUMMARY);
        sheet.fields[&STATUS].kind = statuses("Critical");
    })?;
    assert_eq!(workspace.value(FIRST, STATUS)?, &text("Urgent"));
    assert_eq!(workspace.display(EXTERNAL, JOB_STATUSES, " / ")?, "Critical / Critical");
    assert_eq!(workspace.display(EXTERNAL, RELATED, ", ")?, "Inspect wiring, Recheck equipment");
    Ok(())
}

#[test]
fn filter_orders_mixed_numbers_without_converting_wide_integers_and_short_circuits() -> Result<(), Failure> {
    let number = LiteralValue::Int(9_007_199_254_740_993);
    let filter = Filter::Any(vec![
        Filter::Compare { field: EFFORT, comparison: Comparison::Greater, value: LiteralValue::Number(9_007_199_254_740_992.0) },
        Filter::Not(Box::new(Filter::Compare { field: STATUS, comparison: Comparison::Equal, value: text("Backlog") })),
    ]);
    let saved = serde_json::to_vec(&filter)?;
    let restored = crate::fixtures::decode::<Filter>(&saved)?;
    assert_eq!(restored.fields().collect::<Vec<_>>(), [EFFORT, STATUS]);
    assert_eq!(restored.try_matches(|input| (input == Input::Candidate(EFFORT)).then_some(&number).ok_or(input)), Ok(true));
    assert_eq!(restored.try_matches(|input| (input == Input::Candidate(EFFORT)).then_some(&LiteralValue::Empty).ok_or(input)), Err(Input::Candidate(STATUS)));
    Ok(())
}

#[rstest]
#[case::false_is_not_blank(LiteralValue::Boolean(false), LiteralValue::Empty, Comparison::Equal, false)]
#[case::empty_text_is_not_blank(text(""), LiteralValue::Empty, Comparison::Equal, false)]
#[case::exact_mixed_number(LiteralValue::Number(4.0), LiteralValue::Int(4), Comparison::Equal, true)]
#[case::incompatible_order(text("900"), LiteralValue::Int(18), Comparison::Greater, false)]
#[case::substring(text("Early shift"), text("ly sh"), Comparison::Contains, true)]
#[case::case_sensitive_prefix(text("Early shift"), text("early"), Comparison::StartsWith, false)]
#[case::full_list_member(choices(["South West", "North"]), text("South"), Comparison::Contains, false)]
#[case::intersecting_lists(choices(["South West", "North"]), choices(["North", "South"]), Comparison::Intersects, true)]
#[case::distinct_lists(choices(["South West", "North"]), choices(["South"]), Comparison::Intersects, false)]
fn typed_filter_comparisons(#[case] input: LiteralValue, #[case] operand: LiteralValue, #[case] comparison: Comparison, #[case] matches: bool) {
    let filter = Filter::Compare { field: SUMMARY, comparison, value: operand };
    assert_eq!(filter.matches(|_| &input), matches);
}

#[test]
fn persisted_view_sorts_by_option_order_then_effort_and_keeps_manual_ties() -> Result<(), Failure> {
    let mut workspace = jobs()?;
    let view = View {
        sort: vec![Sort { field: STATUS, descending: false, blanks_first: false }, Sort { field: EFFORT, descending: true, blanks_first: true }],
        fields: Some(vec![SUMMARY, STATUS]),
        ..View::default()
    };
    let view = crate::fixtures::decode::<View>(&serde_json::to_vec(&view)?)?;
    workspace.revise(|snapshot| snapshot.books[&WORKBOOK].sheets[&JOBS].fields[&STATUS].name = "Queue".to_owned())?;
    let selection = view.select(&workspace, JOBS)?;
    assert_eq!(selection.fields, [SUMMARY, STATUS]);
    assert_eq!(selection.rows, [FOURTH, SECOND, FIRST, THIRD]);
    assert!(selection.groups.is_empty());
    assert_eq!(workspace.rows(JOBS)?.collect::<Vec<_>>(), [SECOND, FIRST, THIRD, FOURTH]);
    Ok(())
}

#[test]
fn view_groups_each_list_membership_across_dimensions_and_keeps_drill_down_ids() -> Result<(), Failure> {
    let workspace = jobs()?;
    let view = View {
        filter: Filter::All(vec![Filter::Compare { field: STATUS, comparison: Comparison::Equal, value: text("Urgent") }, Filter::Compare {
            field: LABELS,
            comparison: Comparison::Contains,
            value: text("Inspection"),
        }]),
        group: vec![GroupBy::Members(LABELS), GroupBy::Members(TEAMS)],
        ..View::default()
    };
    let selection = view.select(&workspace, JOBS)?;
    assert_eq!(selection.fields, [SUMMARY, STATUS, EFFORT, LABELS, TEAMS]);
    assert_eq!(selection.rows, [SECOND, FIRST]);
    assert_eq!(selection.groups.len(), 4);
    assert_eq!(serde_json::to_value(&selection)?["groups"][0][1], serde_json::to_value([SECOND, FIRST])?);
    assert_eq!(selection.groups.into_iter().collect::<Vec<_>>(), [
        ([&text("Inspection"), &text("North")].map(Content::Value).to_vec(), vec![SECOND, FIRST]),
        ([&text("Inspection"), &text("South")].map(Content::Value).to_vec(), vec![SECOND]),
        ([&text("Supplies"), &text("North")].map(Content::Value).to_vec(), vec![SECOND]),
        ([&text("Supplies"), &text("South")].map(Content::Value).to_vec(), vec![SECOND]),
    ]);
    let by_value = View { group: vec![GroupBy::Value(LABELS)], ..view };
    assert_eq!(by_value.select(&workspace, JOBS)?.groups.into_values().collect::<Vec<_>>(), [vec![SECOND], vec![FIRST]]);
    Ok(())
}

#[test]
fn selected_ids_use_candidate_order_and_enforce_sheet_ownership() -> Result<(), Failure> {
    let workspace = jobs()?;
    let view = View::default();
    let selection = view.select_from(&workspace, JOBS, [FIRST, SECOND, FIRST, FOURTH])?;
    assert_eq!(selection.rows, [FIRST, SECOND, FOURTH]);
    assert_matches!(view.select_from(&workspace, JOBS, [FIRST, EXTERNAL]), Err(ModelError::WrongSheet { record: EXTERNAL, sheet: JOBS, actual: REQUESTS }));
    Ok(())
}

#[test]
fn empty_list_and_blank_each_keep_their_group_key_and_member() -> Result<(), Failure> {
    let workspace = jobs()?;
    let view = View { group: vec![GroupBy::Members(LABELS), GroupBy::Members(TEAMS)], ..View::default() };
    let selection = view.select_from(&workspace, JOBS, [FOURTH])?;
    let empty_list = choices([]);
    let group = vec![Content::Value(&empty_list), Content::Value(&LiteralValue::Empty)];
    assert_eq!(selection.groups.get(&group).map(Vec::as_slice), Some([FOURTH].as_slice()));
    Ok(())
}

#[test]
fn link_fields_can_be_projected_and_require_a_lookup_for_scalar_sorting() -> Result<(), Failure> {
    let mut workspace = jobs()?;
    let view = View { fields: Some(vec![RELATED]), ..View::default() };
    assert_eq!(view.select(&workspace, REQUESTS)?.fields, [RELATED]);
    let sort = View { sort: vec![Sort { field: RELATED, descending: false, blanks_first: false }], ..view };
    assert_matches!(sort.select_from(&workspace, REQUESTS, []), Err(ModelError::Field { field: RELATED, reason: rasm_workbooks::FieldViolation::ExpectedScalar }));
    let linked = Link::Forward(RELATED).into();
    let ranked = View { sort: vec![Sort { field: EFFORT, descending: true, blanks_first: true }], ..View::default() };
    let selection = ranked.select_related(&workspace, EXTERNAL, &linked)?;
    assert_eq!(selection.sheet, JOBS);
    assert_eq!(selection.rows, [FOURTH, FIRST]);

    let grouped = View { group: vec![GroupBy::Members(JOB_STATUSES)], ..View::default() };
    let summary = grouped.select(&workspace, REQUESTS)?;
    assert_eq!(workspace.value(EXTERNAL, JOB_STATUSES)?, &choices(["Urgent", "Urgent"]));
    assert_eq!(summary.groups.into_iter().collect::<Vec<_>>(), [(vec![Content::Value(&text("Urgent"))], vec![EXTERNAL])]);
    workspace.edit(|edit| edit.set(FIRST, STATUS, text("Backlog")))?;
    assert_eq!(grouped.select(&workspace, REQUESTS)?.groups.into_iter().collect::<Vec<_>>(), [
        (vec![Content::Value(&text("Backlog"))], vec![EXTERNAL]),
        (vec![Content::Value(&text("Urgent"))], vec![EXTERNAL]),
    ]);
    Ok(())
}

#[test]
fn link_membership_filters_and_groups_follow_identity_through_label_and_link_edits() -> Result<(), Failure> {
    let mut workspace = jobs()?;
    let [crew, vacant] = [17, 18].map(|id| RecordId(Uuid::from_u128(id)));
    workspace.edit(|edit| {
        edit.insert(REQUESTS, crew, [])?;
        edit.link(crew, RELATED, SECOND)?;
        edit.insert(REQUESTS, vacant, [])?;
        edit.set(SECOND, SUMMARY, text("Inspect wiring"))
    })?;
    let linked = |record| Filter::Linked { field: RELATED, record };
    let view = View { filter: Filter::Any(vec![linked(Some(FIRST)), linked(None)]), group: vec![GroupBy::Members(RELATED)], ..View::default() };
    let view: View = crate::fixtures::decode(&serde_json::to_vec(&view)?)?;
    assert_eq!(workspace.value(FIRST, SUMMARY)?, workspace.value(SECOND, SUMMARY)?);
    let selected = view.select(&workspace, REQUESTS)?;
    assert_eq!(selected.rows, [EXTERNAL, vacant]);
    assert_eq!(selected.groups.into_iter().collect::<Vec<_>>(), [
        (vec![Content::Links(&[FIRST])], vec![EXTERNAL]),
        (vec![Content::Links(&[FOURTH])], vec![EXTERNAL]),
        (vec![Content::Links(&[])], vec![vacant]),
    ]);
    let view = View { filter: Filter::default(), group: vec![GroupBy::Value(RELATED)], ..view };
    assert_eq!(view.select(&workspace, REQUESTS)?.groups.into_iter().collect::<Vec<_>>(), [
        (vec![Content::Links(&[FIRST, FOURTH])], vec![EXTERNAL]),
        (vec![Content::Links(&[SECOND])], vec![crew]),
        (vec![Content::Links(&[])], vec![vacant]),
    ]);

    workspace.edit(|edit| edit.set(FIRST, SUMMARY, text("Training inspection")))?;
    let choose_first = View { filter: linked(Some(FIRST)), ..view };
    assert_eq!(choose_first.select(&workspace, REQUESTS)?.rows, [EXTERNAL]);
    workspace.edit(|edit| edit.remove(FIRST))?;
    assert_eq!(choose_first.select(&workspace, REQUESTS)?.rows, []);
    let empty = View::default().select_related(&workspace, vacant, &Link::Forward(RELATED).into())?;
    assert_eq!(empty.sheet, JOBS);
    assert_eq!(empty.rows, []);
    Ok(())
}

#[test]
fn a_related_count_reacts_to_link_membership_and_rejects_an_incompatible_filter_field() -> Result<(), Failure> {
    let mut workspace = jobs()?;
    let joined = FieldId(Uuid::from_u128(17));
    let relation = Relation { via: vec![Link::Reverse(RELATED)], filter: Filter::Linked { field: RELATED, record: Some(FIRST) }, sort: Vec::new() };
    workspace.revise(|snapshot| {
        snapshot.books[&WORKBOOK].sheets[&JOBS].fields.insert(joined, Field::new("Shared requests", FieldKind::Count(relation.clone())));
    })?;
    assert_eq!(workspace.value(FOURTH, joined)?, &LiteralValue::Int(1));
    workspace.edit(|edit| edit.unlink(EXTERNAL, RELATED, FIRST))?;
    assert_eq!(workspace.value(FOURTH, joined)?, &LiteralValue::Int(0));
    workspace.edit(|edit| edit.link(EXTERNAL, RELATED, FIRST))?;
    let selected = View::default().select_related(&workspace, FOURTH, &relation)?;
    assert_eq!(selected.sheet, REQUESTS);
    assert_eq!(selected.rows, [EXTERNAL]);
    assert_eq!(workspace.value(FOURTH, joined)?, &LiteralValue::Int(1));

    let invalid = View { filter: Filter::Linked { field: STATUS, record: None }, ..View::default() };
    assert_matches!(invalid.select_from(&workspace, JOBS, []), Err(ModelError::Field { field: STATUS, reason: rasm_workbooks::FieldViolation::ExpectedLink }));
    Ok(())
}

#[test]
fn related_sort_fields_change_lookup_and_rollup_without_changing_links_or_projected_values() -> Result<(), Failure> {
    let mut workspace = jobs()?;
    let [summaries, first] = [17, 18].map(|id| FieldId(Uuid::from_u128(id)));
    let relation =
        Relation { sort: vec![Sort { field: STATUS, descending: false, blanks_first: false }, Sort { field: EFFORT, descending: false, blanks_first: true }], ..Link::Forward(RELATED).into() };
    let lead = Formula { expression: "=INDEX(Summaries,1,1)".to_owned(), bindings: [("Summaries".to_owned(), SUMMARY)].into() };
    workspace.revise(|snapshot| {
        snapshot.books[&INTAKE].sheets[&REQUESTS].fields.extend([
            (summaries, Field::new("Sorted job summaries", FieldKind::Lookup { relation: relation.clone(), field: SUMMARY })),
            (first, Field::new("First job", FieldKind::Rollup { relation: relation.clone(), formula: lead })),
        ]);
    })?;
    assert_eq!(workspace.value(EXTERNAL, summaries)?, &choices(["Recheck equipment", "Inspect wiring"]));
    assert_eq!(workspace.value(EXTERNAL, first)?, &text("Recheck equipment"));
    assert_eq!(View::default().select_related(&workspace, EXTERNAL, &relation)?.rows, [FOURTH, FIRST]);

    let changes = workspace.edit(|edit| edit.set(FOURTH, EFFORT, LiteralValue::Int(14)))?;
    assert_eq!(workspace.value(EXTERNAL, summaries)?, &choices(["Inspect wiring", "Recheck equipment"]));
    assert_eq!(workspace.value(EXTERNAL, first)?, &text("Inspect wiring"));
    assert_eq!(changes.cells[&summaries].iter().copied().collect::<Vec<_>>(), [EXTERNAL]);
    assert_eq!(changes.cells[&first].iter().copied().collect::<Vec<_>>(), [EXTERNAL]);

    let invalid = Relation { sort: vec![Sort { field: RELATED, descending: false, blanks_first: false }], ..relation };
    assert_matches!(View::default().select_related(&workspace, EXTERNAL, &invalid), Err(ModelError::WrongField { sheet: JOBS, field: RELATED }));
    Ok(())
}

#[test]
fn origin_dependent_predicate_powers_link_picker_and_calculated_fields_across_workbooks() -> Result<(), Failure> {
    let mut workspace = jobs()?;
    let [count, totals] = [17, 18].map(|id| FieldId(Uuid::from_u128(id)));
    let filter = Filter::All(vec![
        Filter::CompareOrigin { field: EFFORT, comparison: Comparison::LessOrEqual, origin: CAPACITY },
        Filter::Not(Box::new(Filter::Compare { field: EFFORT, comparison: Comparison::Equal, value: LiteralValue::Int(0) })),
    ]);
    let view = View { filter: filter.clone(), ..View::default() };
    assert_matches!(view.select_from(&workspace, JOBS, []), Err(ModelError::Field { field: CAPACITY, reason: rasm_workbooks::FieldViolation::OriginRequired }));
    assert_matches!(view.candidates(&workspace, EXTERNAL, CAPACITY), Err(ModelError::Field { field: CAPACITY, reason: rasm_workbooks::FieldViolation::ExpectedLink }));
    assert_eq!(filter.inputs().collect::<Vec<_>>(), [Input::Candidate(EFFORT), Input::Origin(CAPACITY)]);

    let view: View = crate::fixtures::decode(&serde_json::to_vec(&view)?)?;
    let picker = view.candidates(&workspace, EXTERNAL, RELATED)?;
    assert_eq!(picker.rows, [SECOND]);
    assert_eq!(workspace.related(EXTERNAL, &Link::Forward(RELATED).into())?, [FIRST, FOURTH]);
    assert_eq!(view.select_related(&workspace, EXTERNAL, &Link::Forward(RELATED).into())?.rows, [FIRST]);

    let relation = Relation { filter, ..Link::Forward(RELATED).into() };
    let hours = Formula { expression: "=SUM(Hours)".to_owned(), bindings: [("Hours".to_owned(), EFFORT)].into() };
    workspace.revise(|snapshot| {
        snapshot.books[&INTAKE].sheets[&REQUESTS].fields.extend([
            (count, Field::new("Assignable jobs", FieldKind::Count(relation.clone()))),
            (totals, Field::new("Assignable hours", FieldKind::Rollup { relation: relation.clone(), formula: hours })),
        ]);
    })?;
    assert_eq!(workspace.value(EXTERNAL, count)?, &LiteralValue::Int(1));
    assert_eq!(workspace.value(EXTERNAL, totals)?.as_serial_number(), Some(4.0));
    let changes = workspace.edit(|edit| edit.set(FOURTH, EFFORT, LiteralValue::Int(3)))?;
    assert_eq!(workspace.value(EXTERNAL, count)?, &LiteralValue::Int(2));
    assert_eq!(workspace.value(EXTERNAL, totals)?.as_serial_number(), Some(7.0));
    assert!(changes.cells[&count].contains(&EXTERNAL));

    let reduced = workspace.edit(|edit| edit.set(EXTERNAL, CAPACITY, LiteralValue::Int(3)))?;
    assert_eq!(workspace.value(EXTERNAL, count)?, &LiteralValue::Int(1));
    assert_eq!(workspace.value(EXTERNAL, totals)?.as_serial_number(), Some(3.0));
    assert!(reduced.cells[&totals].contains(&EXTERNAL));
    assert_eq!(workspace.related(EXTERNAL, &relation)?, [FOURTH]);
    Ok(())
}

#[test]
fn linked_candidate_comparison_uses_record_id_intersection() -> Result<(), Failure> {
    let mut workspace = jobs()?;
    let similar = FieldId(Uuid::from_u128(19));
    workspace.revise(|snapshot| {
        snapshot.books[&WORKBOOK].sheets[&JOBS].fields.insert(similar, Field::new("Similar jobs", FieldKind::Link { sheet: JOBS, many: true }));
    })?;
    workspace.edit(|edit| {
        edit.link(SECOND, similar, FIRST)?;
        edit.link(THIRD, similar, SECOND)?;
        edit.set(SECOND, SUMMARY, text("Inspect wiring"))
    })?;
    let view = View { filter: Filter::CompareOrigin { field: similar, comparison: Comparison::Intersects, origin: RELATED }, ..View::default() };
    assert_eq!(view.candidates(&workspace, EXTERNAL, RELATED)?.rows, [SECOND]);
    let comparison = View { filter: Filter::CompareOrigin { field: similar, comparison: Comparison::Greater, origin: RELATED }, ..view };
    assert_matches!(comparison.candidates(&workspace, EXTERNAL, RELATED), Err(ModelError::Keys { from: RELATED, to }) if to == similar);
    Ok(())
}
