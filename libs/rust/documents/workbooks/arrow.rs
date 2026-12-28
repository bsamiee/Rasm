use core::iter;
use core::num::NonZero;
use core::ops::Range;
use std::collections::HashSet;
use std::sync::Arc;

use arrow_array::builder::{FixedSizeBinaryBuilder, LargeListBuilder, NullBufferBuilder, OffsetBufferBuilder};
use arrow_array::cast::AsArray as _;
use arrow_array::temporal_conversions::time_to_time64ns;
use arrow_array::types::{ArrowTemporalType, DurationMicrosecondType, DurationMillisecondType, DurationNanosecondType, DurationSecondType, Float16Type, Float32Type, Float64Type};
use arrow_array::{
    Array, ArrayRef, ArrowPrimitiveType, BooleanArray, Date32Array, DurationNanosecondArray, FixedSizeBinaryArray, Float64Array, GenericListArray, Int64Array, LargeListArray, LargeStringArray,
    OffsetSizeTrait, RecordBatch, RecordBatchIterator, RecordBatchReader, Time64NanosecondArray, TimestampNanosecondArray, downcast_integer, downcast_temporal,
};
use arrow_schema::extension::Json;
use arrow_schema::{ArrowError, DataType, Field, FieldRef, Schema, SchemaRef, TimeUnit};
use chrono::{NaiveTime, Timelike as _};
use formualizer_common::LiteralValue;
use indexmap::IndexMap;
use itertools::{Either, Itertools as _};
use uuid::Uuid;

use crate::views::Selection;
use crate::{Content, FieldId, FieldKind, ModelError, Output, Record, RecordId, SheetId, Workspace};

// --- [VALUES] --------------------------------------------------------------------------

pub const FIELD_ID: &str = "workbooks.field_id";
pub const REVISION: &str = "workbooks.revision";
pub const SHEET_ID: &str = "workbooks.sheet_id";

const UUID_WIDTH: i32 = 16;

// --- [TYPES] ---------------------------------------------------------------------------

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
    Scalar(Box<dyn Fn(usize) -> Option<LiteralValue> + Send + Sync + 'array>),
    Links(&'array dyn Array),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SCHEMA]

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
        FieldKind::Link { many: true, .. } => DataType::LargeList(Arc::new(Field::new_list_field(DataType::FixedSizeBinary(UUID_WIDTH), false).with_extension_type(arrow_schema::extension::Uuid))),
        FieldKind::MultiSelect(_) => DataType::new_large_list(DataType::LargeUtf8, false),
    }
}

fn compatible(actual: &DataType, expected: &DataType) -> bool {
    let same_shape = actual == expected;
    match (actual, expected) {
        (DataType::Null, _)
        | (DataType::Utf8 | DataType::Utf8View, DataType::LargeUtf8)
        | (DataType::Date64, DataType::Date32)
        | (DataType::Timestamp(_, None), DataType::Timestamp(_, None))
        | (DataType::Time32(_) | DataType::Time64(_), DataType::Time64(_))
        | (DataType::Duration(_), DataType::Duration(_)) => true,
        (actual, DataType::Int64) => actual.is_integer(),
        (actual, DataType::Float64) => actual.is_floating(),
        (DataType::List(actual) | DataType::LargeList(actual), DataType::LargeList(expected)) => compatible(actual.data_type(), expected.data_type()),
        _ => same_shape,
    }
}

// --- [ENCODING]

