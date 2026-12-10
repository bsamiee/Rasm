use rasm_workbooks::WorkbooksError;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Workbooks(#[from] WorkbooksError),
    #[error(transparent)]
    Calamine(#[from] calamine::Error),
    #[error(transparent)]
    XlsxWrite(#[from] rust_xlsxwriter::XlsxError),
    #[error(transparent)]
    Umya(#[from] umya_spreadsheet::XlsxError),
    #[error(transparent)]
    Crypto(#[from] msoffice_crypto::Error),
    #[error(transparent)]
    Index(#[from] core::num::TryFromIntError),
    #[error("missing expected {0}")]
    Missing(&'static str),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod evaluation;
mod reading;
mod templates;
mod values;
mod writing;
