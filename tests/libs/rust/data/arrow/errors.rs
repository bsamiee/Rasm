use arrow::error::ArrowError;
use parquet::errors::ParquetError;
use rasm_arrow::RecordError;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Tables(RecordError),
    Arrow(ArrowError),
    Parquet(ParquetError),
    Jiff(jiff::Error),
    SerdeArrow(serde_arrow::Error),
}
