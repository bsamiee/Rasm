#![feature(cmp_minmax, integer_casts)]

use core::num::TryFromIntError;

use ironcalc::error::XlsxError;

use crate::templates::Refusal;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum WorkbooksError {
    #[error(transparent)]
    Decrypt(#[from] msoffice_crypto::Error),
    #[error(transparent)]
    Read(#[from] calamine::Error),
    #[error("cannot convert date-time or duration cell at row {}, column {}", cell.0, cell.1)]
    Moment { cell: (u32, u32), source: jiff::Error },
    #[error("cannot decode record {index}")]
    Record { index: usize, source: calamine::DeError },
    #[error("cannot write worksheet cell at row {}, column {}", cell.0, cell.1)]
    Write { cell: (u32, u32), source: rust_xlsxwriter::XlsxError },
    #[error("worksheet cell at row {}, column {} exceeds supported coordinates", cell.0, cell.1)]
    Coordinate { cell: (u64, u64), source: TryFromIntError },
    #[error("template name {name} {refusal}")]
    Template { name: String, refusal: Refusal },
    #[error(transparent)]
    Workbook(#[from] umya_spreadsheet::XlsxError),
    #[error(transparent)]
    Archive(#[from] zip::result::ZipError),
    #[error(transparent)]
    Styles(#[from] roxmltree::Error),
    #[error(transparent)]
    Load(#[from] XlsxError),
    #[error("cannot build ironcalc model: {0}")]
    Model(String),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod cells;
pub mod evaluation;
pub mod reading;
pub mod templates;
pub mod writing;