pub fn batches<'selection>(selection: &'selection Selection<'_>, size: NonZero<usize>) -> Result<impl RecordBatchReader + 'selection, ExchangeError> {
    let workbook = selection.workspace;
    let mut seen = HashSet::with_capacity(selection.fields.len());
    let definitions = selection
        .fields
        .iter()
        .copied()
        .map(|id| {
            seen.insert(id).ok_or(ModelError::Field { field: id, reason: crate::FieldViolation::Duplicate })?;
            workbook.output(selection.sheet, id).map(|output| (id, output))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let identity = Field::new("record_id", DataType::FixedSizeBinary(UUID_WIDTH), false).with_metadata([(SHEET_ID, selection.sheet.to_string())]).with_extension_type(arrow_schema::extension::Uuid);
    let columns = iter::once(identity).chain(definitions.iter().map(|&(id, output)| column(id, output))).collect::<Vec<_>>();
    let schema = Arc::new(Schema::new_with_metadata(columns, [(REVISION, workbook.revision().to_string())]));
    let output = schema.clone();
    let records = selection.rows.chunks(size.get()).map(move |rows| encode(workbook, &output, &definitions, rows).map_err(arrow_error));
    Ok(RecordBatchIterator::new(records, schema))
}

fn arrow_error(error: ExchangeError) -> ArrowError {
    match error {
        ExchangeError::Arrow(error) => error,
        other @ (ExchangeError::Model(_) | ExchangeError::Identity(_) | ExchangeError::Value { .. }) => ArrowError::ExternalError(Box::new(other)),
    }
}

fn column(id: FieldId, output: Output<'_>) -> Field {
    let item = Field::new_list_field(physical(output.kind), true);
    let leaf = match output.kind {
        FieldKind::Link { many: false, .. } => item.with_extension_type(arrow_schema::extension::Uuid),
        FieldKind::Rollup { .. } | FieldKind::Formula(_) => item.with_extension_type(Json::default()),
        FieldKind::Link { many: true, .. }
        | FieldKind::Text
        | FieldKind::Number
        | FieldKind::Integer
        | FieldKind::Boolean
        | FieldKind::Date
        | FieldKind::DateTime
        | FieldKind::Time
        | FieldKind::Duration
        | FieldKind::Select(_)
        | FieldKind::MultiSelect(_)
        | FieldKind::Lookup { .. }
        | FieldKind::Count(_) => item,
    };
    let mut field = (0..output.depth).fold(leaf, |element, _| Field::new_list_field(DataType::LargeList(Arc::new(element)), true));
    field.metadata_mut().insert(FIELD_ID, id.to_string());
    field.with_name(&output.field.name).with_nullable(!output.field.required)
}

fn encode(workbook: &Workspace, schema: &SchemaRef, columns: &[(FieldId, Output<'_>)], rows: &[RecordId]) -> Result<RecordBatch, ExchangeError> {
    let records = rows.iter().map(|&id| workbook.record(id).map(|row| (id, row))).collect::<Result<Vec<_>, _>>()?;
    let identity: ArrayRef = Arc::new(FixedSizeBinaryArray::try_from_iter(rows.iter().map(|id| id.0.as_bytes()))?);
    let arrays = iter::once(Ok(identity))
        .chain(columns.iter().copied().zip(schema.fields().iter().skip(1)).map(|((id, output), target)| {
            let values = records.iter().map(|&row| (row.0, workbook.state.content_from(row, (id, output.field))));
            encode_column(id, values, target.data_type(), output.kind)
        }))
        .collect::<Result<Vec<_>, _>>()?;
    Ok(RecordBatch::try_new(schema.clone(), arrays)?)
}

fn encode_column<'value>(field: FieldId, mut values: impl Iterator<Item = (RecordId, Content<'value>)>, target: &DataType, kind: &FieldKind) -> Result<ArrayRef, ExchangeError> {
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
            let mut list = LargeListBuilder::new(FixedSizeBinaryBuilder::new(UUID_WIDTH)).with_field(items.clone());
            values.map(|(record, content)| links(content).ok_or(invalid(record))).try_for_each(|targets| {
                targets?.iter().try_for_each(|id| list.values().append_value(id.0.as_bytes()))?;
                list.append(true);
                Ok::<_, ExchangeError>(())
            })?;
            Ok(Arc::new(list.finish()))
        }
        (FieldKind::Link { many: false, .. }, _) => {
            let mut ids = FixedSizeBinaryBuilder::new(UUID_WIDTH);
            values.try_for_each(|(record, content)| match links(content) {
                Some([]) => {
                    ids.append_null();
                    Ok(())
                }
                Some([id]) => ids.append_value(id.0.as_bytes()).map_err(ExchangeError::from),
                _ => Err(invalid(record)),
            })?;
            Ok(Arc::new(ids.finish()))
        }
        (
            FieldKind::Text
            | FieldKind::Number
            | FieldKind::Integer
            | FieldKind::Boolean
            | FieldKind::Date
            | FieldKind::DateTime
            | FieldKind::Time
            | FieldKind::Duration
            | FieldKind::Select(_)
            | FieldKind::MultiSelect(_)
            | FieldKind::Lookup { .. }
            | FieldKind::Count(_)
            | FieldKind::Rollup { .. }
            | FieldKind::Formula(_),
            DataType::LargeList(items),
        ) => encode_list(field, &mut values, items, kind),
        (FieldKind::Lookup { .. } | FieldKind::Rollup { .. } | FieldKind::Formula(_), _) =>
            values.map(|(record, content)| json_value(content, invalid(record))).process_results(|output| -> ArrayRef { Arc::new(output.collect::<LargeStringArray>()) }),
        (FieldKind::Text | FieldKind::Select(_) | FieldKind::MultiSelect(_), _) => scalar!(LargeStringArray, LiteralValue::Text(value) => Some(value.as_str())),
        (FieldKind::Number, _) => scalar!(Float64Array, LiteralValue::Number(value) => Some(*value)),
        (FieldKind::Integer | FieldKind::Count(_), _) => scalar!(Int64Array, LiteralValue::Int(value) => Some(*value)),
        (FieldKind::Boolean, _) => scalar!(BooleanArray, LiteralValue::Boolean(value) => Some(*value)),
        (FieldKind::Date, _) => scalar!(Date32Array, LiteralValue::Date(value) => Some(value.to_epoch_days())),
        (FieldKind::DateTime, _) => scalar!(TimestampNanosecondArray, LiteralValue::DateTime(value) => (value.nanosecond() < 1_000_000_000).then(|| value.and_utc().timestamp_nanos_opt()).flatten()),
        (FieldKind::Time, _) => scalar!(Time64NanosecondArray, LiteralValue::Time(value) => (value.nanosecond() < 1_000_000_000).then(|| time_to_time64ns(*value))),
        (FieldKind::Duration, _) => scalar!(DurationNanosecondArray, LiteralValue::Duration(value) => value.num_nanoseconds()),
        (FieldKind::Link { many: true, .. }, _) => Err(ArrowError::SchemaError(format!("field {field} has no list storage")).into()),
    }
}

