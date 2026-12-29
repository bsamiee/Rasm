use core::fmt;
use core::mem::DropGuard;
use core::ops::Range;
use std::borrow::Cow;
use std::sync::{Arc, OnceLock};

use imbl::GenericHashMap;
use imbl::hashmap::Entry;
use imbl::shared_ptr::DefaultSharedPtr;
use itertools::Itertools as _;
use rustc_hash::FxBuildHasher;
use typst::foundations::Bytes;
use typst_kit::files::FileLoader;
use typst_library::diag::FileResult;
use typst_syntax::{FileId, Source};

use crate::files::{Cache, Storage, UTF8_BOM, missing, parse};
use crate::{Project, TypstError};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CHANGES]

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Change<'text> {
    Replace { file: FileId, range: Range<usize>, text: Cow<'text, str> },
    Write { file: FileId, bytes: Option<Bytes> },
    Revert(FileId),
    Move { from: FileId, to: FileId },
}

impl Change<'static> {
    #[must_use]
    pub fn write(file: FileId, text: impl AsRef<str> + Send + Sync + 'static) -> Self { Self::Write { file, bytes: Some(Bytes::from_string(text)) } }
}

#[derive(Clone)]
pub struct Editor<F> {
    pub mut(self) base: F,
    overlay: GenericHashMap<FileId, Option<Arc<File>>, FxBuildHasher, DefaultSharedPtr>,
}

impl<F> From<F> for Editor<F> {
    fn from(value: F) -> Self { Self { base: value, overlay: GenericHashMap::default() } }
}

impl<F> Editor<F> {
    pub fn ids(&self) -> impl ExactSizeIterator<Item = FileId> + '_ { self.overlay.keys().copied() }

    #[cfg(feature = "stream")]
    pub(super) fn with_base<G>(self, base: G) -> Editor<G> { Editor { base, ..self } }

    fn lookup(&self, id: FileId) -> FileResult<Option<&File>> { self.overlay.get(&id).map(|file| file.as_deref().ok_or_else(|| missing(id))).transpose() }
}

impl<F: Storage> Storage for Editor<F> {
    fn source(&self, id: FileId) -> FileResult<Source> { self.lookup(id)?.map_or_else(|| self.base.source(id), |file| file.source(id)) }

    fn file(&self, id: FileId) -> FileResult<Bytes> { self.lookup(id)?.map_or_else(|| self.base.file(id), |file| Ok(file.bytes())) }

    fn source_file(&self, id: FileId) -> (FileResult<Source>, FileResult<Bytes>) {
        match self.lookup(id) {
            Ok(None) => self.base.source_file(id),
            Ok(Some(file)) => (file.source(id), Ok(file.bytes())),
            Err(error) => (Err(error.clone()), Err(error)),
        }
    }
}

#[cfg(feature = "ide")]
impl<F: crate::ide::Catalog> crate::ide::Catalog for Editor<F> {
    fn collect_files(&self, current: FileId, files: &mut Vec<FileId>) {
        self.base.collect_files(current, files);
        files.retain(|id| !self.overlay.contains_key(id));
        files.extend(self.overlay.iter().filter_map(|(&id, file)| file.as_ref().map(|_| id)));
    }

    fn packages(&self) -> &[(typst_syntax::package::PackageSpec, Option<ecow::EcoString>)] { self.base.packages() }
}

impl<F> fmt::Debug for Editor<F> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { f.debug_struct("Editor").field("overlay", &format_args!("[{:?}]", self.overlay.keys().format(", "))).finish_non_exhaustive() }
}

// --- [FILE_OVERRIDES]

#[derive(Debug, Clone)]
enum File {
    Raw { bytes: Bytes, parsed: OnceLock<FileResult<Source>> },
    Edited { source: Source, bom: bool, encoded: OnceLock<Bytes> },
}

impl File {
    fn raw(bytes: Bytes) -> Arc<Self> { Arc::new(Self::Raw { bytes, parsed: OnceLock::new() }) }

    const fn edited(source: Source, bom: bool) -> Self { Self::Edited { source, bom, encoded: OnceLock::new() } }

    fn source(&self, id: FileId) -> FileResult<Source> {
        match self {
            Self::Raw { bytes, parsed } => parsed.get_or_init(|| parse(id, bytes)).clone(),
            Self::Edited { source, .. } => Ok(source.clone()),
        }
    }

    fn bytes(&self) -> Bytes {
        match self {
            Self::Raw { bytes, .. } => bytes.clone(),
            Self::Edited { source, bom, encoded } => encoded
                .get_or_init(|| match bom {
                    true => Bytes::from_string(format!("{UTF8_BOM}{}", source.text())),
                    false => Bytes::from_string(source.clone()),
                })
                .clone(),
        }
    }

