use core::iter;
use std::collections::{HashMap, HashSet};
use std::io::{self, Read};
use std::path::{Path, PathBuf, absolute};
use std::sync::Arc;

use cap_std::ambient_authority;
use cap_std::fs::Dir;
use ecow::eco_format;
use indexmap::IndexMap;
use itertools::Itertools as _;
use tar::{Archive, EntryType};
use typst::foundations::Bytes;
use typst_bundle::VirtualFs;
use typst_kit::files::{FileLoader, FileStore, FsRoot};
use typst_kit::packages::SystemPackages;
use typst_library::diag::{FileError, FileResult, PackageError};
use typst_syntax::package::PackageSpec;
use typst_syntax::{FileId, PathError, RootedPath, Source, VirtualPath, VirtualRoot};

use crate::Sources;

// --- [MODULES] -------------------------------------------------------------------------

#[cfg(feature = "http")]
pub mod http;
pub mod template;

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Storage: Send + Sync {
    fn source(&self, id: FileId) -> FileResult<Source>;
    fn file(&self, id: FileId) -> FileResult<Bytes>;

    fn source_file(&self, id: FileId) -> (FileResult<Source>, FileResult<Bytes>) { (self.source(id), self.file(id)) }
}

impl<L: FileLoader + Send + Sync> Storage for FileStore<L> {
    fn source(&self, id: FileId) -> FileResult<Source> { FileStore::source(self, id) }
    fn file(&self, id: FileId) -> FileResult<Bytes> { FileStore::file(self, id) }
}

impl<F: Storage + ?Sized> Storage for &F {
    fn source(&self, id: FileId) -> FileResult<Source> { (*self).source(id) }
    fn file(&self, id: FileId) -> FileResult<Bytes> { (*self).file(id) }
    fn source_file(&self, id: FileId) -> (FileResult<Source>, FileResult<Bytes>) { (*self).source_file(id) }
}

impl<F: Storage + ?Sized> Storage for Arc<F> {
    fn source(&self, id: FileId) -> FileResult<Source> { (**self).source(id) }
    fn file(&self, id: FileId) -> FileResult<Bytes> { (**self).file(id) }
    fn source_file(&self, id: FileId) -> (FileResult<Source>, FileResult<Bytes>) { (**self).source_file(id) }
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
    pub inputs: IndexMap<VirtualRoot, Arc<VirtualFs>>,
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
        self.access(id, |_| None, |root| root.resolve(id.vpath()).map(Some))
    }

    #[cfg(feature = "ide")]
    pub(crate) fn memory_files<'files>(&'files self, root: &'files VirtualRoot) -> impl Iterator<Item = FileId> + 'files {
        self.input(root).ok().into_iter().flat_map(move |input| {
            self.overlay.keys().copied().filter(move |id| id.root() == root)
                .chain(input.into_iter().flat_map(move |files| files.keys().map(move |path| RootedPath::new(root.clone(), path.clone()).intern())))
        })
    }

    #[cfg(feature = "ide")]
    pub(crate) fn local_root<T>(&self, id: FileId, within: impl FnOnce(&Root) -> T) -> Option<T> {
        match (id.root(), self.input(id.root()).ok()?) {
            (_, Some(_)) => None,
            (VirtualRoot::Project, None) => self.root.as_ref().map(within),
            (VirtualRoot::Package(spec), None) => {
                let packages = self.packages.as_ref()?;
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

    fn input(&self, root: &VirtualRoot) -> FileResult<Option<&Arc<VirtualFs>>> {
        match root {
            VirtualRoot::Package(spec) if self.locked.as_ref().is_some_and(|locked| !locked.contains(spec)) => Err(PackageError::NotFound(spec.clone()).into()),
            _ => Ok(self.inputs.get(root)),
        }
    }

    fn package(&self, spec: &PackageSpec) -> FileResult<Root> {
        let packages = self.packages.as_ref().ok_or_else(|| PackageError::NotFound(spec.clone()))?;
        Root::open(packages.obtain(spec)?)
    }

    fn access<T>(&self, id: FileId, memory: impl FnOnce(&Bytes) -> T, disk: impl FnOnce(&Root) -> FileResult<T>) -> FileResult<T> {
        let path = id.get();
        let missing = || FileError::NotFound(path.vpath().get_without_slash().into());
        match (self.overlay.get(&id), self.input(path.root())?, path.root()) {
            (Some(bytes), _, _) => Ok(memory(bytes)),
            (None, Some(files), _) => files.get(path.vpath()).map(memory).ok_or_else(missing),
            (None, None, VirtualRoot::Project) => disk(self.root.as_ref().ok_or_else(missing)?),
            (None, None, VirtualRoot::Package(spec)) => disk(&self.package(spec)?),
        }
    }
}

impl FileLoader for Files {
    fn load(&self, id: FileId) -> FileResult<Bytes> {
        self.access(id, Bytes::clone, |root| root.read(id.vpath()))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

impl TryFrom<&Sources> for Files {
    type Error = FileError;

    fn try_from(sources: &Sources) -> FileResult<Self> {
        let grouped = sources.dependencies().map(|(id, file)| (id.get(), file.bytes)).sorted_unstable_by_key(|&(path, _)| {
            let package = match path.root() {
                VirtualRoot::Project => None,
                VirtualRoot::Package(spec) => Some((&spec.namespace, &spec.name, spec.version)),
            };
            (package, path.vpath().get_with_slash())
        }).chunk_by(|&(path, _)| path);
        let paths = grouped.into_iter().map(|(path, mut files)| {
            let bytes = files.all_equal_value().map_err(|_| FileError::Other(Some(eco_format!("conflicting contents for {path:?}"))))
                .and_then(|(_, bytes)| bytes.clone());
            (path, bytes)
        }).chunk_by(|&(path, _)| path.root());
        let inputs = paths.into_iter().map(|(root, files)| {
            let entries = files.map(|(path, bytes)| bytes.map(|bytes| (path.vpath().clone(), bytes))).collect::<FileResult<_>>()?;
            Ok((root.clone(), Arc::new(entries)))
        }).collect::<FileResult<_>>()?;
        Ok(Self { inputs, ..Self::default() })
    }
}

pub fn unpack(mut archive: Archive<impl Read>) -> Result<VirtualFs, PackageError> {
    fn malformed(error: impl core::fmt::Display) -> PackageError { PackageError::MalformedArchive(Some(eco_format!("{error}"))) }

    archive.entries().map_err(malformed)?.map(|entry| {
        let mut entry = entry.map_err(malformed)?;
        match entry.header().entry_type() {
            EntryType::Directory | EntryType::XGlobalHeader | EntryType::XHeader => Ok(None),
            EntryType::Regular | EntryType::Continuous | EntryType::GNUSparse => {
                let path = VirtualPath::new(str::from_utf8(&entry.path_bytes()).map_err(malformed)?).map_err(malformed)?;
                let mut bytes = Vec::new();
                entry.read_to_end(&mut bytes).map_err(malformed)?;
                Ok(Some((path, Bytes::new(bytes))))
            }
            kind => Err(malformed(format_args!("unsupported {kind:?} at {}", entry.path().map_err(malformed)?.display()))),
        }
    }).filter_map(Result::transpose).collect()
}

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
