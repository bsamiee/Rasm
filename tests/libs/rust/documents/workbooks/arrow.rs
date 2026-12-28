use core::num::NonZero;
use core::panic::Location;
use core::{assert_matches, iter};
use std::sync::Arc;

use arrow::ipc::reader::StreamReader;
use arrow::ipc::writer::StreamWriter;
use arrow_array::cast::AsArray as _;
use arrow_array::types::Int64Type;
use arrow_array::{ArrayRef, FixedSizeBinaryArray, Int32Array, RecordBatch, RecordBatchReader as _, StringArray, TimestampMillisecondArray, UInt64Array};
use arrow_schema::extension::{Json, Uuid};
use arrow_schema::{DataType, Schema, TimeUnit};
use chrono::{NaiveDate, NaiveTime, TimeDelta};
use formualizer_common::LiteralValue;
use rasm_workbooks::arrow::{Bindings, ExchangeError, FIELD_ID, REVISION, batches, records};
use rasm_workbooks::formulas::Formula;
use rasm_workbooks::views::{Sort, View};
use rasm_workbooks::{Field, FieldId, FieldKind, Link, RecordId, Sheet, SheetId, Workbook, WorkbookId, Workspace};

use crate::errors::Failure;

// --- [FIXTURES] ------------------------------------------------------------------------

const SHEET: SheetId = SheetId(uuid::Uuid::from_u128(1));
const FIELDS: [FieldId; 10] = [
    FieldId(uuid::Uuid::from_u128(2)),
    FieldId(uuid::Uuid::from_u128(3)),
    FieldId(uuid::Uuid::from_u128(4)),
    FieldId(uuid::Uuid::from_u128(5)),
    FieldId(uuid::Uuid::from_u128(6)),
    FieldId(uuid::Uuid::from_u128(7)),
    FieldId(uuid::Uuid::from_u128(8)),
    FieldId(uuid::Uuid::from_u128(9)),
    FieldId(uuid::Uuid::from_u128(10)),
    FieldId(uuid::Uuid::from_u128(11)),
];
const EARLIER: RecordId = RecordId(uuid::Uuid::from_u128(12));
const LATER: RecordId = RecordId(uuid::Uuid::from_u128(13));
const WORKBOOK: WorkbookId = WorkbookId(uuid::Uuid::from_u128(14));

