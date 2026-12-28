use core::iter;
use core::num::NonZero;
use core::ops::Range;
use std::collections::HashSet;
use std::sync::Arc;

use arrow_array::builder::{FixedSizeBinaryBuilder, LargeListBuilder, LargeStringBuilder};
use arrow_array::cast::AsArray;
use arrow_array::temporal_conversions::time_to_time64ns;
use arrow_array::types::{Date32Type, Date64Type, DurationMicrosecondType, DurationMillisecondType, DurationNanosecondType, DurationSecondType, Float16Type, Float32Type, Float64Type};
use arrow_array::{
    Array, ArrayRef, BooleanArray, Date32Array, DurationNanosecondArray, FixedSizeBinaryArray, Float64Array, GenericListArray, Int64Array, LargeStringArray, OffsetSizeTrait, RecordBatch,
    RecordBatchIterator, RecordBatchReader, Time64NanosecondArray, TimestampNanosecondArray, downcast_integer, downcast_temporal,
};
use arrow_schema::extension::Json;
use arrow_schema::{ArrowError, DataType, Schema, SchemaRef, TimeUnit};
use chrono::{NaiveTime, Timelike};
use formualizer_common::LiteralValue;
use indexmap::IndexMap;
use itertools::{Either, Itertools};
use uuid::Uuid;

use crate::views::Selection;
use crate::{Content, Field, FieldId, FieldKind, ModelError, Record, RecordId, SheetId, Workspace};

// --- [SCHEMA] ---------------------------------------------------------------------------

const SHEET_ID: &str = "workbooks.sheet_id";
const FIELD_ID: &str = "workbooks.field_id";
const RECORD_ID: &str = "workbooks.record_id";
const UUID_WIDTH: i32 = 16;

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum ExchangeError {
    #[error(transparent)]
    Model(#[from] ModelError),
    #[error(transparent)]
    Arrow(#[from] ArrowError),
    #[error("Arrow row {0} has no record UUID")]
    Identity(usize),
    #[error("record {record}, field {field} cannot be converted losslessly")]
    Value { record: RecordId, field: FieldId },
}

#[derive(Debug, Clone, Copy)]
pub struct Bindings<'columns> {
    pub sheet: SheetId,
    pub identity: usize,
    pub fields: &'columns [(usize, FieldId)],
}

enum Reader<'array> {
    Scalar(Box<dyn Fn(usize) -> Option<LiteralValue> + 'array>),
    Links(&'array dyn Array),
}

fn physical(kind: &FieldKind) -> DataType {
    match kind {
        FieldKind::Text | FieldKind::Select(_) | FieldKind::Lookup { .. } | FieldKind::Rollup { .. } | FieldKind::Formula(_) => DataType::LargeUtf8,
        FieldKind::Number => DataType::Float64,
        FieldKind::Integer | FieldKind::Count(_) => DataType::Int64,
        FieldKind::Boolean => DataType::Boolean,
        FieldKind::Date => DataType::Date32,
        FieldKind::DateTime => DataType::Timestamp(TimeUnit::Nanosecond, None),
        FieldKind::Time => DataType::Time64(TimeUnit::Nanosecond),
        FieldKind::Duration => DataType::Duration(TimeUnit::Nanosecond),
        FieldKind::Link { many: false, .. } => DataType::FixedSizeBinary(UUID_WIDTH),
        FieldKind::Link { many: true, .. } =>
            DataType::LargeList(Arc::new(arrow_schema::Field::new(arrow_schema::Field::LIST_FIELD_DEFAULT_NAME, DataType::FixedSizeBinary(UUID_WIDTH), false)
                .with_extension_type(arrow_schema::extension::Uuid))),
        FieldKind::MultiSelect(_) => DataType::LargeList(Arc::new(arrow_schema::Field::new(arrow_schema::Field::LIST_FIELD_DEFAULT_NAME, DataType::LargeUtf8, false))),
    }
}

fn column(id: FieldId, definition: &Field) -> arrow_schema::Field {
    let field = arrow_schema::Field::new(&definition.name, physical(&definition.kind), !definition.required).with_metadata([(FIELD_ID, id.to_string())]);
    match &definition.kind {
        FieldKind::Link { many: false, .. } => field.with_extension_type(arrow_schema::extension::Uuid),
        FieldKind::Lookup { .. } | FieldKind::Rollup { .. } | FieldKind::Formula(_) => field.with_extension_type(Json::default()),
        _ => field,
    }
}

// --- [EXPORT] ---------------------------------------------------------------------------

pub fn batches<'selection>(
    selection: &'selection Selection<'_>, size: NonZero<usize>,
) -> Result<impl RecordBatchReader + 'selection, ExchangeError> {
    let workbook = selection.workspace;
    let sheet = workbook.sheet(selection.sheet)?;
    let definitions = selection.fields.iter().copied().map(|id| sheet.fields.get(&id).map(|field| (id, field)).ok_or(ModelError::MissingField(id)))
        .collect::<Result<Vec<_>, _>>()?;
    distinct(definitions.iter().map(|&(id, _)| id))?;
    let identity = arrow_schema::Field::new("record_id", DataType::FixedSizeBinary(UUID_WIDTH), false)
        .with_metadata([(RECORD_ID, selection.sheet.to_string())]).with_extension_type(arrow_schema::extension::Uuid);
    let schema = Arc::new(Schema::new_with_metadata(
        iter::once(identity).chain(definitions.iter().map(|&(id, field)| column(id, field))).collect::<Vec<_>>(),
        [(SHEET_ID, selection.sheet.to_string())],
    ));
    let output = Arc::clone(&schema);
    let records = selection.rows.chunks(size.get()).map(move |rows| encode(workbook, &output, &definitions, rows).map_err(arrow_error));
    Ok(RecordBatchIterator::new(records, schema))
}