    fn source_mut(&mut self, id: FileId) -> FileResult<&mut Source> {
        match self {
            Self::Raw { bytes, parsed } => {
                let source = parsed.get_or_init(|| parse(id, bytes)).clone()?;
                *self = Self::edited(source, bytes.starts_with(UTF8_BOM.as_bytes()));
                self.source_mut(id)
            }
            Self::Edited { source, encoded, .. } => {
                drop(encoded.take());
                Ok(source)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROJECT_EDITS]

impl<L: FileLoader> Project<Editor<Cache<L>>> {
    pub fn revise_files<R>(&mut self, edit: impl FnOnce(&mut L) -> R) -> R { self.files.base.revise(edit) }
}

impl<F: Storage> Project<Editor<F>> {
    pub fn edit<R>(&mut self, id: FileId, edit: impl FnOnce(&mut Source) -> R) -> FileResult<R> { self.files.edit(id, edit) }

    pub fn revise<'text>(&mut self, changes: impl IntoIterator<Item = Change<'text>>) -> Result<(), TypstError> {
        let mut draft = Editor { base: &self.files.base, overlay: self.files.overlay.clone() };
        (self.main, self.files.overlay) = (draft.apply(self.main, changes)?, draft.overlay);
        Ok(())
    }

    #[cfg(feature = "ide")]
    pub(crate) fn revise_observed<'text>(&mut self, world: &Project<crate::Sources>, changes: impl IntoIterator<Item = Change<'text>>) -> Result<(), TypstError> {
        use typst::World as _;

        use crate::files::sources::Observations;

        let invalidated = self.main != world.main || self.library() != world.library() || !Arc::ptr_eq(&self.fonts, &world.fonts) || self.now != world.now || self.now.date() != world.now.date();
        let mut draft = Editor { base: Observations::new(&self.files.base, self.main), overlay: self.files.overlay.clone() };
        let stale = invalidated.then_some(world.main).or_else(|| world.files.changes(&draft).next().map(|(file, _)| file));
        match stale {
            Some(file) => Err(TypstError::Stale { file }),
            None => {
                (self.main, self.files.overlay) = (draft.apply(self.main, changes)?, draft.overlay);
                Ok(())
            }
        }
    }
}

impl<F: Storage> Editor<F> {
    fn edit<R>(&mut self, id: FileId, edit: impl FnOnce(&mut Source) -> R) -> FileResult<R> {
        let update = |source: &mut Source| {
            let mut source = DropGuard::new(source, |source| locate(id, source));
            edit(&mut source)
        };
        match self.overlay.entry(id) {
            Entry::Occupied(entry) => {
                let file = entry.into_mut().as_mut().ok_or_else(|| missing(id))?;
                Ok(update(Arc::make_mut(file).source_mut(id)?))
            }
            Entry::Vacant(entry) => {
                let (source, bytes) = self.base.source_file(id);
                let (mut source, bom) = (source?, bytes?.starts_with(UTF8_BOM.as_bytes()));
                locate(id, &mut source);
                let original = source.clone();
                let result = update(&mut source);
                _ = (!core::ptr::eq(source.root(), original.root())).then(|| entry.insert(Some(Arc::new(File::edited(source, bom)))));
                Ok(result)
            }
        }
    }

    fn apply<'text>(&mut self, main: FileId, changes: impl IntoIterator<Item = Change<'text>>) -> Result<FileId, TypstError> {
        let failed = |file| move |source| TypstError::Edit { file, source };
        let replace = |range, text: Cow<'text, str>| {
            move |source: &mut Source| {
                let Range { start, end } = byte_range(source, range)?;
                let carriage = start.checked_sub(1).filter(|&byte| source.text().as_bytes().get(byte) == Some(&b'\r'));
                let (start, replacement) = match carriage {
                    Some(byte) => (byte, Cow::Owned(format!("\r{text}"))),
                    None => (start, text),
                };
                Ok::<_, TypstError>(source.edit(start..end, &replacement))
            }
        };
        changes.into_iter().try_fold(main, |main, change| match change {
            Change::Replace { file, range, text } => self.edit(file, replace(range, text)).map_err(failed(file))?.map(|_| main),
            Change::Write { file, bytes } => {
                drop(self.overlay.insert(file, bytes.map(File::raw)));
                Ok(main)
            }
            Change::Revert(file) => {
                drop(self.overlay.remove(&file));
                Ok(main)
            }
            Change::Move { from, to } if from != to => {
                let bytes = self.file(from).map_err(failed(from))?;
                self.overlay.extend([(from, None), (to, Some(File::raw(bytes)))]);
                Ok(match main {
                    moved if moved == from => to,
                    other => other,
                })
            }
            Change::Move { .. } => Ok(main),
        })
    }
}

// --- [SOURCE_COORDINATES]

pub(crate) fn byte_range(source: &Source, range: Range<usize>) -> Result<Range<usize>, TypstError> {
    let lines = source.lines();
    let byte = |offset| lines.utf16_to_byte(offset).filter(|&index| lines.byte_to_utf16(index) == Some(offset));
    byte(range.start).zip(byte(range.end)).filter(|(start, end)| start <= end).map(|(start, end)| start..end).ok_or(TypstError::Utf16Range { file: source.id(), range })
}

fn locate(id: FileId, source: &mut Source) { _ = (source.id() != id).then(|| *source = Source::new(id, source.text().to_owned())); }
