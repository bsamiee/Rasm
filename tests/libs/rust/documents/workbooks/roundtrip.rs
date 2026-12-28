use core::assert_matches;
use core::panic::Location;
use std::io::{Cursor, Read as _};
use std::sync::Arc;

use calamine::{Data, Reader as _};
use formualizer_common::LiteralValue::{Boolean, Empty, Int, Number, Text};
use formualizer_eval::engine::CancelToken;
use formualizer_workbook::{CalculationDeferredReason, IoError, XlsxRecalculateOptions};
use rasm_workbooks::reading::open;
use rasm_workbooks::views::{Sort, View};
use rasm_workbooks::xlsx::records::{Binding, RevisionError};
use rasm_workbooks::{Field, FieldId, FieldKind, ModelError, RecordId, Sheet, SheetId, Workbook, WorkbookId, WorkbooksError, Workspace};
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

fn orders() -> Result<Workspace, Failure> {
    let fields = [
        (CODE, Field { unique: true, ..Field::new("Order", FieldKind::Text) }),
        (QUANTITY, Field::new("Quantity", FieldKind::Integer)),
        (SHIPPED, Field::new("Shipped", FieldKind::Boolean)),
        (TOTAL, Field::new("Charges", FieldKind::Number)),
        (MEMO, Field::new("Internal memo", FieldKind::Text)),
    ];
    let mut workspace = Workspace::new([(WorkbookId(Uuid::from_u128(1)), Workbook::new("Shipping", [(ORDERS, Sheet::new("Orders", fields))]))])?;
    workspace.edit(|draft| {
        draft.insert(ORDERS, FIRST, [(CODE, Text("Q-4".to_owned())), (QUANTITY, Int(3)), (SHIPPED, Boolean(true)), (TOTAL, Number(999.0)), (MEMO, Text("local memo".to_owned()))])?;
        draft.insert(ORDERS, SECOND, [(CODE, Text("Q-7".to_owned())), (QUANTITY, Int(5)), (TOTAL, Number(999.0))])
    })?;
    Ok(workspace)
}

fn source(second_result: &str, first_key: Option<&str>) -> Result<Arc<[u8]>, Failure> {
    let mut book = rust_xlsxwriter::Workbook::new();
    let sheet = book.add_worksheet().set_name("Quote")?;
    sheet.write_row(2, 1, ["Order", "Quantity", "Rate", "Shipped", "Charges", "Comment"])?;
    match first_key {
        Some(formula) => sheet.write_formula(3, 1, Formula::new(formula).set_result("Q-4"))?,
        None => sheet.write(3, 1, "Q-4")?,
    };
    sheet.write_row(3, 2, [3, 10])?.write(3, 4, true)?.write_formula(3, 5, Formula::new("C4*D4+SUM($C$4:$C$5)").set_result("999"))?.write(3, 6, "keep with order")?;
    sheet.write(4, 1, "Q-7")?.write_row(4, 2, [5, 5])?.write_formula(4, 5, Formula::new(second_result).set_result("999"))?;
    sheet.write(5, 1, "Archived")?.write(5, 2, 11)?.write_formula(5, 5, Formula::new("C6+1").set_result("12"))?;
    let mut chart = Chart::new(ChartType::Column);
    chart.add_series().set_values(("Archive", 0, 0, 1, 0));
    book.add_worksheet().set_name("Archive")?.write_column(0, 0, [7, 12])?.insert_chart(0, 2, &chart)?;
    book.save_to_buffer().map(Into::into).map_err(Failure::from)
}