const fn links(content: Content<'_>) -> Option<&[RecordId]> {
    match content {
        Content::Links(ids) => Some(ids),
        Content::Value(_) => None,
    }
}

fn encode_list(field: FieldId, values: &mut dyn Iterator<Item = (RecordId, Content<'_>)>, items: &FieldRef, kind: &FieldKind) -> Result<ArrayRef, ExchangeError> {
    let capacity = values.size_hint().0;
    let mut offsets = OffsetBufferBuilder::new(capacity);
    let mut validity = NullBufferBuilder::new(capacity);
    let elements = values
        .map(|(record, content)| {
            let rows = match content {
                Content::Value(LiteralValue::Empty) => Ok(None),
                Content::Value(LiteralValue::Array(rows)) => Ok(Some(rows)),
                Content::Value(_) | Content::Links(_) => Err(ExchangeError::Value { record, field }),
            }?;
            validity.append(rows.is_some());
            let rows = rows.map_or(&[][..], Vec::as_slice);
            offsets.push_length(rows.len());
            Ok::<_, ExchangeError>(rows.iter().flatten().map(move |value| (record, Content::Value(value))))
        })
        .flatten_ok()
        .process_results(|members| encode_column(field, members, items.data_type(), kind))??;
    Ok(Arc::new(LargeListArray::try_new(items.clone(), offsets.finish(), elements, validity.finish())?))
}

fn json_value(content: Content<'_>, error: ExchangeError) -> Result<Option<String>, ExchangeError> {
    match content {
        Content::Value(LiteralValue::Empty) => Ok(None),
        Content::Value(value) => serde_json::to_string(value).map(Some).map_err(|source| ArrowError::ExternalError(Box::new(source)).into()),
        Content::Links(_) => Err(error),
    }
}

fn collect_scalars<'value, A, T>(field: FieldId, values: impl Iterator<Item = (RecordId, Content<'value>)>, encode: impl Fn(&'value LiteralValue) -> Option<T>) -> Result<ArrayRef, ExchangeError>
where A: Array + FromIterator<Option<T>> + 'static {
    values
        .map(|(record, content)| match content {
            Content::Value(LiteralValue::Empty) => Ok(None),
            Content::Value(value) => encode(value).map(Some).ok_or(ExchangeError::Value { record, field }),
            Content::Links(_) => Err(ExchangeError::Value { record, field }),
        })
        .process_results(|output| -> ArrayRef { Arc::new(output.collect::<A>()) })
}

// --- [DECODING]

