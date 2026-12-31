use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;

use arrow::ipc::reader::StreamReader;
use arrow::ipc::writer::StreamWriter;
use arrow_array::RecordBatchReader as _;
use arrow_array::cast::AsArray as _;
use arrow_array::types::Float64Type;
use calamine::{Data, Range};
use formualizer_common::LiteralValue::{self, Boolean, Int, Number};
use formualizer_eval::engine::EvalConfig;
use formualizer_parse::parse;
use rasm_workbooks::arrow::batches;
use rasm_workbooks::formulas::Formula;
use rasm_workbooks::grid::{BindingError, Grid};
use rasm_workbooks::projection::{Cell, Columns};
use rasm_workbooks::sync::{Change, Departure, Member, Refresh, RefreshError, Source};
use rasm_workbooks::views::{Comparison, Filter, GroupBy, Selection, Sort, View};
use rasm_workbooks::{Field, FieldId, FieldKind, Link, Record, RecordId, Relation, Sheet, SheetId, Snapshot, Workbook, WorkbookId, Workspace, ods, reading, xlsx};
use uuid::Uuid;

use crate::errors::Failure;
use crate::fixtures::{first_sheet, text, xlsx_sheet};
use crate::ids;

// --- [FIXTURES] ------------------------------------------------------------------------

ids!(SheetId, 1, OPENINGS, QUOTES);
ids!(FieldId, 3, MARK, ELEVATION, UNITS, NOTE, BEST, ALLOWANCE, FOR_OPENING, APPROVED, RATE, LEAD);

const INSPECTOR_NOTE: &str = "Retain the original frame. Verify fixing depth before award";

fn register() -> Result<(Workspace, Relation), Failure> {
    let ranked = Relation {
        filter: Filter::Compare { field: APPROVED, comparison: Comparison::Equal, value: Boolean(true) },
        sort: [RATE, LEAD].map(Sort::ascending).into(),
        ..Link::Reverse(FOR_OPENING).into()
    };
    let amount = |name: &str, kind| Field { result: Some(Box::new(FieldKind::Number)), ..Field::new(name, kind) };
    let openings = Sheet::new("Measured openings", [
        (MARK, Field { unique: true, ..Field::new("Mark", FieldKind::Text) }),
        (ELEVATION, Field::new("Elevation", FieldKind::Text)),
        (UNITS, Field::new("Units", FieldKind::Integer)),
        (NOTE, Field::new("Inspector note", FieldKind::Text)),
        (BEST, amount("Preferred rate", FieldKind::Rollup { relation: ranked.clone(), formula: Formula::new("=INDEX(Rates,1,1)", [("Rates", RATE)]) })),
        (ALLOWANCE, amount("Allowance", FieldKind::Formula(Formula::new("=IFERROR(Units*Rate,0)", [("Units", UNITS), ("Rate", BEST)])))),
    ]);
    let quotes = Sheet::new("Supplier quotes", [
        (FOR_OPENING, Field::new("Opening", FieldKind::Link { sheet: OPENINGS, many: false })),
        (APPROVED, Field::new("Approved", FieldKind::Boolean)),
        (RATE, Field::new("Rate", FieldKind::Number)),
        (LEAD, Field::new("Lead days", FieldKind::Integer)),
    ]);
    let workspace = Workspace::new([
        (WorkbookId(Uuid::from_u128(1)), Workbook::new("Envelope survey", [(OPENINGS, openings)])),
        (WorkbookId(Uuid::from_u128(2)), Workbook::new("Procurement", [(QUOTES, quotes)])),
    ])?;
    Ok((workspace, ranked))
}

fn observed(mark: &str, elevation: &str, units: i64) -> Change<String> {
    Change::Merge { key: mark.to_owned(), record: Record::new(OPENINGS, [(MARK, text(mark)), (ELEVATION, text(elevation)), (UNITS, Int(units))]) }
}

fn publish(grid: &mut Grid, revision: u64, selection: &Selection<'_>) -> Result<Option<LiteralValue>, Failure> {
    grid.publish_selection("Register", revision, selection)?;
    Ok(grid.engine.evaluate_cell("Estimate", 1, 1)?)
}