fn encode(workbook: &Workspace, schema: &SchemaRef, columns: &[(FieldId, &Field)], rows: &[RecordId]) -> Result<RecordBatch, ExchangeError> {
    let records = rows.iter().map(|&id| workbook.record(id).map(|row| (id, row))).collect::<Result<Vec<_>, _>>()?;
    let identity: ArrayRef = Arc::new(FixedSizeBinaryArray::try_from_iter(rows.iter().map(|id| id.0.as_bytes()))?);
    let arrays = iter::once(Ok(identity)).chain(columns.iter().copied().zip(schema.fields().iter().skip(1)).map(|((id, field), target)| {
        let values = records.iter().map(|&row| (row.0, workbook.state.content_from(row, (id, field))));
        encode_column(id, values, target.data_type(), &field.kind)
    })).collect::<Result<Vec<_>, _>>()?;
    Ok(RecordBatch::try_new(Arc::clone(schema), arrays)?)
}

fn encode_column<'value>(
    field: FieldId, mut values: impl Iterator<Item = (RecordId, Content<'value>)>, target: &DataType, kind: &FieldKind,
) -> Result<ArrayRef, ExchangeError> {
    macro_rules! scalar {
        ($array:ty, $pattern:pat => $value:expr) => {
            collect_scalars::<$array, _>(field, values, |content| match content {
                $pattern => $value,
                _ => None,
            })
        };
    }
    let invalid = |record| ExchangeError::Value { record, field };
    match (kind, target) {
        (FieldKind::Link { many: true, .. }, DataType::LargeList(items)) => {
            let mut list = LargeListBuilder::new(FixedSizeBinaryBuilder::new(UUID_WIDTH)).with_field(Arc::clone(items));
            values.map(|(record, content)| links(content).ok_or_else(|| invalid(record))).try_for_each(|targets| {
                targets?.iter().try_for_each(|id| list.values().append_value(id.0.as_bytes()))?;
                list.append(true);
                Ok::<_, ExchangeError>(())
            })?;
            Ok(Arc::new(list.finish()))
        }
        (FieldKind::Link { many: false, .. }, _) => {
            let mut ids = FixedSizeBinaryBuilder::new(UUID_WIDTH);
            values.try_for_each(|(record, content)| match links(content) {
                Some([]) => Ok(ids.append_null()),
                Some([id]) => ids.append_value(id.0.as_bytes()).map_err(ExchangeError::from),
                _ => Err(invalid(record)),
            })?;
            Ok(Arc::new(ids.finish()))
        }
        (FieldKind::MultiSelect(_), DataType::LargeList(items)) => {
            let mut list = LargeListBuilder::new(LargeStringBuilder::new()).with_field(Arc::clone(items));
            values.try_for_each(|(record, content)| match content {
                Content::Value(LiteralValue::Empty) => Ok(list.append_null()),
                Content::Value(LiteralValue::Array(rows)) => rows.iter().map(|row| choice(row).ok_or_else(|| invalid(record)))
                    .process_results(|items| list.append_value(items.map(Some))),
                _ => Err(invalid(record)),
            })?;
            Ok(Arc::new(list.finish()))
        }
        (FieldKind::Lookup { .. } | FieldKind::Rollup { .. } | FieldKind::Formula(_), _) => values.map(|(record, content)| match content {
            Content::Value(LiteralValue::Empty) => Ok(None),
            Content::Value(value) => serde_json::to_string(value).map(Some).map_err(|source| ArrowError::ExternalError(Box::new(source)).into()),
            Content::Links(_) => Err(invalid(record)),
        }).process_results(|output| -> ArrayRef { Arc::new(output.collect::<LargeStringArray>()) }),
        (FieldKind::Text | FieldKind::Select(_), _) => scalar!(LargeStringArray, LiteralValue::Text(value) => Some(value.as_str())),
        (FieldKind::Number, _) => scalar!(Float64Array, LiteralValue::Number(value) => Some(*value)),
        (FieldKind::Integer | FieldKind::Count(_), _) => scalar!(Int64Array, LiteralValue::Int(value) => Some(*value)),
        (FieldKind::Boolean, _) => scalar!(BooleanArray, LiteralValue::Boolean(value) => Some(*value)),
        (FieldKind::Date, _) => scalar!(Date32Array, LiteralValue::Date(value) => Some(value.to_epoch_days())),
        (FieldKind::DateTime, _) =>
            scalar!(TimestampNanosecondArray, LiteralValue::DateTime(value) => (value.nanosecond() < 1_000_000_000).then(|| value.and_utc().timestamp_nanos_opt()).flatten()),
        (FieldKind::Time, _) => scalar!(Time64NanosecondArray, LiteralValue::Time(value) => (value.nanosecond() < 1_000_000_000).then(|| time_to_time64ns(*value))),
        (FieldKind::Duration, _) => scalar!(DurationNanosecondArray, LiteralValue::Duration(value) => value.num_nanoseconds()),
        (FieldKind::MultiSelect(_) | FieldKind::Link { many: true, .. }, _) => Err(ArrowError::SchemaError(format!("field {field} has no list storage")).into()),
    }
}

