#![feature(error_iter, error_reporter, explicit_tail_calls, float_conversions, nonzero_strict_ops, try_blocks_heterogeneous)]
#![expect(incomplete_features, reason = "explicit_tail_calls lowers `become` through the incomplete tail-call backend")]

use core::fmt;
use core::num::NonZero;
use std::io;

use merman::RenderError;
use merman_export::NativeFontError;
use read_fonts::ReadError;
use rmp_serde::{decode, encode};
use typst_library::diag::FileError;
use typst_syntax::VirtualPath;
use typst_syntax::package::PackageSpec;

use crate::diagnostics::Diagnostic;

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum TypstError {
    #[error("cannot encode value{}", fmt::from_fn(|formatter| .element.map_or(Ok(()), |index| write!(formatter, " at queried element {index}"))))]
    Serialize { element: Option<usize>, source: serde_path_to_error::Error<encode::Error> },
    #[error("cannot decode value{}", fmt::from_fn(|formatter| .element.map_or(Ok(()), |index| write!(formatter, " at queried element {index}"))))]
    Deserialize { element: Option<usize>, source: serde_path_to_error::Error<decode::Error> },
    #[error("font buffer {index} face {face} is unreadable")]
    Font { index: usize, face: u32, source: Option<ReadError> },
    #[error("cannot read {spec} template")]
    Template { spec: PackageSpec, source: FileError },
    #[error("{report}")]
    Typst { diagnostics: Vec<Diagnostic>, report: String },
    #[error("{} page {page} rasterizes to {width} by {height} pixels past the pixmap size limit", path.get_without_slash())]
    Raster { path: VirtualPath, page: NonZero<usize>, width: u32, height: u32 },
    #[error("{} rasterizes to {pixels} pixels past the {budget} pixel budget", path.get_without_slash())]
    Budget { path: VirtualPath, pixels: u128, budget: NonZero<u64> },
    #[error("cannot encode {} page {page} as PNG", path.get_without_slash())]
    Encode { path: VirtualPath, page: NonZero<usize>, source: png::EncodingError },
    #[error("cannot write {}", path.get_without_slash())]
    Write { path: VirtualPath, source: io::Error },
    #[error(transparent)]
    NativeFont(NativeFontError),
    #[error("cannot render diagram {}", path.get_without_slash())]
    Diagram { path: VirtualPath, source: Box<RenderError> },
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod compilation;
pub mod diagnostics;
pub mod diagrams;
pub mod export;
pub mod files;
pub mod fonts;
mod project;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use project::Project;
