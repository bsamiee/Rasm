use core::panic::Location;

use rasm_workbooks::WorkbooksError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Workbooks(WorkbooksError),
    Calamine(calamine::Error),
    Range(calamine::CellLimitExceeded),
    XlsxWrite(rust_xlsxwriter::XlsxError),
    Umya(umya_spreadsheet::XlsxError),
    Crypto(msoffice_crypto::Error),
    Index(core::num::TryFromIntError),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