fn arrow_error(error: ExchangeError) -> ArrowError {
    match error {
        ExchangeError::Arrow(error) => error,
        other => ArrowError::ExternalError(Box::new(other)),
    }
}

fn links(content: Content<'_>) -> Option<&[RecordId]> {
    match content {
        Content::Links(ids) => Some(ids),
        Content::Value(_) => None,
    }
}

fn choice(row: &[LiteralValue]) -> Option<&str> {
    match row {
        [LiteralValue::Text(value)] => Some(value),
        _ => None,
    }
}

fn collect_scalars<'value, A, T>(
    field: FieldId, values: impl Iterator<Item = (RecordId, Content<'value>)>, encode: impl Fn(&'value LiteralValue) -> Option<T>,
) -> Result<ArrayRef, ExchangeError>
where A: Array + FromIterator<Option<T>> + 'static {
    values.map(|(record, content)| match content {
        Content::Value(LiteralValue::Empty) => Ok(None),
        Content::Value(value) => encode(value).map(Some).ok_or(ExchangeError::Value { record, field }),
        Content::Links(_) => Err(ExchangeError::Value { record, field }),
    }).process_results(|output| -> ArrayRef { Arc::new(output.collect::<A>()) })
}

// --- [IMPORT] ---------------------------------------------------------------------------

