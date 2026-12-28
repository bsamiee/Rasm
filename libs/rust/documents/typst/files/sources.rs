use core::ptr;
use std::sync::{Arc, OnceLock};

use typst::foundations::Bytes;
use typst_library::diag::FileResult;
use typst_syntax::{FileId, Source};

use super::{Cache, Slot, Storage, missing, parse};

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
    const fn dependency(&self) -> Dependency<'_> {
        match &self.source {
            Parsed::Observed { source, read_bytes } => Dependency { bytes: &self.bytes, source: Some(source), read_bytes: *read_bytes },
            Parsed::Derived(_) => Dependency { bytes: &self.bytes, source: None, read_bytes: true },
        }
    }

    fn source(&self, id: FileId) -> FileResult<Source> {
        match &self.source {
            Parsed::Observed { source, .. } => source,
            Parsed::Derived(source) => source.get_or_init(|| self.bytes.as_ref().map_err(Clone::clone).and_then(|bytes| parse(id, bytes))),
        }
        .clone()
    }
}

// --- [PROJECTION] ----------------------------------------------------------------------

impl Sources {
    pub fn ids(&self) -> impl ExactSizeIterator<Item = FileId> + '_ { self.0.iter().map(|(id, _)| *id) }

    #[must_use]
    pub fn dependency(&self, id: FileId) -> Option<Dependency<'_>> { self.get(id).map(File::dependency) }

    pub fn dependencies(&self) -> impl ExactSizeIterator<Item = (FileId, Dependency<'_>)> + '_ { self.0.iter().map(|(id, file)| (*id, file.dependency())) }

    pub fn changes<'sources>(&'sources self, next: &'sources dyn Storage) -> impl Iterator<Item = (FileId, FileChange)> + 'sources {
        self.dependencies().filter_map(move |(id, file)| file.change(id, next).map(|change| (id, change)))
    }

    #[must_use]
    pub fn changed(&self, id: FileId, next: &dyn Storage) -> Option<FileChange> { self.dependency(id)?.change(id, next) }

    fn get(&self, id: FileId) -> Option<&File> {
        let index = self.0.binary_search_by_key(&id.into_raw(), |(candidate, _)| candidate.into_raw()).ok()?;
        Some(&self.0[index].1)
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
    let coordinates = |source: &Source, line| {
        let byte = source.lines().line_to_byte(line)?;
        Some((byte, source.lines().byte_to_utf16(byte)?))
    };
    previous.id() == next.id()
        && (ptr::eq(previous.root(), next.root())
            || previous.text() == next.text()
                && previous.root() == next.root()
                && previous.lines().len_lines() == next.lines().len_lines()
                && (0..previous.lines().len_lines()).all(|line| coordinates(previous, line) == coordinates(next, line)))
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
            || {
                let error = missing(id);
                (Err(error.clone()), Err(error))
            },
            |file| (file.source(id), file.bytes.clone()),
        )
    }
}

// --- [CAPTURE] -------------------------------------------------------------------------

pub(crate) struct Observations<'store> {
    cache: Cache<&'store dyn Storage>,
    main: (FileId, OnceLock<Slot>),
}

impl From<Slot> for File {
    fn from(value: Slot) -> Self {
        Self {
            bytes: value.bytes,
            source: value.source.into_inner().map_or_else(|| Parsed::Derived(OnceLock::new()), |source| Parsed::Observed { source, read_bytes: value.read_bytes.into_inner().is_some() }),
        }
    }
}

impl<'store> Observations<'store> {
    pub(crate) fn new(store: &'store dyn Storage, main: FileId) -> Self { Self { cache: Cache::new(store), main: (main, OnceLock::new()) } }

    pub(crate) fn finish(self) -> Sources {
        let main = self.main.1.into_inner().map(|slot| (self.main.0, File::from(slot)));
        let files = self.cache.files.into_inner();
        let observed: Arc<[_]> = match (main, files.is_empty()) {
            (Some(entry), true) => Arc::new([entry]),
            (None, true) => Arc::default(),
            (main, false) => {
                let mut entries = Vec::with_capacity(files.len() + usize::from(main.is_some()));
                entries.extend(main);
                entries.extend(files.into_iter().filter_map(|(id, cell)| Arc::unwrap_or_clone(cell).into_inner().map(|slot| (id, File::from(slot)))));
                entries.sort_unstable_by_key(|(id, _)| id.into_raw());
                Arc::from(entries)
            }
        };
        Sources(observed)
    }

    fn observe<R>(&self, id: FileId, read: impl FnOnce(&OnceLock<Slot>, &dyn Storage) -> R) -> R {
        match &self.main {
            (main, slot) if *main == id => read(slot, self.cache.loader),
            _ => read(&self.cache.slot(id), self.cache.loader),
        }
    }
}

impl Storage for Observations<'_> {
    fn source(&self, id: FileId) -> FileResult<Source> {
        self.observe(id, |cell, store| {
            let slot = cell.get_or_init(|| {
                let (source, bytes) = store.source_file(id);
                Slot::new(bytes, source.into())
            });
            slot.source.get_or_init(|| store.source(id)).clone()
        })
    }

    fn file(&self, id: FileId) -> FileResult<Bytes> {
        self.observe(id, |cell, store| {
            let slot = cell.get_or_init(|| Slot::new(store.file(id), OnceLock::new()));
            slot.read_bytes.get_or_init(|| ());
            slot.bytes.clone()
        })
    }
}
