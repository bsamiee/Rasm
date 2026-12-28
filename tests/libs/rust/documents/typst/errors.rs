use core::panic::Location;
use std::io;

use hayro_syntax::LoadPdfError;
use itertools::Itertools as _;
use nonempty_collections::NEVec;
use rasm_typst::TypstError;
use typst::diag::{EcoString, FileError, PackageError};
use typst::syntax::PathError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
pub(super) enum Failure {
    Typeset(TypstError),
    #[display("typesetting failed\n{}", _0.iter().format("\n"))]
    Errors(#[error(not(source))] NEVec<TypstError>),
    Io(io::Error),
    Utf8(core::str::Utf8Error),
    Join(tokio::task::JoinError),
    Jiff(jiff::Error),
    Png(png::DecodingError),
    Path(PathError),
    TypstFile(FileError),
    Package(PackageError),
    #[display("invalid package specification: {_0}")]
    PackageSpec(#[error(not(source))] EcoString),
    Manifest(toml::ser::Error),
    Http(reqwest::Error),
    Pdf(LoadPdfError),
    Imposition(rasm_typst::export::imposition::LayoutError),
    #[display("expected one exported file, got {_0}")]
    FileCount(#[error(not(source))] usize),
    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}