pub fn records<'batch>(
    workbook: &Workspace, batch: &'batch RecordBatch, bindings: Option<Bindings<'_>>,
) -> Result<impl ExactSizeIterator<Item = Result<(RecordId, Record), ExchangeError>> + use<'batch>, ExchangeError> {
    let (sheet, identity, fields) = match bindings {
        Some(Bindings { sheet, identity, fields }) => (sheet, identity, Either::Left(fields.iter().copied().map(Ok))),
        None => {
            let (sheet, identity, fields) = embedded(batch.schema_ref())?;
            (sheet, identity, Either::Right(fields))
        }
    };
    workbook.sheet(sheet)?;
    let keys = batch.columns().get(identity).and_then(|array| array.as_fixed_size_binary_opt()).filter(|keys| keys.value_length() == UUID_WIDTH)
        .ok_or_else(|| ArrowError::SchemaError(format!("identity column {identity} needs fixed-size binary UUID storage")))?;
    let mut seen = HashSet::new();
    let columns = fields.map(|binding| {
        let (position, id) = binding?;
        seen.insert(id).then_some(()).ok_or(ModelError::DuplicateField(id))?;
        let kind = &workbook.field(sheet, id)?.kind;
        match (kind.computed(), bindings.is_some()) {
            (true, true) => Err(ModelError::Computed(id).into()),
            (true, false) => Ok(None),
            (false, _) => {
                let array = batch.columns().get(position).ok_or_else(|| ArrowError::SchemaError(format!("column {position} for field {id} is missing")))?;
                let expected = physical(kind);
                let actual = array.data_type();
                compatible(actual, &expected).then_some(()).ok_or_else(|| ArrowError::SchemaError(format!("field {id} uses {actual}, expected {expected}")))?;
                let reader = match kind {
                    FieldKind::Link { .. } => Some(Reader::Links(array.as_ref())),
                    _ => scalar_reader(array.as_ref()),
                }.ok_or_else(|| ArrowError::SchemaError(format!("field {id} has no reader for {actual}")))?;
                Ok(Some((id, reader)))
            }
        }
    }).filter_map(Result::transpose).collect::<Result<Vec<_>, ExchangeError>>()?;

    Ok((0..batch.num_rows()).map(move |row| {
        let record = record_id(keys, row).ok_or(ExchangeError::Identity(row))?;
        let mut decoded = Record { sheet, values: IndexMap::new(), links: IndexMap::new() };
        columns.iter().try_for_each(|(field, reader)| {
            let field = *field;
            let error = ExchangeError::Value { record, field };
            match reader {
                Reader::Links(column) => {
                    decoded.links.insert(field, decode_links(column, row).ok_or(error)?);
                }
                Reader::Scalar(read) => {
                    decoded.values.insert(field, read(row).ok_or(error)?);
                }
            }
            Ok::<_, ExchangeError>(())
        })?;
        Ok((record, decoded))
    }))
}

fn embedded(schema: &Schema) -> Result<(SheetId, usize, impl Iterator<Item = Result<(usize, FieldId), ArrowError>>), ArrowError> {
    let sheet = metadata_id(schema.metadata().get(SHEET_ID), SHEET_ID).map(SheetId)?;
    let identity = schema.fields().iter().positions(|field| field.metadata().contains_key(RECORD_ID)).exactly_one()
        .map_err(|_| ArrowError::SchemaError("one record identity column is required".to_owned()))?;
    let declared = metadata_id(schema.field(identity).metadata().get(RECORD_ID), RECORD_ID).map(SheetId)?;
    (declared == sheet).then_some(()).ok_or_else(|| ArrowError::SchemaError(format!("record identities belong to sheet {declared}, expected {sheet}")))?;
    let fields = schema.fields().iter().enumerate().filter(move |(position, _)| *position != identity)
        .map(|(position, field)| metadata_id(field.metadata().get(FIELD_ID), FIELD_ID).map(|id| (position, FieldId(id))));
    Ok((sheet, identity, fields))
}

