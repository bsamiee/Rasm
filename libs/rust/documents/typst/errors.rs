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
use serde_core::de::value::Error;
use serde_path_to_error::Segment;
use typst_library::diag::FileError;
use typst_syntax::package::PackageSpec;
use typst_syntax::{FileId, VirtualPath};

use crate::diagnostics::Diagnostic;
use crate::{Match, Project, Sources};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(derive_more::Debug, thiserror::Error)]
#[non_exhaustive]
pub enum TypstError {
    // --- [DATA_CONVERSION]
    #[error("cannot encode document inputs")]
    Serialize { source: serde_path_to_error::Error<serde_content::Error> },
    #[error("cannot convert document inputs{}", input_path(path))]
    Input { path: Vec<Segment>, source: Error },
    #[error("cannot decode queried element {}", element.value)]
    Deserialize { element: Box<Match<usize>>, source: serde_path_to_error::Error<Error> },

    // --- [PROJECT_FILES]
    #[error("cannot read font buffer {index}{}", fmt::from_fn(|formatter| match face {
        Some(face) => write!(formatter, " face {face}"),
        None => Ok(()),
    }))]
    Font { index: usize, face: Option<u32>, source: Option<ReadError> },
    #[error("cannot read {spec} template")]
    Template { spec: PackageSpec, source: FileError },
    #[error("cannot edit {file:?}")]
    Edit { file: FileId, source: FileError },
    #[error("invalid UTF-16 range {range:?} in {file:?}")]
    Utf16Range { file: FileId, range: Range<usize> },
    #[cfg(feature = "ide")]
    #[error("cannot format {file:?}")]
    Format { file: FileId, source: typstyle_core::Error },
    #[cfg(feature = "ide")]
    #[error("the revision containing {file:?} changed after reference lookup")]
    Stale { file: FileId },
    #[cfg(feature = "ide")]
    #[error("{name:?} cannot be used as a {kind:?} identifier")]
    Identifier { name: String, kind: typst_syntax::SyntaxMode },
    #[cfg(feature = "ide")]
    #[error("renaming to {name:?} would change the binding at {span:?}")]
    Capture { name: String, span: typst_syntax::Span },

    // --- [COMPILATION]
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

    // --- [PUBLICATION]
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
    #[error("cannot {operation} {}", path.get_without_slash())]
    Publish { operation: crate::export::Operation, path: VirtualPath, source: io::Error },

    // --- [DIAGRAMS]
    #[cfg(feature = "diagrams")]
    #[error(transparent)]
    NativeFont(#[from] NativeFontError),
    #[cfg(feature = "diagrams")]
    #[error("cannot render diagram {} in {:?}", block.index + 1, block.file)]
    Diagram { block: crate::diagrams::BlockId, source: Arc<RenderError> },
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn input_path(path: &[Segment]) -> impl fmt::Display {
    fmt::from_fn(move |formatter| match path {
        [] => Ok(()),
        [first, rest @ ..] => {
            write!(formatter, " at {first}")?;
            rest.iter().try_for_each(|segment| match segment {
                Segment::Seq { .. } => write!(formatter, "{segment}"),
                _ => write!(formatter, ".{segment}"),
            })
        }
    })
}
