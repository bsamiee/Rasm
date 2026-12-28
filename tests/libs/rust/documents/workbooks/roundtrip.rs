use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;
use std::io::{Cursor, Read};
use std::sync::Arc;

use arrow_array::cast::AsArray as _;
use arrow_array::types::{Float64Type, Int64Type};
use calamine::{Data, Reader, open_workbook_auto_from_rs};
use chrono::NaiveDate;
use formualizer_common::LiteralValue::{Boolean, Date, Empty, Int, Number, Text};
use formualizer_eval::engine::CancelToken;
use formualizer_workbook::{CalculationDeferredReason, IoError, XlsxRecalculateOptions};
use rasm_workbooks::arrow::{REVISION, batches, records};
use rasm_workbooks::reading::open;
use rasm_workbooks::sync::{Change, Departure, Member, Refresh, Source};
use rasm_workbooks::views::{Comparison, Filter, Sort, View};
use rasm_workbooks::xlsx::records::{Binding, RevisionError};
use rasm_workbooks::{Field, FieldId, FieldKind, Link, ModelError, Record, RecordId, Sheet, SheetId, Workbook, WorkbookId, WorkbooksError, Workspace};
use rust_xlsxwriter::{Chart, ChartType, Formula};
use uuid::Uuid;
use zip::ZipArchive;

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

const ORDERS: SheetId = SheetId(Uuid::from_u128(2));
const CODE: FieldId = FieldId(Uuid::from_u128(3));
const QUANTITY: FieldId = FieldId(Uuid::from_u128(4));
const SHIPPED: FieldId = FieldId(Uuid::from_u128(5));
const TOTAL: FieldId = FieldId(Uuid::from_u128(6));
const MEMO: FieldId = FieldId(Uuid::from_u128(7));
const FIRST: RecordId = RecordId(Uuid::from_u128(8));
const SECOND: RecordId = RecordId(Uuid::from_u128(9));

fn order_sheet() -> Sheet {
    Sheet::new("Orders", [
        (CODE, Field { unique: true, ..Field::new("Order", FieldKind::Text) }),
        (QUANTITY, Field::new("Quantity", FieldKind::Integer)),
        (SHIPPED, Field::new("Shipped", FieldKind::Boolean)),
        (TOTAL, Field::new("Charges", FieldKind::Number)),
        (MEMO, Field::new("Internal memo", FieldKind::Text)),
    ])
}

fn orders() -> Result<Workspace, Failure> {
    let mut workspace = Workspace::new([(WorkbookId(Uuid::from_u128(1)), Workbook::new("Shipping", [(ORDERS, order_sheet())]))])?;
    workspace.edit(|draft| {
        draft.insert(ORDERS, FIRST, [(CODE, Text("Q-4".to_owned())), (QUANTITY, Int(3)), (SHIPPED, Boolean(true)), (TOTAL, Number(999.0)), (MEMO, Text("local memo".to_owned()))])?;
        draft.insert(ORDERS, SECOND, [(CODE, Text("Q-7".to_owned())), (QUANTITY, Int(5)), (TOTAL, Number(999.0))])
    })?;
    Ok(workspace)
}

