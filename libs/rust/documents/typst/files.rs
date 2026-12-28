use core::iter;
use std::collections::{HashMap, HashSet};
use std::io;
use std::path::{Path, PathBuf, absolute};
use std::sync::Arc;

use cap_std::ambient_authority;
use cap_std::fs::Dir;
use ecow::eco_format;
use typst::foundations::Bytes;
use typst_kit::files::{FileLoader, FileStore, FsRoot};
use typst_kit::packages::SystemPackages;
use typst_library::diag::{FileError, FileResult, PackageError};
use typst_syntax::package::PackageSpec;
use typst_syntax::{FileId, PathError, RootedPath, Source, VirtualPath, VirtualRoot};

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "http")]
pub mod http;
pub mod template;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Storage: Send + Sync {
    fn source(&self, id: FileId) -> FileResult<Source>;
    fn file(&self, id: FileId) -> FileResult<Bytes>;
}

impl<L: FileLoader + Send + Sync> Storage for FileStore<L> {
    fn source(&self, id: FileId) -> FileResult<Source> { FileStore::source(self, id) }
    fn file(&self, id: FileId) -> FileResult<Bytes> { FileStore::file(self, id) }
}

impl<F: Storage + ?Sized> Storage for &F {
    fn source(&self, id: FileId) -> FileResult<Source> { (*self).source(id) }
    fn file(&self, id: FileId) -> FileResult<Bytes> { (*self).file(id) }
}

impl<F: Storage + ?Sized> Storage for Arc<F> {
    fn source(&self, id: FileId) -> FileResult<Source> { (**self).source(id) }
    fn file(&self, id: FileId) -> FileResult<Bytes> { (**self).file(id) }
}

#[derive(Debug)]
pub struct Root {
    pub mut(self) path: FsRoot,
    pub mut(self) directory: Dir,
}

impl Root {
    pub fn open(path: FsRoot) -> FileResult<Self> {
        let path = FsRoot::new(absolute(path.path()).map_err(|error| FileError::from_io(error, path.path()))?);
        let directory = Dir::open_ambient_dir(path.path(), ambient_authority()).map_err(|error| FileError::from_io(error, path.path()))?;
        Ok(Self { path, directory })
    }

    pub fn read(&self, path: &VirtualPath) -> FileResult<Bytes> { self.at(path, |directory, relative| directory.read(relative)).map(Bytes::new) }

    pub fn resolve(&self, path: &VirtualPath) -> FileResult<PathBuf> {
        self.at(path, |directory, relative| directory.canonicalize(relative)).map(|real| self.path.path().join(real))
    }

    pub fn paths(&self) -> FileResult<impl Iterator<Item = FileResult<VirtualPath>> + '_> {
        let root = self.path.path();
        let entries = self.directory.entries().map_err(|error| FileError::from_io(error, root))?;
        let mut directories = vec![(PathBuf::new(), entries)];
        Ok(iter::from_fn(move || loop {
            let (parent, entries) = directories.last_mut()?;
            let entry = match entries.next() {
                Some(Ok(entry)) => entry,
                Some(Err(error)) => break Some(Err(FileError::from_io(error, &root.join(parent)))),
                None => {
                    drop(directories.pop());
                    continue;
                }
            };
            let path = parent.join(entry.file_name());
            let children = entry.file_type().and_then(|kind| {
                kind.is_dir().then(|| entry.open_dir()?.entries()).transpose()
            });
            match children {
                Ok(Some(entries)) => directories.push((path, entries)),
                Ok(None) => break Some(VirtualPath::virtualize(Path::new(""), &path).map_err(|error| {
                    FileError::Other(Some(eco_format!("{}: {error}", root.join(&path).display())))
                })),
                Err(error) => break Some(Err(FileError::from_io(error, &root.join(path)))),
            }
        }))
    }

    fn subdirectory(&self, path: &VirtualPath) -> FileResult<Self> {
        let directory = self.at(path, |directory, relative| directory.open_dir(relative))?;
        Ok(Self { path: FsRoot::new(self.path.resolve(path)?), directory })
    }

    fn at<T>(&self, path: &VirtualPath, operation: impl FnOnce(&Dir, &Path) -> io::Result<T>) -> FileResult<T> {
        let relative = path.realize(Path::new("."))?;
        operation(&self.directory, &relative).map_err(|error| match error.kind() {
            io::ErrorKind::IsADirectory => FileError::IsDirectory,
            _ => FileError::from_io(error, &self.path.path().join(relative)),
        })
    }
}