fn raw(bytes: &[u8], part: &[u8]) -> Result<Vec<u8>, Failure> {
    let mut archive = ZipArchive::new(Cursor::new(bytes))?;
    let mut file = archive.get_raw_by_raw_name(part)?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes)?;
    Ok(bytes)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn selected_record_changes_revise_the_original_file_and_return_persisted_formula_values() -> Result<(), Failure> {
    let mut workspace = orders()?;
    let sources = source("C5*D5+SUM($C$4:$C$5)", None)?;
    let view = View { sort: vec![Sort { field: CODE, descending: true, blanks_first: false }], ..View::default() };
    let [selected, neighbor] = <[RecordId; 2]>::try_from(view.select(&workspace, ORDERS)?.rows.as_slice()).map_err(|_| Location::caller())?;
    assert_eq!([selected, neighbor], [SECOND, FIRST]);

    let binding = Binding { worksheet: "Quote", rows: 3..=5, key: (1, CODE), inputs: &[(2, QUANTITY), (4, SHIPPED)], outputs: &[(5, TOTAL)] };
    let edits = [(selected, QUANTITY, Int(9)), (neighbor, SHIPPED, Empty)];
    let (revision, changes) = binding.revise(&mut workspace, Arc::clone(&sources), XlsxRecalculateOptions::workbook(), edits)?;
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
    let (repeated, changes) = binding.revise(&mut workspace, Arc::clone(&accepted), XlsxRecalculateOptions::workbook(), [])?;
    assert_eq!(repeated.bytes, accepted.as_ref());
    assert!(changes.cells.is_empty());
    let mut saved = open(repeated.bytes, None)?;
    let values = saved.worksheet_range("Quote")?;
    assert_eq!(values.get_value((3, 4)), Some(&Data::Empty));
    assert_eq!(values.get_value((3, 5)), Some(&Data::Float(42.0)));
    assert_eq!(values.get_value((4, 2)), Some(&Data::Float(9.0)));
    assert_eq!(values.get_value((3, 6)).and_then(|cell| match cell { Data::String(text) => Some(text.as_str()), _ => None }), Some("keep with order"));
    assert_eq!(values.get_value((5, 5)), Some(&Data::Float(12.0)));
    assert_eq!(saved.worksheet_formula("Quote")?.get_value((4, 5)).map(String::as_str), Some("C5*D5+SUM($C$4:$C$5)"));
    Ok(())
}

#[test]
fn readback_refusals_and_a_cancellation_discard_the_entire_record_revision() -> Result<(), Failure> {
    let mut workspace = orders()?;
    let before = workspace.snapshot();
    let version = workspace.revision();
    let binding = Binding { worksheet: "Quote", rows: 3..=5, key: (1, CODE), inputs: &[(2, QUANTITY)], outputs: &[(5, TOTAL)] };

    let bad_cache = source("C5/0", None)?;
    assert_matches!(
        binding.revise(&mut workspace, bad_cache, XlsxRecalculateOptions::workbook(), [(SECOND, QUANTITY, Int(9))]),
        Err(RevisionError::Model(ModelError::Invalid { record: SECOND, field: TOTAL }))
    );
    assert_eq!(workspace.snapshot(), before);

    let incomplete = source("NO_SUCH_OPERATION(C5)", None)?;
    assert_matches!(
        binding.revise(&mut workspace, incomplete, XlsxRecalculateOptions::workbook(), [(SECOND, QUANTITY, Int(9))]),
        Err(RevisionError::Workbook(WorkbooksError::PreservingCalculation(IoError::CalculationDeferred { reason: CalculationDeferredReason::KnownCoverageIncomplete, .. })))
    );
    assert_eq!(workspace.snapshot(), before);

    let moving_key = source("C5*D5", Some(r#"IF(C4>3,"Q-9","Q-4")"#))?;
    assert_matches!(
        binding.revise(&mut workspace, moving_key, XlsxRecalculateOptions::workbook(), [(FIRST, QUANTITY, Int(9))]),
        Err(RevisionError::KeyChanged { record: FIRST, row: 3 })
    );
    assert_eq!(workspace.snapshot(), before);

    let cancel = CancelToken::new();
    let options = XlsxRecalculateOptions { cancel: Some(cancel.clone()), ..XlsxRecalculateOptions::workbook() };
    let edits = core::iter::once_with(|| {
        cancel.cancel();
        (SECOND, QUANTITY, Int(9))
    });
    assert_matches!(
        binding.revise(&mut workspace, source("C5*D5", None)?, options, edits),
        Err(RevisionError::Workbook(WorkbooksError::PreservingCalculation(IoError::Engine(error)))) if error.kind == formualizer_common::ExcelErrorKind::Cancelled
    );
    assert_eq!(workspace.snapshot(), before);
    assert_eq!(workspace.revision(), version);
    Ok(())
}
