use core::borrow::Borrow;
#[cfg(feature = "ide")]
use core::error::Error;
use core::hash::Hash;
use core::iter;
use std::collections::{HashMap, HashSet};
#[cfg(feature = "ide")]
use std::error::Report;
use std::io::Read;
use std::path::PathBuf;
use std::sync::nonpoison::RwLock;
use std::sync::{Arc, OnceLock};

use ecow::eco_format;
use indexmap::IndexMap;
use itertools::Itertools as _;
#[cfg(feature = "ide")]
use opentelemetry_semantic_conventions::attribute::EXCEPTION_MESSAGE;
use rustc_hash::FxHashMap;
use tar::{Archive, EntryType};
use typst::foundations::Bytes;
use typst_bundle::VirtualFs;
use typst_kit::files::{FileLoader, FileStore};
use typst_kit::packages::SystemPackages;
use typst_library::diag::{FileError, FileResult, PackageError};
use typst_syntax::package::PackageSpec;
use typst_syntax::{FileId, PathError, RootedPath, Source, VirtualPath, VirtualRoot};

use self::directory::Root;
use crate::Sources;

// --- [MODULES] -------------------------------------------------------------------------

pub mod directory;
#[cfg(feature = "http")]
pub mod http;
pub(crate) mod sources;
pub mod template;

// --- [VALUES] --------------------------------------------------------------------------

pub(crate) const UTF8_BOM: &str = "\u{feff}";

macro_rules! modules {
    ($directory:literal; $($name:literal),+ $(,)?) => {
        [$((
            concat!($name, ".typ"),
            include_str!(concat!($directory, "/", $name, ".typ")),
        )),+]
    };
}

// --- [TYPES] ---------------------------------------------------------------------------

pub trait Storage: Send + Sync {
    fn source(&self, id: FileId) -> FileResult<Source>;
    fn file(&self, id: FileId) -> FileResult<Bytes>;

    fn source_file(&self, id: FileId) -> (FileResult<Source>, FileResult<Bytes>) { (self.source(id), self.file(id)) }
}

// --- [CACHE]

#[derive(Debug, Clone)]
struct Slot {
    bytes: FileResult<Bytes>,
    source: OnceLock<FileResult<Source>> = OnceLock::new(),
    read_bytes: OnceLock<()> = OnceLock::new(),
}

impl Slot {
    fn parse(&self, id: FileId) -> FileResult<Source> { self.source.get_or_init(|| parse(id, self.bytes.as_ref().map_err(Clone::clone)?)).clone() }
}

#[derive(Debug)]
pub struct Cache<L> {
    pub mut(self) loader: L,
    files: RwLock<FxHashMap<FileId, Arc<OnceLock<Slot>>>>,
}

impl<L> Cache<L> {
    #[must_use]
    pub fn new(loader: L) -> Self { Self { loader, files: RwLock::default() } }

    pub(crate) fn dependencies(&mut self) -> (&L, impl Iterator<Item = FileId> + '_) { (&self.loader, self.files.get_mut().keys().copied()) }

    pub(crate) fn revise<R>(&mut self, edit: impl FnOnce(&mut L) -> R) -> R {
        self.files.get_mut().clear();
        edit(&mut self.loader)
    }

    fn read<R>(&self, id: FileId, read: impl FnOnce(&Slot) -> R) -> R
    where L: FileLoader {
        read(slot(&self.files, &id, |&key| key).get_or_init(|| Slot { bytes: self.loader.load(id), .. }))
    }
}

impl<L: FileLoader + Send + Sync> Storage for Cache<L> {
    fn source(&self, id: FileId) -> FileResult<Source> { self.read(id, |slot| slot.parse(id)) }

    fn file(&self, id: FileId) -> FileResult<Bytes> { self.read(id, |slot| slot.bytes.clone()) }

    fn source_file(&self, id: FileId) -> (FileResult<Source>, FileResult<Bytes>) { self.read(id, |slot| (slot.parse(id), slot.bytes.clone())) }
}

// --- [VIRTUAL_FILES]

#[derive(Debug, Default)]
pub struct Files {
    pub root: Option<Root>,
    pub overlay: HashMap<FileId, Bytes>,
    pub inputs: IndexMap<VirtualRoot, Arc<VirtualFs>>,
    pub packages: Option<SystemPackages>,
    pub locked: Option<HashSet<PackageSpec>>,
}

impl TryFrom<&Sources> for Files {
    type Error = FileError;

