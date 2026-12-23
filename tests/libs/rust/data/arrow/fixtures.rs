use std::io::Cursor;
use std::sync::Arc;

use arrow::array::{FixedSizeBinaryArray, Float64Array, Int32Array, ListArray, StringArray, TimestampNanosecondArray};
use arrow::buffer::OffsetBuffer;
use arrow::datatypes::{DataType, Field, Schema, SchemaRef};
use arrow::error::ArrowError;
use arrow::record_batch::RecordBatch;
use bytes::Bytes;
use jiff::Timestamp;
use newtype_uuid_macros::impl_typed_uuid_kinds;
use parquet::arrow::ArrowWriter;
use parquet::errors::ParquetError;
use parquet::file::metadata::ParquetMetaData;
use parquet::file::properties::WriterProperties;
use rasm_arrow::Record;
use rasm_arrow::columns::{Column as _, Key};
use serde::{Deserialize, Serialize};
use serde_with::serde_as;
use uom::si::f64::Length;
use uom::si::length::meter;

// --- [OPERATIONS] ----------------------------------------------------------------------

macro_rules! assert_refused {
    ($refusal:expr, [$($column:pat),+]) => {
        ::core::assert_matches!($refusal, Err(::rasm_arrow::RecordError::Columns { columns, .. }) if {
            let mut errors = columns.iter().map(|(field, error)| (field.name().as_str(), error));
            matches!(errors.next_chunk(), Ok([$($column),+])) && errors.next().is_none()
        })
    };
}

// --- [FIXTURES] ------------------------------------------------------------------------

impl_typed_uuid_kinds! {
    kinds = {
        Item = {},
    },
}

#[serde_as]
#[derive(Debug, PartialEq, Deserialize)]
pub(super) struct OptionalRecord {
    #[serde_as(as = "Option<Key>")]
    pub(super) id: Option<ItemUuid>,
    pub(super) span: Option<Length>,
}

impl Record for OptionalRecord {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![<Option<ItemUuid>>::field("id"), <Option<Length>>::field("span")])) }
}

#[serde_as]
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(super) struct Sample {
    #[serde_as(as = "Key")]
    pub(super) id: ItemUuid,
    pub(super) recorded_at: Timestamp,
    pub(super) span: Length,
    pub(super) label: Option<String>,
    pub(super) tags: Vec<i32>,
}

impl Sample {
    pub(super) fn batch(rows: &[Self]) -> Result<RecordBatch, ArrowError> {
        let timestamps = rows.iter().map(|row| i64::try_from(row.recorded_at.as_nanosecond())).collect::<Result<Vec<_>, _>>().map_err(|source| ArrowError::ExternalError(Box::new(source)))?;

        let tags = ListArray::try_new(
            Arc::new(Field::new_list_field(DataType::Int32, false)),
            OffsetBuffer::from_lengths(rows.iter().map(|row| row.tags.len())),
            Arc::new(Int32Array::from_iter_values(rows.iter().flat_map(|row| row.tags.iter().copied()))),
            None,
        )?;

        RecordBatch::try_new(Self::schema(), vec![
            Arc::new(FixedSizeBinaryArray::try_from_sparse_iter_with_size(rows.iter().map(|row| Some(row.id.as_bytes())), 16)?),
            Arc::new(TimestampNanosecondArray::from(timestamps).with_timezone("UTC")),
            Arc::new(Float64Array::from_iter_values(rows.iter().map(|row| row.span.get::<meter>()))),
            Arc::new(StringArray::from_iter(rows.iter().map(|row| row.label.as_deref()))),
            Arc::new(tags),
        ])
    }
}

impl Record for Sample {
    fn schema() -> SchemaRef {
        Arc::new(Schema::new(vec![
            ItemUuid::field("id"),
            Timestamp::field("recorded_at"),
            Length::field("span"),
            Field::new("label", DataType::Utf8, true),
            Field::new_list("tags", Field::new_list_field(DataType::Int32, false), false),
        ]))
    }
}

pub(super) fn parquet_batch(batch: &RecordBatch, properties: Option<WriterProperties>) -> Result<(Cursor<Bytes>, ParquetMetaData), ParquetError> {
    let mut bytes = Vec::new();
    let mut writer = ArrowWriter::try_new(&mut bytes, batch.schema(), properties)?;
    writer.write(batch)?;
    let metadata = writer.close()?;
    Ok((Cursor::new(Bytes::from(bytes)), metadata))
}

// --- [EXPORTS] -------------------------------------------------------------------------

pub(super) use assert_refused;
