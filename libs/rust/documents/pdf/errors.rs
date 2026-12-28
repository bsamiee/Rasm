use core::fmt;
use core::num::NonZero;
use core::str::Utf8Error;
use std::error::Report;
use std::sync::Arc;

use hayro_syntax::LoadPdfError;
use krilla::configure::{Accessibility, Archival, ConfigurationError, Validators};
use krilla::error::KrillaError;
use kurbo::{Affine, Rect};
use lopdf::ObjectId;
use moxcms::CmsError;
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use pdf_oxide::compliance::{PdfXLevel, XComplianceError};
#[cfg(feature = "ocr")]
use pdf_oxide::ocr::OcrError;
use rasm_drawing::LineworkError;
use rasn::error::{DecodeError, EncodeError};
use rasn::types::Enumerated as _;
use rasn_cms::tsp::PkiStatus;
use typed_floats::InvalidNumber;

use crate::conformance::{Family, Standard};

// --- [TYPES] ---------------------------------------------------------------------------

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
    pub(crate) fn element(page: usize, layer: &Arc<str>) -> impl Fn(usize) -> Self + Copy + '_ { move |index| Self::Element { page, layer: layer.clone(), index } }

    pub(crate) fn located<E>(self) -> impl FnOnce(NEVec<E>) -> NEVec<(Self, PdfError)>
    where PdfError: From<E> {
        move |errors| errors.into_nonempty_iter().map(|error| (self.clone(), PdfError::from(error))).collect()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display, derive_more::Error)]
pub enum Refusal {
    #[display("raster fails to decode")]
    Decode,
    #[display("metadata holds no element")]
    Metadata,
    #[display("invalid XMP property")]
    MetadataProperty,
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

impl Refusal {
    pub(crate) fn named(self, name: impl Into<Arc<str>>) -> PdfError { PdfError::Named { name: name.into(), refusal: self } }
}

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum PdfError {
    // --- [SOURCES]
    #[error(transparent)]
    Allocation(#[from] std::collections::TryReserveError),
    #[error(transparent)]
    Structure(#[from] lopdf::Error),
    #[error(transparent)]
    Engine(#[from] pdf_oxide::Error),
    #[error(transparent)]
    Writer(#[from] KrillaError),
    #[error(transparent)]
    Tag(#[from] crate::authoring::TagError),
    #[error(transparent)]
    Pagination(#[from] crate::authoring::layout::PaginationError),
    #[error(transparent)]
    Length(#[from] rasm_drawing::PositiveLengthError),

    #[cfg(feature = "office")]
    #[error("the source document has no visible pages")]
    NoVisiblePages,
    #[error("could not shape {text:?}")]
    Typesetting {
        text: Arc<str>,
        #[source]
        source: rasm_drafting::DraftingError,
    },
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
    Miter(#[from] rasm_drawing::strokes::MiterLimitError),
    #[error(transparent)]
    Number(#[from] InvalidNumber),
    #[error(transparent)]
    Dashes(#[from] rasm_drawing::strokes::DashesError),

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
    Pixel(#[from] pixel_diff::PixelError),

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
    #[cfg(feature = "ocr")]
    #[error(transparent)]
    Recognition(#[from] OcrError),

    // --- [DOCUMENT]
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
    #[error("page fields require an application name and creation timestamp")]
    PageFields,

    // --- [PRINTING_AND_PROOFS]
    #[error("profile describes no CMYK output device")]
    Intent,
    #[error("sheet {sheet} combines incompatible output intents")]
    OutputIntentConflict { sheet: usize },
    #[error("an overlay needs at least one page pair")]
    NoPagePairs,
    #[error("review anchors must advance in both revisions, encountered pages {pages:?}")]
    AnchorOrder { pages: [usize; 2] },
    #[error(transparent)]
    Parts(#[from] crate::prepress::parts::PartError),
    #[error("invalid processing-step colorant name {0:?}")]
    ProcessingColorant(Vec<u8>),

    // --- [MEASUREMENT]
    #[error("PDF viewports require PDF 1.6, while authoring selected {}", .0.as_str())]
    ViewportVersion(krilla::configure::PdfVersion),
    #[error("rectilinear measurement cannot represent transform {0:?}")]
    MeasureGeometry(Affine),
    #[error("viewport {bounds:?} is not orthogonal at segment {segment:?}")]
    MeasureBoundary { bounds: Rect, segment: Option<usize> },
    #[error("dimension annotation {annotation:?} has {operands} coordinate operands")]
    MeasurePath { annotation: ObjectId, operands: usize },
    #[error("invalid number format or measurement factor {0:?}")]
    MeasureFactor(crate::measurement::rectilinear::Factor),
    #[cfg(feature = "geospatial")]
    #[error("cannot project map control coordinates for PDF 2.0")]
    Projection(#[source] Box<crate::measurement::geospatial::RegistrationError>),
    #[cfg(not(feature = "geospatial"))]
    #[error("converting projected map controls to PDF 2.0 requires the geospatial feature")]
    Projection,

    // --- [STANDARDS]
    #[error("{0} needs output the writer cannot produce")]
    Press(PdfXLevel),
    #[error("unsupported {family} identification {claim}")]
    Claim { family: Family, claim: Arc<str> },
    #[error("page label range at page {0} numbers from zero, where ISO 32000 starts at one")]
    Numbering(usize),

    // --- [OUTPUT]
    #[error("timestamp authority answered {}", fmt::from_fn(|formatter| match .0 {
        Some(status) => write!(formatter, "status {}", status.discriminant()),
        None => formatter.write_str("no RFC 3161 token"),
    }))]
    Timestamp(Option<PkiStatus>),
    #[error("timestamp token stamps other bytes")]
    Imprint,

    #[error("raster of {width} by {height} pixels exceeds addressable memory")]
    Raster { width: u64, height: u64 },
    #[cfg(feature = "separations")]
    #[error("the native plate grid for page {page} differs from the render plan at {dpi} dpi")]
    PlateScale { page: usize, dpi: NonZero<u32> },

    #[error("document is encrypted, and the signer appends its signature dictionary unencrypted")]
    Encrypted,
    #[error("changing encryption requires a full rewrite")]
    IncrementalEncryption,
    #[error("the requested form changes would invalidate {0} signatures")]
    Signed(NonZero<usize>),

    #[error("{level} validator refused the claim{}", fmt::from_fn(|formatter| errors.iter().try_for_each(|error| write!(formatter, "\n{error}"))))]
    Nonconforming { level: PdfXLevel, errors: Vec<XComplianceError> },
    #[error("refused{}", fmt::from_fn(|formatter| .0.iter().try_for_each(|(subject, error)| write!(formatter, "\n{subject}: {}", Report::new(error)))))]
    Refused(NEVec<(Subject, Self)>),
}

impl From<NEVec<(Subject, Self)>> for PdfError {
    fn from(value: NEVec<(Subject, Self)>) -> Self { Self::Refused(value) }
}

#[derive(Debug, thiserror::Error)]
#[error("could not extract page {index}")]
pub struct PageError {
    pub index: usize,
    pub source: PdfError,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl From<PageError> for (Subject, PdfError) {
    fn from(value: PageError) -> Self { (Subject::Page(value.index), value.source) }
}
