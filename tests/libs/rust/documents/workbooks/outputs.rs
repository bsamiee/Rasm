use core::num::NonZero;
use core::panic::Location;

use arrow_array::cast::AsArray as _;
use arrow_array::types::Date32Type;
use chrono::NaiveDate;
use formualizer_common::LiteralValue::{Array, Date, Empty, Int};
use rasm_workbooks::arrow::batches;
use rasm_workbooks::formulas::Formula;
use rasm_workbooks::views::{Comparison, Filter, GroupBy, View};
use rasm_workbooks::{Content, Field, FieldId, FieldKind, Link, RecordId, Relation, Sheet, SheetId, Workbook, WorkbookId, Workspace};
use uuid::Uuid;

use crate::errors::Failure;

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn customer_renewals_filter_against_a_computed_deadline_and_group_as_dates() -> Result<(), Failure> {
    let book = WorkbookId(Uuid::from_u128(1));
    let [customers, contracts] = [2, 3].map(|id| SheetId(Uuid::from_u128(id)));
    let [renewal, parent, deadline, customer, due, cutoff, peers] = [4, 5, 6, 7, 8, 9, 10].map(|id| FieldId(Uuid::from_u128(id)));
    let [group, current, later, blank, first, second, third, unlinked] = [11, 12, 13, 14, 15, 16, 17, 18].map(|id| RecordId(Uuid::from_u128(id)));
    let link = FieldKind::Link { sheet: customers, many: false };
    let formula = Formula { expression: "=DATE(2028,2,29)".to_owned(), bindings: std::collections::BTreeMap::default() };
    let accounts = Sheet::new("Customers", [
        (renewal, Field::new("Renewal", FieldKind::Date)),
        (parent, Field::new("Parent", link.clone())),
        (deadline, Field { result: Some(Box::new(FieldKind::Date)), ..Field::new("Deadline", FieldKind::Formula(formula)) }),
    ]);
    let relation = |via| Relation { via, filter: Filter::default(), sort: Vec::new() };
    let lookup = |name: &str, via, field| Field::new(name, FieldKind::Lookup { relation: relation(via), field });
    let agreements = Sheet::new("Contracts", [
        (customer, Field::new("Customer", link)),
        (due, lookup("Renewal", vec![Link::Forward(customer)], renewal)),
        (cutoff, lookup("Parent deadline", vec![Link::Forward(customer), Link::Forward(parent)], deadline)),
        (peers, lookup("Subsidiary renewals", vec![Link::Forward(customer), Link::Reverse(parent)], renewal)),
    ]);
    let mut data = Workspace::new([(book, Workbook::new("Renewals", [(customers, accounts), (contracts, agreements)]))])?;
    let day = NaiveDate::from_ymd_opt(2028, 2, 29).ok_or(Location::caller())?;
    let tomorrow = day.succ_opt().ok_or(Location::caller())?;
    data.edit(|edit| {
        edit.insert(customers, group, [])?;
        edit.insert(customers, current, [(renewal, Date(day))])?;
        edit.insert(customers, later, [(renewal, Date(tomorrow))])?;
        edit.insert(customers, blank, [])?;
        edit.link(current, parent, group)?;
        edit.link(later, parent, group)?;
        edit.link(blank, parent, current)?;
        edit.insert(contracts, unlinked, [])?;
        [(first, current), (second, later), (third, blank)].into_iter().try_for_each(|(contract, account)| {
            edit.insert(contracts, contract, [])?;
            edit.link(contract, customer, account)
        })
    })?;
    assert_eq!(data.value_if_present(unlinked, due)?, None);
    assert_eq!(data.value_if_present(third, due)?, Some(&Empty));
    assert_eq!(data.value(first, peers)?, &Array(vec![vec![Empty]]));
    assert_eq!(data.value(second, peers)?, &Array(vec![]));
    let view = View {
        fields: Some(vec![due, cutoff]),
        filter: Filter::CompareOrigin { field: due, comparison: Comparison::LessOrEqual, origin: deadline },
        group: vec![GroupBy::Value(due)],
        ..View::default()
    };
    let portfolio = relation(vec![Link::Reverse(parent), Link::Reverse(customer)]);
    let selection = view.select_related(&data, group, &portfolio)?;
    assert_eq!(selection.rows, [first]);
    let pivot = selection.pivot(1, [])?;
    assert_eq!(pivot.row_keys[1], [Content::Value(&Date(day))]);
    assert_eq!(pivot.cells[&(1, 0)].records, [first]);
    let batch = batches(&selection, NonZero::<usize>::MIN)?.next().transpose()?.ok_or(Location::caller())?;
    assert_eq!(batch.column(1).as_primitive::<Date32Type>().value_as_date(0), Some(day));
    assert_eq!(batch.column(2).as_primitive::<Date32Type>().value_as_date(0), Some(day));
    Ok(())
}

#[test]
fn only_a_declared_unique_target_makes_a_match_scalar() -> Result<(), Failure> {
    let book = WorkbookId(Uuid::from_u128(1));
    let sheet = SheetId(Uuid::from_u128(2));
    let [code, key, reference] = [3, 4, 5].map(|id| FieldId(Uuid::from_u128(id)));
    let [source, target] = [6, 7].map(|id| RecordId(Uuid::from_u128(id)));
    let relation = Link::Match { from: key, to: code }.into();
    let rows = Sheet::new("Orders", [
        (code, Field { unique: true, ..Field::new("Code", FieldKind::Integer) }),
        (key, Field::new("Replaces", FieldKind::Integer)),
        (reference, Field::new("Superseded order", FieldKind::Lookup { relation, field: code })),
    ]);
    let mut data = Workspace::new([(book, Workbook::new("Orders", [(sheet, rows)]))])?;
    data.edit(|edit| {
        edit.insert(sheet, source, [(key, Int(17))])?;
        edit.insert(sheet, target, [(code, Int(17))])
    })?;
    assert_eq!(data.output(sheet, reference)?.depth, 0);
    assert_eq!(data.value_if_present(source, reference)?, Some(&Int(17)));
    assert_eq!(data.value_if_present(target, reference)?, None);
    data.revise(|snapshot| snapshot.books[&book].sheets[&sheet].fields[&code].unique = false)?;
    assert_eq!(data.output(sheet, reference)?.depth, 1);
    assert_eq!(data.value(source, reference)?, &Array(vec![vec![Int(17)]]));
    assert_eq!(data.value(target, reference)?, &Array(vec![]));
    Ok(())
}