fn fixture() -> Result<Workspace, Failure> {
    let [label, quantity, elapsed, date, time, moment, choices, links, anchor, count] = FIELDS;
    let relation = Link::Forward(links).into();
    let fields = [
        Field::new("Label", FieldKind::Text),
        Field::new("Quantity", FieldKind::Integer),
        Field::new("Elapsed", FieldKind::Duration),
        Field::new("Date", FieldKind::Date),
        Field::new("Time", FieldKind::Time),
        Field::new("Moment", FieldKind::DateTime),
        Field::new("Categories", FieldKind::MultiSelect(["Urgent", "Field work"].map(|key| (key.to_owned(), key.to_owned())).into())),
        Field::new("Related", FieldKind::Link { sheet: SHEET, many: true }),
        Field::new("Anchor", FieldKind::Link { sheet: SHEET, many: false }),
        Field::new("Count", FieldKind::Count(relation)),
    ];
    let sheet = Sheet::new("Events", iter::zip(FIELDS, fields).collect::<indexmap::IndexMap<_, _>>());
    let mut workspace = Workspace::new([(WORKBOOK, Workbook::new("Events", [(SHEET, sheet)]))])?;
    let day = NaiveDate::from_ymd_opt(1959, 11, 5).ok_or(Location::caller())?;
    let time_of_day = NaiveTime::from_hms_nano_opt(13, 43, 57, 123_456_789).ok_or(Location::caller())?;
    workspace.edit(|edit| {
        edit.insert(SHEET, EARLIER, [
            (label, LiteralValue::Text(String::new())),
            (quantity, LiteralValue::Int(i64::MIN)),
            (elapsed, LiteralValue::Duration(TimeDelta::nanoseconds(-987_654_321))),
            (date, LiteralValue::Date(day)),
            (time, LiteralValue::Time(time_of_day)),
            (moment, LiteralValue::DateTime(day.and_time(time_of_day))),
            (choices, LiteralValue::Array(vec![vec![LiteralValue::Text("Field work".to_owned())], vec![LiteralValue::Text("Urgent".to_owned())]])),
        ])?;
        edit.insert(SHEET, LATER, [(quantity, LiteralValue::Int(i64::MAX)), (choices, LiteralValue::Array(vec![]))])?;
        edit.set_links(EARLIER, links, [LATER, EARLIER])?;
        edit.set_links(LATER, anchor, [EARLIER])?;
        Ok(())
    })?;
    assert_matches!(workspace.value(EARLIER, count)?, LiteralValue::Int(2));
    Ok(workspace)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn ordered_batches_round_trip_record_identity_links_choices_and_temporal_values() -> Result<(), Failure> {
    let source = fixture()?;
    let [label, quantity, elapsed, date, time, moment, choices, links, anchor, count] = FIELDS;
    let view = View {
        fields: Some(vec![links, quantity, choices, label, elapsed, date, time, moment, anchor, count]),
        sort: vec![Sort { field: quantity, descending: true, blanks_first: false }],
        ..View::default()
    };
    let selection = view.select(&source, SHEET)?;
    let mut exports = batches(&selection, NonZero::<usize>::MIN)?;
    let schema = exports.schema();
    let mut writer = StreamWriter::try_new(Vec::new(), &schema)?;
    exports.try_for_each(|batch| writer.write(&batch?))?;
    let bytes = writer.into_inner()?;
    let mut reader = StreamReader::try_new(bytes.as_slice(), None)?;
    assert_eq!(reader.schema(), schema);
    assert_eq!(reader.schema().metadata().get(REVISION), Some(&source.revision().to_string()));
    schema.field(0).try_extension_type::<Uuid>()?;
    let items = match schema.field(1).data_type() {
        DataType::LargeList(items) => Some(items),
        _ => None,
    }
    .ok_or(Location::caller())?;
    items.try_extension_type::<Uuid>()?;
    assert_eq!(schema.field(8).data_type(), &DataType::Timestamp(TimeUnit::Nanosecond, None));

    let later = reader.next().transpose()?.ok_or(Location::caller())?;
    let earlier = reader.next().transpose()?.ok_or(Location::caller())?;
    assert_matches!(reader.next(), None);
    assert_eq!((later.num_rows(), earlier.num_rows()), (1, 1));
    assert_eq!(later.column(2).as_primitive::<Int64Type>().value(0), i64::MAX);
    assert_eq!(earlier.column(2).as_primitive::<Int64Type>().value(0), i64::MIN);
    assert!(later.column(4).is_null(0));
    assert_eq!(earlier.column(4).as_string::<i64>().value(0), "");

    let earlier = earlier.project(&[7, 5, 3, 0, 2, 4, 6, 8, 1, 9, 10])?;
    let fields = earlier.schema().fields().iter().map(|field| Arc::new(field.as_ref().clone().with_name(format!("Foreign {}", field.name())))).collect::<Vec<_>>();
    let earlier = RecordBatch::try_new(Arc::new(Schema::new_with_metadata(fields, earlier.schema().metadata().clone())), earlier.columns().to_vec())?;
    let mut restored = Workspace::new(source.books().clone())?;
    let mut decoded = records(&restored, &later, None)?.chain(records(&restored, &earlier, None)?);
    restored.try_edit(|edit| {
        decoded.try_for_each(|entry| {
            let (id, record) = entry?;
            edit.merge(id, record)?;
            Ok::<_, ExchangeError>(())
        })
    })?;
    assert_eq!(restored.rows(SHEET)?.collect::<Vec<_>>(), [LATER, EARLIER]);
    assert_eq!(restored.record(EARLIER)?, source.record(EARLIER)?);
    assert_eq!(restored.record(LATER)?, source.record(LATER)?);
    assert_eq!((restored.value(EARLIER, count)?, restored.value(LATER, count)?), (&LiteralValue::Int(2), &LiteralValue::Int(0)));
    Ok(())
}

#[test]
fn an_empty_selection_keeps_its_schema_and_field_order() -> Result<(), Failure> {
    let source = fixture()?;
    let selection = View { fields: Some(FIELDS[..2].iter().copied().rev().collect()), ..View::default() }.select_from(&source, SHEET, [])?;
    let mut reader = batches(&selection, NonZero::<usize>::MIN)?;
    assert_eq!(reader.schema().fields().iter().skip(1).map(|field| field.name().as_str()).collect::<Vec<_>>(), ["Quantity", "Label"]);
    assert_matches!(reader.next(), None);
    Ok(())
}

#[test]
fn ordered_lookups_keep_nested_lists_native_and_untyped_formulas_keep_json() -> Result<(), Failure> {
    let mut source = fixture()?;
    let [labels, nested, dynamic] = [15, 16, 17].map(|id| FieldId(uuid::Uuid::from_u128(id)));
    let linked = |field| FieldKind::Lookup { relation: Link::Forward(FIELDS[7]).into(), field };
    source.revise(|snapshot| {
        let copy = Formula { expression: "=Labels".into(), bindings: [("Labels".to_owned(), labels)].into() };
        snapshot.books[&WORKBOOK].sheets[&SHEET].fields.extend([
            (labels, Field::new("Labels", linked(FIELDS[0]))),
            (nested, Field::new("Related labels", linked(labels))),
            (dynamic, Field::new("Copy", FieldKind::Formula(copy))),
        ]);
    })?;
    let selection = View { fields: Some(vec![labels, nested, dynamic]), ..View::default() }.select(&source, SHEET)?;
    let batch = batches(&selection, NonZero::<usize>::MAX)?.next().transpose()?.ok_or(Location::caller())?;
    let direct = batch.column(1).as_list::<i64>();
    assert_eq!(direct.value_offsets(), [0, 2, 2]);
    assert_eq!(direct.values().as_string::<i64>().iter().collect::<Vec<_>>(), [None, Some("")]);
    let outer = batch.column(2).as_list::<i64>();
    assert_eq!(outer.value_offsets(), [0, 2, 2]);
    let inner = outer.values().as_list::<i64>();
    assert_eq!(inner.value_offsets(), [0, 0, 2]);
    assert_eq!(inner.values().as_string::<i64>().iter().collect::<Vec<_>>(), [None, Some("")]);
    assert_eq!(batch.schema_ref().field(2).metadata().get(FIELD_ID), Some(&nested.to_string()));
    batch.schema_ref().field(3).try_extension_type::<Json>()?;
    let value = crate::fixtures::decode::<LiteralValue>(batch.column(3).as_string::<i64>().value(0).as_bytes())?;
    assert_eq!(value, LiteralValue::Array(vec![vec![LiteralValue::Empty], vec![LiteralValue::Text(String::new())]]));
    Ok(())
}

#[test]
fn a_projected_batch_cannot_silently_duplicate_or_lose_its_identity() -> Result<(), Failure> {
    let source = fixture()?;
    let selection = View::default().select(&source, SHEET)?;
    let batch = batches(&selection, NonZero::<usize>::MIN)?.next().transpose()?.ok_or(Location::caller())?;
    let duplicate = batch.project(&[0, 1, 1])?;
    let failure = records(&source, &duplicate, None).err();
    assert_matches!(failure, Some(ExchangeError::Model(rasm_workbooks::ModelError::Field { field, reason: rasm_workbooks::FieldViolation::Duplicate })) if field == FIELDS[0]);
    assert_matches!(records(&source, &batch.project(&[1])?, None).err(), Some(ExchangeError::Arrow(arrow_schema::ArrowError::SchemaError(_))));
    Ok(())
}

#[test]
fn binds_native_query_columns_and_applies_only_present_fields() -> Result<(), Failure> {
    let mut source = fixture()?;
    let [label, quantity, _, _, _, moment, _, links, _, _] = FIELDS;
    let instant = chrono::DateTime::from_timestamp_millis(-123).ok_or(Location::caller())?.naive_utc();
    let columns: [(_, ArrayRef); _] = [
        ("observed_at", Arc::new(TimestampMillisecondArray::from(vec![Some(-123)]))),
        ("record_uuid", Arc::new(FixedSizeBinaryArray::try_from_iter(iter::once(EARLIER.0.as_bytes()))?)),
        ("quantity_count", Arc::new(Int32Array::from(vec![19]))),
        ("shipment_name", Arc::new(StringArray::from(vec![None::<&str>]))),
    ];
    let query = RecordBatch::try_from_iter(columns)?;
    let mut decoded = records(&source, &query, Some(Bindings { sheet: SHEET, identity: 1, fields: &[(3, label), (0, moment), (2, quantity)] }))?;
    source.try_edit(|edit| {
        decoded.try_for_each(|entry| {
            let (id, record) = entry?;
            edit.merge(id, record)?;
            Ok::<_, ExchangeError>(())
        })
    })?;
    assert_eq!(source.value(EARLIER, quantity)?, &LiteralValue::Int(19));
    assert_eq!(source.value(EARLIER, moment)?, &LiteralValue::DateTime(instant));
    assert_eq!(source.value(EARLIER, label)?, &LiteralValue::Empty);
    assert_matches!(source.content(EARLIER, links)?, rasm_workbooks::Content::Links([LATER, EARLIER]));
    Ok(())
}

#[test]
fn a_late_lossy_value_keeps_an_arrow_merge_atomic() -> Result<(), Failure> {
    let mut source = fixture()?;
    let quantity = FIELDS[1];
    let ids = [EARLIER, LATER];
    let columns: [(_, ArrayRef); _] = [("id", Arc::new(FixedSizeBinaryArray::try_from_iter(ids.iter().map(|id| id.0.as_bytes()))?)), ("quantity", Arc::new(UInt64Array::from(vec![4, u64::MAX])))];
    let query = RecordBatch::try_from_iter(columns)?;
    let mut decoded = records(&source, &query, Some(Bindings { sheet: SHEET, identity: 0, fields: &[(1, quantity)] }))?;
    let changed = source.try_edit(|edit| {
        decoded.try_for_each(|entry| {
            let (id, record) = entry?;
            edit.merge(id, record)?;
            Ok::<_, ExchangeError>(())
        })
    });
    assert_matches!(changed, Err(ExchangeError::Value { record: LATER, field }) if field == quantity);
    assert_eq!(source.value(EARLIER, quantity)?, &LiteralValue::Int(i64::MIN));
    Ok(())
}