fn workbooks(data: &Range<Data>) -> Result<[Range<Data>; 2], Failure> {
    let mut excel = rust_xlsxwriter::Workbook::new();
    xlsx::block(excel.add_worksheet().set_name("Openings")?, (2, 1), data)?;
    let excel = xlsx_sheet(excel.save_to_buffer()?)?;

    let mut document = spreadsheet_ods::WorkBook::new_empty();
    let mut sheet = spreadsheet_ods::Sheet::new("Openings");
    ods::block(&mut sheet, (2, 1), data)?;
    document.push_sheet(sheet);
    let bytes = spreadsheet_ods::write_ods_buf(&mut document, Vec::new())?;
    Ok([excel, first_sheet(reading::open(bytes, None)?)?])
}

fn analytical_rows(selection: &Selection<'_>) -> Result<Vec<(RecordId, f64, f64)>, Failure> {
    let mut batches = batches(selection, NonZero::<usize>::MIN)?;
    let schema = batches.schema();
    let rate = schema.index_of("Preferred rate")?;
    let allowance = schema.index_of("Allowance")?;
    let mut writer = StreamWriter::try_new(Vec::new(), &schema)?;
    batches.try_for_each(|batch| writer.write(&batch?))?;
    let bytes = writer.into_inner()?;
    StreamReader::try_new(bytes.as_slice(), None)?
        .map(|batch| {
            let batch = batch?;
            let key = batch.column(0).as_fixed_size_binary().value(0);
            let id = Uuid::from_bytes(*key.as_array().ok_or(Location::caller())?);
            let amount = |column| batch.column(column).as_primitive::<Float64Type>().value(0);
            Ok((RecordId(id), amount(rate), amount(allowance)))
        })
        .collect()
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn refreshed_survey_keeps_opening_identity_and_publishes_one_repriced_register() -> Result<(), Failure> {
    let [canal_id, yard_id, workshop, rivet, declined, glazier] = [13, 14, 15, 16, 17, 18].map(Uuid::from_u128).map(RecordId);

    let (mut workspace, ranked) = register()?;
    let mut survey = Source::<String, u64>::new(Uuid::from_u128(21), OPENINGS, [MARK, ELEVATION, UNITS]);
    let canal = "C-05".to_owned();
    let identities = indexmap::IndexMap::from([(canal.as_str(), canal_id), ("Y-06", yard_id)]);
    let from_canal = |units| observed(&canal, "Canal elevation", units);
    let from_yard = |units| observed("Y-06", "Yard elevation", units);
    survey
        .refresh(&mut workspace, Refresh::Complete { previous: None, position: 1, absent: Departure::Leave }, [from_canal(1), from_yard(3)].map(Ok::<_, Failure>), |mark| identities[mark.as_str()])?;
    workspace.edit(|edit| {
        edit.set(canal_id, NOTE, text(INSPECTOR_NOTE))?;
        [(workshop, canal_id, 418, 10, true), (rivet, canal_id, 460, 7, true), (declined, canal_id, 210, 5, false), (glazier, yard_id, 680, 16, true)].into_iter().try_for_each(
            |(id, opening, rate, lead, approved)| {
                edit.insert(QUOTES, id, [(RATE, Int(rate)), (LEAD, Int(lead)), (APPROVED, Boolean(approved))])?;
                edit.link(id, FOR_OPENING, opening)
            },
        )
    })?;

    let view = View { fields: Some(vec![MARK, ELEVATION, UNITS, NOTE, ALLOWANCE, BEST]), sort: vec![Sort::descending(ALLOWANCE)], group: vec![GroupBy::Value(ELEVATION)], ..View::default() };
    let mut live = view.live(&workspace, OPENINGS)?;
    assert_eq!(live.rows().collect::<Vec<_>>(), [yard_id, canal_id]);
    assert_eq!(workspace.related(canal_id, &ranked)?, [workshop, rivet]);
    let mut grid = Grid::new(EvalConfig::default());
    grid.engine.set_cell_formula("Estimate", 1, 1, parse("=SUM(Register[Allowance])")?)?;
    assert_eq!(publish(&mut grid, 1, &live.selection()?)?, Some(Number(2458.0)));

    let revised = survey.refresh(&mut workspace, Refresh::Complete { previous: Some(1), position: 2, absent: Departure::Leave }, [Ok::<_, Failure>(from_yard(2))], |_| RecordId(Uuid::nil()))?;
    assert!(live.update(&workspace, &revised)?.edited.contains(&yard_id));
    assert_eq!(survey.member(&canal), Some(Member::Left(canal_id)));
    assert_eq!(workspace.value(canal_id, NOTE)?, &text(INSPECTOR_NOTE));

    let repriced = workspace.edit(|edit| edit.set(rivet, RATE, Int(405)))?;
    assert!(live.update(&workspace, &repriced)?.edited.contains(&canal_id));
    assert_eq!(workspace.related(canal_id, &ranked)?, [rivet, workshop]);
    assert_eq!(workspace.value(canal_id, ALLOWANCE)?.as_serial_number(), Some(405.0));

    let before = workspace.revision;
    let override_note = Change::Merge { key: canal.clone(), record: Record::new(OPENINGS, [(NOTE, text("Imported note"))]) };
    let rejected = survey.refresh(&mut workspace, Refresh::Partial { previous: Some(2), position: 3 }, [from_yard(99), override_note].map(Ok::<_, Failure>), |_| RecordId(Uuid::nil()));
    assert_matches!(rejected, Err(Failure::Sync(RefreshError::Field(NOTE))));
    assert_eq!(workspace.revision, before);
    assert_eq!(survey.position(), Some(&2));
    assert_eq!(workspace.value(yard_id, UNITS)?, &Int(2));

    let saved = serde_json::to_vec(&(workspace.snapshot(), survey))?;
    let (snapshot, mut resumed): (Snapshot, Source<String, u64>) = rasm_testing::fixtures::decoded(&saved)?;
    let mut restored = Workspace::try_from(snapshot)?;
    let returned = resumed
        .refresh(&mut restored, Refresh::Complete { previous: Some(2), position: 3, absent: Departure::Leave }, [from_canal(4), from_yard(2)].map(Ok::<_, Failure>), |_| RecordId(Uuid::nil()))?;
    assert!(returned.inserted.is_empty());
    assert_eq!(resumed.member(&canal), Some(Member::Present(canal_id)));
    assert_eq!(restored.find(MARK, text(&canal))?, Some(canal_id));
    assert_eq!(restored.value(canal_id, NOTE)?, &text(INSPECTOR_NOTE));
    assert_matches!(live.update(&restored, &returned)?.placements, deref!([_, ..]));

    let selection = live.selection()?;
    assert_eq!(selection.rows, [canal_id, yard_id]);
    let sum = Formula::new("=SUM(Allowances)", [("Allowances", ALLOWANCE)]).compile()?;
    let summary = selection.pivot(1, [("Allowance", &sum)])?;
    assert_eq!(summary.cells[&(0, 0)].values[0].as_serial_number(), Some(2980.0));
    assert_eq!(summary.cells[&(1, 0)].records, [canal_id]);
    assert_eq!(summary.cells[&(1, 0)].values[0].as_serial_number(), Some(1620.0));

    let revision = resumed.position().copied().ok_or(Location::caller())?;
    assert_eq!(publish(&mut grid, revision, &selection)?, Some(Number(2980.0)));
    assert_matches!(grid.publish_selection("Register", 2, &selection), Err(BindingError::Revision { revision: 2, published: 3, .. }));

    let data = Columns::new(&restored, selection.sheet, selection.fields.iter().copied())?.range(selection.rows.iter().copied(), Cell::to_data)?;
    workbooks(&data)?.into_iter().for_each(|native| {
        assert_eq!(native.get_value((3, 1)), Some(&Data::from("C-05")));
        assert_eq!(native.get_value((3, 4)), Some(&Data::from(INSPECTOR_NOTE)));
        assert_eq!(native.get_value((3, 5)).and_then(calamine::DataType::as_f64), Some(1620.0));
        assert_eq!(native.get_value((4, 5)).and_then(calamine::DataType::as_f64), Some(1360.0));
    });
    assert_eq!(analytical_rows(&selection)?, [(canal_id, 405.0, 1620.0), (yard_id, 680.0, 1360.0)]);
    Ok(())
}