fn metadata_id(value: Option<&String>, key: &str) -> Result<Uuid, ArrowError> {
    value.and_then(|id| id.parse().ok()).ok_or_else(|| ArrowError::SchemaError(format!("{key} must contain a UUID")))
}

fn distinct(fields: impl Iterator<Item = FieldId>) -> Result<(), ModelError> {
    fields.duplicates().next().map_or(Ok(()), |field| Err(ModelError::DuplicateField(field)))
}

fn compatible(actual: &DataType, expected: &DataType) -> bool {
    match (actual, expected) {
        (DataType::Null, _) | (DataType::Utf8 | DataType::Utf8View, DataType::LargeUtf8) | (DataType::Date64, DataType::Date32)
        | (DataType::Timestamp(_, None), DataType::Timestamp(_, None)) | (DataType::Time32(_) | DataType::Time64(_), DataType::Time64(_)) | (DataType::Duration(_), DataType::Duration(_)) => true,
        (actual, DataType::Int64) => actual.is_integer(),
        (actual, DataType::Float64) => actual.is_floating(),
        (DataType::List(actual) | DataType::LargeList(actual), DataType::LargeList(expected)) => compatible(actual.data_type(), expected.data_type()),
        _ => actual == expected,
    }
}

fn record_id(array: &FixedSizeBinaryArray, index: usize) -> Option<RecordId> {
    array.is_valid(index).then(|| Uuid::from_slice(array.value(index)).ok().map(RecordId)).flatten()
}

fn decode_links(array: &dyn Array, row: usize) -> Option<Vec<RecordId>> {
    match array.data_type() {
        _ if array.is_null(row) || matches!(array.data_type(), DataType::Null) => Some(Vec::new()),
        DataType::FixedSizeBinary(_) => record_id(array.as_fixed_size_binary_opt()?, row).map(|id| vec![id]),
        _ => {
            let (items, indices) = list_span(array, row)?;
            let ids = items.as_fixed_size_binary_opt()?;
            indices.map(|index| record_id(ids, index)).collect()
        }
    }
}

