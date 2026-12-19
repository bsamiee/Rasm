use core::fmt;
use std::collections::{HashMap, HashSet};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use cap_std::ambient_authority;
use cap_std::fs::Dir;
use ecow::eco_format;
use typst::foundations::Bytes;
use typst_kit::files::{FileLoader, FileStore, FsRoot};
use typst_kit::packages::SystemPackages;
use typst_library::diag::{FileError, FileResult, PackageError};
use typst_syntax::package::{PackageManifest, PackageSpec};
use typst_syntax::{FileId, RootedPath, VirtualPath, VirtualRoot};

use crate::TypstError;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug)]
pub struct Root {
    pub path: FsRoot,
    pub directory: Dir,
}

impl Root {
    fn open(path: FsRoot) -> FileResult<Self> {
        let directory = Dir::open_ambient_dir(path.path(), ambient_authority()).map_err(|error| FileError::from_io(error, path.path()))?;
        Ok(Self { path, directory })
    }

    fn at<T>(&self, path: &VirtualPath, operation: impl FnOnce(&Dir, &Path) -> io::Result<T>) -> FileResult<T> {
        let relative = path.realize(Path::new("."))?;
        operation(&self.directory, &relative).map_err(|error| match error.kind() {
            io::ErrorKind::IsADirectory => FileError::IsDirectory,
            _ => FileError::from_io(error, &self.path.path().join(relative)),
        })
    }

    fn read(&self, path: &VirtualPath) -> FileResult<Bytes> { self.at(path, |directory, relative| directory.read(relative)).map(Bytes::new) }
}

#[derive(Debug, Default)]
pub struct Files {
    pub root: Option<Root>,
    pub overlay: HashMap<FileId, Bytes>,
    pub diagrams: HashMap<FileId, Bytes>,
    pub packages: Option<SystemPackages>,
    pub package_roots: papaya::HashMap<PackageSpec, OnceLock<Root>>,
    pub locked: Option<HashSet<PackageSpec>>,
}

impl Files {
    fn memory(&self, id: FileId) -> Option<&Bytes> { self.overlay.get(&id).or_else(|| self.diagrams.get(&id)) }

    fn rooted<T>(&self, id: FileId, within: impl FnOnce(&Root) -> FileResult<T>) -> FileResult<T> {
        match (id.root(), &self.root, &self.packages) {
            (VirtualRoot::Project, Some(root), _) => within(root),
            (VirtualRoot::Project, None, _) => Err(FileError::NotFound(PathBuf::from(id.vpath().get_without_slash()))),
            (VirtualRoot::Package(spec), _, Some(packages)) if self.locked.as_ref().is_none_or(|locked| locked.contains(spec)) => {
                let roots = self.package_roots.pin();
                let root = roots.get(spec).unwrap_or_else(|| roots.get_or_insert_with(spec.clone(), OnceLock::new));
                within(root.get_or_try_init(|| Root::open(packages.obtain(spec)?))?)
            }
            (VirtualRoot::Package(spec), ..) => Err(FileError::Package(PackageError::NotFound(spec.clone()))),
        }
    }

    pub fn resolve(&self, id: FileId) -> FileResult<Option<PathBuf>> {
        match self.memory(id) {
            Some(_) => Ok(None),
            None => self.rooted(id, |root| root.at(id.vpath(), |directory, relative| directory.canonicalize(relative)).map(|real| Some(root.path.path().join(real)))),
        }
    }
}

impl FileLoader for Files {
    fn load(&self, id: FileId) -> FileResult<Bytes> {
        match self.memory(id) {
            Some(bytes) => Ok(bytes.clone()),
            None => self.rooted(id, |root| root.read(id.vpath())),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn package_closure<L>(files: &mut FileStore<L>) -> HashSet<PackageSpec>
where L: FileLoader {
    files
        .dependencies()
        .1
        .filter_map(|id| match id.root() {
            VirtualRoot::Package(spec) => Some(spec.clone()),
            VirtualRoot::Project => None,
        })
        .collect()
}

pub fn template(packages: &SystemPackages, spec: &PackageSpec) -> Result<(HashMap<FileId, Bytes>, FileId), TypstError> {
    fn other(error: impl fmt::Display) -> FileError { FileError::Other(Some(eco_format!("{error}"))) }
    #[stacksafe::stacksafe]
    fn files(directory: &Dir, path: &Path, found: &mut HashMap<FileId, Bytes>) -> io::Result<()> {
        directory.entries()?.try_for_each(|entry| {
            let entry = entry?;
            let path = path.join(entry.file_name());
            match entry.file_type()? {
                kind if kind.is_dir() => files(&entry.open_dir()?, &path, found),
                _ => {
                    let path = VirtualPath::virtualize(Path::new(""), &path).map_err(io::Error::other)?;
                    let id = RootedPath::new(VirtualRoot::Project, path).intern();
                    directory.read(entry.file_name()).map(|bytes| drop(found.insert(id, Bytes::new(bytes))))
                }
            }
        })
    }
    let project = |path| RootedPath::new(VirtualRoot::Project, path).intern();
    let instantiated = try bikeshed FileResult<_> {
        let root = Root::open(packages.obtain(spec)?)?;
        let manifest = toml::from_slice::<PackageManifest>(&root.read(&VirtualPath::new("typst.toml").map_err(other)?)?).map_err(other)?;
        manifest.validate(spec).map_err(|message| PackageError::Other(Some(message)))?;
        let template = manifest.template.ok_or_else(|| PackageError::Other(Some(eco_format!("{spec} holds no template"))))?;
        let path = VirtualPath::new(&template.path).map_err(other)?;
        let mut entries = HashMap::new();
        root.at(&path, |directory, relative| files(&directory.open_dir(relative)?, Path::new(""), &mut entries))?;
        let main = project(VirtualPath::new(&template.entrypoint).map_err(other)?);
        entries.contains_key(&main).ok_or_else(|| FileError::NotFound(root.path.path().join(path.get_without_slash()).join(main.vpath().get_without_slash())))?;
        (entries, main)
    };
    instantiated.map_err(|source| TypstError::Template { spec: spec.clone(), source })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod http;
