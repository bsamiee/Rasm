use core::ptr;
use std::sync::nonpoison::RwLock;
use std::sync::{Arc, OnceLock};

use rustc_hash::FxHashMap;
use typst::foundations::Bytes;
use typst_library::diag::{FileError, FileResult};
use typst_syntax::{FileId, Source};

use crate::files::Storage;

pub(crate) const UTF8_BOM: &str = "\u{feff}";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct Sources(Arc<[(FileId, File)]>);

#[derive(Debug)]
pub struct Dependency<'sources> {
    pub bytes: &'sources FileResult<Bytes>,
    pub source: Option<&'sources FileResult<Source>>,
    pub read_bytes: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FileChange {
    Bytes,
    Source,
    Both,
}

#[derive(Debug)]
struct File {
    bytes: FileResult<Bytes>,
    source: Parsed,
}

#[derive(Debug)]
enum Parsed {
    Observed { source: FileResult<Source>, read_bytes: bool },
    Derived(OnceLock<FileResult<Source>>),
}

impl File {
    fn dependency(&self) -> Dependency<'_> {
        match &self.source {
            Parsed::Observed { source, read_bytes } => Dependency { bytes: &self.bytes, source: Some(source), read_bytes: *read_bytes },
            Parsed::Derived(_) => Dependency { bytes: &self.bytes, source: None, read_bytes: true },
        }
    }

    fn source(&self, id: FileId) -> FileResult<Source> {
        match &self.source {
            Parsed::Observed { source, .. } => source,
            Parsed::Derived(source) => source.get_or_init(|| self.bytes.as_ref().map_err(Clone::clone).and_then(|bytes| parse(id, bytes))),
        }.clone()
    }
}

// --- [PROJECTION] ----------------------------------------------------------------------

impl Sources {
    pub fn ids(&self) -> impl ExactSizeIterator<Item = FileId> + '_ { self.0.iter().map(|(id, _)| *id) }

    pub fn parsed(&self) -> impl Iterator<Item = FileId> + '_ {
        self.0.iter().filter_map(|(id, file)| matches!(file.source, Parsed::Observed { .. }).then_some(*id))
    }

    #[must_use]
    pub fn dependency(&self, id: FileId) -> Option<Dependency<'_>> { self.get(id).map(File::dependency) }

    pub fn dependencies(&self) -> impl ExactSizeIterator<Item = (FileId, Dependency<'_>)> + '_ {
        self.0.iter().map(|(id, file)| (*id, file.dependency()))
    }

    pub fn changes<'sources>(&'sources self, next: &'sources dyn Storage) -> impl Iterator<Item = (FileId, FileChange)> + 'sources {
        self.dependencies().filter_map(move |(id, file)| file.change(id, next).map(|change| (id, change)))
    }

    #[must_use]
    pub fn changed(&self, id: FileId, next: &dyn Storage) -> Option<FileChange> { self.dependency(id)?.change(id, next) }

    #[cfg(feature = "ide")]
    pub(crate) fn available(&self) -> impl Iterator<Item = FileId> + '_ {
        self.dependencies().filter_map(|(id, Dependency { bytes, source, .. })| {
            (bytes.is_ok() || source.is_some_and(Result::is_ok)).then_some(id)
        })
    }

    fn get(&self, id: FileId) -> Option<&File> {
        match self.0.binary_search_by_key(&id.into_raw(), |(candidate, _)| candidate.into_raw()) {
            Ok(index) => Some(&self.0[index].1),
            Err(_) => None,
        }
    }
}

impl Dependency<'_> {
    fn change(&self, id: FileId, next: &dyn Storage) -> Option<FileChange> {
        match (self.source, self.read_bytes) {
            (Some(previous), true) => {
                let (source, bytes) = next.source_file(id);
                match (differs(previous, &source, same_source), differs(self.bytes, &bytes, same_bytes)) {
                    (true, true) => Some(FileChange::Both),
                    (true, false) => Some(FileChange::Source),
                    (false, true) => Some(FileChange::Bytes),
                    (false, false) => None,
                }
            }
            (Some(previous), false) => differs(previous, &next.source(id), same_source).then_some(FileChange::Source),
            (None, _) => differs(self.bytes, &next.file(id), same_bytes).then_some(FileChange::Bytes),
        }
    }
}

fn differs<T>(previous: &FileResult<T>, next: &FileResult<T>, equal: impl FnOnce(&T, &T) -> bool) -> bool {
    match (previous, next) {
        (Ok(previous), Ok(next)) => !equal(previous, next),
        (Err(previous), Err(next)) => previous != next,
        _ => true,
    }
}

