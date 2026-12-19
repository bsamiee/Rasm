use core::any::Any;
use std::collections::HashMap;
use std::io::{self, Read};
use std::path::Path;
use std::sync::Arc;

use jiff::ZonedDateTime;
use rasm_typst::Project;
use rasm_typst::files::Files;
use typst::diag::{PackageError, eco_format};
use typst::foundations::Bytes;
use typst::syntax::package::PackageSpec;
use typst::syntax::{FileId, RootedPath, VirtualPath, VirtualRoot};
use typst::{Features, Library, LibraryExt as _};
use typst_kit::downloader::Downloader;
use typst_kit::fonts::FontStore;
use typst_kit::packages::{FsPackages, SystemPackages, UniversePackages};

use crate::errors::Failure;

// --- [STATE] ---------------------------------------------------------------------------

pub(super) fn embedded() -> Arc<FontStore> {
    let mut fonts = FontStore::new();
    fonts.extend(typst_kit::fonts::embedded());
    Arc::new(fonts)
}

// --- [MODELS] --------------------------------------------------------------------------

struct Offline;

impl Downloader for Offline {
    fn stream(&self, _: &dyn Any, _: &str) -> io::Result<(Option<usize>, Box<dyn Read>)> { Err(io::ErrorKind::NotConnected.into()) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn file_id(text: &str) -> Result<FileId, Failure> { Ok(RootedPath::new(VirtualRoot::Project, VirtualPath::new(text)?).intern()) }

pub(super) fn project(source: impl AsRef<str> + Send + Sync + 'static) -> Result<Project, Failure> { project_at("main.typ", source, Features::default()) }

pub(super) fn project_at(path: &str, source: impl AsRef<str> + Send + Sync + 'static, features: Features) -> Result<Project, Failure> {
    let main = file_id(path)?;
    let files = Files { overlay: HashMap::from([(main, Bytes::from_string(source))]), ..Files::default() };
    let now: ZonedDateTime = "2026-06-15T14:30:00+02:00[Europe/Berlin]".parse()?;
    Ok(Project::from_library(Library::builder().with_features(features).build(), embedded(), files, main, now))
}

pub(super) fn tempdir() -> io::Result<tempfile::TempDir> { tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")) }

pub(super) fn local_packages(data: Option<FsPackages>) -> SystemPackages { SystemPackages::from_parts(data, None, UniversePackages::new(Offline)) }

pub(super) fn local_package(folder: &Path, spec: &PackageSpec, entries: &[(&str, &[u8])]) -> Result<SystemPackages, Failure> {
    let data = FsPackages::new(folder);
    data.store(spec, |root| {
        entries
            .iter()
            .try_for_each(|(name, bytes)| {
                let target = root.join(name);
                target.parent().map(fs_err::create_dir_all).transpose()?;
                fs_err::write(target, bytes)
            })
            .map_err(|error| PackageError::Other(Some(eco_format!("{error}"))))
    })?;
    Ok(local_packages(Some(data)))
}
