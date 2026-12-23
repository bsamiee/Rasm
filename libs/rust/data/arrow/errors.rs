use std::error::Report;
use std::fmt;

use arrow::datatypes::{DataType, FieldRef, SchemaRef};
use arrow::error::ArrowError;
use jiff::Timestamp;
use nonempty_collections::NEVec;
use parquet::errors::ParquetError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum RecordError {
    #[error("columns refuse their record types{}", fmt::from_fn(|formatter| .columns.iter().try_for_each(|(column, source)| write!(formatter, "\n{}: {}", column.name(), Report::new(source)))))]
    Columns { found: SchemaRef, columns: NEVec<(FieldRef, Self)> },
    #[error("required column is absent")]
    Absent,
    #[error("required column holds nulls in {rows} rows")]
    Nulls { rows: usize },
    #[error(
        "extension {:?} with metadata {:?} differs from the record's {:?} with metadata {:?}",
        .found.extension_type_name(),
        .found.extension_type_metadata(),
        .expected.extension_type_name(),
        .expected.extension_type_metadata(),
    )]
    Extension { expected: FieldRef, found: FieldRef },
    #[error("{found} does not conform to {expected}")]
    Shape { expected: DataType, found: DataType },
    #[error("member {}", .field.name())]
    Member { field: FieldRef, source: Box<Self> },

    #[error("record holds no uuid key column {column}")]
    KeyColumn { column: String },
    #[error("instant {at} precedes the Unix epoch a version 7 key encodes")]
    Key { at: Timestamp, source: jiff::Error },

    #[error(transparent)]
    Arrow(#[from] ArrowError),
    #[error(transparent)]
    Records(#[from] serde_arrow::Error),
    #[error(transparent)]
    Parquet(#[from] ParquetError),
}
