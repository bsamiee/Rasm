use core::convert::Infallible;
use core::num::TryFromIntError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum WorkbooksError {
    #[error(transparent)]
    Decrypt(#[from] msoffice_crypto::Error),
    #[error(transparent)]
    Read(#[from] calamine::Error),
    #[error(transparent)]
    Range(#[from] calamine::CellLimitExceeded),
    #[error(transparent)]
    Delimited(#[from] csv::Error),
    #[error("streaming worksheet cells requires XLSX, XLSM or XLSB")]
    StreamingUnsupported,

    #[error("cannot convert date-time or duration cell at row {}, column {}", cell.0, cell.1)]
    Moment { cell: (u32, u32), source: jiff::Error },
    #[error("cannot read headers at row {row}")]
    Header { row: u32, source: calamine::DeError },
    #[error("duplicate header {name:?} at row {row}, column {column}")]
    DuplicateHeader { name: String, row: u32, column: u32 },
    #[error("cannot read column metadata for table {table:?} on worksheet {sheet:?}")]
    TableHeader { table: String, sheet: String, source: crate::reading::HeaderError },
    #[error("cannot decode record {index} at worksheet row {row}")]
    Record { index: usize, row: u32, column: Option<u32>, source: serde_path_to_error::Error<calamine::DeError> },
    #[cfg(feature = "xlsx")]
    #[error("cannot write worksheet cell at row {}, column {}", cell.0, cell.1)]
    Write { cell: (u32, u32), source: rust_xlsxwriter::XlsxError },
    #[error("worksheet cell at row {}, column {} exceeds supported coordinates", cell.0, cell.1)]
    Coordinate { cell: (u64, u64), source: TryFromIntError },

    #[cfg(feature = "ods")]
    #[error("cannot write OpenDocument cell at row {}, column {}", cell.0, cell.1)]
    OpenDocument { cell: (u32, u32), source: crate::ods::Refusal },
    #[cfg(feature = "editing")]
    #[error("target {target} {refusal}")]
    Edit { target: String, refusal: crate::xlsx::editing::Refusal },

    #[cfg(feature = "editing")]
    #[error(transparent)]
    Workbook(#[from] umya_spreadsheet::XlsxError),
    #[error(transparent)]
    #[cfg(feature = "xlsx")]
    Preservation(#[from] xlsx_intact::Error),
    #[cfg(feature = "xlsx")]
    #[error(transparent)]
    PreservingCalculation(#[from] formualizer_workbook::IoError),
    #[cfg(feature = "calculation")]
    #[error(transparent)]
    Load(#[from] ironcalc::error::XlsxError),
    #[cfg(feature = "calculation")]
    #[error("cannot calculate {at:?} because {reason}")]
    Calculation { at: ironcalc_base::expressions::types::CellReferenceIndex, reason: String },
}

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum RowError<E> {
    #[error("cannot obtain source data for worksheet row {row}")]
    Source { row: u32, source: E },
    #[error(transparent)]
    Write(#[from] WorkbooksError),
}

impl From<RowError<Infallible>> for WorkbooksError {
    fn from(error: RowError<Infallible>) -> Self {
        match error {
            RowError::Write(error) => error,
            RowError::Source { source, .. } => match source {},
        }
    }
}

