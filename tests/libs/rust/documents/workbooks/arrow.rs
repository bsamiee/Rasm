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
use crate::fixtures::{choices, multi_select};
use crate::ids;

// --- [FIXTURES] ------------------------------------------------------------------------

ids!(SheetId, 1, SHEET);
ids!(FieldId, 2, LABEL, QUANTITY, ELAPSED, DATE, TIME, MOMENT, CHOICES, LINKS, ANCHOR, COUNT);
ids!(RecordId, 12, EARLIER, LATER);
ids!(WorkbookId, 14, WORKBOOK);

fn fixture() -> Result<Workspace, Failure> {
    let sheet = Sheet::new("Events", [
        (LABEL, Field::new("Label", FieldKind::Text)),
        (QUANTITY, Field::new("Quantity", FieldKind::Integer)),
        (ELAPSED, Field::new("Elapsed", FieldKind::Duration)),
        (DATE, Field::new("Date", FieldKind::Date)),
        (TIME, Field::new("Time", FieldKind::Time)),
        (MOMENT, Field::new("Moment", FieldKind::DateTime)),
        (CHOICES, multi_select("Categories", ["Urgent", "Field work"])),
        (LINKS, Field::new("Related", FieldKind::Link { sheet: SHEET, many: true })),
        (ANCHOR, Field::new("Anchor", FieldKind::Link { sheet: SHEET, many: false })),
        (COUNT, Field::new("Count", FieldKind::Count(Link::Forward(LINKS).into()))),
    ]);
    let mut workspace = Workspace::new([(WORKBOOK, Workbook::new("Events", [(SHEET, sheet)]))])?;
    let day = NaiveDate::from_ymd_opt(1959, 11, 5).ok_or(Location::caller())?;
    let time_of_day = NaiveTime::from_hms_nano_opt(13, 43, 57, 123_456_789).ok_or(Location::caller())?;
    workspace.edit(|edit| {
        edit.insert(SHEET, EARLIER, [
            (LABEL, LiteralValue::Text(String::new())),
            (QUANTITY, LiteralValue::Int(i64::MIN)),
            (ELAPSED, LiteralValue::Duration(TimeDelta::nanoseconds(-987_654_321))),
            (DATE, LiteralValue::Date(day)),
            (TIME, LiteralValue::Time(time_of_day)),
            (MOMENT, LiteralValue::DateTime(day.and_time(time_of_day))),
            (CHOICES, choices(["Field work", "Urgent"])),
        ])?;
        edit.insert(SHEET, LATER, [(QUANTITY, LiteralValue::Int(i64::MAX)), (CHOICES, choices([]))])?;
        edit.set_links(EARLIER, LINKS, [LATER, EARLIER])?;
        edit.set_links(LATER, ANCHOR, [EARLIER])
    })?;
    assert_matches!(workspace.value(EARLIER, COUNT)?, LiteralValue::Int(2));
    Ok(workspace)
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn ordered_batches_round_trip_record_identity_links_choices_and_temporal_values() -> Result<(), Failure> {
    let source = fixture()?;
    let view = View { fields: Some(vec![LINKS, QUANTITY, CHOICES, LABEL, ELAPSED, DATE, TIME, MOMENT, ANCHOR, COUNT]), sort: vec![Sort::descending(QUANTITY)], ..View::default() };
    let selection = view.select(&source, SHEET)?;
    let mut exports = batches(&selection, NonZero::<usize>::MIN)?;
    let schema = exports.schema();
    let mut writer = StreamWriter::try_new(Vec::new(), &schema)?;
    exports.try_for_each(|batch| writer.write(&batch?))?;
    let bytes = writer.into_inner()?;
    let mut reader = StreamReader::try_new(bytes.as_slice(), None)?;
    assert_eq!(reader.schema(), schema);
    assert_eq!(reader.schema().metadata().get(REVISION), Some(&source.revision.to_string()));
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
    let decoded = records(&restored, &later, None)?.chain(records(&restored, &earlier, None)?);
    restored.try_merge(decoded)?;
    assert_eq!(restored.rows(SHEET)?.collect::<Vec<_>>(), [LATER, EARLIER]);
    assert_eq!(restored.record(EARLIER)?, source.record(EARLIER)?);
    assert_eq!(restored.record(LATER)?, source.record(LATER)?);
    assert_eq!((restored.value(EARLIER, COUNT)?, restored.value(LATER, COUNT)?), (&LiteralValue::Int(2), &LiteralValue::Int(0)));
    Ok(())
}

#[test]
fn an_empty_selection_keeps_its_schema_and_field_order() -> Result<(), Failure> {
    let source = fixture()?;
    let selection = View { fields: Some(vec![QUANTITY, LABEL]), ..View::default() }.select_from(&source, SHEET, [])?;
    let mut reader = batches(&selection, NonZero::<usize>::MIN)?;
    assert_eq!(reader.schema().fields().iter().skip(1).map(|field| field.name().as_str()).collect::<Vec<_>>(), ["Quantity", "Label"]);
    assert_matches!(reader.next(), None);
    Ok(())
}

#[test]
fn ordered_lookups_keep_nested_lists_native_and_untyped_formulas_keep_json() -> Result<(), Failure> {
    let mut source = fixture()?;
    let [labels, nested, dynamic] = [15, 16, 17].map(|id| FieldId(uuid::Uuid::from_u128(id)));
    let linked = |field| FieldKind::Lookup { relation: Link::Forward(LINKS).into(), field };
    source.revise(|snapshot| {
        let copy = Formula::new("=Labels", [("Labels", labels)]);
        snapshot.books[&WORKBOOK].sheets[&SHEET].fields.extend([
            (labels, Field::new("Labels", linked(LABEL))),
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
    let value = rasm_testing::fixtures::decoded::<LiteralValue>(batch.column(3).as_string::<i64>().value(0).as_bytes())?;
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
    assert_matches!(failure, Some(ExchangeError::Model(rasm_workbooks::ModelError::Field { field: LABEL, reason: rasm_workbooks::FieldViolation::Duplicate })));
    assert_matches!(records(&source, &batch.project(&[1])?, None).err(), Some(ExchangeError::Arrow(arrow_schema::ArrowError::SchemaError(_))));
    Ok(())
}

#[test]
fn binds_native_query_columns_and_applies_only_present_fields() -> Result<(), Failure> {
    let mut source = fixture()?;
    let instant = chrono::DateTime::from_timestamp_millis(-123).ok_or(Location::caller())?.naive_utc();
    let columns: [(_, ArrayRef); _] = [
        ("observed_at", Arc::new(TimestampMillisecondArray::from(vec![Some(-123)]))),
        ("record_uuid", Arc::new(FixedSizeBinaryArray::try_from_iter(iter::once(EARLIER.0.as_bytes()))?)),
        ("quantity_count", Arc::new(Int32Array::from(vec![19]))),
        ("shipment_name", Arc::new(StringArray::from(vec![None::<&str>]))),
    ];
    let query = RecordBatch::try_from_iter(columns)?;
    let decoded = records(&source, &query, Some(Bindings { sheet: SHEET, identity: 1, fields: &[(3, LABEL), (0, MOMENT), (2, QUANTITY)] }))?;
    source.try_merge(decoded)?;
    assert_eq!(source.value(EARLIER, QUANTITY)?, &LiteralValue::Int(19));
    assert_eq!(source.value(EARLIER, MOMENT)?, &LiteralValue::DateTime(instant));
    assert_eq!(source.value(EARLIER, LABEL)?, &LiteralValue::Empty);
    assert_matches!(source.content(EARLIER, LINKS)?, rasm_workbooks::Content::Links([LATER, EARLIER]));
    Ok(())
}

#[test]
fn a_late_lossy_value_keeps_an_arrow_merge_atomic() -> Result<(), Failure> {
    let mut source = fixture()?;
    let ids = [EARLIER, LATER];
    let columns: [(_, ArrayRef); _] = [("id", Arc::new(FixedSizeBinaryArray::try_from_iter(ids.iter().map(|id| id.0.as_bytes()))?)), ("quantity", Arc::new(UInt64Array::from(vec![4, u64::MAX])))];
    let query = RecordBatch::try_from_iter(columns)?;
    let decoded = records(&source, &query, Some(Bindings { sheet: SHEET, identity: 0, fields: &[(1, QUANTITY)] }))?;
    let changed = source.try_merge(decoded);
    assert_matches!(changed, Err(ExchangeError::Value { record: LATER, field: QUANTITY }));
    assert_eq!(source.value(EARLIER, QUANTITY)?, &LiteralValue::Int(i64::MIN));
    Ok(())
}
