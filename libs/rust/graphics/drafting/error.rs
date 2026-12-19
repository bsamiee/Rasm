use std::sync::Arc;

use imagesize::{ImageError, ImageSize};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use parlance::ParseFontFamilyError;
use rasm_drawing::LineworkError;
use skrifa::ScaleError;
use typed_floats::InvalidNumber;
use validated::Validated;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Lookup {
    Family,
    Slot,
    Element,
    Sheet,
    Viewport,
    Layer,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Defect {
    #[display("was never registered")]
    Unregistered,
    #[display("declares no positive cap height")]
    CapHeight,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Feature {
    Gradient,
    Pattern,
    Mask,
    Filter,
    Blend,
    Opacity,
    Stroke,
    Font,
    #[display("text layout")]
    Layout,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Geometry {
    #[display("points coincide or span no direction")]
    Coincident,
    #[display("lines are parallel")]
    Parallel,
    #[display("span is no longer than its gaps")]
    Gap,
    #[display("extent is not positive and finite")]
    Extent,
    #[display("domain spans no values")]
    Domain,
    #[display("station lies outside its line")]
    Station,
    #[display("spans columns the table lacks or another cell holds")]
    Overlap,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Subject {
    #[display("item {_0}")]
    Item(usize),
    #[display("{lookup} {name}")]
    Named { lookup: Lookup, name: Arc<str> },
    #[display("cell at row {row}, column {column}")]
    Cell { row: usize, column: usize },
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum DraftingError {
    #[error(transparent)]
    Linework(#[from] LineworkError),
    #[error(transparent)]
    Svg(#[from] usvg::Error),
    #[error("font {position} holds no readable face")]
    Font { position: usize },
    #[error("font family list {list} fails to parse")]
    Stack { list: Arc<str>, source: ParseFontFamilyError },
    #[error("no {lookup} named {name}")]
    Unknown { lookup: Lookup, name: Arc<str> },
    #[error("face {index} {defect}")]
    Face { index: u32, defect: Defect },
    #[error("glyph {glyph} draws no outline")]
    Outline { glyph: u32, source: ScaleError },
    #[error("{0}")]
    Geometry(Geometry),
    #[error("{0} lies outside the linework model")]
    Unsupported(Feature),
    #[error("tolerance leaves its range once scaled")]
    Tolerance(#[from] InvalidNumber),
    #[error(transparent)]
    Image(#[from] ImageError),
    #[error("raster of {} by {} pixels spans no placeable extent", .0.width, .0.height)]
    Raster(ImageSize),
    #[error("viewport {name} sits on sheets {} and {}", sheets[0], sheets[1])]
    Duplicate { name: Arc<str>, sheets: [Arc<str>; 2] },
    #[error("{subject}")]
    Within { subject: Subject, source: Box<Self> },
}

impl DraftingError {
    pub(crate) fn linework(errors: NEVec<LineworkError>) -> NEVec<Self> { errors.into_nonempty_iter().map(Self::from).collect() }
}

impl From<DraftingError> for NEVec<DraftingError> {
    fn from(value: DraftingError) -> Self { Self::new(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn within<T>(subject: &Subject, result: Result<T, NEVec<DraftingError>>) -> Validated<T, DraftingError> {
    result.map_or_else(|errors| Validated::Fail(errors.into_nonempty_iter().map(|source| DraftingError::Within { subject: subject.clone(), source: Box::new(source) }).collect()), Validated::Good)
}

pub(crate) fn indexed<T, C, I>(results: I) -> Result<C, NEVec<DraftingError>>
where
    C: FromIterator<T>,
    I: IntoIterator<Item = Result<T, NEVec<DraftingError>>>,
{
    results.into_iter().enumerate().map(|(index, result)| within(&Subject::Item(index), result)).collect::<Validated<C, _>>().ok()
}

pub(crate) const fn validated<T>(result: Result<T, NEVec<DraftingError>>) -> Validated<T, DraftingError> { result.map_or_else(Validated::Fail, Validated::Good) }
