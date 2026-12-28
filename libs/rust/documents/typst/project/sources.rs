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
pub struct Sources {
    files: Arc<FxHashMap<FileId, Arc<File>>>,
}

#[derive(Debug, Default)]
struct File {
    bytes: OnceLock<FileResult<Bytes>>,
    source: OnceLock<(SourceOrigin, FileResult<Source>)>,
}

impl File {
    fn bytes(&self, id: FileId) -> FileResult<&Bytes> {
        self.bytes.get().ok_or_else(|| missing(id))?.as_ref().map_err(Clone::clone)
    }
}

#[derive(Debug)]
enum SourceOrigin {
    Observed,
    Derived,
}

impl Sources {
    pub fn ids(&self) -> impl ExactSizeIterator<Item = FileId> + '_ { self.files.keys().copied() }

    pub fn parsed(&self) -> impl Iterator<Item = FileId> + '_ {
        self.files.iter().filter_map(|(&id, file)| matches!(file.source.get(), Some((SourceOrigin::Observed, _))).then_some(id))
    }

    #[cfg(feature = "ide")]
    pub(crate) fn available(&self) -> impl Iterator<Item = FileId> + '_ {
        self.files.iter().filter_map(|(&id, file)| {
            (matches!(file.bytes.get(), Some(Ok(_))) || matches!(file.source.get(), Some((SourceOrigin::Observed, Ok(_))))).then_some(id)
        })
    }
}

impl Storage for Sources {
    fn source(&self, id: FileId) -> FileResult<Source> {
        let file = self.files.get(&id).ok_or_else(|| missing(id))?;
        file.source.get_or_init(|| (SourceOrigin::Derived, file.bytes(id).and_then(|bytes| parse(id, bytes)))).1.clone()
    }

    fn file(&self, id: FileId) -> FileResult<Bytes> { self.files.get(&id).ok_or_else(|| missing(id))?.bytes(id).cloned() }
}

pub(super) fn parse(id: FileId, bytes: &Bytes) -> FileResult<Source> {
    let text = bytes.as_str()?;
    Ok(Source::new(id, text.strip_prefix(UTF8_BOM).unwrap_or(text).to_owned()))
}

pub(super) fn missing(id: FileId) -> FileError { FileError::NotFound(id.vpath().get_without_slash().into()) }

pub(crate) struct Observations<'store> {
    store: &'store dyn Storage,
    files: RwLock<FxHashMap<FileId, Arc<File>>>,
}

impl<'store> Observations<'store> {
    pub(crate) fn new(store: &'store dyn Storage) -> Self { Self { store, files: RwLock::default() } }

    pub(crate) fn finish(self) -> Sources { Sources { files: Arc::new(self.files.into_inner()) } }

    fn observe<T: Clone>(&self, id: FileId, cached: impl FnOnce(&File) -> Option<&T>, load: impl FnOnce(&File) -> &T) -> T {
        let result = self.files.read().get(&id).and_then(|file| cached(file)).cloned();
        result.unwrap_or_else(|| {
            let file = self.files.write().entry(id).or_default().clone();
            load(&file).clone()
        })
    }
}

impl Storage for Observations<'_> {
    fn source(&self, id: FileId) -> FileResult<Source> {
        self.observe(
            id,
            |file| file.bytes.get().and(file.source.get()).map(|(_, source)| source),
            |file| {
                let (_, source) = file.source.get_or_init(|| (SourceOrigin::Observed, self.store.source(id)));
                _ = file.bytes.get_or_init(|| self.store.file(id));
                source
            },
        )
    }

    fn file(&self, id: FileId) -> FileResult<Bytes> { self.observe(id, |file| file.bytes.get(), |file| file.bytes.get_or_init(|| self.store.file(id))) }
}
