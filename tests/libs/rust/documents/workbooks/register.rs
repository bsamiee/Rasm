use core::assert_matches;
use core::num::NonZero;
use core::panic::Location;

use arrow::ipc::reader::StreamReader;
use arrow::ipc::writer::StreamWriter;
use arrow_array::RecordBatchReader as _;
use arrow_array::cast::AsArray as _;
use arrow_array::types::Float64Type;
use calamine::{Data, Range};
use formualizer_common::LiteralValue::{self, Boolean, Int, Number, Text};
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
use crate::fixtures::{first_sheet, xlsx_sheet};

// --- [FIXTURES] ------------------------------------------------------------------------

const OPENINGS: SheetId = SheetId(Uuid::from_u128(1));
const QUOTES: SheetId = SheetId(Uuid::from_u128(2));
const MARK: FieldId = FieldId(Uuid::from_u128(3));
const ELEVATION: FieldId = FieldId(Uuid::from_u128(4));
const UNITS: FieldId = FieldId(Uuid::from_u128(5));
const NOTE: FieldId = FieldId(Uuid::from_u128(6));
const BEST: FieldId = FieldId(Uuid::from_u128(7));
const ALLOWANCE: FieldId = FieldId(Uuid::from_u128(8));
const FOR_OPENING: FieldId = FieldId(Uuid::from_u128(9));
const APPROVED: FieldId = FieldId(Uuid::from_u128(10));
const RATE: FieldId = FieldId(Uuid::from_u128(11));
const LEAD: FieldId = FieldId(Uuid::from_u128(12));
const CANAL: RecordId = RecordId(Uuid::from_u128(13));
const YARD: RecordId = RecordId(Uuid::from_u128(14));
const WORKSHOP: RecordId = RecordId(Uuid::from_u128(15));
const RIVET: RecordId = RecordId(Uuid::from_u128(16));
const INSPECTOR_NOTE: &str = "Retain the original frame. Verify fixing depth before award";

fn text(value: &str) -> LiteralValue { Text(value.to_owned()) }

fn expression<const N: usize>(source: &str, bindings: [(&str, FieldId); N]) -> Formula {
    Formula { expression: source.to_owned(), bindings: bindings.into_iter().map(|(name, id)| (name.to_owned(), id)).collect() }
}

