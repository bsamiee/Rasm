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
pub(super) struct OptionalRecord {
    #[serde_as(as = "Option<Key>")]
    pub(super) id: Option<ItemUuid>,
    pub(super) span: Option<Length>,
}

impl Record for OptionalRecord {
    fn schema() -> SchemaRef { Arc::new(Schema::new(vec![<Option<ItemUuid>>::field("id".to_owned()), <Option<Length>>::field("span".to_owned())])) }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(super) enum Failure {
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

// --- [OPERATIONS] ----------------------------------------------------------------------

macro_rules! assert_refused {
    ($refusal:expr, $columns:pat) => {
        ::core::assert_matches!($refusal, Some(::rasm_arrow::TablesError::Columns { columns, .. }) if matches!(
            &columns.iter().map(|(field, error)| (field.name().as_str(), error)).collect::<Vec<_>>(),
            $columns
        ))
    };
}

pub(super) use assert_refused;