pub fn records<'batch>(
    workbook: &Workspace,
    batch: &'batch RecordBatch,
    bindings: Option<Bindings<'_>>,
) -> Result<impl ExactSizeIterator<Item = Result<(RecordId, Record), ExchangeError>> + use<'batch>, ExchangeError> {
    let (sheet, identity, fields) = match bindings {
        Some(Bindings { sheet, identity, fields }) => (sheet, identity, Either::Left(fields.iter().copied().map(Ok))),
        None => {
            let (sheet, identity, fields) = embedded(batch.schema_ref())?;
            (sheet, identity, Either::Right(fields))
        }
    };
    workbook.sheet(sheet)?;
    let keys = batch
        .columns()
        .get(identity)
        .and_then(|array| array.as_fixed_size_binary_opt())
        .filter(|keys| keys.value_length() == UUID_WIDTH)
        .ok_or_else(|| ArrowError::SchemaError(format!("identity column {identity} needs fixed-size binary UUID storage")))?;
    let mut seen = HashSet::new();
    let columns = fields
        .map(|binding| {
            let (position, id) = binding?;
            seen.insert(id).then_some(()).ok_or(ModelError::Field { field: id, reason: crate::FieldViolation::Duplicate })?;
            let kind = &workbook.field(sheet, id)?.kind;
            match (kind.computed(), bindings.is_some()) {
                (true, true) => Err(ModelError::Field { field: id, reason: crate::FieldViolation::Computed }.into()),
                (true, false) => Ok(None),
                (false, _) => {
                    let array = batch.columns().get(position).ok_or_else(|| ArrowError::SchemaError(format!("column {position} for field {id} is missing")))?;
                    let expected = physical(kind);
                    let actual = array.data_type();
                    compatible(actual, &expected).then_some(()).ok_or_else(|| ArrowError::SchemaError(format!("field {id} uses {actual}, expected {expected}")))?;
                    let reader = match kind.link() {
                        Some(_) => Some(Reader::Links(array.as_ref())),
                        None => scalar_reader(array.as_ref()),
                    }
                    .ok_or_else(|| ArrowError::SchemaError(format!("field {id} has no reader for {actual}")))?;
                    Ok(Some((id, reader)))
                }
            }
        })
        .filter_map(Result::transpose)
        .collect::<Result<Vec<_>, ExchangeError>>()?;

    Ok((0..batch.num_rows()).map(move |row| {
        let record = record_id(keys, row).ok_or(ExchangeError::Identity(row))?;
        let mut decoded = Record { sheet, values: IndexMap::new(), links: IndexMap::new() };
        columns.iter().try_for_each(|(field, reader)| {
            let field = *field;
            let error = ExchangeError::Value { record, field };
            match reader {
                Reader::Links(column) => {
                    decoded.links.insert(field, decode_links(*column, row).ok_or(error)?);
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
    let identity = schema
        .fields()
        .iter()
        .positions(|field| field.metadata().contains_key(SHEET_ID))
        .exactly_one()
        .map_err(|error| ArrowError::SchemaError(format!("one record identity column is required ({error})")))?;
    let sheet = metadata_id(schema.field(identity).metadata().get(SHEET_ID), SHEET_ID).map(SheetId)?;
    let fields = schema
        .fields()
        .iter()
        .enumerate()
        .filter(move |(position, _)| *position != identity)
        .map(|(position, field)| metadata_id(field.metadata().get(FIELD_ID), FIELD_ID).map(|id| (position, FieldId(id))));
    Ok((sheet, identity, fields))
}

fn metadata_id(value: Option<&String>, key: &str) -> Result<Uuid, ArrowError> {
    value.ok_or_else(|| ArrowError::SchemaError(format!("missing {key}")))?.parse().map_err(|error| ArrowError::SchemaError(format!("{key} must contain a UUID ({error})")))
}

fn record_id(array: &FixedSizeBinaryArray, index: usize) -> Option<RecordId> {
    array.is_valid(index).then_some(())?;
    array.value(index).as_array::<16>().copied().map(Uuid::from_bytes).map(RecordId)
}

fn decode_links(array: &dyn Array, row: usize) -> Option<Vec<RecordId>> {
    match array.data_type() {
        _ if array.is_null(row) || array.data_type().is_null() => Some(Vec::new()),
        DataType::FixedSizeBinary(_) => record_id(array.as_fixed_size_binary_opt()?, row).map(|id| vec![id]),
        _ => {
            let (items, indices) = match array.data_type() {
                DataType::List(_) => array.as_list_opt::<i32>().map(|items| range(items, row)),
                DataType::LargeList(_) => array.as_list_opt::<i64>().map(|items| range(items, row)),
                _ => None,
            }?;
            match items.as_fixed_size_binary_opt() {
                Some(ids) => indices.map(|index| record_id(ids, index)).collect(),
                None => indices.is_empty().then(Vec::new),
            }
        }
    }
}

fn scalar_reader(array: &dyn Array) -> Option<Reader<'_>> {
    macro_rules! integer {
        ($kind:ty) => {
            read_integer::<$kind>(array)
        };
    }

    macro_rules! temporal {
        ($kind:ty) => {
            read_temporal::<$kind>(array)
        };
    }

    match array.data_type() {
        DataType::Null => Some(Reader::Scalar(Box::new(|_| Some(LiteralValue::Empty)))),
        DataType::Utf8 => bind(array.as_string_opt::<i32>(), |values, row| Some(LiteralValue::Text(values.value(row).to_owned()))),
        DataType::LargeUtf8 => bind(array.as_string_opt::<i64>(), |values, row| Some(LiteralValue::Text(values.value(row).to_owned()))),
        DataType::Utf8View => bind(array.as_string_view_opt(), |values, row| Some(LiteralValue::Text(values.value(row).to_owned()))),
        DataType::Float16 => bind(array.as_primitive_opt::<Float16Type>(), |values, row| number(values.value(row).to_f64())),
        DataType::Float32 => bind(array.as_primitive_opt::<Float32Type>(), |values, row| number(f64::from(values.value(row)))),
        DataType::Float64 => bind(array.as_primitive_opt::<Float64Type>(), |values, row| number(values.value(row))),
        DataType::Boolean => bind(array.as_boolean_opt(), |values, row| Some(LiteralValue::Boolean(values.value(row)))),
        DataType::Duration(TimeUnit::Second) => temporal!(DurationSecondType),
        DataType::Duration(TimeUnit::Millisecond) => temporal!(DurationMillisecondType),
        DataType::Duration(TimeUnit::Microsecond) => temporal!(DurationMicrosecondType),
        DataType::Duration(TimeUnit::Nanosecond) => temporal!(DurationNanosecondType),
        DataType::List(_) => bind(array.as_list_opt::<i32>(), read_choices),
        DataType::LargeList(_) => bind(array.as_list_opt::<i64>(), read_choices),
        kind if kind.is_integer() => downcast_integer!(kind => (integer), _ => None),
        kind => downcast_temporal!(kind => (temporal), _ => None),
    }
}

fn bind<'array, A>(array: Option<&'array A>, read: impl Fn(&'array A, usize) -> Option<LiteralValue> + Send + Sync + 'array) -> Option<Reader<'array>>
where A: Array {
    let array = array?;
    Some(Reader::Scalar(Box::new(move |row| if array.is_null(row) { Some(LiteralValue::Empty) } else { read(array, row) })))
}

fn read_integer<T>(array: &dyn Array) -> Option<Reader<'_>>
where
    T: ArrowPrimitiveType,
    i64: TryFrom<T::Native>,
{
    bind(array.as_primitive_opt::<T>(), |values, row| i64::try_from(values.value(row)).ok().map(LiteralValue::Int))
}

fn number(value: f64) -> Option<LiteralValue> { value.is_finite().then_some(LiteralValue::Number(value)) }

fn read_temporal<T>(array: &dyn Array) -> Option<Reader<'_>>
where
    i64: From<T::Native>,
    T: ArrowTemporalType,
{
    let values = array.as_primitive_opt::<T>();
    match T::DATA_TYPE {
        DataType::Date32 => bind(values, |values, row| values.value_as_date(row).map(LiteralValue::Date)),
        DataType::Date64 => bind(values, |values, row| values.value_as_datetime(row).filter(|value| value.time() == NaiveTime::MIN).map(|value| LiteralValue::Date(value.date()))),
        DataType::Timestamp(_, None) => bind(values, |values, row| values.value_as_datetime(row).map(LiteralValue::DateTime)),
        DataType::Time32(_) | DataType::Time64(_) => bind(values, |values, row| values.value_as_time(row).map(LiteralValue::Time)),
        DataType::Duration(_) => bind(values, |values, row| values.value_as_duration(row).map(LiteralValue::Duration)),
        _ => None,
    }
}

fn read_choices<Offset>(list: &GenericListArray<Offset>, row: usize) -> Option<LiteralValue>
where Offset: OffsetSizeTrait {
    let (items, indices) = range(list, row);
    indices.map(|index| text(items, index).map(|value| vec![LiteralValue::Text(value.to_owned())])).collect::<Option<Vec<_>>>().map(LiteralValue::Array)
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

fn range<Offset>(items: &GenericListArray<Offset>, row: usize) -> (&dyn Array, Range<usize>)
where Offset: OffsetSizeTrait {
    let offsets = items.value_offsets();
    (items.values().as_ref(), offsets[row].as_usize()..offsets[row + 1].as_usize())
}
