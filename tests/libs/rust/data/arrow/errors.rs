use arrow::error::ArrowError;
use parquet::errors::ParquetError;
use rasm_arrow::RecordError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Record(RecordError),
    Arrow(ArrowError),
    Parquet(ParquetError),
    Jiff(jiff::Error),
}
