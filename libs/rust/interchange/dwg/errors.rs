#[cfg(feature = "drawing")]
use core::num::TryFromIntError;
use std::fmt;
use std::sync::Arc;

#[cfg(feature = "drawing")]
use acadrust::Handle;
use acadrust::{AuditIssue, AuditLocation, DxfError, DxfOmission};
use nonempty_collections::NEVec;
#[cfg(feature = "drawing")]
use rasm_drawing::{LineworkError, PositiveLengthError};

use crate::Format;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
#[non_exhaustive]
pub enum CadError {
    #[error("{operation}")]
    Drawing { operation: Operation, source: DxfError },
    #[error("drawing unit code {code} names no length")]
    Unit { code: i16 },
    #[cfg(feature = "drawing")]
    #[error("drawing unit code {code} has an invalid length")]
    UnitLength { code: i16, source: PositiveLengthError },
    #[error("audit refuses the drawing{}", fmt::from_fn(|formatter| .issues.iter().try_for_each(|AuditIssue { location, message, .. }| match location {
        AuditLocation::Document => write!(formatter, "\ndocument: {message}"),
        AuditLocation::TableEntry { table, name, handle } => write!(formatter, "\n{table} entry {name} {handle}: {message}"),
        AuditLocation::Entity { handle } => write!(formatter, "\nentity {handle}: {message}"),
        AuditLocation::Object { handle } => write!(formatter, "\nobject {handle}: {message}"),
        AuditLocation::Reference { owner, target } => write!(formatter, "\nreference {owner} to {target}: {message}"),
    })))]
    Audit { issues: NEVec<AuditIssue> },
    #[error("DXF save drops architecture records{}", fmt::from_fn(|formatter| .records.iter().try_for_each(|record| write!(formatter, "\n{} {}: {}", record.name, record.handle, record.reason))))]
    Omitted { records: NEVec<DxfOmission> },

    #[cfg(feature = "drawing")]
    #[error("{subject} {reason}")]
    Refused { subject: Subject, reason: Refusal },
    #[cfg(feature = "drawing")]
    #[error("{subject}")]
    Geometry { subject: Subject, source: LineworkError },
}

impl From<CadError> for NEVec<CadError> {
    fn from(value: CadError) -> Self { Self::new(value) }
}

#[derive(Debug, Clone, PartialEq, Eq, derive_more::Display)]
pub enum Operation {
    #[display("read drawing")]
    Read,
    #[display("write {_0}")]
    Write(Format),
    #[display("author layout {_0}")]
    Layout(Arc<str>),
    #[display("add table entry {_0}")]
    Table(String),
}

#[cfg(feature = "drawing")]
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum Refusal {
    #[error("has no linework form")]
    Unsupported,
    #[error("states a code past its integer range")]
    Range(#[from] TryFromIntError),
    #[error("holds fit points alone")]
    Fitted,
    #[error("inserts itself")]
    Cycle,
    #[error("inserts an undefined block")]
    Undefined,
    #[error("has no text height")]
    Height,
    #[error("has a shape or text dash")]
    Linetype,
    #[error("fills a gradient")]
    Gradient,
    #[error("looks along no plan view")]
    View,
    #[error("measures paper in pixels")]
    Units,
    #[error("prints a device color")]
    DeviceColor,
    #[error("places off a similarity")]
    Skew,
    #[error("places external content")]
    Content,
    #[error("sits under a clip DXF cannot hold")]
    Clipped,
    #[error("crops by more than one contour")]
    Boundary,
}

#[cfg(feature = "drawing")]
#[derive(Debug, Clone, PartialEq, Eq, derive_more::Display)]
pub enum Subject {
    #[display("{kind} {handle}")]
    Record { handle: Handle, kind: &'static str },
    #[display("element {index} on layer {layer} in {space}")]
    Element { space: Arc<str>, layer: Arc<str>, index: usize },
    #[display("layer {layer} in {space}")]
    Layer { space: Arc<str>, layer: Arc<str> },
    #[display("viewport {index} on {layout}")]
    Viewport { layout: Arc<str>, index: usize },
}