#[derive(Debug, Default)]
pub struct Files {
    pub root: Option<Root>,

    pub overlay: HashMap<FileId, Bytes>,

    pub packages: Option<SystemPackages>,
    pub locked: Option<HashSet<PackageSpec>>,
}

macro_rules! modules {
    ($directory:literal; $($name:literal),+ $(,)?) => {
        [$((
            concat!($name, ".typ"),
            include_str!(concat!($directory, "/", $name, ".typ")),
        )),+]
    };
}

impl Files {
    pub fn layout(&mut self, directory: &str) -> Result<(), PathError> {
        self.mount(directory, modules!("layout"; "css", "fit", "flow", "intervals", "regions", "schedule", "tracks").into_iter().chain(modules!("figures"; "scales")))
    }

    pub fn diagrams(&mut self, directory: &str) -> Result<(), PathError> {
        self.mount(directory, modules!("diagrams"; "architecture", "classes", "entities", "flowchart", "gantt", "mermaid", "sankey", "sequence", "states", "syntax"))
    }

    pub fn figures(&mut self, directory: &str) -> Result<(), PathError> {
        self.mount(directory, modules!("figures"; "layers", "network", "plot", "routes", "scales", "treemap"))
    }

    pub fn resolve(&self, id: FileId) -> FileResult<Option<PathBuf>> {
        match self.overlay.contains_key(&id) {
            true => Ok(None),
            false => self.rooted(id, |root| root.resolve(id.vpath()).map(Some)),
        }
    }

    #[cfg(feature = "ide")]
    pub(crate) fn local_root<T>(&self, id: FileId, within: impl FnOnce(&Root) -> T) -> Option<T> {
        match id.root() {
            VirtualRoot::Project => self.root.as_ref().map(within),
            VirtualRoot::Package(spec) => {
                let packages = self.packages(spec)?;
                let path = packages.data().into_iter().chain(packages.cache()).find_map(|location| location.obtain(spec))?;
                Root::open(path).ok().map(|root| within(&root))
            }
        }
    }

    fn mount(&mut self, directory: &str, modules: impl IntoIterator<Item = (&'static str, &'static str)>) -> Result<(), PathError> {
        let base = VirtualPath::new(directory)?;
        modules.into_iter().try_for_each(|(name, source)| {
            self.overlay.entry(project_id(base.join(name)?)).or_insert_with(|| Bytes::from_string(source));
            Ok(())
        })
    }

    fn packages(&self, spec: &PackageSpec) -> Option<&SystemPackages> {
        self.packages.as_ref().filter(|_| self.locked.as_ref().is_none_or(|locked| locked.contains(spec)))
    }

    fn rooted<T>(&self, id: FileId, within: impl FnOnce(&Root) -> FileResult<T>) -> FileResult<T> {
        match id.root() {
            VirtualRoot::Project => {
                let root = self.root.as_ref().ok_or_else(|| FileError::NotFound(id.vpath().get_without_slash().into()))?;
                within(root)
            }
            VirtualRoot::Package(spec) => {
                let packages = self.packages(spec).ok_or_else(|| PackageError::NotFound(spec.clone()))?;
                within(&Root::open(packages.obtain(spec)?)?)
            }
        }
    }
}

impl FileLoader for Files {
    fn load(&self, id: FileId) -> FileResult<Bytes> {
        match self.overlay.get(&id) {
            Some(bytes) => Ok(bytes.clone()),
            None => self.rooted(id, |root| root.read(id.vpath())),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn project_id(path: VirtualPath) -> FileId { RootedPath::new(VirtualRoot::Project, path).intern() }

#[must_use]
pub fn package_closure(files: impl IntoIterator<Item = FileId>) -> HashSet<PackageSpec> {
    files.into_iter()
        .filter_map(|id| match id.root() {
            VirtualRoot::Package(spec) => Some(spec.clone()),
            VirtualRoot::Project => None,
        })
        .collect()
}
