#![feature(default_field_values)]

use std::sync::Arc;

use arrow::datatypes::{DataType, Field, Schema, SchemaRef};
use arrow::error::ArrowError;
use jiff::Timestamp;
use newtype_uuid_macros::impl_typed_uuid_kinds;
use parquet::errors::ParquetError;
use rasm_arrow::{Column as _, Key, Record, TablesError};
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
struct Sample {
    #[serde_as(as = "Key")]
    id: ItemUuid,
    recorded_at: Timestamp,
    span: Length,
    label: Option<String>,
    tags: Vec<i32>,
}

impl Record for Sample {
    fn schema() -> SchemaRef {
        Arc::new(Schema::new(vec![
            ItemUuid::field("id".to_owned()),
            Timestamp::field("recorded_at".to_owned()),
            Length::field("span".to_owned()),
            Field::new("label", DataType::Utf8, true),
            Field::new_list("tags", Field::new(Field::LIST_FIELD_DEFAULT_NAME, DataType::Int32, false), false),
        ]))
    }
}

#[serde_as]
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct OptionalRecord {
    #[serde_as(as = "Option<Key>")]
    id: Option<ItemUuid>,
    span: Option<Length>,
}

impl Record for OptionalRecord {
    fn schema() -> SchemaRef {
        Arc::new(Schema::new(vec![<Option<ItemUuid>>::field("id".to_owned()), <Option<Length>>::field("span".to_owned())]))
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Tables(#[from] TablesError),
    #[error(transparent)]
    Arrow(#[from] ArrowError),
    #[error(transparent)]
    Parquet(#[from] ParquetError),
    #[error(transparent)]
    Jiff(#[from] jiff::Error),
    #[error(transparent)]
    SerdeArrow(#[from] serde_arrow::Error),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod decode;
mod lookup;
mod schema;
mod storage;