fn register() -> Result<(Workspace, Relation), Failure> {
    let ranked = Relation {
        filter: Filter::Compare { field: APPROVED, comparison: Comparison::Equal, value: Boolean(true) },
        sort: [RATE, LEAD].map(|field| Sort { field, descending: false, blanks_first: false }).to_vec(),
        ..Link::Reverse(FOR_OPENING).into()
    };
    let amount = |name: &str, kind| Field { result: Some(Box::new(FieldKind::Number)), ..Field::new(name, kind) };
    let openings = Sheet::new("Measured openings", [
        (MARK, Field { unique: true, ..Field::new("Mark", FieldKind::Text) }),
        (ELEVATION, Field::new("Elevation", FieldKind::Text)),
        (UNITS, Field::new("Units", FieldKind::Integer)),
        (NOTE, Field::new("Inspector note", FieldKind::Text)),
        (BEST, amount("Preferred rate", FieldKind::Rollup { relation: ranked.clone(), formula: expression("=INDEX(Rates,1,1)", [("Rates", RATE)]) })),
        (ALLOWANCE, amount("Allowance", FieldKind::Formula(expression("=IFERROR(Units*Rate,0)", [("Units", UNITS), ("Rate", BEST)])))),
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
    Change::Merge {
        key: mark.to_owned(),
        record: Record { sheet: OPENINGS, values: [(MARK, text(mark)), (ELEVATION, text(elevation)), (UNITS, Int(units))].into(), links: indexmap::IndexMap::default() },
    }
}

fn publish(grid: &mut Grid, revision: u64, selection: &Selection<'_>) -> Result<Option<LiteralValue>, Failure> {
    grid.publish_selection("Register", revision, selection)?;
    Ok(grid.engine_mut().evaluate_cell("Estimate", 1, 1)?)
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
    const DECLINED: RecordId = RecordId(Uuid::from_u128(17));
    const GLAZIER: RecordId = RecordId(Uuid::from_u128(18));

    let (mut workspace, ranked) = register()?;
    let mut survey = Source::<String, u64>::new(Uuid::from_u128(21), OPENINGS, [MARK, ELEVATION, UNITS]);
    let canal = "C-05".to_owned();
    let identities = indexmap::IndexMap::from([(canal.as_str(), CANAL), ("Y-06", YARD)]);
    let from_canal = |units| observed(&canal, "Canal elevation", units);
    let from_yard = |units| observed("Y-06", "Yard elevation", units);
    survey
        .refresh(&mut workspace, Refresh::Complete { previous: None, position: 1, absent: Departure::Leave }, [from_canal(1), from_yard(3)].map(Ok::<_, Failure>), |mark| identities[mark.as_str()])?;
    workspace.edit(|edit| {
        edit.set(CANAL, NOTE, text(INSPECTOR_NOTE))?;
        [(WORKSHOP, CANAL, 418, 10, true), (RIVET, CANAL, 460, 7, true), (DECLINED, CANAL, 210, 5, false), (GLAZIER, YARD, 680, 16, true)].into_iter().try_for_each(
            |(id, opening, rate, lead, approved)| {
                edit.insert(QUOTES, id, [(RATE, Int(rate)), (LEAD, Int(lead)), (APPROVED, Boolean(approved))])?;
                edit.link(id, FOR_OPENING, opening)
            },
        )
    })?;

    let view = View {
        fields: Some(vec![MARK, ELEVATION, UNITS, NOTE, ALLOWANCE, BEST]),
        sort: vec![Sort { field: ALLOWANCE, descending: true, blanks_first: false }],
        group: vec![GroupBy::Value(ELEVATION)],
        ..View::default()
    };
    let mut live = view.live(&workspace, OPENINGS)?;
    assert_eq!(live.rows().collect::<Vec<_>>(), [YARD, CANAL]);
    assert_eq!(workspace.related(CANAL, &ranked)?, [WORKSHOP, RIVET]);
    let mut grid = Grid::new(EvalConfig::default());
    grid.engine_mut().set_cell_formula("Estimate", 1, 1, parse("=SUM(Register[Allowance])")?)?;
    assert_eq!(publish(&mut grid, 1, &live.selection()?)?, Some(Number(2458.0)));

    let revised = survey.refresh(&mut workspace, Refresh::Complete { previous: Some(1), position: 2, absent: Departure::Leave }, [Ok::<_, Failure>(from_yard(2))], |_| RecordId(Uuid::nil()))?;
    assert!(live.update(&workspace, &revised)?.edited.contains(&YARD));
    assert_eq!(survey.member(&canal), Some(Member::Left(CANAL)));
    assert_eq!(workspace.value(CANAL, NOTE)?, &text(INSPECTOR_NOTE));

    let repriced = workspace.edit(|edit| edit.set(RIVET, RATE, Int(405)))?;
    assert!(live.update(&workspace, &repriced)?.edited.contains(&CANAL));
    assert_eq!(workspace.related(CANAL, &ranked)?, [RIVET, WORKSHOP]);
    assert_eq!(workspace.value(CANAL, ALLOWANCE)?.as_serial_number(), Some(405.0));

    let before = workspace.revision();
    let override_note = Change::Merge { key: canal.clone(), record: Record { sheet: OPENINGS, values: [(NOTE, text("Imported note"))].into(), links: indexmap::IndexMap::default() } };
    let rejected = survey.refresh(&mut workspace, Refresh::Partial { previous: Some(2), position: 3 }, [from_yard(99), override_note].map(Ok::<_, Failure>), |_| RecordId(Uuid::nil()));
    assert_matches!(rejected, Err(Failure::Sync(RefreshError::Field(NOTE))));
    assert_eq!(workspace.revision(), before);
    assert_eq!(survey.position(), Some(&2));
    assert_eq!(workspace.value(YARD, UNITS)?, &Int(2));

    let saved = serde_json::to_vec(&(workspace.snapshot(), survey))?;
    let (snapshot, mut resumed): (Snapshot, Source<String, u64>) = crate::fixtures::decode(&saved)?;
    let mut restored = Workspace::try_from(snapshot)?;
    let returned = resumed
        .refresh(&mut restored, Refresh::Complete { previous: Some(2), position: 3, absent: Departure::Leave }, [from_canal(4), from_yard(2)].map(Ok::<_, Failure>), |_| RecordId(Uuid::nil()))?;
    assert!(returned.inserted.is_empty());
    assert_eq!(resumed.member(&canal), Some(Member::Present(CANAL)));
    assert_eq!(restored.find(MARK, text(&canal))?, Some(CANAL));
    assert_eq!(restored.value(CANAL, NOTE)?, &text(INSPECTOR_NOTE));
    assert_matches!(live.update(&restored, &returned)?.placements, deref!([_, ..]));

    let selection = live.selection()?;
    assert_eq!(selection.rows, [CANAL, YARD]);
    let sum = expression("=SUM(Allowances)", [("Allowances", ALLOWANCE)]).compile()?;
    let summary = selection.pivot(1, [("Allowance", &sum)])?;
    assert_eq!(summary.cells[&(0, 0)].values[0].as_serial_number(), Some(2980.0));
    assert_eq!(summary.cells[&(1, 0)].records, [CANAL]);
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
    assert_eq!(analytical_rows(&selection)?, [(CANAL, 405.0, 1620.0), (YARD, 680.0, 1360.0)]);
    Ok(())
}