    fn try_from(value: &Sources) -> FileResult<Self> {
        let grouped = value
            .dependencies()
            .map(|(id, file)| (id.get(), file.bytes))
            .sorted_unstable_by_key(|&(path, _)| {
                let package = match path.root() {
                    VirtualRoot::Project => None,
                    VirtualRoot::Package(spec) => Some((&spec.namespace, &spec.name, spec.version)),
                };
                (package, path.vpath().get_with_slash())
            })
            .chunk_by(|&(path, _)| path);
        let paths = grouped
            .into_iter()
            .map(|(path, mut files)| {
                let bytes = files.all_equal_value().map_err(|error| FileError::Other(Some(eco_format!("conflicting contents for {path:?}: {error}")))).and_then(|(_, bytes)| bytes.clone());
                (path, bytes)
            })
            .chunk_by(|&(path, _)| path.root());
        let inputs = paths
            .into_iter()
            .map(|(root, files)| {
                let entries = files.map(|(path, bytes)| bytes.map(|bytes| (path.vpath().clone(), bytes))).collect::<FileResult<_>>()?;
                Ok((root.clone(), Arc::new(entries)))
            })
            .collect::<FileResult<_>>()?;
        Ok(Self { inputs, ..Self::default() })
    }
}

impl Files {
    pub fn diagrams(&mut self, directory: &str) -> Result<(), PathError> {
        self.mount(directory, modules!("diagrams/mermaid"; "architecture", "classes", "entities", "flowchart", "gantt", "mermaid", "sankey", "sequence", "states", "syntax"))
    }

    pub fn figures(&mut self, directory: &str) -> Result<(), PathError> {
        self.mount(directory, iter::chain(modules!("figures/network"; "layers", "network", "routes"), modules!("figures"; "plot", "scales", "treemap")))
    }

    pub fn layout(&mut self, directory: &str) -> Result<(), PathError> {
        self.mount(directory, iter::chain(modules!("layout"; "css", "fit", "flow", "intervals", "regions", "schedule", "tracks"), modules!("figures"; "scales")))
    }

    fn mount(&mut self, directory: &str, modules: impl IntoIterator<Item = (&'static str, &'static str)>) -> Result<(), PathError> {
        let base = VirtualPath::new(directory)?;
        modules.into_iter().try_for_each(|(name, source)| {
            self.overlay.entry(project_id(base.join(name)?)).or_insert_with(|| Bytes::from_string(source));
            Ok(())
        })
    }

    pub fn resolve(&self, id: FileId) -> FileResult<Option<PathBuf>> { self.access(id, |_| None, |root| root.resolve(id.vpath()).map(Some)) }

    #[cfg(feature = "ide")]
    pub fn siblings(&self, current: FileId) -> impl Iterator<Item = RootedPath> + use<> {
        let root = current.get().root();
        let selected = current.vpath().parent().and_then(|parent| {
            let entries = |directory: &Root| directory.at(&parent, |base, relative| base.read_dir(relative));
            let children = match (root, catalog(root, self.input(root))?) {
                (_, Some(_)) => None,
                (VirtualRoot::Project, None) => self.root.as_ref().map(entries),
                (VirtualRoot::Package(spec), None) => {
                    let packages = self.packages.as_ref()?;
                    let location = iter::chain(packages.data(), packages.cache()).find_map(|source| source.obtain(spec))?;
                    Some(Root::open(location).and_then(|directory| entries(&directory)))
                }
            }?;
            Some((parent, catalog(root, children)?))
        });
        selected.into_iter().flat_map(move |(parent, children)| {
            children.filter_map(move |entry| {
                let entry = catalog(root, entry)?;
                let kind = catalog(root, entry.file_type())?;
                (kind.is_file() || kind.is_symlink()).then_some(())?;
                let path = catalog(root, parent.join(entry.file_name().to_str()?))?;
                Some(RootedPath::new(root.clone(), path))
            })
        })
    }

    #[cfg(feature = "ide")]
    pub(crate) fn memory_files<'files>(&'files self, root: &'files VirtualRoot) -> impl Iterator<Item = FileId> + 'files {
        catalog(root, self.input(root)).into_iter().flat_map(move |input| {
            self.overlay
                .keys()
                .copied()
                .filter(move |id| id.root() == root)
                .chain(input.into_iter().flat_map(move |files| files.keys().map(move |path| RootedPath::new(root.clone(), path.clone()).intern())))
        })
    }

