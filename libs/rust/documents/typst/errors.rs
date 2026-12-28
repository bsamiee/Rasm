use core::fmt;
use core::num::NonZero;
use core::ops::Range;
use std::io;
#[cfg(feature = "diagrams")]
use std::sync::Arc;

#[cfg(feature = "diagrams")]
use merman::RenderError;
#[cfg(feature = "diagrams")]
use merman::svg::export::NativeFontError;
use read_fonts::ReadError;
use rmp_serde::{decode, encode};
use typst_library::diag::FileError;
use typst_syntax::{FileId, VirtualPath};
use typst_syntax::package::PackageSpec;

use crate::diagnostics::Diagnostic;
use crate::{Project, Sources};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(derive_more::Debug, thiserror::Error)]
#[non_exhaustive]
pub enum TypstError {
    #[error("cannot encode {}", transfer_subject(*element))]
    Serialize {
        element: Option<usize>,
        source: serde_path_to_error::Error<encode::Error>,
    },
    #[error("cannot decode {}", transfer_subject(*element))]
    Deserialize {
        element: Option<usize>,
        source: serde_path_to_error::Error<decode::Error>,
    },

    #[error("cannot read font buffer {index}{}", fmt::from_fn(|formatter| match face {
        Some(face) => write!(formatter, " face {face}"),
        None => Ok(()),
    }))]
    Font {
        index: usize,
        face: Option<u32>,
        source: Option<ReadError>,
    },
    #[error("cannot read {spec} template")]
    Template { spec: PackageSpec, source: FileError },
    #[error("cannot edit {file:?}")]
    Edit { file: FileId, source: FileError },
    #[error("invalid UTF-16 range {range:?} in {file:?}")]
    Utf16Range { file: FileId, range: Range<usize> },
    #[cfg(feature = "ide")]
    #[error("cannot format {file:?}")]
    Format { file: FileId, source: typstyle_core::Error },

    #[error("{report}")]
    Diagnostics {
        diagnostics: Vec<Diagnostic>,
        report: String,
        #[debug(skip)]
        world: Option<Box<Project<Sources>>>,
    },

    #[cfg(feature = "stream")]
    #[error("typesetting worker stopped")]
    Worker(#[from] tokio::task::JoinError),
    #[error("page {page} is unavailable in {} ({count} pages)", path.get_without_slash())]
    Page { path: VirtualPath, page: NonZero<usize>, count: usize },
    #[error("{} cannot render at {pixels_per_point} pixels per point", path.get_without_slash())]
    Density { path: VirtualPath, pixels_per_point: f64 },
    #[error("{} page {page} rasterizes to {width} by {height} pixels past the pixmap size limit", path.get_without_slash())]
    Raster { path: VirtualPath, page: NonZero<usize>, width: u32, height: u32 },
    #[error("{} rasterizes to {pixels} pixels past the {budget} pixel budget", path.get_without_slash())]
    Budget { path: VirtualPath, pixels: u128, budget: NonZero<u64> },
    #[error("cannot encode {} page {page} as PNG", path.get_without_slash())]
    Encode { path: VirtualPath, page: NonZero<usize>, source: png::EncodingError },
    #[error("cannot write {}", path.get_without_slash())]
    Write { path: VirtualPath, source: io::Error },
    #[error("cannot remove {}", path.get_without_slash())]
    Remove { path: VirtualPath, source: io::Error },

    #[cfg(feature = "diagrams")]
    #[error(transparent)]
    NativeFont(#[from] NativeFontError),
    #[cfg(feature = "diagrams")]
    #[error("cannot render diagram {} in {:?}", block.index + 1, block.file)]
    Diagram { block: crate::diagrams::BlockId, source: Arc<RenderError> },
    #[cfg(feature = "diagrams")]
    #[error("cannot read diagram source {file:?}")]
    DiagramSource { file: FileId, source: FileError },
}

// --- [FORMATTING] ----------------------------------------------------------------------

fn transfer_subject(element: Option<usize>) -> impl fmt::Display {
    fmt::from_fn(move |formatter| match element {
        Some(index) => write!(formatter, "queried element {index}"),
        None => formatter.write_str("document inputs"),
    })
}
