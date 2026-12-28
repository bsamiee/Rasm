use core::num::TryFromIntError;
use core::str::Utf8Error;
use std::io;

use rasm_drawing::strokes::DashesError;
use rasm_drawing::{LineworkError, PositiveLengthError, ResolutionError};
use rasm_pdf::PdfError;
use typed_floats::InvalidNumber;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(crate) enum Failure {
    Pdf(PdfError),
    Page(rasm_pdf::PageError),
    Remediation(rasm_pdf::accessibility::RemediationError),
    Geospatial(rasm_pdf::measurement::geospatial::RegistrationError),
    Linework(LineworkError),
    Float(InvalidNumber),
    Length(PositiveLengthError),
    Dashes(DashesError),
    Resolution(ResolutionError),
    Font(skrifa::raw::ReadError),
    Int(TryFromIntError),
    Utf8(Utf8Error),
    Io(io::Error),
    Jiff(jiff::Error),
    Lopdf(lopdf::Error),
    Oxide(pdf_oxide::Error),
    Office(office_oxide::OfficeError),
    Xml(roxmltree::Error),
    Cms(moxcms::CmsError),
    Tiff(tiff::TiffError),
    Rcgen(rcgen::Error),
    RasnEncode(rasn::error::EncodeError),
    RasnDecode(rasn::error::DecodeError),
    Url(reqwest::Error),
    #[from(skip)]
    ParseUrl(<reqwest::Url as core::str::FromStr>::Err),
    #[from(skip)]
    Time(<rasn::types::GeneralizedTime as core::str::FromStr>::Err),
    Join(tokio::task::JoinError),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static core::panic::Location<'static>),
}
