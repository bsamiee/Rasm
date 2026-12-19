use std::io::Cursor;
use std::sync::Arc;

use arrow::datatypes::{DataType, Field, Schema, SchemaRef};
use arrow::record_batch::RecordBatch;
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

// --- [TYPES] ---------------------------------------------------------------------------

impl_typed_uuid_kinds! {
    kinds = {
        Item = {},
    },
}

// --- [MODELS] --------------------------------------------------------------------------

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

#[serde_as]
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(super) struct OptionalRecord {
    #[serde_as(as = "Option<Key>")]
    pub(super) id: Option<ItemUuid>,
    pub(super) span: Option<Length>,
}

impl Record for OptionalRecord {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![<Option<ItemUuid>>::field("id"), <Option<Length>>::field("span")])) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn parquet_batch(batch: &RecordBatch, properties: Option<WriterProperties>) -> Result<(Cursor<Vec<u8>>, ParquetMetaData), ParquetError> {
    let mut bytes = Vec::new();
    let mut writer = ArrowWriter::try_new(&mut bytes, batch.schema(), properties)?;
    writer.write(batch)?;
    let metadata = writer.close()?;
    Ok((Cursor::new(bytes), metadata))
}

macro_rules! assert_refused {
    ($refusal:expr, [$($column:pat),+]) => {
        ::core::assert_matches!($refusal, Some(::rasm_arrow::RecordError::Columns { columns, .. }) if {
            let mut errors = columns.iter().map(|(field, error)| (field.name().as_str(), error));
            matches!(errors.next_chunk(), Ok([$($column),+])) && errors.next().is_none()
        })
    };
}

pub(super) use assert_refused;
