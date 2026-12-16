use std::collections::HashMap;
use std::io;
use std::sync::Arc;

use hayro_syntax::LoadPdfError;
use jiff::ZonedDateTime;
use nonempty_collections::NEVec;
use rasm_typst::{Files, Project, TypesetError};
use typst::Features;
use typst::foundations::Bytes;
use typst::syntax::{FileId, PathError, RootedPath, VirtualPath, VirtualRoot};
use typst_kit::fonts::FontStore;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub(super) enum Missing {
    OnePdfArtifact,
    OneSelectedSvgArtifact,
    OnePngArtifact,
    PngOutputBuffer,
    TwoPageDocument,
    EmbeddedFont,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub(super) enum Failure {
    #[error(transparent)]
    Typeset(#[from] TypesetError),
    #[error("typesetting failed: {}", .0.first())]
    Errors(NEVec<TypesetError>),
    #[error(transparent)]
    Io(#[from] io::Error),
    #[error(transparent)]
    Join(#[from] tokio::task::JoinError),
    #[error(transparent)]
    Jiff(#[from] jiff::Error),
    #[error(transparent)]
    Png(#[from] png::DecodingError),
    #[error(transparent)]
    Path(#[from] PathError),
    #[error(transparent)]
    TypstFile(#[from] typst::diag::FileError),
    #[error(transparent)]
    Pdf(#[from] LoadPdfError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn fonts_store() -> Arc<FontStore> {
    let mut store = FontStore::new();
    store.extend(typst_kit::fonts::embedded());
    Arc::new(store)
}

pub(super) fn file_id(text: &str) -> Result<FileId, Failure> { Ok(RootedPath::new(VirtualRoot::Project, VirtualPath::new(text)?).intern()) }

pub(super) fn fixed_now() -> Result<ZonedDateTime, Failure> { Ok("2026-06-15T14:30:00+02:00[Europe/Berlin]".parse()?) }

pub(super) fn memory_project(main: &str, entries: &[(&str, &str)], features: Features) -> Result<Project, Failure> {
    let overlay = entries.iter().map(|&(name, content)| file_id(name).map(|id| (id, Bytes::from_string(content.to_owned())))).collect::<Result<HashMap<_, _>, _>>()?;
    let files = Files { overlay, ..Files::default() };
    Ok(Project::new(&HashMap::<String, String>::new(), features, fonts_store(), files, VirtualPath::new(main)?, fixed_now()?)?)
}

pub(super) fn tempdir() -> io::Result<tempfile::TempDir> { tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")) }