fn decode_scalar(array: &dyn Array, row: usize) -> Option<LiteralValue> {
    match array.data_type() {
        _ if array.is_null(row) || matches!(array.data_type(), DataType::Null) => Some(LiteralValue::Empty),
        DataType::Utf8 | DataType::LargeUtf8 | DataType::Utf8View => text(array, row).map(|value| LiteralValue::Text(value.to_owned())),
        DataType::Int8 => integer::<Int8Type>(array, row),
        DataType::Int16 => integer::<Int16Type>(array, row),
        DataType::Int32 => integer::<Int32Type>(array, row),
        DataType::Int64 => integer::<Int64Type>(array, row),
        DataType::UInt8 => integer::<UInt8Type>(array, row),
        DataType::UInt16 => integer::<UInt16Type>(array, row),
        DataType::UInt32 => integer::<UInt32Type>(array, row),
        DataType::UInt64 => integer::<UInt64Type>(array, row),
        DataType::Float16 => number(array.as_primitive_opt::<Float16Type>()?.value(row).to_f64()),
        DataType::Float32 => number(f64::from(array.as_primitive_opt::<Float32Type>()?.value(row))),
        DataType::Float64 => number(array.as_primitive_opt::<Float64Type>()?.value(row)),
        DataType::Boolean => Some(LiteralValue::Boolean(array.as_boolean_opt()?.value(row))),
        DataType::Date32 => array.as_primitive_opt::<Date32Type>()?.value_as_date(row).map(LiteralValue::Date),
        DataType::Date64 => array.as_primitive_opt::<Date64Type>()?.value_as_datetime(row).filter(|value| value.time() == NaiveTime::MIN).map(|value| LiteralValue::Date(value.date())),
        DataType::Timestamp(TimeUnit::Second, None) => temporal::<TimestampSecondType>(array, row),
        DataType::Timestamp(TimeUnit::Millisecond, None) => temporal::<TimestampMillisecondType>(array, row),
        DataType::Timestamp(TimeUnit::Microsecond, None) => temporal::<TimestampMicrosecondType>(array, row),
        DataType::Timestamp(TimeUnit::Nanosecond, None) => temporal::<TimestampNanosecondType>(array, row),
        DataType::Time32(TimeUnit::Second) => temporal::<Time32SecondType>(array, row),
        DataType::Time32(TimeUnit::Millisecond) => temporal::<Time32MillisecondType>(array, row),
        DataType::Time64(TimeUnit::Microsecond) => temporal::<Time64MicrosecondType>(array, row),
        DataType::Time64(TimeUnit::Nanosecond) => temporal::<Time64NanosecondType>(array, row),
        DataType::Duration(TimeUnit::Second) => temporal::<DurationSecondType>(array, row),
        DataType::Duration(TimeUnit::Millisecond) => temporal::<DurationMillisecondType>(array, row),
        DataType::Duration(TimeUnit::Microsecond) => temporal::<DurationMicrosecondType>(array, row),
        DataType::Duration(TimeUnit::Nanosecond) => temporal::<DurationNanosecondType>(array, row),
        DataType::List(_) | DataType::LargeList(_) => {
            let (items, indices) = list_span(array, row)?;
            indices.map(|index| text(items, index).map(|value| vec![LiteralValue::Text(value.to_owned())])).collect::<Option<Vec<_>>>().map(LiteralValue::Array)
        }
        _ => None,
    }
}

fn integer<T>(array: &dyn Array, row: usize) -> Option<LiteralValue>
where
    T: ArrowPrimitiveType,
    i64: TryFrom<T::Native>,
{
    i64::try_from(array.as_primitive_opt::<T>()?.value(row)).ok().map(LiteralValue::Int)
}

fn number(value: f64) -> Option<LiteralValue> { value.is_finite().then_some(LiteralValue::Number(value)) }

fn temporal<T: ArrowTemporalType>(array: &dyn Array, row: usize) -> Option<LiteralValue>
where i64: From<T::Native>
{
    let values = array.as_primitive_opt::<T>()?;
    match values.data_type() {
        DataType::Timestamp(_, None) => values.value_as_datetime(row).map(LiteralValue::DateTime),
        DataType::Time32(_) | DataType::Time64(_) => values.value_as_time(row).map(LiteralValue::Time),
        DataType::Duration(_) => values.value_as_duration(row).map(LiteralValue::Duration),
        _ => None,
    }
}

fn text(array: &dyn Array, index: usize) -> Option<&str> {
    array.is_valid(index).then_some(())?;
    match array.data_type() {
        DataType::Utf8 => array.as_string_opt::<i32>().map(|values| values.value(index)),
        DataType::LargeUtf8 => array.as_string_opt::<i64>().map(|values| values.value(index)),
        DataType::Utf8View => array.as_string_view_opt().map(|values| values.value(index)),
        _ => None,
    }
}

fn list_span(array: &dyn Array, row: usize) -> Option<(&dyn Array, Range<usize>)> {
    match array.data_type() {
        DataType::List(_) => array.as_list_opt::<i32>().map(|items| range(items, row)),
        DataType::LargeList(_) => array.as_list_opt::<i64>().map(|items| range(items, row)),
        _ => None,
    }
}

fn range<Offset>(items: &GenericListArray<Offset>, row: usize) -> (&dyn Array, Range<usize>)
where Offset: OffsetSizeTrait {
    let offsets = items.value_offsets();
    (items.values().as_ref(), offsets[row].as_usize()..offsets[row + 1].as_usize())
}
