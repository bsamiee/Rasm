#![feature(array_try_map, const_result_trait_fn, const_trait_impl, default_field_values, deref_patterns, error_reporter, float_conversions, integer_casts, mut_restriction, try_blocks_heterogeneous)]

use core::fmt;
use core::num::NonZero;
use core::str::Utf8Error;
use std::error::Report;
use std::sync::Arc;

use hayro_syntax::LoadPdfError;
use krilla::configure::{Accessibility, Archival, ConfigurationError, Validators};
use krilla::error::KrillaError;
use kurbo::Rect;
use lopdf::ObjectId;
use moxcms::CmsError;
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use pdf_oxide::compliance::{PdfXLevel, XComplianceError};
use pdf_oxide::ocr::OcrError;
use rasm_drawing::LineworkError;
use rasn::error::{DecodeError, EncodeError};
use rasn::types::Enumerated as _;
use rasn_cms::tsp::PkiStatus;
use typed_floats::InvalidNumber;

use crate::conformance::{Family, Standard};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Subject {
    #[display("element {index} of layer {layer} on page {page}")]
    Element {
        page: usize,
        layer: Arc<str>,
        index: usize,
    },
    #[display("page {_0}")]
    Page(usize),
    #[display("part {_0}")]
    Part(usize),
    #[display("metadata")]
    Metadata,
    #[display("outline")]
    Outline,
    #[display("optional content configuration")]
    Configuration,
    #[display("optional content group {_0}")]
    Group(usize),
    Standard(Standard),
}

impl Subject {
    pub(crate) fn element(page: usize, layer: Arc<str>) -> impl Fn(usize) -> Self { move |index| Self::Element { page, layer: layer.clone(), index } }

    pub(crate) fn located<E>(self) -> impl FnOnce(NEVec<E>) -> NEVec<(Self, PdfError)>
    where PdfError: From<E> {
        move |errors| errors.into_nonempty_iter().map(|error| (self.clone(), PdfError::from(error))).collect()
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Refusal {
    #[display("raster fails to decode")]
    Decode,
    #[display("text reaches the writer unshaped")]
    Unshaped,
    #[display("metadata holds no element")]
    Metadata,
    #[display("label names two pages")]
    Label,
    #[display("outline entry names no page and no label")]
    Destination,
    #[display("attachment is embedded twice")]
    Attachment,
    #[display("measure unit names no length")]
    Unit,
    #[display("layer prints and views differently under a standard forbidding usage application")]
    Usage,
}

#[derive(Debug, thiserror::Error)]
pub enum PdfError {
    #[error(transparent)]
    Structure(#[from] lopdf::Error),
    #[error(transparent)]
    Engine(#[from] pdf_oxide::Error),
    #[error(transparent)]
    Writer(#[from] KrillaError),
    #[error("{}", fmt::from_fn(|formatter| {
        let standards = |validators: Validators| fmt::from_fn(move |list| {
            let archival = validators.archival().map_or("no archival standard", Archival::as_str);
            let accessibility = validators.accessibility().map_or("no accessibility standard", Accessibility::as_str);
            write!(list, "{archival} and {accessibility}")
        });
        match .0 {
            ConfigurationError::NoOverlappingValidatorsRange(validators) => write!(formatter, "{} share no PDF version", standards(*validators)),
            ConfigurationError::VersionDoesNotMatchValidatorsRange(version, validators) => write!(formatter, "{} lies outside the versions {} allow", version.as_str(), standards(*validators)),
        }
    }))]
    Configuration(ConfigurationError),
    #[error(transparent)]
    Load(#[from] LoadPdfError),
    #[error(transparent)]
    Linework(#[from] LineworkError),
    #[error(transparent)]
    Width(InvalidNumber),
    #[error(transparent)]
    Svg(#[from] usvg::Error),
    #[error(transparent)]
    Image(#[from] image::ImageError),
    #[error(transparent)]
    Tiff(#[from] tiff::TiffError),
    #[error(transparent)]
    Resize(#[from] fast_image_resize::ResizeError),
    #[error(transparent)]
    ImageBuffer(#[from] fast_image_resize::ImageBufferError),
    #[error(transparent)]
    Profile(#[from] CmsError),
    #[error(transparent)]
    Compare(#[from] image_compare::CompareError),
    #[error(transparent)]
    Xml(#[from] xot::Error),
    #[error(transparent)]
    Decode(#[from] DecodeError),
    #[error(transparent)]
    Encode(#[from] EncodeError),
    #[error(transparent)]
    Text(#[from] Utf8Error),
    #[error(transparent)]
    Http(#[from] reqwest::Error),
    #[error(transparent)]
    Recognition(#[from] OcrError),
    #[error("{refusal}: {name}")]
    Named { name: Arc<str>, refusal: Refusal },
    #[error("page {index} lies past the {count} pages of the document")]
    Page { index: usize, count: usize },
    #[error("area of {} by {} encloses nothing", .0.width(), .0.height())]
    Area(Rect),
    #[error("font data of {family} holds no face {index}")]
    Font { family: Arc<str>, index: u32 },
    #[error("document holds no optional content group {} {} R", .0.0, .0.1)]
    Group(ObjectId),
    #[error("PDF metadata cannot represent year {0}")]
    Year(i16),
    #[error("profile describes no CMYK output device")]
    Intent,
    #[error("{0} needs output the writer cannot produce")]
    Press(PdfXLevel),
    #[error("document claims {family} conformance {claim}, which no validator checks")]
    Claim { family: Family, claim: Arc<str> },
    #[error("page label range at page {0} numbers from zero, where ISO 32000 starts at one")]
    Numbering(usize),
    #[error("timestamp authority answered {}", fmt::from_fn(|formatter| match .0 {
        Some(status) => write!(formatter, "status {}", status.discriminant()),
        None => formatter.write_str("no RFC 3161 token"),
    }))]
    Timestamp(Option<PkiStatus>),
    #[error("timestamp token stamps other bytes")]
    Imprint,
    #[error("raster of {width} by {height} pixels exceeds addressable memory")]
    Raster { width: u64, height: u64 },
    #[error("document is encrypted, and the signer appends its signature dictionary unencrypted")]
    Encrypted,
    #[error("document holds {0} signatures, and filling rewrites the whole file, which invalidates them")]
    Signed(NonZero<usize>),
    #[error("{level} validator refused the claim{}", fmt::from_fn(|formatter| errors.iter().try_for_each(|error| write!(formatter, "\n{error}"))))]
    Nonconforming { level: PdfXLevel, errors: Vec<XComplianceError> },
    #[error("refused{}", fmt::from_fn(|formatter| .0.iter().try_for_each(|(subject, error)| write!(formatter, "\n{subject}: {}", Report::new(error)))))]
    Refused(NEVec<(Subject, Self)>),
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod authoring;
pub mod conformance;
mod document;
pub mod editing;
pub mod extraction;
pub mod layers;
pub mod measurement;
pub mod metadata;
pub mod navigation;
mod objects;
pub mod proofs;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use document::Document;
