use core::num::{ParseFloatError, ParseIntError};

use data_encoding::DecodeError;
use newtype_uuid::TypedUuid;
use nonempty_collections::NEVec;
use typed_floats::InvalidNumber;
use typed_path::CheckedPathError;
use zip::result::ZipError;

use crate::Guid;
use crate::markup::Topic;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Alphabet {
    #[display("IfcGuid")]
    IfcGuid,
    #[display("hexadecimal color")]
    Hex,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Collision {
    #[display("repeats another entry name")]
    Name,
    #[display("is stored twice with different content")]
    Content,
    #[display("repeats {_0}")]
    Guid(Guid),
}

#[derive(Debug, Clone, PartialEq, derive_more::Display)]
pub enum Constraint {
    #[display("number {_0} is not finite")]
    Finite(f64),
    #[display("length {_0} m is not positive")]
    Length(f64),
    #[display("field of view {_0}° lies outside 0° to 180°")]
    FieldOfView(f64),
    #[display("BCF text is empty")]
    Text,
    #[display("{_0} is no boolean")]
    Boolean(Box<str>),
    #[display("color holds {_0} bytes")]
    Color(usize),
    #[display("IfcGuid {_0} holds more than 128 bits")]
    IfcGuid(Box<str>),
}

#[derive(Debug, thiserror::Error)]
pub enum BcfError {
    #[error("{0}")]
    Constrained(Constraint),
    #[error("{text} is no number")]
    Number { text: Box<str>, source: ParseFloatError },
    #[error("{text} is no integer")]
    Integer { text: Box<str>, source: ParseIntError },
    #[error("{text} is no timestamp")]
    Timestamp { text: Box<str>, source: jiff::Error },
    #[error("{text} is no UUID")]
    Uuid { text: Box<str>, source: uuid::Error },
    #[error("{text} is no URI")]
    Uri { text: Box<str>, source: url::ParseError },
    #[error("{text} is no {alphabet}")]
    Encoded { alphabet: Alphabet, text: Box<str>, source: DecodeError },
    #[error("aspect ratio {ratio} is not positive")]
    AspectRatio { ratio: f64, source: InvalidNumber },

    #[error("BCF {found} is no BCF release this crate reads")]
    Version { found: Box<str> },
    #[error("BCF entry {entry} is unreadable")]
    Archive { entry: Box<str>, source: ZipError },
    #[error("BCF entry {entry} has an invalid archive path")]
    Path { entry: Box<str>, source: CheckedPathError },
    #[error("BCF entry {entry} holds malformed XML")]
    Xml { entry: Box<str>, source: xot::Error },
    #[error("BCF entry {entry} holds {element} as {}", .text.as_deref().unwrap_or("nothing"))]
    Element { entry: Box<str>, element: Box<str>, text: Option<Box<str>> },
    #[error("BCF entry {entry} holds a malformed {element}")]
    Content { entry: Box<str>, element: Box<str>, source: Box<Self> },
    #[error("BCF entry {entry} {collision}")]
    Duplicate { entry: Box<str>, collision: Collision },

    #[error("BCF topic {topic} names absent {guid}")]
    Dangling { topic: TypedUuid<Topic>, guid: Guid },
    #[error("BCF entry {entry} identifies {found} instead of {expected}")]
    MismatchedGuid { entry: Box<str>, expected: Guid, found: Guid },
}

impl From<BcfError> for NEVec<BcfError> {
    fn from(value: BcfError) -> Self { Self::new(value) }
}
