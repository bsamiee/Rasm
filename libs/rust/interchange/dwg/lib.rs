#![feature(const_trait_impl, default_field_values, deref_patterns)]
#![cfg_attr(feature = "drawing", feature(const_result_trait_fn, f128, float_conversions, float_mul_add_relaxed))]

#[cfg(feature = "drawing")]
use core::num::TryFromIntError;
use std::fmt;
use std::io::{self, Read, Seek, Write};
use std::sync::Arc;

#[cfg(feature = "drawing")]
use acadrust::Handle;
use acadrust::{AuditIssue, AuditLocation, CadDocument, DwgReadOptions, DwgReader, DwgWriter, DxfError, DxfOmission, DxfReader, DxfReaderConfiguration, DxfWriter, ReadOutcome};
use derive_where::derive_where;
use nonempty_collections::{IntoIteratorExt as _, NEVec, NonEmptyIterator};
#[cfg(feature = "drawing")]
use rasm_drawing::LineworkError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Format {
    #[display("DXF")]
    Dxf,
    #[display("binary DXF")]
    BinaryDxf,
    #[display("DWG")]
    Dwg,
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

// --- [CONSTANTS] -----------------------------------------------------------------------

#[cfg(feature = "drawing")]
pub(crate) const NOISE: f64 = f64::EPSILON * 64.0;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone)]
#[derive_where(Debug)]
pub struct Reading {
    pub options: DwgReadOptions,
    pub default_encoding: Option<String> = None,
    #[derive_where(skip(Debug))]
    pub progress: Option<Arc<dyn Fn(u16) + Send + Sync>> = None,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum CadError {
    #[error("{operation}")]
    Drawing { operation: Operation, source: DxfError },
    #[error("drawing unit code {code} names no length")]
    Unit { code: i16 },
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

// --- [OPERATIONS] ----------------------------------------------------------------------

impl Reading {
    pub fn read<R>(self, mut stream: R) -> Result<ReadOutcome, CadError>
    where R: Read + Seek + 'static {
        let Self { options, default_encoding, progress } = self;
        let drawing = |source| CadError::Drawing { operation: Operation::Read, source };
        let mut signature = [0_u8; 2];
        let unread = |source: io::Error| drawing(DxfError::from(source));
        stream.read_exact(&mut signature).map_err(unread)?;
        stream.rewind().map_err(unread)?;
        match signature {
            [b'A', b'C'] => default_encoding.into_iter().try_fold(DwgReader::from_stream_with_options(stream, options), DwgReader::with_r12_code_page).and_then(|mut reader| {
                progress.into_iter().for_each(|progress| reader.set_progress_callback(progress));
                reader.read_with_stats()
            }),
            _ => DxfReader::from_reader(stream).and_then(|reader| reader.with_configuration(DxfReaderConfiguration { failsafe: options.failsafe, default_encoding }).read_with_stats()),
        }
        .map_err(drawing)
    }
}

impl Format {
    pub fn write<W>(self, document: &CadDocument, refused: impl Fn(&AuditIssue) -> bool, sink: W) -> Result<(), CadError>
    where W: Write + Seek {
        document.audit().issues.into_iter().filter(refused).try_into_nonempty_iter().map(NonEmptyIterator::collect::<NEVec<_>>).map_or(Ok(()), |issues| Err(CadError::Audit { issues }))?;
        let drawing = |source| CadError::Drawing { operation: Operation::Write(self), source };
        let dxf = |writer: DxfWriter<'_>, output: W| {
            let writer = writer.with_version(document.version);
            NEVec::try_from_vec(writer.omitted_architecture_records()).map_or_else(|| writer.write_to_writer(output).map_err(drawing), |records| Err(CadError::Omitted { records }))
        };
        match self {
            Self::Dxf => dxf(DxfWriter::new(document), sink),
            Self::BinaryDxf => dxf(DxfWriter::new_binary(document), sink),
            Self::Dwg => DwgWriter::write_to_writer(sink, document).map_err(drawing),
        }
    }
}

#[cfg(feature = "drawing")]
mod authoring;
#[cfg(feature = "drawing")]
mod curves;
#[cfg(feature = "drawing")]
pub mod layouts;
#[cfg(feature = "drawing")]
mod projection;
#[cfg(feature = "drawing")]
mod splines;
#[cfg(feature = "drawing")]
mod text;
mod units;

#[cfg(feature = "drawing")]
pub use authoring::Authoring;
#[cfg(feature = "drawing")]
pub use projection::Projection;
pub use units::{Measurement, Unit};