fn source(second_result: &str, first_key: Option<&str>) -> Result<Arc<[u8]>, Failure> {
    let mut book = rust_xlsxwriter::Workbook::new();
    let sheet = book.add_worksheet().set_name("Quote")?;
    sheet.write_row(2, 2, ["Quantity", "Rate", "Shipped", "Charges", "Comment", "Order"])?;
    match first_key {
        Some(formula) => sheet.write_formula(3, 7, Formula::new(formula).set_result("Q-4"))?,
        None => sheet.write(3, 7, "Q-4")?,
    };
    sheet.write_row(3, 2, [3, 10])?.write(3, 4, true)?.write_formula(3, 5, Formula::new("C4*D4+SUM($C$4:$C$5)").set_result("999"))?.write(3, 6, "keep with order")?;
    sheet.write(4, 7, "Q-7")?.write_row(4, 2, [5, 5])?.write_formula(4, 5, Formula::new(second_result).set_result("999"))?;
    sheet.write_formula(5, 7, Formula::new(r#"IF(C5=C6,"Q-4","Archived")"#).set_result("Archived"))?.write(5, 2, 11)?.write_formula(5, 5, Formula::new("C6+1").set_result("12"))?;
    let mut chart = Chart::new(ChartType::Column);
    chart.add_series().set_values(("Archive", 0, 0, 1, 0));
    book.add_worksheet().set_name("Archive")?.write_column(0, 0, [7, 12])?.insert_chart(0, 2, &chart)?;
    book.save_to_buffer().map(Into::into).map_err(Failure::from)
}

fn raw(bytes: &[u8], part: &[u8]) -> Result<Vec<u8>, Failure> {
    let mut archive = ZipArchive::new(Cursor::new(bytes))?;
    let mut file = archive.get_raw_by_raw_name(part)?;
    let mut content = Vec::new();
    Read::read_to_end(&mut file, &mut content)?;
    Ok(content)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn selected_record_changes_revise_the_original_file_and_return_persisted_formula_values() -> Result<(), Failure> {
    let mut workspace = orders()?;
    let sources = source("C5*D5+SUM($C$4:$C$5)", None)?;
    let view = View { sort: vec![Sort { field: CODE, descending: true, blanks_first: false }], ..View::default() };
    let [selected, neighbor] = *view.select(&workspace, ORDERS)?.rows.as_array().ok_or(Location::caller())?;
    assert_eq!([selected, neighbor], [SECOND, FIRST]);

    let mut binding = Binding { acknowledged: workspace.clone(), worksheet: "Quote", rows: 3..=5, key: (7, CODE), inputs: &[(4, SHIPPED), (2, QUANTITY)], outputs: &[(5, TOTAL)] };
    let edits = [(selected, QUANTITY, Int(9)), (neighbor, SHIPPED, Empty)];
    let (revision, changes) = binding.revise(&mut workspace, sources.clone(), XlsxRecalculateOptions::workbook(), edits)?;
    assert_eq!(revision.cache_cells_changed, 2);
    assert_eq!(changes.cells[&TOTAL].iter().copied().collect::<Vec<_>>(), [FIRST, SECOND]);
    assert_eq!(workspace.value(FIRST, TOTAL)?, &Number(42.0));
    assert_eq!(workspace.value(SECOND, TOTAL)?, &Number(57.0));
    assert_eq!(workspace.value(FIRST, QUANTITY)?, &Int(3));
    assert_eq!(workspace.value(SECOND, QUANTITY)?, &Int(9));
    assert_eq!(workspace.value(FIRST, SHIPPED)?, &Empty);
    assert_eq!(workspace.value(FIRST, MEMO)?, &Text("local memo".to_owned()));

    ["xl/worksheets/sheet2.xml", "xl/charts/chart1.xml", "xl/drawings/drawing1.xml", "xl/styles.xml"].into_iter().try_for_each(|part| {
        assert_eq!(raw(&sources, part.as_bytes())?, raw(&revision.bytes, part.as_bytes())?, "{part}");
        Ok::<_, Failure>(())
    })?;
    let accepted: Arc<[u8]> = revision.bytes.into();
    let (repeated, replay) = binding.revise(&mut workspace, accepted.clone(), XlsxRecalculateOptions::workbook(), [])?;
    assert_eq!(repeated.bytes, accepted.as_ref());
    assert!(replay.cells.is_empty());
    let mut saved = open(repeated.bytes, None)?;
    let values = Reader::worksheet_range(&mut saved, "Quote")?;
    assert_eq!(values.get_value((3, 4)), Some(&Data::Empty));
    assert_eq!(values.get_value((3, 5)), Some(&Data::Float(42.0)));
    assert_eq!(values.get_value((4, 2)), Some(&Data::Float(9.0)));
    assert_eq!(
        values.get_value((3, 6)).and_then(|cell| match cell {
            Data::String(text) => Some(text.as_str()),
            _ => None,
        }),
        Some("keep with order")
    );
    assert_eq!(values.get_value((5, 5)), Some(&Data::Float(12.0)));
    assert_eq!(saved.worksheet_formula("Quote")?.get_value((4, 5)).map(String::as_str), Some("C5*D5+SUM($C$4:$C$5)"));
    Ok(())
}

#[test]
fn returning_order_keeps_its_account_and_memo_when_repriced_in_a_sorted_sheet_and_undone_from_arrow() -> Result<(), Failure> {
    let accounts = SheetId(Uuid::from_u128(10));
    let customer = FieldId(Uuid::from_u128(11));
    let balance = FieldId(Uuid::from_u128(12));
    let account = RecordId(Uuid::from_u128(13));
    let promised = FieldId(Uuid::from_u128(16));
    let mut orders = order_sheet();
    orders.fields.extend([(customer, Field::new("Customer", FieldKind::Link { sheet: accounts, many: false })), (promised, Field::new("Promised date", FieldKind::Date))]);
    let rollup = FieldKind::Rollup {
        relation: Link::Reverse(customer).into(),
        formula: rasm_workbooks::formulas::Formula { expression: "=SUM(Charges)".to_owned(), bindings: [("Charges".to_owned(), TOTAL)].into() },
    };
    let ledger = Sheet::new("Accounts", [(balance, Field { result: Some(Box::new(FieldKind::Number)), ..Field::new("Balance", rollup) })]);
    let mut workspace =
        Workspace::new([(WorkbookId(Uuid::from_u128(1)), Workbook::new("Shipping", [(ORDERS, orders)])), (WorkbookId(Uuid::from_u128(14)), Workbook::new("Billing", [(accounts, ledger)]))])?;
    let mut feed = Source::new(Uuid::from_u128(15), ORDERS, [CODE, QUANTITY]);
    let order = |key, units| Ok::<_, Failure>(Change::Merge { key, record: Record { sheet: ORDERS, values: [(CODE, Text(format!("Q-{key}"))), (QUANTITY, Int(units))].into(), links: [].into() } });
    let snapshot = Refresh::Complete { previous: None, position: 1, absent: Departure::Leave };
    feed.refresh(&mut workspace, snapshot, [order(4, 3), order(7, 5)], |key| match key {
        4 => FIRST,
        _ => SECOND,
    })?;
    workspace.edit(|edit| {
        edit.insert(accounts, account, [])?;
        edit.link(FIRST, customer, account)?;
        edit.set(FIRST, MEMO, Text("Call before dispatch".to_owned()))
    })?;
    let view = View { source: Some(feed.id()), sort: vec![Sort { field: QUANTITY, descending: false, blanks_first: false }], ..View::default() };
    let mut live = view.live(&workspace, ORDERS)?;
    let absent = Refresh::Complete { previous: Some(1), position: 2, absent: Departure::Leave };
    let departure = feed.refresh(&mut workspace, absent, [order(7, 5)], |_| SECOND)?;
    assert!(live.update(&workspace, &departure)?.removed.contains(&FIRST));
    assert_eq!(feed.member(&4), Some(Member::Left(FIRST)));
    assert_eq!(live.selection()?.rows, [SECOND]);
    let returning = Refresh::Complete { previous: Some(2), position: 3, absent: Departure::Leave };
    let arrived = feed.refresh(&mut workspace, returning, [order(7, 5), order(4, 3)], |_| SECOND)?;
    live.update(&workspace, &arrived)?;
    assert_eq!(feed.member(&4), Some(Member::Present(FIRST)));
    assert_eq!(live.selection()?.rows, [FIRST, SECOND]);

    let mut file = rust_xlsxwriter::Workbook::new();
    let sheet = file.add_worksheet().set_name("Quote")?;
    sheet.write(0, 1, "Q-7")?.write_row(0, 2, [5, 5])?.write_formula(0, 4, "C1>6")?.write_formula(0, 5, Formula::new("C1*D1").set_result("25.000000000000004"))?;
    sheet.write(1, 1, "Q-4")?.write_row(1, 2, [3, 10])?.write_formula(1, 4, "C2>6")?.write_formula(1, 5, "C2*D2")?.write(1, 6, "Customer copy")?.write_formula(1, 7, "DATE(2027,1,1)+C2")?;
    let mut binding = Binding { acknowledged: workspace.clone(), worksheet: "Quote", rows: 0..=1, key: (1, CODE), inputs: &[(2, QUANTITY)], outputs: &[(5, TOTAL), (4, SHIPPED), (7, promised)] };
    let (initial, imported) = binding.revise(&mut workspace, file.save_to_buffer()?.into(), XlsxRecalculateOptions::workbook(), [])?;
    live.update(&workspace, &imported)?;
    assert_eq!(workspace.value(account, balance)?, &Number(30.0));
    assert_eq!(workspace.value(SECOND, TOTAL)?, &Number(25.0_f64.next_up()));
    let before = workspace.snapshot();
    let prior = batches(&live.selection()?, NonZero::<usize>::MAX)?.next().transpose()?.ok_or(Location::caller())?;
    assert_eq!(prior.schema_ref().metadata()[REVISION], imported.after.to_string());
    let (id, old) = records(&workspace, &prior, None)?.next().transpose()?.ok_or(Location::caller())?;
    assert_eq!(id, FIRST);

    let request = [(id, QUANTITY, Int(9))];
    let (priced, changes) = binding.revise(&mut workspace, initial.bytes.into(), XlsxRecalculateOptions::workbook(), request.clone())?;
    let approved = workspace.snapshot();
    assert!(changes.cells[&balance].contains(&account));
    assert_eq!(workspace.value(account, balance)?, &Number(90.0));
    live.update(&workspace, &changes)?;
    assert_eq!(live.selection()?.rows, [SECOND, FIRST]);
    let accepted = batches(&live.selection()?, NonZero::<usize>::MAX)?.next().transpose()?.ok_or(Location::caller())?;
    assert_eq!(accepted.schema_ref().metadata()[REVISION], changes.after.to_string());
    let (returned, row) = records(&workspace, &accepted, None)?.last().transpose()?.ok_or(Location::caller())?;
    assert_eq!(returned, FIRST);
    assert_eq!(row.links[&customer], [account]);
    assert_eq!(row.values[&MEMO], Text("Call before dispatch".to_owned()));
    assert_eq!(row.values[&QUANTITY], Int(9));
    assert_eq!(row.values[&TOTAL], Number(90.0));
    assert_eq!(row.values[&SHIPPED], Boolean(true));
    assert_eq!(row.values[&promised], Date(NaiveDate::from_ymd_opt(2027, 1, 10).ok_or(Location::caller())?));
    let cells = open_workbook_auto_from_rs(Cursor::new(priced.bytes.as_slice()))?.worksheet_range("Quote")?;
    assert_eq!(cells.get_value((0, 2)), Some(&Data::Float(5.0)));
    assert_eq!(cells.get_value((1, 4)), Some(&Data::Bool(true)));
    assert_eq!(cells.get_value((1, 5)), Some(&Data::Float(90.0)));
    assert_eq!(cells.get_value((1, 6)), Some(&Data::String("Customer copy".to_owned())));

    let undo = [(id, QUANTITY, old.values[&QUANTITY].clone())];
    let (restored_file, restored) = binding.revise(&mut workspace, priced.bytes.into(), XlsxRecalculateOptions::workbook(), undo)?;
    live.update(&workspace, &restored)?;
    assert_eq!(workspace.snapshot(), before);
    assert_eq!(workspace.value(account, balance)?, &Number(30.0));
    assert_eq!(live.selection()?.rows, [FIRST, SECOND]);
    let (retry, retried) = binding.revise(&mut workspace, restored_file.bytes.into(), XlsxRecalculateOptions::workbook(), request)?;
    live.update(&workspace, &retried)?;
    assert_eq!(workspace.snapshot(), approved);
    assert_eq!(live.selection()?.rows, [SECOND, FIRST]);
    assert_eq!(open(retry.bytes, None)?.worksheet_range("Quote")?, cells);
    Ok(())
}

#[test]
fn independent_quantities_merge_and_competing_changes_report_the_three_values() -> Result<(), Failure> {
    let mut workspace = orders()?;
    let price = FieldId(Uuid::from_u128(17));
    let formula = rasm_workbooks::formulas::Formula { expression: "=Charges/Quantity".to_owned(), bindings: [("Charges".to_owned(), TOTAL), ("Quantity".to_owned(), QUANTITY)].into() };
    workspace.revise(|snapshot| {
        let field = Field { result: Some(Box::new(FieldKind::Number)), ..Field::new("Price per unit", FieldKind::Formula(formula)) };
        snapshot.books[0].sheets[&ORDERS].fields.insert(price, field);
    })?;
    let mut binding = Binding { acknowledged: workspace.clone(), worksheet: "Quote", rows: 3..=5, key: (7, CODE), inputs: &[(2, QUANTITY)], outputs: &[(5, TOTAL)] };
    workspace.edit(|draft| draft.set(FIRST, MEMO, Text("Awaiting approval".to_owned())))?;
    let view = View {
        filter: Filter::All(vec![Filter::Compare { field: QUANTITY, comparison: Comparison::GreaterOrEqual, value: Int(8) }, Filter::Compare {
            field: price,
            comparison: Comparison::Greater,
            value: Number(10.0),
        }]),
        fields: Some(vec![QUANTITY, TOTAL, price, MEMO]),
        ..View::default()
    };
    let mut live = view.live(&workspace, ORDERS)?;
    assert_eq!(live.rows().len(), 0);
    let file = source("C5*D5+SUM($C$4:$C$5)", None)?;
    let mut editor = formualizer_workbook::Workbook::open_preserving(file, XlsxRecalculateOptions::workbook()).map_err(WorkbooksError::from)?;
    editor.set_value("Quote", 4, 3, Int(8)).map_err(WorkbooksError::from)?;
    editor.evaluate_all().map_err(WorkbooksError::from)?;
    let external_bytes: Arc<[u8]> = editor.to_preserved_xlsx_bytes().map_err(WorkbooksError::from)?.bytes.into();

    let mut competing = workspace.clone();
    let local = competing.edit(|draft| draft.set(FIRST, QUANTITY, Int(6)))?;
    let before = competing.snapshot();
    let request = [(SECOND, QUANTITY, Int(9))];
    assert_matches!(
        binding.revise(&mut competing, external_bytes.clone(), XlsxRecalculateOptions::workbook(), request.clone()),
        Err(RevisionError::Conflict { record: FIRST, field: QUANTITY, row: 3, column: 2, prior, proposed, observed })
            if *prior == Int(3) && *proposed == Int(6) && *observed == Int(8)
    );
    assert_eq!(competing.snapshot(), before);
    assert_eq!(competing.revision(), local.after);
    assert_eq!(binding.acknowledged.value(FIRST, QUANTITY)?, &Int(3));

    let mut independent = binding.clone();
    let (merged, changes) = binding.revise(&mut workspace, external_bytes.clone(), XlsxRecalculateOptions::workbook(), request)?;
    assert_eq!(binding.acknowledged.revision(), changes.after);
    [QUANTITY, TOTAL, price].into_iter().for_each(|field| assert_eq!(changes.cells[&field].iter().copied().collect::<Vec<_>>(), [FIRST, SECOND]));
    assert!(!changes.cells.contains_key(&MEMO));
    assert_eq!(workspace.value(FIRST, QUANTITY)?, &Int(8));
    assert_eq!(workspace.value(FIRST, TOTAL)?, &Number(97.0));
    assert_eq!(workspace.value(FIRST, price)?, &Number(12.125));
    assert_eq!(workspace.value(SECOND, TOTAL)?, &Number(62.0));
    assert_eq!(workspace.value(FIRST, MEMO)?, &Text("Awaiting approval".to_owned()));
    let delta = live.update(&workspace, &changes)?;
    assert_matches!(delta.placements.as_slice(), [placement] if placement.record == FIRST && placement.inserted);
    let batch = batches(&live.selection()?, NonZero::<usize>::MAX)?.next().transpose()?.ok_or(Location::caller())?;
    assert_eq!(batch.schema_ref().metadata()[REVISION], changes.after.to_string());
    assert_eq!(batch.num_rows(), 1);
    assert_eq!(batch.column(0).as_fixed_size_binary().value(0), FIRST.0.as_bytes());
    assert_eq!(batch.column(1).as_primitive::<Int64Type>().value(0), 8);
    assert_eq!(batch.column(2).as_primitive::<Float64Type>().value(0), 97.0);
    assert_eq!(batch.column(3).as_primitive::<Float64Type>().value(0), 12.125);
    assert_eq!(batch.column(4).as_string::<i64>().value(0), "Awaiting approval");

    competing.edit(|draft| {
        draft.set(FIRST, QUANTITY, Int(8))?;
        draft.set(SECOND, QUANTITY, Int(9))
    })?;
    let (agreed, _) = independent.revise(&mut competing, external_bytes, XlsxRecalculateOptions::workbook(), [])?;
    assert_eq!(competing.snapshot(), workspace.snapshot());
    assert_eq!(agreed.bytes, merged.bytes);
    Ok(())
}

#[test]
fn readback_refusals_and_a_cancellation_discard_the_entire_record_revision() -> Result<(), Failure> {
    let mut workspace = orders()?;
    let before = workspace.snapshot();
    let version = workspace.revision();
    let mut binding = Binding { acknowledged: workspace.clone(), worksheet: "Quote", rows: 3..=5, key: (7, CODE), inputs: &[(2, QUANTITY)], outputs: &[(5, TOTAL)] };

    let mut duplicate = rust_xlsxwriter::Workbook::new();
    duplicate.add_worksheet().set_name("Quote")?.write_column(3, 7, ["Q-4", "Q-4"])?;
    assert_matches!(
        binding.revise(&mut workspace, duplicate.save_to_buffer()?.into(), XlsxRecalculateOptions::workbook(), []),
        Err(RevisionError::Model(ModelError::DuplicateKey { field: CODE, first: 3, row: 4 }))
    );

    let file = source("C5*D5", None)?;
    let mut pending = workspace.clone();
    pending.edit(|draft| draft.set(FIRST, QUANTITY, Int(7)))?;
    let mut subset = Binding { rows: 4..=5, ..binding.clone() };
    assert_matches!(subset.revise(&mut pending, file.clone(), XlsxRecalculateOptions::workbook(), []), Err(RevisionError::Record(FIRST)));
    assert_eq!(pending.value(FIRST, QUANTITY)?, &Int(7));

    let mut corrected = workspace.clone();
    corrected.edit(|draft| draft.set(SECOND, TOTAL, Number(40.0)))?;
    assert_matches!(
        binding.revise(&mut corrected, file.clone(), XlsxRecalculateOptions::workbook(), []),
        Err(RevisionError::Conflict { record: SECOND, field: TOTAL, proposed, observed, .. })
            if *proposed == Number(40.0) && *observed == Number(25.0)
    );
    assert_eq!(corrected.value(FIRST, TOTAL)?, &Number(999.0));
    assert_eq!(corrected.value(SECOND, TOTAL)?, &Number(40.0));

    assert_matches!(
        binding.revise(&mut workspace, file.clone(), XlsxRecalculateOptions::workbook(), [(FIRST, QUANTITY, Int(i64::MAX))]),
        Err(RevisionError::Model(ModelError::Cell { record: FIRST, field: QUANTITY, reason: rasm_workbooks::CellViolation::Invalid }))
    );
    assert_eq!(workspace.snapshot(), before);

    let bad_cache = source("C5/0", None)?;
    assert_matches!(
        binding.revise(&mut workspace, bad_cache, XlsxRecalculateOptions::workbook(), [(SECOND, QUANTITY, Int(9))]),
        Err(RevisionError::Model(ModelError::Cell { record: SECOND, field: TOTAL, reason: rasm_workbooks::CellViolation::Invalid }))
    );
    assert_eq!(workspace.snapshot(), before);

    let incomplete = source("NO_SUCH_OPERATION(C5)", None)?;
    assert_matches!(
        binding.revise(&mut workspace, incomplete, XlsxRecalculateOptions::workbook(), [(SECOND, QUANTITY, Int(9))]),
        Err(RevisionError::Workbook(WorkbooksError::PreservingCalculation(IoError::CalculationDeferred { reason: CalculationDeferredReason::KnownCoverageIncomplete, .. })))
    );
    assert_eq!(workspace.snapshot(), before);

    let moving_key = source("C5*D5", Some(r#"IF(C4>3,"Q-9","Q-4")"#))?;
    assert_matches!(binding.revise(&mut workspace, moving_key, XlsxRecalculateOptions::workbook(), [(FIRST, QUANTITY, Int(9))]), Err(RevisionError::KeyChanged { record: FIRST, row: 3 }));
    assert_eq!(workspace.snapshot(), before);

    assert_matches!(binding.revise(&mut workspace, file.clone(), XlsxRecalculateOptions::workbook(), [(SECOND, QUANTITY, Int(11))]), Err(RevisionError::KeyChanged { record: FIRST, row: 5 }));
    assert_eq!(workspace.snapshot(), before);

    let cancel = CancelToken::new();
    let options = XlsxRecalculateOptions { cancel: Some(cancel.clone()), ..XlsxRecalculateOptions::workbook() };
    let edits = core::iter::once_with(|| {
        cancel.cancel();
        (SECOND, QUANTITY, Int(9))
    });
    assert_matches!(
        binding.revise(&mut workspace, file, options, edits),
        Err(RevisionError::Workbook(WorkbooksError::PreservingCalculation(IoError::Engine(error)))) if error.kind == formualizer_common::ExcelErrorKind::Cancelled
    );
    assert_eq!(workspace.snapshot(), before);
    assert_eq!(workspace.revision(), version);
    assert_eq!(binding.acknowledged.revision(), version);
    Ok(())
}
