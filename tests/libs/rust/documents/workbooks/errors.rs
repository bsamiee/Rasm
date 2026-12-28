use core::panic::Location;

use rasm_workbooks::WorkbooksError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Workbooks(WorkbooksError),
    Formula(rasm_workbooks::formulas::FormulaError),
    Grid(rasm_workbooks::grid::BindingError),
    Frame(rasm_workbooks::grid::recalculation::FrameError),
    Excel(formualizer_common::ExcelError),
    Parse(formualizer_parse::parser::ParserError),
    Address(#[error(not(source))] formualizer_common::A1ParseError),
    Model(rasm_workbooks::ModelError),
    Projection(rasm_workbooks::projection::ConversionError),
    Json(serde_json::Error),
    Path(serde_path_to_error::Error<serde_json::Error>),
    Calamine(calamine::Error),
    Range(calamine::CellLimitExceeded),
    XlsxWrite(rust_xlsxwriter::XlsxError),
    Umya(umya_spreadsheet::XlsxError),
    Preservation(xlsx_intact::Error),
    Zip(zip::result::ZipError),
    Io(std::io::Error),
    OpenDocument(spreadsheet_ods::OdsError),
    Xml(roxmltree::Error),
    Print(rasm_workbooks::printing::PaginationError),
    XlsxPrint(rasm_workbooks::xlsx::printing::PrintError),
    Pivot(rasm_workbooks::views::pivot::AggregationError),
    Arrow(arrow_schema::ArrowError),
    Exchange(rasm_workbooks::arrow::ExchangeError),
    Sync(rasm_workbooks::sync::RefreshError),
    Revision(rasm_workbooks::xlsx::records::RevisionError),
    Crypto(msoffice_crypto::Error),
    Index(core::num::TryFromIntError),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