fn same_source(previous: &Source, next: &Source) -> bool {
    previous.id() == next.id()
        && (ptr::eq(previous.root(), next.root())
            || previous.text() == next.text()
                && previous.root() == next.root()
                && previous.lines().len_lines() == next.lines().len_lines()
                && (0..previous.lines().len_lines()).all(|line| {
                    let coordinates = |source: &Source| source.lines().line_to_byte(line)
                        .and_then(|byte| source.lines().byte_to_utf16(byte).map(|utf16| (byte, utf16)));
                    coordinates(previous) == coordinates(next)
                }))
}

fn same_bytes(previous: &Bytes, next: &Bytes) -> bool {
    let (previous, next) = (previous.as_slice(), next.as_slice());
    ptr::eq(previous, next) || previous == next
}

impl Storage for Sources {
    fn source(&self, id: FileId) -> FileResult<Source> { self.get(id).ok_or_else(|| missing(id))?.source(id) }

    fn file(&self, id: FileId) -> FileResult<Bytes> { self.get(id).ok_or_else(|| missing(id))?.bytes.clone() }

    fn source_file(&self, id: FileId) -> (FileResult<Source>, FileResult<Bytes>) {
        self.get(id).map_or_else(
            || { let error = missing(id); (Err(error.clone()), Err(error)) },
            |file| (file.source(id), file.bytes.clone()),
        )
    }
}

pub(super) fn parse(id: FileId, bytes: &Bytes) -> FileResult<Source> {
    let text = bytes.as_str()?;
    Ok(Source::new(id, text.strip_prefix(UTF8_BOM).unwrap_or(text).to_owned()))
}

pub(super) fn missing(id: FileId) -> FileError { FileError::NotFound(id.vpath().get_without_slash().into()) }

// --- [CAPTURE] -------------------------------------------------------------------------

pub(crate) struct Observations<'store> {
    store: &'store dyn Storage,
    main: (FileId, Slot),
    files: RwLock<FxHashMap<FileId, Arc<Slot>>>,
}

#[derive(Default, Clone)]
struct Slot {
    bytes: OnceLock<FileResult<Bytes>>,
    source: OnceLock<FileResult<Source>>,
    read_bytes: OnceLock<()>,
}

impl Slot {
    fn finish(self) -> Option<File> {
        Some(File {
            bytes: self.bytes.into_inner()?,
            source: self.source.into_inner().map_or_else(
                || Parsed::Derived(OnceLock::new()),
                |source| Parsed::Observed { source, read_bytes: self.read_bytes.into_inner().is_some() },
            ),
        })
    }

    fn source(&self, id: FileId, store: &dyn Storage) -> &FileResult<Source> {
        self.source.get_or_init(|| {
            let mut source = None;
            _ = self.bytes.get_or_init(|| {
                let (parsed, bytes) = store.source_file(id);
                source = Some(parsed);
                bytes
            });
            source.unwrap_or_else(|| store.source(id))
        })
    }

    fn raw(&self) -> Option<&FileResult<Bytes>> {
        _ = self.read_bytes.get_or_init(|| ());
        self.bytes.get()
    }
}

impl<'store> Observations<'store> {
    pub(crate) fn new(store: &'store dyn Storage, main: FileId) -> Self {
        Self { store, main: (main, Slot::default()), files: RwLock::default() }
    }

    pub(crate) fn finish(self) -> Sources {
        let (id, slot) = self.main;
        let main = slot.finish().map(|file| (id, file));
        let files = self.files.into_inner();
        let observed: Arc<[_]> = match (main, files.is_empty()) {
            (Some(entry), true) => Arc::new([entry]),
            (None, true) => Arc::default(),
            (main, false) => {
                let mut entries = Vec::with_capacity(files.len() + usize::from(main.is_some()));
                entries.extend(main);
                entries.extend(files.into_iter().filter_map(|(id, slot)| Arc::unwrap_or_clone(slot).finish().map(|file| (id, file))));
                entries.sort_unstable_by_key(|(id, _)| id.into_raw());
                Arc::from(entries)
            }
        };
        Sources(observed)
    }

    fn observe<T: Clone>(&self, id: FileId, cached: impl Fn(&Slot) -> Option<&T>, load: impl FnOnce(&Slot) -> &T) -> T {
        match &self.main {
            (main, slot) if *main == id => load(slot).clone(),
            _ => {
                let ready = self.files.read().get(&id).and_then(|slot| cached(slot)).cloned();
                ready.unwrap_or_else(|| {
                    let slot = self.files.write().entry(id).or_default().clone();
                    load(&slot).clone()
                })
            }
        }
    }
}

impl Storage for Observations<'_> {
    fn source(&self, id: FileId) -> FileResult<Source> {
        self.observe(id, |slot| slot.source.get(), |slot| slot.source(id, self.store))
    }

    fn file(&self, id: FileId) -> FileResult<Bytes> {
        self.observe(id, Slot::raw, |slot| {
            slot.raw().unwrap_or_else(|| slot.bytes.get_or_init(|| self.store.file(id)))
        })
    }
}
