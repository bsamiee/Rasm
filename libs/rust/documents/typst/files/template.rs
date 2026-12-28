use core::fmt;
use std::collections::HashMap;
use std::sync::OnceLock;

use ecow::eco_format;
use typst::foundations::Bytes;
use typst_kit::packages::SystemPackages;
use typst_library::diag::{FileError, FileResult, PackageError};
use typst_syntax::package::{PackageManifest, PackageSpec};
use typst_syntax::{FileId, VirtualPath};

use super::{Root, project_id};
use crate::TypstError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Template {
    pub mut(self) manifest: PackageManifest,
    pub mut(self) root: Root,
    pub mut(self) main: FileId,
    spec: PackageSpec,
    package: Root,
    files: OnceLock<HashMap<FileId, Bytes>>,
    thumbnail: OnceLock<Option<Bytes>>,
}

impl Template {
    pub fn open(packages: &SystemPackages, spec: &PackageSpec) -> Result<Self, TypstError> {
        (try bikeshed FileResult<_> {
            let package = Root::open(packages.obtain(spec)?)?;
            let manifest = toml::from_slice::<PackageManifest>(&package.read(&VirtualPath::new("typst.toml").map_err(other)?)?).map_err(other)?;
            manifest.validate(spec).map_err(|message| PackageError::Other(Some(message)))?;
            let template = manifest.template.as_ref().ok_or_else(|| PackageError::Other(Some(eco_format!("{spec} holds no template"))))?;
            let root = package.subdirectory(&VirtualPath::new(&template.path).map_err(other)?)?;
            let main = project_id(VirtualPath::new(&template.entrypoint).map_err(other)?);
            Self { manifest, root, main, spec: spec.clone(), package, files: OnceLock::new(), thumbnail: OnceLock::new() }
        })
        .map_err(|source| TypstError::Template { spec: spec.clone(), source })
    }

    pub fn thumbnail(&self) -> FileResult<Option<Bytes>> {
        self.thumbnail
            .get_or_try_init(|| {
                self.manifest.template.as_ref()
                    .and_then(|template| template.thumbnail.as_ref())
                    .map(|path| self.package.read(&VirtualPath::new(path).map_err(other)?))
                    .transpose()
            })
            .cloned()
    }

    pub fn files(&self) -> Result<&HashMap<FileId, Bytes>, TypstError> {
        self.files.get_or_try_init(|| read_files(&self.root, self.main, &self.spec))
    }

    pub fn instantiate(self) -> Result<HashMap<FileId, Bytes>, TypstError> {
        self.files.into_inner().map_or_else(|| read_files(&self.root, self.main, &self.spec), Ok)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn read_files(root: &Root, main: FileId, spec: &PackageSpec) -> Result<HashMap<FileId, Bytes>, TypstError> {
    (try bikeshed FileResult<_> {
        let files = root.paths()?
            .map(|path| {
                let path = path?;
                root.read(&path).map(|bytes| (project_id(path), bytes))
            })
            .collect::<FileResult<HashMap<_, _>>>()?;
        files.contains_key(&main).ok_or_else(|| root.path.resolve(main.vpath()).map_or_else(core::convert::identity, FileError::NotFound))?;
        files
    })
    .map_err(|source| TypstError::Template { spec: spec.clone(), source })
}

fn other(error: impl fmt::Display) -> FileError { FileError::Other(Some(eco_format!("{error}"))) }