    fn access<T>(&self, id: FileId, memory: impl FnOnce(&Bytes) -> T, disk: impl FnOnce(&Root) -> FileResult<T>) -> FileResult<T> {
        let path = id.get();
        let missing = || missing(id);
        match (self.overlay.get(&id), self.input(path.root())?, path.root()) {
            (Some(bytes), ..) => Ok(memory(bytes)),
            (None, Some(files), _) => files.get(path.vpath()).map(memory).ok_or_else(missing),
            (None, None, VirtualRoot::Project) => disk(self.root.as_ref().ok_or_else(missing)?),
            (None, None, VirtualRoot::Package(spec)) => disk(&self.package(spec)?),
        }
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
}

impl FileLoader for Files {
    fn load(&self, id: FileId) -> FileResult<Bytes> { self.access(id, Bytes::clone, |root| root.read(id.vpath())) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STORAGE]

pub(crate) fn slot<'key, K, Q, T>(cache: &RwLock<FxHashMap<K, Arc<OnceLock<T>>>>, key: &'key Q, owned: impl FnOnce(&'key Q) -> K) -> Arc<OnceLock<T>>
where
    K: Borrow<Q> + Eq + Hash,
    Q: Eq + Hash + ?Sized,
{
    let existing = cache.read().get(key).cloned();
    existing.unwrap_or_else(|| cache.write().entry(owned(key)).or_default().clone())
}

macro_rules! storage_pointers {
    ($($pointer:ty),+) => {$(
        impl<F> Storage for $pointer
        where F: Storage + ?Sized {
            fn source(&self, id: FileId) -> FileResult<Source> { (**self).source(id) }
            fn file(&self, id: FileId) -> FileResult<Bytes> { (**self).file(id) }
            fn source_file(&self, id: FileId) -> (FileResult<Source>, FileResult<Bytes>) { (**self).source_file(id) }
        }

        #[cfg(feature = "ide")]
        impl<F> crate::ide::Catalog for $pointer
        where F: crate::ide::Catalog + ?Sized {
            fn collect_files(&self, current: FileId, files: &mut Vec<FileId>) { (**self).collect_files(current, files); }
            fn packages(&self) -> &[(PackageSpec, Option<ecow::EcoString>)] { (**self).packages() }
        }
    )+};
}

storage_pointers!(&F, Arc<F>);

impl<L: FileLoader + Send + Sync> Storage for FileStore<L> {
    fn source(&self, id: FileId) -> FileResult<Source> { Self::source(self, id) }
    fn file(&self, id: FileId) -> FileResult<Bytes> { Self::file(self, id) }
}

// --- [PROJECT_FILES]

#[must_use]
pub fn project_id(path: VirtualPath) -> FileId { RootedPath::new(VirtualRoot::Project, path).intern() }

pub(crate) fn without_bom(text: &str) -> &str { text.strip_prefix(UTF8_BOM).unwrap_or(text) }

pub(crate) fn parse(id: FileId, bytes: &Bytes) -> FileResult<Source> { Ok(Source::new(id, without_bom(bytes.as_str()?).to_owned())) }

pub(crate) fn missing(id: FileId) -> FileError { FileError::NotFound(id.vpath().get_without_slash().into()) }

#[cfg(feature = "ide")]
fn catalog<T>(root: &VirtualRoot, result: Result<T, impl Error>) -> Option<T> {
    result.inspect_err(|error| tracing::debug!({ EXCEPTION_MESSAGE } = %Report::new(error), ?root, "cannot list catalog entry")).ok()
}

// --- [PACKAGES]

pub fn unpack(mut archive: Archive<impl Read>) -> Result<VirtualFs, PackageError> {
    fn malformed(error: impl core::fmt::Display) -> PackageError { PackageError::MalformedArchive(Some(eco_format!("{error}"))) }

    archive
        .entries()
        .map_err(malformed)?
        .map(|entry| {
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
        })
        .filter_map(Result::transpose)
        .collect()
}

#[must_use]
pub fn package_closure(files: impl IntoIterator<Item = FileId>) -> HashSet<PackageSpec> {
    files
        .into_iter()
        .filter_map(|id| match id.root() {
            VirtualRoot::Package(spec) => Some(spec.clone()),
            VirtualRoot::Project => None,
        })
        .collect()
}
