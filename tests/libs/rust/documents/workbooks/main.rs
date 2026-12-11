use rasm_workbooks::WorkbooksError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    Sheet,
    IntCell,
    FloatCell,
    TextCell,
    BoolCell,
    DatetimeCell,
    DurationCell,
    Div0Cell,
    GettingDataCell,
    FormulaAnchor,
    A3Cell,
    ItemsName,
    Serial1900,
    Serial1904,
    BottomName,
    LineName,
    D4Cell,
}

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
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod evaluation;
mod reading;
mod templates;
mod values;
mod writing;
