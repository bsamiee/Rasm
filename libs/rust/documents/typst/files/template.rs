use core::fmt;
use std::collections::HashMap;
use std::collections::hash_map::Entry;
use std::sync::{Arc, OnceLock};

use ecow::eco_format;
use typst::foundations::Bytes;
use typst_bundle::VirtualFs;
use typst_library::diag::{FileError, FileResult, PackageError};
use typst_syntax::package::{PackageManifest, PackageSpec};
use typst_syntax::{FileId, PathError, VirtualPath, VirtualRoot};

use super::directory::Root;
use super::{Files, project_id};
use crate::TypstError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug)]
pub struct Template {
    pub mut(self) manifest: PackageManifest,
    pub mut(self) root: Option<Root>,
    pub mut(self) main: FileId,
    spec: PackageSpec,
    package: Option<Root>,
    memory: Arc<VirtualFs>,
    starter: VirtualPath,
    files: OnceLock<HashMap<FileId, Bytes>>,
    thumbnail: OnceLock<Option<Bytes>>,
}

impl Template {
    pub fn open(files: &Files, spec: &PackageSpec) -> Result<Self, TypstError> {
        (try bikeshed FileResult<_> {
            let namespace = VirtualRoot::Package(spec.clone());
            let input = files.input(&namespace)?;
            let mut memory = input.cloned().unwrap_or_default();
            files.overlay.iter().filter(|(id, _)| id.root() == &namespace).for_each(|(id, bytes)| {
                drop(Arc::make_mut(&mut memory).insert(id.vpath().clone(), bytes.clone()));
            });
            let package = match input {
                Some(_) => None,
                None => match files.package(spec) {
                    Err(FileError::Package(PackageError::NotFound(_))) if !memory.is_empty() => None,
                    result => Some(result?),
                },
            };
            let bytes = read(&memory, package.as_ref(), "typst.toml")?;
            let manifest = toml::from_slice::<PackageManifest>(&bytes).map_err(other)?;
            manifest.validate(spec).map_err(|message| PackageError::Other(Some(message)))?;
            let template = manifest.template.as_ref().ok_or_else(|| PackageError::Other(Some(eco_format!("{spec} holds no template"))))?;
            let starter = VirtualPath::new(&template.path).map_err(other)?;
            let root = match package.as_ref().map(|root| root.subdirectory(&starter)).transpose() {
                Err(FileError::NotFound(_)) if !memory.is_empty() => None,
                result => result?,
            };
            let main = project_id(VirtualPath::new(&template.entrypoint).map_err(other)?);
            Self { manifest, root, main, spec: spec.clone(), package, memory, starter, files: OnceLock::new(), thumbnail: OnceLock::new() }
        })
        .map_err(|source| TypstError::Template { spec: spec.clone(), source })
    }

    pub fn thumbnail(&self) -> FileResult<Option<Bytes>> {
        self.thumbnail
            .get_or_try_init(|| self.manifest.template.as_ref().and_then(|template| template.thumbnail.as_ref()).map(|path| read(&self.memory, self.package.as_ref(), path)).transpose())
            .cloned()
    }

    pub fn files(&self) -> Result<&HashMap<FileId, Bytes>, TypstError> { self.files.get_or_try_init(|| self.starter_files()) }

    pub fn instantiate(mut self) -> Result<HashMap<FileId, Bytes>, TypstError> { self.files.take().map_or_else(|| self.starter_files(), Ok) }

    fn starter_files(&self) -> Result<HashMap<FileId, Bytes>, TypstError> {
        (try bikeshed FileResult<_> {
            let mut files = self
                .memory
                .iter()
                .filter_map(|(path, bytes)| match VirtualPath::new(path.relative_from(&self.starter)) {
                    Ok(relative) => (!relative.is_root()).then(|| Ok((project_id(relative), bytes.clone()))),
                    Err(PathError::Escapes) => None,
                    Err(error) => Some(Err(other(error))),
                })
                .collect::<FileResult<HashMap<_, _>>>()?;
            self.root
                .as_ref()
                .map(|root| -> FileResult<()> {
                    root.paths()?.try_for_each(|path| {
                        let path = path?;
                        match files.entry(project_id(path)) {
                            Entry::Occupied(_) => Ok(()),
                            Entry::Vacant(slot) => {
                                let bytes = root.read(slot.key().vpath())?;
                                slot.insert(bytes);
                                Ok(())
                            }
                        }
                    })
                })
                .transpose()?;
            files.contains_key(&self.main).ok_or_else(|| FileError::NotFound(self.main.vpath().get_without_slash().into()))?;
            files
        })
        .map_err(|source| TypstError::Template { spec: self.spec.clone(), source })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn read(memory: &VirtualFs, package: Option<&Root>, path: &str) -> FileResult<Bytes> {
    let path = VirtualPath::new(path).map_err(other)?;
    match memory.get(&path) {
        Some(bytes) => Ok(bytes.clone()),
        None => package.ok_or_else(|| FileError::NotFound(path.get_without_slash().into()))?.read(&path),
    }
}

fn other(error: impl fmt::Display) -> FileError { FileError::Other(Some(eco_format!("{error}"))) }
